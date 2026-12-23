// Transaction list and search.

import FinanceCore
import SwiftUI

struct ActivityView: View {
    @Environment(Store.self) private var store
    @State private var filter: Filter = .all

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All", spending = "Spending", income = "Income", uncategorized = "Uncategorized"
        var id: Self { self }
    }

    var body: some View {
        let rows: [Txn] = switch filter {
        case .all: store.txns
        case .spending: store.txns.filter { $0.amountCents < 0 && store.ledger.counts($0) }
        case .income: store.txns.filter { $0.amountCents > 0 && store.ledger.counts($0) }
        case .uncategorized: store.txns.filter { $0.categoryID == nil }
        }
        NavigationStack {
            TransactionList(txns: rows, emptyTitle: "No transactions") {
                FilterChips(selection: $filter)
            }
            .navigationTitle("Activity")
            .refreshable { await store.sync() }
        }
    }
}

private struct FilterChips: View {
    @Binding var selection: ActivityView.Filter

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView(.horizontal, showsIndicators: false) {
                GlassEffectContainer(spacing: 8) {
                    HStack(spacing: 8) {
                        ForEach(ActivityView.Filter.allCases) { f in
                            Button(f.rawValue) {
                                withAnimation(.snappy) {
                                    selection = f
                                    // It can be cut off at the edge. Centering stops at the ends of the
                                    // row; the others move only if they are cut off.
                                    scroll.scrollTo(f, anchor: f == .all || f == .uncategorized ? .center : nil)
                                }
                            }
                            .buttonStyle(.plain)
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .foregroundStyle(selection == f ? .white : .primary)
                            .glassEffect(selection == f ? .regular.tint(.accentColor).interactive() : .regular.interactive(),
                                         in: .capsule)
                            .accessibilityAddTraits(selection == f ? .isSelected : [])
                            .id(f)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 4)
                }
            }
        }
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
        .sensoryFeedback(.selection, trigger: selection)
    }
}

struct SearchView: View {
    @Environment(Store.self) private var store
    /// Changes with each Find command.
    var findRequests = 0
    @State private var query = ""
    @FocusState private var searching: Bool

    var body: some View {
        let q = straightQuotes(query.trimmingCharacters(in: .whitespaces))
        let hasQuote = q.contains("'")
        let rows = q.isEmpty ? [] : store.txns.filter { t in
            [store.name(t), t.name, store.category(t.categoryID)?.name, t.notes]
                .contains { $0.map { (hasQuote ? straightQuotes($0) : $0).localizedCaseInsensitiveContains(q) } ?? false }
                || amountMatches(t.amountCents, q)
        }
        NavigationStack {
            Group {
                if q.isEmpty {
                    ContentUnavailableView("Search transactions", systemImage: "magnifyingglass",
                                           description: Text("Merchant, category, note, or amount."))
                } else {
                    TransactionList(txns: rows, emptyTitle: "No results for “\(q)”")
                }
            }
            .navigationTitle("Search")
        }
        .searchable(text: $query, prompt: "Merchants, categories, amounts")
        .searchFocused($searching)
        .onChange(of: findRequests, initial: true) { if findRequests > 0 { searching = true } }
    }

    /// iPhone types ’ in a search for a name the bank writes with '.
    private func straightQuotes(_ s: String) -> String {
        s.replacingOccurrences(of: "’", with: "'")
    }
}

/// Pending first, then one section per day.
struct TransactionList<Header: View>: View {
    @Environment(Store.self) private var store
    let txns: [Txn]
    let emptyTitle: String
    @ViewBuilder var header: Header

    var body: some View {
        let pending = txns.filter(\.pending)
        let posted = txns.filter { !$0.pending }
        let days = Dictionary(grouping: posted, by: \.date).sorted { $0.key > $1.key }
        List {
            header
            if txns.isEmpty {
                ContentUnavailableView(emptyTitle, systemImage: "tray")
                    .listRowBackground(Color.clear)
            }
            if !pending.isEmpty {
                Section {
                    ForEach(pending) { row($0) }
                } header: {
                    HStack {
                        TitleAndAmount {
                            Label("Pending", systemImage: "clock")
                        } amount: {
                            Text(formatMoney(pending.reduce(0) { $0 + $1.amountCents })).monospacedDigit()
                        }
                    }
                    .lineLimit(1)
                }
            }
            ForEach(days, id: \.key) { day, rows in
                Section(day.relativeTitle(today: store.today)) {
                    ForEach(rows) { row($0) }
                }
            }
        }
        .groupedList()
    }

    private func row(_ t: Txn) -> some View {
        NavigationLink {
            TransactionDetailView(txnID: t.id)
        } label: {
            TransactionRow(txn: t)
        }
    }
}

extension TransactionList where Header == EmptyView {
    init(txns: [Txn], emptyTitle: String) {
        self.init(txns: txns, emptyTitle: emptyTitle) { EmptyView() }
    }
}

struct TransactionRow: View {
    @Environment(Store.self) private var store
    @Environment(\.dynamicTypeSize) private var textSize
    let txn: Txn

    var body: some View {
        let category = store.category(txn.categoryID)
        HStack(spacing: 14) {
            if txn.pending {
                IconTile(symbol: "dollarsign", color: Color.mutedFill)
            } else {
                CategoryIcon(name: category?.name)
            }
            TitleAndAmount(minGap: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(store.name(txn))
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    Text(txn.pending ? "Pending" : category?.name ?? "Uncategorized")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } amount: {
                VStack(alignment: textSize.isAccessibilitySize ? .leading : .trailing, spacing: 2) {
                    HStack(spacing: 4) {
                        if txn.notes != nil {
                            Image(systemName: "note.text").font(.caption).foregroundStyle(.secondary)
                                .accessibilityLabel("Has a note")
                        }
                        AmountText(txn: txn)
                    }
                    Text(store.account(txn.accountID)?.name ?? "")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .opacity(txn.pending ? 0.7 : 1)
    }
}
