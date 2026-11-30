// Transaction detail: category, rule offer, note.

import FinanceCore
import SwiftUI

struct TransactionDetailView: View {
    @Environment(Store.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    let txnID: String
    @State private var notes = ""
    @State private var rulePrompt: RulePrompt?
    @State private var queuedPrompt: RulePrompt?
    @State private var pickingCategory = false

    struct RulePrompt: Identifiable {
        let pattern: String
        let categoryID: Int64
        let others: Int
        var id: String { pattern }
    }

    var body: some View {
        if let txn = store.txns.first(where: { $0.id == txnID }) {
            content(txn)
        } else {
            ContentUnavailableView("Transaction removed", systemImage: "tray",
                                   description: Text("The bank no longer reports it."))
        }
    }

    private func content(_ txn: Txn) -> some View {
        let category = store.category(txn.categoryID)
        let account = store.account(txn.accountID)
        return Form {
            Section {
                VStack(spacing: 10) {
                    CategoryIcon(name: category?.name, size: 64)
                    Text(store.name(txn))
                        .font(.title3.weight(.semibold))
                        .multilineTextAlignment(.center)
                    Text(formatMoney(txn.amountCents))
                        .font(.system(size: 40, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(txn.amountCents > 0 && !txn.isTransfer ? .green : .primary)
                    HStack(spacing: 6) {
                        if txn.pending { Badge(text: "Pending", symbol: "clock", tint: .orange) }
                        if txn.isTransfer { Badge(text: "Transfer", symbol: "arrow.left.arrow.right", tint: .gray) }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .listRowBackground(Color.clear)
            }

            Section {
                Button {
                    pickingCategory = true
                } label: {
                    HStack {
                        Text("Category").foregroundStyle(.primary)
                        Spacer()
                        Text(category?.name ?? "Uncategorized").foregroundStyle(.secondary)
                        Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(.tertiary)
                    }
                    .contentShape(.rect)
                }
                .tint(.primary)
                .rowButtonStyle()
                LabeledContent("Set by", value: sourceText(txn.categorySource))
            } footer: {
                if txn.isTransfer {
                    Text("Matched with an opposite amount in another of your accounts, so it isn't counted as spending or income.")
                }
            }

            Section {
                LabeledContent("Date", value: txn.date.date().formatted(date: .long, time: .omitted))
                if let account {
                    LabeledContent("Account") {
                        Text([account.name, account.mask.map { "••\($0)" }].compactMap { $0 }.joined(separator: " "))
                    }
                    LabeledContent("Bank", value: account.institution)
                }
                LabeledContent("Bank description") {
                    Text(txn.name).textSelection(.enabled).multilineTextAlignment(.trailing)
                }
            }

            Section("Note") {
                TextField("Add a note", text: $notes, axis: .vertical)
                    .lineLimit(1...6)
                    .onSubmit { store.setNotes(txn, notes) }
            }
        }
        .formStyle(.grouped)
        .inlineTitle()
        .onAppear { notes = txn.notes ?? "" }
        .onDisappear { saveNotes(txn) }
        // The app can be closed from the background without onDisappear.
        .onChange(of: scenePhase) { _, phase in if phase != .active { saveNotes(txn) } }
        // A dialog can't present over a sheet that is still dismissing.
        .sheet(isPresented: $pickingCategory, onDismiss: {
            rulePrompt = queuedPrompt
            queuedPrompt = nil
        }) {
            CategoryPicker(selected: txn.categoryID) { id in
                if let pattern = store.setCategory(txn, to: id), let id {
                    let others = store.matches(pattern: pattern, categoryID: id, excluding: txn.id)
                    if others > 0 { queuedPrompt = RulePrompt(pattern: pattern, categoryID: id, others: others) }
                }
                pickingCategory = false
            }
        }
        .confirmationDialog(
            rulePrompt.map { "Always categorize “\($0.pattern)” as \(store.category($0.categoryID)?.name ?? "")?" } ?? "",
            isPresented: Binding(get: { rulePrompt != nil }, set: { if !$0 { rulePrompt = nil } }),
            titleVisibility: .visible,
            presenting: rulePrompt
        ) { p in
            Button("Create Rule") { store.addRule(pattern: p.pattern, categoryID: p.categoryID) }
            Button("Just This One", role: .cancel) {}
        } message: { p in
            Text("\(p.others) other transaction\(p.others == 1 ? "" : "s") match. Your own choices are never changed.")
        }
    }

    private func saveNotes(_ txn: Txn) {
        let clean = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean != (txn.notes ?? "") { store.setNotes(txn, clean) }
    }

    private func sourceText(_ s: CategorySource) -> String {
        switch s {
        case .user: "You"
        case .rule: "Your rule"
        case .default: "Automatic"
        case .none: "—"
        }
    }
}

private struct Badge: View {
    let text: String
    let symbol: String
    let tint: Color

    var body: some View {
        Label(text, systemImage: symbol)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .foregroundStyle(tint)
            .background(tint.opacity(0.14), in: .capsule)
    }
}

struct CategoryPicker: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    let selected: Int64?
    let choose: (Int64?) -> Void
    @State private var query = ""
    @State private var editing: EditTarget?
    @State private var createdID: Int64?

    /// What the editor sheet is open for.
    private enum EditTarget: Identifiable {
        case new(name: String)
        case icon(FinanceCore.Category)

        var id: String {
            switch self {
            case .new: "new"
            case .icon(let c): "icon-\(c.id)"
            }
        }
    }

    var body: some View {
        let q = query.trimmingCharacters(in: .whitespaces)
        let shown = q.isEmpty ? store.categories : store.categories.filter { $0.name.localizedCaseInsensitiveContains(q) }
        NavigationStack {
            List {
                SearchRow(prompt: "Search categories", text: $query)
                if shown.isEmpty {
                    ContentUnavailableView.search(text: q)
                        .listRowBackground(Color.clear)
                }
                ForEach([CategoryKind.expense, .income, .transfer], id: \.self) { kind in
                    let cats = shown.filter { $0.kind == kind }
                    if !cats.isEmpty {
                        Section(kind == .expense ? "Spending" : kind == .income ? "Income" : "Transfers") {
                            ForEach(cats) { c in row(c) }
                        }
                    }
                }
                if q.isEmpty {
                    Section {
                        Button("Automatic", systemImage: "wand.and.stars") { choose(nil) }
                    } footer: {
                        Text("Clears your choice so rules and built-in merchant matching decide. To change a category's icon, \(longPress) it.")
                    }
                }
            }
            .navigationTitle("Category")
            .noticeAlert()
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("New Category", systemImage: "plus") { editing = .new(name: q) }
                }
            }
            // Choose after the editor closes; this sheet closes with the choice.
            .sheet(item: $editing, onDismiss: {
                if let id = createdID {
                    createdID = nil
                    choose(id)
                }
            }) { target in
                switch target {
                case .new(let name): CategoryEditor(category: nil, name: name) { createdID = $0 }
                case .icon(let c): CategoryEditor(category: c)
                }
            }
        }
        .presentationDetents([.medium, .large])
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 520)
        #endif
    }

    private var longPress: String {
        #if os(iOS)
        "touch and hold"
        #else
        "Control-click"
        #endif
    }

    private func row(_ c: FinanceCore.Category) -> some View {
        Button {
            choose(c.id)
        } label: {
            HStack(spacing: 14) {
                CategoryIcon(name: c.name, size: 30)
                Text(c.name).foregroundStyle(.primary)
                Spacer()
                if c.id == selected {
                    Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(.rect)
        }
        .tint(.primary)
        .rowButtonStyle()
        .contextMenu {
            Button("Change Icon…", systemImage: "square.grid.2x2") { editing = .icon(c) }
        }
    }
}
