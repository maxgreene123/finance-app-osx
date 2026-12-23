// Settings, rules, and the welcome screen.

import FinanceCore
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var token = ""
    @State private var confirmDisconnect = false
    @State private var confirmErase = false
    @State private var choosingFolder = false
    @State private var connectingNextcloud = false
    @State private var changingNextcloudFolder = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if store.isConnected {
                        // A Label here becomes the row's own icon and title and stretches the row.
                        LabeledContent("SimpleFIN") {
                            HStack(spacing: 6) {
                                Image(systemName: "checkmark.circle.fill")
                                Text("Connected")
                            }
                            .foregroundStyle(.green)
                        }
                        if let last = store.lastSync {
                            LabeledContent("Last sync") { Text(last, format: .relative(presentation: .named)) }
                        }
                        Button {
                            Task { await store.sync() }
                        } label: {
                            Label(store.isSyncing ? "Syncing…" : "Sync Now", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .disabled(store.isSyncing)
                        ForEach(store.items) { item in
                            LabeledContent(item.institutionName) {
                                Image(systemName: item.needsAttention ? "exclamationmark.triangle.fill" : "checkmark")
                                    .foregroundStyle(item.needsAttention ? .orange : .secondary)
                                    .accessibilityLabel(item.needsAttention ? "Needs attention" : "Working")
                            }
                        }
                        Link(destination: SimpleFIN.bridgeURL) {
                            Label("Manage Banks on SimpleFIN Bridge", systemImage: "arrow.up.forward.app")
                        }
                        Button("Disconnect", role: .destructive) { confirmDisconnect = true }
                    } else {
                        SetupTokenField(token: $token)
                    }
                } header: {
                    Text("Bank Connection")
                } footer: {
                    Text("The Bridge refreshes about once a day. The first sync gets the last \(SimpleFIN.maxWindowDays) days. The access key is kept in the Keychain on this \(thisDevice) only.")
                }

                Section {
                    LabeledContent("This device", value: store.deviceLabel)
                    Picker("Sync mode", selection: Binding(get: { store.syncMode }, set: { store.setSyncMode($0) })) {
                        Text("Two-way · all devices").tag(CategorySync.Mode.twoWay)
                        Text("Download only · all devices").tag(CategorySync.Mode.downloadAll)
                        Text("Download only · choose a device…").tag(CategorySync.Mode.chooseSource)
                        ForEach(store.sourceIDs, id: \.self) { id in
                            Text("Download from \(store.sourceLabel(id))").tag(CategorySync.Mode.downloadFrom(id))
                        }
                    }
                    .disabled(store.isCloudSyncing)
                    if let place = store.syncPlace {
                        switch place {
                        case .folder(let name):
                            LabeledContent("Folder", value: name)
                        case .nextcloud(let account):
                            LabeledContent("Nextcloud", value: "\(account.loginName) on \(account.server.host() ?? "")")
                            LabeledContent("Folder", value: account.folder)
                        }
                        if let error = store.cloudError {
                            Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        } else if store.syncMode == .chooseSource {
                            Text(store.sourceIDs.isEmpty ? "No other devices found." : "Choose a device in Sync mode.")
                        } else if let last = store.lastCloudSync {
                            LabeledContent("Last sync") { Text(last, format: .relative(presentation: .named)) }
                        }
                        Button {
                            Task { await store.syncCategoriesNow() }
                        } label: {
                            Label(store.isCloudSyncing ? "Syncing…" : "Sync Categories Now",
                                  systemImage: "arrow.triangle.2.circlepath.icloud")
                        }
                        .disabled(store.isCloudSyncing)
                        Button("Change Folder…", systemImage: "folder") {
                            if case .folder = place { choosingFolder = true } else { changingNextcloudFolder = true }
                        }
                        Button("Stop Syncing", role: .destructive) { store.stopCloudSync() }
                    } else {
                        Button("Choose iCloud Drive Folder…", systemImage: "folder.badge.plus") { choosingFolder = true }
                        Button("Connect Nextcloud…", systemImage: "cloud") { connectingNextcloud = true }
                    }
                } header: {
                    Text("Sync Between Devices")
                } footer: {
                    Text("Use the same iCloud Drive folder, or the same Nextcloud folder, on your Mac and iPhone. Custom categories, icons, rules, and categories you pick by hand sync between them. Each device still gets bank data from SimpleFIN itself.")
                }

                Section("Categories") {
                    NavigationLink {
                        RulesView()
                    } label: {
                        LabeledContent("Rules", value: "\(store.rules.count)")
                    }
                }

                Section {
                    Button(role: .destructive) { confirmErase = true } label: {
                        Label("Erase All Data", systemImage: "trash").foregroundStyle(.red)
                    }
                } header: {
                    Text("Data")
                } footer: {
                    Text("Everything is stored on this \(thisDevice) in a SQLite file that uses the same format as the desktop app.")
                }

                Section {
                    LabeledContent("Version",
                                   value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—")
                }
            }
            .navigationTitle("Settings")
            .inlineTitle()
            .formStyle(.grouped)
            #if os(iOS)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                }
            }
            #endif
            .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
                switch result {
                case .success(let url): Task { await store.setCloudFolder(url) }
                case .failure(let error):
                    store.notice = Store.Notice(title: "Couldn't use that folder", message: error.localizedDescription)
                }
            }
            .sheet(isPresented: $connectingNextcloud) { NextcloudSignInView() }
            .sheet(isPresented: $changingNextcloudFolder) { NextcloudFolderView() }
            .confirmationDialog("Disconnect SimpleFIN?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
                Button("Disconnect, Keep Data") { store.disconnect(erase: false) }
                Button("Disconnect and Erase Data", role: .destructive) { store.disconnect(erase: true) }
            } message: {
                Text("To connect again you'll need a new setup token.")
            }
            .confirmationDialog("Erase all data?", isPresented: $confirmErase, titleVisibility: .visible) {
                Button("Erase All Data", role: .destructive) {
                    store.eraseAll()
                    if !store.isConnected { dismiss() }
                }
            } message: {
                Text("Accounts, transactions, rules, and the categories you made are deleted from this \(thisDevice)\(store.isCloudSyncOn ? ", and it stops syncing with your other devices" : ""). This can't be undone.\(store.isConnected ? " SimpleFIN stays connected, so the next sync brings recent transactions back." : "")")
            }
            .noticeAlert() // Around the sheets, so it knows when one covers it.
        }
    }
}

/// Signs in to Nextcloud in the browser, then syncs through a folder there.
struct NextcloudSignInView: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var server = ""
    @State private var folder = "Finance"
    @State private var signIn: Task<Void, Never>?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Server", text: $server, prompt: Text("cloud.example.com"))
                        .textContentType(.URL)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                    TextField("Folder", text: $folder, prompt: Text("Finance"))
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                } footer: {
                    Text("Finance opens Nextcloud in your browser so you can sign in. Use the same server and folder on your other devices. The folder is created if needed.")
                }
                if signIn != nil {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text("Waiting for you to grant access in the browser…")
                        }
                    }
                } else if let error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Connect Nextcloud")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Sign In", action: start)
                        .disabled(server.trimmingCharacters(in: .whitespaces).isEmpty || signIn != nil)
                }
            }
        }
        #if os(macOS)
        .frame(width: 440)
        #endif
        .noticeAlert()
        .onDisappear { signIn?.cancel() }
    }

    private func start() {
        guard let url = Nextcloud.serverURL(server) else {
            error = server.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("http://")
                ? "Finance only connects to Nextcloud over HTTPS. Use an address that starts with https://."
                : "Enter your Nextcloud server address, such as cloud.example.com."
            return
        }
        error = nil
        let folder = folder
        signIn = Task {
            defer { signIn = nil }
            do {
                // Signing in makes an app password on the server, so check first that it can be saved.
                try Keychain.checkWritable(Keychain.nextcloudKey)
                let flow = try await Nextcloud.startLogin(server: url)
                openURL(flow.login)
                let result = try await Nextcloud.finishLogin(flow, folder: folder)
                store.setNextcloud(result.account, password: result.password)
                dismiss()
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

/// Moves Nextcloud sync to another folder in the same account, without signing in again.
struct NextcloudFolderView: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var folder = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Folder", text: $folder, prompt: Text("Finance"))
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                        .onSubmit(save)
                } footer: {
                    Text("A path in your Nextcloud files, such as Finance or Apps/Finance. Finance creates it if needed and syncs there right away. Use the same folder on your other devices.")
                }
                if let error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Change Sync Folder")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                }
            }
        }
        #if os(macOS)
        .frame(width: 440)
        #endif
        .noticeAlert()
        .onAppear {
            if case .nextcloud(let account) = store.syncPlace { folder = account.folder }
        }
    }

    private func save() {
        do {
            try store.setNextcloudFolder(folder)
            dismiss()
        } catch {
            self.error = "Couldn't save the folder: \(error.localizedDescription)"
        }
    }
}

/// Gear button: a sheet on iPhone, the Settings window on Mac.
struct SettingsToolbarItem: ToolbarContent {
    @Binding var show: Bool

    var body: some ToolbarContent {
        #if os(iOS)
        ToolbarItem(placement: .topBarLeading) {
            Button("Settings", systemImage: "gearshape") { show = true }
        }
        #else
        ToolbarItem(placement: .navigation) {
            OpenSettingsButton(title: "Settings", systemImage: "gearshape")
        }
        #endif
    }
}

#if os(macOS)
/// Opens the Settings window. It is a window group, so `SettingsLink` can't open it.
struct OpenSettingsButton: View {
    static let windowID = "settings"
    @Environment(\.openWindow) private var openWindow
    let title: String
    var systemImage: String?

    var body: some View {
        if let systemImage {
            Button(title, systemImage: systemImage, action: open)
        } else {
            Button(title, action: open)
        }
    }

    /// The same value each time brings the open window forward instead of making another.
    private func open() { openWindow(id: Self.windowID, value: Self.windowID) }
}
#endif

struct SetupTokenField: View {
    @Environment(Store.self) private var store
    @Binding var token: String
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        let buttons = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
        TextField("Setup token", text: $token, prompt: Text("Paste setup token"), axis: .vertical)
            .labelsHidden()
            .lineLimit(1...4)
            .font(.callout.monospaced())
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .autocorrectionDisabled()
        buttons {
            PasteButton(payloadType: String.self) { strings in
                if let s = strings.first { token = s }
            }
            .buttonBorderShape(.capsule)
            .labelStyle(.titleAndIcon)
            if !textSize.isAccessibilitySize { Spacer() }
            Button {
                Task {
                    await store.connect(setupToken: token)
                    if store.isConnected { token = "" }
                }
            } label: {
                if store.isSyncing {
                    ProgressView()
                } else {
                    Text("Connect").fontWeight(.semibold).lineLimit(1)
                }
            }
            .buttonStyle(.glassProminent)
            .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.isSyncing)
        }
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
        Link(destination: SimpleFIN.bridgeURL) {
            Label("Get a token at SimpleFIN Bridge", systemImage: "arrow.up.forward.app")
        }
    }
}

struct RulesView: View {
    @Environment(Store.self) private var store

    var body: some View {
        List {
            if store.rules.isEmpty {
                ContentUnavailableView("No rules yet", systemImage: "wand.and.stars",
                                       description: Text("Change a transaction's category and Finance offers to make a rule."))
                    .listRowBackground(Color.clear)
            }
            Section {
                ForEach(store.rules) { rule in
                    let cat = store.category(rule.categoryID)
                    HStack(spacing: 14) {
                        CategoryIcon(name: cat?.name, size: 30)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rule.pattern).font(.body.monospaced()).lineLimit(1)
                            Text("\(matchText(rule)) → \(cat?.name ?? "?")")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .swipeActions {
                        Button("Delete", systemImage: "trash", role: .destructive) { store.deleteRule(rule) }
                    }
                }
            } footer: {
                if !store.rules.isEmpty {
                    Text("Rules run before the built-in merchant list. Categories you set by hand are never changed.")
                }
            }
        }
        .navigationTitle("Rules")
    }

    private func matchText(_ r: Rule) -> String {
        let field = switch r.field {
        case .any: "Description"
        case .merchant: "Merchant"
        case .name: "Bank text"
        }
        let how = switch r.matchType {
        case .contains: "contains"
        case .exact: "is"
        case .regex: "matches"
        }
        return "\(field) \(how)"
    }
}

struct WelcomeView: View {
    @Environment(Store.self) private var store
    @State private var token = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 14) {
                        Image(systemName: "dollarsign")
                            .font(.system(size: 44, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 96, height: 96)
                            .background(LinearGradient(colors: [Color(red: 0.29, green: 0.89, blue: 0.54),
                                                                Color(red: 0.04, green: 0.48, blue: 0.23)],
                                                       startPoint: .top, endPoint: .bottom),
                                        in: .rect(cornerRadius: 26, style: .continuous))
                            .glassEffect(.regular, in: .rect(cornerRadius: 26, style: .continuous))
                        Text("Finance").font(.largeTitle.bold())
                        Text("Balances, spending, and automatic categories, from your banks through SimpleFIN Bridge.")
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .listRowBackground(Color.clear)
                }

                Section {
                    SetupTokenField(token: $token)
                } header: {
                    Text("Connect Your Banks")
                } footer: {
                    Text("On bridge.simplefin.org ($1.50/month), add your banks and create an app connection. Copy its setup token and paste it here.")
                }

                Section {
                    Button("Try With Demo Data", systemImage: "sparkles") { store.loadDemo() }
                } footer: {
                    Text("Made-up accounts and a year of transactions. Connecting your banks replaces them.")
                }
            }
            .formStyle(.grouped)
            .scrollDismissesKeyboard(.immediately) // It covers the buttons below the token.
        }
    }
}
