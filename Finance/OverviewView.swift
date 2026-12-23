// Month view: spending, cashflow, and spending by category.

import FinanceCore
import SwiftUI

struct OverviewView: View {
    @Environment(Store.self) private var store
    @Binding var tab: AppTab
    @State private var month = Day.today().firstOfMonth
    @State private var showSettings = false

    private var isCurrentMonth: Bool { month == store.today.firstOfMonth }

    var body: some View {
        let ledger = store.ledger
        let spending = ledger.spendingByCategory(from: month, to: month.lastOfMonth)
        // Not the sum of the categories: one with more refunds than purchases isn't among them.
        let cashflow = ledger.cashflow(from: month, to: month.lastOfMonth)

        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if !store.itemsNeedingAttention.isEmpty { AttentionCard(items: store.itemsNeedingAttention) }
                    SpendingCard(spending: spending, cashflow: cashflow)
                    CategoriesCard(spending: spending, month: month, isCurrentMonth: isCurrentMonth)
                    RecentCard(tab: $tab)
                }
                .padding(.horizontal)
                .padding(.bottom, 24)
                .animation(.snappy, value: month)
            }
            .cardScreen()
            .refreshable { await store.sync() }
            .inlineTitle()
            #if os(macOS)
            // The Mac toolbar has no room for a two-line title; use the window title.
            .navigationTitle("\(month.monthTitle) \(month.yearTitle)")
            #endif
            .toolbar {
                SettingsToolbarItem(show: $showSettings)
                #if os(iOS)
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text(month.monthTitle).font(.headline)
                        Text(month.yearTitle).font(.caption).foregroundStyle(.secondary)
                    }
                    .contentTransition(.numericText())
                }
                #endif
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("Previous month", systemImage: "chevron.left") { month = month.addingMonths(-1) }
                    Button("Next month", systemImage: "chevron.right") { month = month.addingMonths(1) }
                        .disabled(isCurrentMonth)
                }
            }
            .sensoryFeedback(.selection, trigger: month)
            // An app left open over the end of a month moves on with it.
            .onChange(of: store.today) { old, new in
                if month == old.firstOfMonth { month = new.firstOfMonth }
            }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .navigationDestination(for: CategoryTotal.self) { c in
                CategoryActivityView(categoryID: c.categoryID, name: c.name, month: month)
            }
        }
    }
}

private struct SpendingCard: View {
    let spending: [CategoryTotal]
    let cashflow: Cashflow
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        let flows = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
        Card {
            CardLabel(title: "Spending", symbol: "chart.pie.fill")
            Text(formatMoney(cashflow.spending))
                .font(.system(size: 44, weight: .bold, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText())
                .padding(.top, 6)
            StackedBar(spending: spending, total: spending.reduce(0) { $0 + $1.spentCents })
                .padding(.vertical, 14)
            flows {
                Flow(title: "Income", cents: cashflow.income, tint: .green, symbol: "arrow.down.left")
                Flow(title: "Spent", cents: cashflow.spending, tint: .orange, symbol: "arrow.up.right")
                Flow(title: "Net", cents: cashflow.net, tint: cashflow.net < 0 ? .red : .blue, symbol: "equal")
            }
        }
    }

    private struct Flow: View {
        let title: String
        let cents: Cents
        let tint: Color
        let symbol: String

        var body: some View {
            VStack(alignment: .leading, spacing: 2) {
                Label(title, systemImage: symbol)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(formatMoneyShort(cents))
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(tint.opacity(0.1), in: .rect(cornerRadius: 14, style: .continuous))
        }
    }
}

/// Category shares, biggest first; the rest merge into gray.
struct StackedBar: View {
    let spending: [CategoryTotal]
    let total: Cents

    var body: some View {
        let shown = Array(spending.prefix(6))
        let rest = spending.dropFirst(6).reduce(0) { $0 + $1.spentCents }
        GeometryReader { geo in
            HStack(spacing: 2) {
                if total <= 0 {
                    Capsule().fill(Color.subtleFill)
                } else {
                    ForEach(shown) { c in
                        Rectangle()
                            .fill(CategoryStyle.of(c.name).color)
                            .frame(width: max(2, geo.size.width * CGFloat(c.spentCents) / CGFloat(total)))
                    }
                    if rest > 0 { Rectangle().fill(Color.restFill) }
                }
            }
            .clipShape(.rect(cornerRadius: 6, style: .continuous))
        }
        .frame(height: 16)
    }
}

private struct CategoriesCard: View {
    let spending: [CategoryTotal]
    let month: Day
    let isCurrentMonth: Bool

    var body: some View {
        Card(padding: 0) {
            HStack {
                Text("Categories").font(.headline)
                Spacer()
                Text("Spent").font(.subheadline).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .padding([.horizontal, .top], 16)
            .padding(.bottom, 6)
            if spending.isEmpty {
                ContentUnavailableView("No spending", systemImage: "leaf",
                                       description: Text("Nothing spent in \(month.monthTitle)\(isCurrentMonth ? " yet" : "")."))
                    .padding(.bottom, 12)
            }
            ForEach(Array(spending.enumerated()), id: \.element.id) { i, c in
                NavigationLink(value: c) {
                    HStack(spacing: 14) {
                        CategoryIcon(name: c.categoryID == nil ? nil : c.name)
                        TitleAndAmount {
                            Text(c.name).foregroundStyle(.primary)
                        } amount: {
                            AmountPill(cents: c.spentCents, tint: CategoryStyle.of(c.name).color)
                                .foregroundStyle(.primary)
                                .layoutPriority(1)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                if i < spending.count - 1 { Divider().padding(.leading, 64) }
            }
            Spacer().frame(height: 8)
        }
    }
}

private struct RecentCard: View {
    @Environment(Store.self) private var store
    @Binding var tab: AppTab

    var body: some View {
        let recent = Array(store.txns.prefix(5))
        Card(padding: 0) {
            HStack {
                Text("Recent").font(.headline)
                Spacer()
                Button("See All") { tab = .activity }.font(.subheadline.weight(.semibold))
            }
            .padding([.horizontal, .top], 16)
            .padding(.bottom, 6)
            ForEach(Array(recent.enumerated()), id: \.element.id) { i, t in
                NavigationLink {
                    TransactionDetailView(txnID: t.id)
                } label: {
                    TransactionRow(txn: t).padding(.horizontal, 16).padding(.vertical, 8).contentShape(.rect)
                }
                .buttonStyle(.plain)
                if i < recent.count - 1 { Divider().padding(.leading, 64) }
            }
            Spacer().frame(height: 8)
        }
    }
}

/// Banks that need a new sign-in on the Bridge.
struct AttentionCard: View {
    let items: [Item]

    var body: some View {
        Card {
            Label(items.count == 1 ? "\(items[0].institutionName) needs attention" : "\(items.count) banks need attention",
                  systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.orange)
            Text(items.compactMap(\.error).first ?? "Sign in again on SimpleFIN Bridge to keep syncing.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.top, 4)
            Link(destination: SimpleFIN.bridgeURL) {
                Text("Open SimpleFIN Bridge").frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .padding(.top, 12)
        }
    }
}

struct CategoryActivityView: View {
    @Environment(Store.self) private var store
    let categoryID: Int64?
    let name: String
    let month: Day

    var body: some View {
        let rows = store.txns.filter { t in
            t.date >= month && t.date <= month.lastOfMonth && !t.isUncountedTransfer
                && store.account(t.accountID)?.hidden != true
                && (categoryID == nil ? t.categoryID == nil && t.amountCents < 0 : t.categoryID == categoryID)
        }
        TransactionList(txns: rows, emptyTitle: "No transactions")
            // The name can change while this is open.
            .navigationTitle(store.category(categoryID)?.name ?? name)
            .navigationSubtitle("\(month.monthTitle) \(month.yearTitle)")
    }
}
