// Net worth over time and every account, grouped by kind.

import Charts
import FinanceCore
import SwiftUI

enum ChartRange: String, CaseIterable, Identifiable {
    case week = "1W", month = "1M", quarter = "3M", ytd = "YTD", year = "1Y"
    var id: Self { self }

    func start(today: Day) -> Day {
        switch self {
        case .week: today - 7
        case .month: today.addingMonths(-1)
        case .quarter: today.addingMonths(-3)
        case .ytd: today.firstOfYear
        case .year: today.addingMonths(-12)
        }
    }
}

struct AccountsView: View {
    @Environment(Store.self) private var store
    @State private var showSettings = false

    var body: some View {
        let visible = store.accounts.filter { !$0.hidden }
        let hidden = store.accounts.filter(\.hidden)
        let groups = Dictionary(grouping: visible, by: \.group).sorted { $0.key < $1.key }
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if !store.itemsNeedingAttention.isEmpty { AttentionCard(items: store.itemsNeedingAttention) }
                    NetWorthCard(accountIDs: nil)
                    ForEach(groups, id: \.key) { group, accounts in
                        AccountGroupCard(title: group.label, accounts: accounts)
                    }
                    if !hidden.isEmpty {
                        AccountGroupCard(title: "Hidden from totals", accounts: hidden, showTotal: false)
                    }
                }
                .padding(.horizontal)
                .padding(.bottom, 24)
            }
            .cardScreen()
            .navigationTitle("Accounts")
            .refreshable { await store.sync() }
            .toolbar {
                SettingsToolbarItem(show: $showSettings)
            }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .navigationDestination(for: Account.self) { AccountDetailView(accountID: $0.id) }
        }
    }
}

/// Balance and line chart. `accountIDs` nil means all visible accounts.
struct NetWorthCard: View {
    @Environment(Store.self) private var store
    let accountIDs: Set<String>?
    var title = "Net worth"
    @State private var range: ChartRange = .ytd

    var body: some View {
        let today = store.today
        let ledger = scopedLedger
        let history = accountIDs.map { ids in store.history.filter { ids.contains($0.accountID) } } ?? store.history
        let raw = ledger.netWorthSeries(history: history, from: range.start(today: today), today: today)

        Card {
            CardLabel(title: title, symbol: "chart.xyaxis.line")
            NetWorthChart(series: Self.thinned(raw), first: raw.first?.cents ?? 0, current: ledger.netWorth)
            RangePicker(selection: $range)
        }
        .animation(.snappy, value: range)
    }

    /// At most ~90 points, keeping the last: smoother line, fewer marks.
    private static func thinned(_ series: [NetWorthPoint]) -> [NetWorthPoint] {
        let step = (series.count + 89) / 90
        guard step > 1 else { return series }
        var out = stride(from: series.count - 1, through: 0, by: -step).map { series[$0] }
        out.reverse()
        return out
    }

    private var scopedLedger: Ledger {
        guard let ids = accountIDs else { return store.ledger }
        // A hidden account still charts its own balance.
        let accounts = store.accounts.filter { ids.contains($0.id) }.map { var a = $0; a.hidden = false; return a }
        return Ledger(accounts: accounts, txns: store.txns.filter { ids.contains($0.accountID) }, categories: [])
    }
}

/// Headline and chart. Scrubbing only redraws this, not the series.
private struct NetWorthChart: View {
    let series: [NetWorthPoint]
    let first: Cents
    let current: Cents
    @State private var selectedDate: Date?
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        let headline = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 10))
        let selected = selectedDate.flatMap { date in
            let d = Day(date)
            return series.min { abs($0.day - d) < abs($1.day - d) }
        }
        let shown = selected?.cents ?? current
        let change = changeLabel(from: first, to: current)
        let up = current >= first
        let tint: Color = up ? .green : .red

        VStack(alignment: .leading, spacing: 0) {
            headline {
                Text(formatMoney(shown))
                    .font(.system(size: 34, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    // On the account screen, large text made it shrink for no reason.
                    .fixedSize(horizontal: false, vertical: textSize.isAccessibilitySize)
                if let change, selected == nil {
                    Label(change,
                          systemImage: up ? "arrow.up.right" : "arrow.down.right")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .foregroundStyle(tint)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(tint.opacity(0.14), in: .capsule)
                }
            }
            .padding(.top, 4)
            Text(selected.map { $0.day.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted)) } ?? " ")
                .font(.caption)
                .foregroundStyle(.secondary)

            chart(series, selected: selected, tint: tint)
                .frame(height: 150)
                .padding(.vertical, 8)
        }
    }

    private func chart(_ series: [NetWorthPoint], selected: NetWorthPoint?, tint: Color) -> some View {
        let values = series.map(\.cents)
        let lo = Double(values.min() ?? 0) / 100
        let hi = Double(values.max() ?? 0) / 100
        let pad = max((hi - lo) * 0.12, 1)
        return Chart {
            ForEach(series) { p in
                AreaMark(x: .value("Day", p.day.date()),
                         yStart: .value("Floor", lo - pad),
                         yEnd: .value("Balance", Double(p.cents) / 100))
                    .interpolationMethod(.monotone)
                    .foregroundStyle(LinearGradient(colors: [tint.opacity(0.28), tint.opacity(0.02)],
                                                    startPoint: .top, endPoint: .bottom))
                LineMark(x: .value("Day", p.day.date()), y: .value("Balance", Double(p.cents) / 100))
                    .interpolationMethod(.monotone)
                    .foregroundStyle(tint)
                    .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
            }
            if let p = selected ?? series.last {
                PointMark(x: .value("Day", p.day.date()), y: .value("Balance", Double(p.cents) / 100))
                    .symbol {
                        Circle().strokeBorder(tint, lineWidth: 2.5)
                            .background(Circle().fill(Color.cardBackground))
                            .frame(width: 12, height: 12)
                    }
            }
            if let p = selected {
                RuleMark(x: .value("Day", p.day.date()))
                    .foregroundStyle(.secondary.opacity(0.5))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartYScale(domain: (lo - pad)...(hi + pad))
        .chartLegend(.hidden)
        .chartXSelection(value: $selectedDate)
        .sensoryFeedback(.selection, trigger: selected?.day)
    }
}

struct RangePicker: View {
    @Binding var selection: ChartRange
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 0) {
            ForEach(ChartRange.allCases) { r in
                Button {
                    withAnimation(.snappy) { selection = r }
                } label: {
                    Text(r.rawValue)
                        .font(.subheadline.weight(selection == r ? .bold : .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .foregroundStyle(selection == r ? .primary : .secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background {
                            if selection == r {
                                Capsule().fill(Color.subtleFill).matchedGeometryEffect(id: "sel", in: ns)
                            }
                        }
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == r ? .isSelected : [])
            }
        }
        .sensoryFeedback(.selection, trigger: selection)
    }
}

private struct AccountGroupCard: View {
    let title: String
    let accounts: [Account]
    var showTotal = true
    @State private var expanded = true

    var body: some View {
        let total = accounts.reduce(0) { $0 + $1.balanceCents }
        Card(padding: 0) {
            Button {
                withAnimation(.snappy) { expanded.toggle() }
            } label: {
                HStack {
                    Image(systemName: "chevron.down")
                        .font(.footnote.weight(.bold))
                        .rotationEffect(.degrees(expanded ? 0 : -90))
                        .accessibilityHidden(true)
                    TitleAndAmount {
                        Text(title).font(.headline)
                    } amount: {
                        if showTotal {
                            Text(formatMoney(total))
                                .font(.headline)
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.5)
                                .foregroundStyle(total < 0 ? .red : .green)
                                .layoutPriority(1)
                        }
                    }
                }
                .padding(16)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            if expanded {
                ForEach(Array(accounts.sorted { $0.name < $1.name }.enumerated()), id: \.element.id) { i, a in
                    Divider().padding(.leading, i == 0 ? 16 : 64)
                    NavigationLink(value: a) { AccountRow(account: a) }
                        .buttonStyle(.plain)
                }
                Spacer().frame(height: 6)
            }
        }
    }
}

struct AccountRow: View {
    let account: Account

    var body: some View {
        HStack(spacing: 12) {
            IconTile(symbol: account.group.symbol, color: account.group.color)
            TitleAndAmount(minGap: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.name).lineLimit(2)
                    // The mask stays visible; a long bank name truncates instead.
                    HStack(spacing: 4) {
                        Text(shortInstitution(account.institution)).lineLimit(1)
                        if let mask = account.mask { Text("••\(mask)").fixedSize() }
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
            } amount: {
                Text(formatMoney(account.balanceCents))
                    .monospacedDigit()
                    .fontWeight(.semibold)
                    .foregroundStyle(account.balanceCents < 0 ? .red : .green)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .layoutPriority(1)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .contentShape(.rect)
    }
}

struct AccountDetailView: View {
    @Environment(Store.self) private var store
    let accountID: String

    var body: some View {
        if let account = store.account(accountID) {
            let txns = store.txns.filter { $0.accountID == accountID }
            TransactionList(txns: txns, emptyTitle: "No transactions") {
                Section {
                    NetWorthCard(accountIDs: [accountID], title: "Balance")
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
                Section {
                    if let available = account.availableCents {
                        LabeledContent("Available", value: formatMoney(available))
                    }
                    LabeledContent("Bank", value: account.institution)
                    if let updated = account.updatedAt.flatMap(parseTimestamp) {
                        LabeledContent("Updated") { Text(updated, format: .relative(presentation: .named)) }
                    }
                    Toggle("Count in totals", isOn: Binding(
                        get: { !account.hidden },
                        set: { store.setHidden(account, !$0) }))
                }
            }
            .navigationTitle(account.name)
            .inlineTitle()
        } else {
            ContentUnavailableView("Account removed", systemImage: "building.columns")
        }
    }
}
