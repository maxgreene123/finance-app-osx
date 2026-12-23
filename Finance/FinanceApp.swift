import FinanceCore
import SwiftUI

@main
struct FinanceApp: App {
    @State private var store = Store()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        // With an id, macOS saves the window's size under it. Without one it uses the names of the
        // views inside, which change.
        WindowGroup(id: "main") {
            Group {
                if store.hasData || store.isConnected {
                    // Erasing closes the screens that show erased data.
                    RootView().id(store.dataGeneration)
                } else {
                    WelcomeView()
                }
            }
            .noticeAlert()
            .environment(store)
            .onChange(of: scenePhase, initial: true) { _, phase in
                if phase == .active { Task { await store.syncIfStale() } }
                if phase == .background { store.syncPendingEdits() }
            }
            #if os(macOS)
            .frame(minWidth: 760, minHeight: 560)
            #endif
        }
        #if os(macOS)
        .defaultSize(width: 1100, height: 780)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Sync Now") { Task { await store.sync() } }
                    .keyboardShortcut("r")
                    .disabled(!store.isConnected || store.isSyncing)
            }
            CommandGroup(replacing: .appSettings) {
                OpenSettingsButton(title: "Settings…").keyboardShortcut(",")
            }
            TabCommands()
        }
        #endif

        #if os(macOS)
        // A window group, not a Settings or Window scene. Those keep their window after it
        // closes, and yabai's autoraise can raise that window back onto the screen.
        // Opening it with the same value each time keeps it to one window.
        WindowGroup("Settings", id: OpenSettingsButton.windowID, for: String.self) { _ in
            SettingsView()
                .environment(store)
                .frame(width: 520, height: 640)
        }
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)
        .commandsRemoved()
        #endif
    }
}

enum AppTab: Hashable {
    case overview, activity, accounts, search
}

extension EnvironmentValues {
    /// Changes with each Find command.
    @Entry var findRequests = 0
}

#if os(macOS)
/// The tab of the window in front, for the menu bar.
private nonisolated struct AppTabKey: FocusedValueKey {
    typealias Value = Binding<AppTab>
}

/// Counts Find commands in the window in front, so each one moves to the search field.
private nonisolated struct FindRequestsKey: FocusedValueKey {
    typealias Value = Binding<Int>
}

nonisolated extension FocusedValues {
    var appTab: Binding<AppTab>? {
        get { self[AppTabKey.self] }
        set { self[AppTabKey.self] = newValue }
    }

    var findRequests: Binding<Int>? {
        get { self[FindRequestsKey.self] }
        set { self[FindRequestsKey.self] = newValue }
    }
}

/// View › Overview, Activity, Accounts, Search, and Edit › Find.
private struct TabCommands: Commands {
    @FocusedValue(\.appTab) private var tab
    @FocusedValue(\.findRequests) private var findRequests

    var body: some Commands {
        CommandGroup(before: .sidebar) {
            item("Overview", .overview, "1")
            item("Activity", .activity, "2")
            item("Accounts", .accounts, "3")
            item("Search", .search, "4")
            Divider()
        }
        CommandGroup(after: .pasteboard) {
            Button("Find…") {
                tab?.wrappedValue = .search
                findRequests?.wrappedValue += 1
            }
            .keyboardShortcut("f")
            .disabled(tab == nil)
        }
    }

    private func item(_ title: String, _ target: AppTab, _ key: KeyEquivalent) -> some View {
        Button(title) { tab?.wrappedValue = target }
            .keyboardShortcut(key)
            .disabled(tab == nil)
    }
}
#endif

struct RootView: View {
    @Environment(Store.self) private var store
    @State private var tab: AppTab = {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-tab"), i + 1 < args.count {
            return ["activity": .activity, "accounts": .accounts, "search": .search][args[i + 1]] ?? .overview
        }
        #endif
        return .overview
    }()
    @State private var findRequests = 0

    var body: some View {
        TabView(selection: $tab) {
            Tab("Overview", systemImage: "chart.pie.fill", value: .overview) {
                OverviewView(tab: $tab)
            }
            Tab("Activity", systemImage: "list.bullet.rectangle.portrait.fill", value: .activity) {
                ActivityView()
            }
            .badge(store.pendingCount)
            Tab("Accounts", systemImage: "building.columns.fill", value: .accounts) {
                AccountsView()
            }
            Tab(value: .search, role: .search) {
                // Only here: a transaction open in another tab stays open.
                SearchView().environment(\.findRequests, findRequests)
            }
        }
        #if os(iOS)
        .tabBarMinimizeBehavior(.onScrollDown)
        .tabViewBottomAccessory {
            SyncAccessory()
        }
        #else
        .tabViewStyle(.sidebarAdaptable)
        .tabViewSidebarBottomBar {
            SyncFooter()
        }
        .focusedSceneValue(\.appTab, $tab)
        .focusedSceneValue(\.findRequests, $findRequests)
        #endif
    }
}

/// Sync state shared by the iPhone accessory and the Mac toolbar.
private struct SyncStatus {
    let store: Store

    var symbol: String {
        if store.isSyncing { return "arrow.triangle.2.circlepath" }
        if !store.itemsNeedingAttention.isEmpty { return "exclamationmark.triangle.fill" }
        return store.isConnected ? "checkmark.circle.fill" : "sparkles"
    }

    var color: Color {
        if store.isSyncing { return .accentColor }
        if !store.itemsNeedingAttention.isEmpty { return .orange }
        return store.isConnected ? .green : .purple
    }

    @ViewBuilder var text: some View {
        if store.isSyncing {
            Text("Syncing…")
        } else if !store.isConnected {
            Text(store.isDemo ? "Demo data" : "Not connected")
        } else if let last = store.lastSync {
            Text("Updated \(last, format: .relative(presentation: .named))")
        } else {
            Text("Not synced yet")
        }
    }
}

#if os(iOS)
/// Net worth and sync status above the tab bar. Tap to sync.
struct SyncAccessory: View {
    @Environment(Store.self) private var store
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    var body: some View {
        let status = SyncStatus(store: store)
        Button {
            Task { await store.sync() }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: status.symbol)
                    .symbolEffect(.rotate, isActive: store.isSyncing)
                    .foregroundStyle(status.color)
                    .font(.body.weight(.semibold))
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 0) {
                    Text(formatMoney(store.netWorth))
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .contentTransition(.numericText())
                    if placement != .inline {
                        Text("Net worth").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                if placement != .inline {
                    status.text.font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(.horizontal, 16)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        // The bar has a fixed height, as the tab bar does; larger text is cut off.
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .accessibilityHint("Syncs your banks")
        .disabled(!store.isConnected)
        .animation(.snappy, value: store.netWorth)
    }
}
#else
/// Net worth and sync status under the Mac sidebar. Click to sync.
struct SyncFooter: View {
    @Environment(Store.self) private var store

    var body: some View {
        let status = SyncStatus(store: store)
        Button {
            Task { await store.sync() }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: status.symbol)
                    .symbolEffect(.rotate, isActive: store.isSyncing)
                    .foregroundStyle(status.color)
                    .font(.title3.weight(.semibold))
                VStack(alignment: .leading, spacing: 1) {
                    Text(formatMoney(store.netWorth))
                        .font(.headline)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .contentTransition(.numericText())
                    status.text.font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help("Sync Now (⌘R)")
        .disabled(!store.isConnected || store.isSyncing)
        .animation(.snappy, value: store.netWorth)
    }
}
#endif
