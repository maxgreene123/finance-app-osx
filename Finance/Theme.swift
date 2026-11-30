// Shared styles: category icons, amount pills, cards.

import FinanceCore
import SwiftUI

struct CategoryStyle {
    let symbol: String
    let color: Color

    private static let known: [String: CategoryStyle] = [
        "Income": .init(symbol: "dollarsign", color: .green),
        "Transfers": .init(symbol: "arrow.left.arrow.right", color: .gray),
        "Groceries": .init(symbol: "cart.fill", color: .green),
        "Dining": .init(symbol: "fork.knife", color: .orange),
        "Gas": .init(symbol: "fuelpump.fill", color: .red),
        "Auto & Transport": .init(symbol: "car.fill", color: .blue),
        "Shopping": .init(symbol: "bag.fill", color: .pink),
        "Subscriptions": .init(symbol: "play.rectangle.fill", color: .blue),
        "Utilities": .init(symbol: "bolt.fill", color: .yellow),
        "Rent & Mortgage": .init(symbol: "house.fill", color: .indigo),
        "Insurance": .init(symbol: "umbrella.fill", color: .purple),
        "Healthcare": .init(symbol: "cross.case.fill", color: .red),
        "Entertainment": .init(symbol: "gamecontroller.fill", color: .purple),
        "Travel": .init(symbol: "suitcase.rolling.fill", color: .teal),
        "Personal Care": .init(symbol: "sparkles", color: .mint),
        "Education": .init(symbol: "graduationcap.fill", color: .brown),
        "Gifts & Donations": .init(symbol: "gift.fill", color: .pink),
        "Fees & Interest": .init(symbol: "percent", color: .red),
        "Home": .init(symbol: "hammer.fill", color: .brown),
        "Pets": .init(symbol: "pawprint.fill", color: .orange),
        "Taxes": .init(symbol: "building.columns.fill", color: .gray),
        "Cash & ATM": .init(symbol: "banknote.fill", color: .green),
        "Other": .init(symbol: "ellipsis", color: .gray),
    ]

    private static let palette: [Color] = [.blue, .green, .orange, .pink, .purple, .teal, .indigo, .mint, .cyan]

    static func of(_ name: String?) -> CategoryStyle {
        guard let name else { return .init(symbol: "questionmark", color: .gray) }
        if let s = known[name] { return s }
        // Custom categories: a stable color from the name.
        let hash = name.unicodeScalars.reduce(5381) { ($0 &* 33) &+ Int($1.value) }
        return .init(symbol: "tag.fill", color: palette[Int(UInt(bitPattern: hash) % UInt(palette.count))])
    }
}

extension AccountGroup {
    var symbol: String {
        switch self {
        case .cash: "building.columns.fill"
        case .creditCards: "creditcard.fill"
        case .investing: "chart.line.uptrend.xyaxis"
        case .loans: "doc.text.fill"
        }
    }

    var color: Color {
        switch self {
        case .cash: .blue
        case .creditCards: .purple
        case .investing: .green
        case .loans: .orange
        }
    }
}

/// Rounded square with a white symbol.
struct IconTile: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 34

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color.gradient, in: .rect(cornerRadius: size * 0.27, style: .continuous))
    }
}

struct CategoryIcon: View {
    @Environment(Store.self) private var store
    let name: String?
    var size: CGFloat = 34

    var body: some View {
        let s = CategoryStyle.of(name)
        IconTile(symbol: name.flatMap { store.categoryIcons[$0] } ?? s.symbol, color: s.color, size: size)
    }
}

struct AmountPill: View {
    let cents: Cents
    var tint: Color = .gray

    var body: some View {
        Text(formatMoney(cents))
            .font(.callout.weight(.semibold))
            .monospacedDigit()
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(tint.opacity(0.16), in: .capsule)
    }
}

struct Card<Content: View>: View {
    var padding: CGFloat = 16
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.cardBackground, in: .rect(cornerRadius: 26, style: .continuous))
    }
}

struct CardLabel: View {
    let title: String
    let symbol: String
    var tint: Color = .accentColor

    var body: some View {
        Label(title, systemImage: symbol)
            .font(.headline)
            .foregroundStyle(tint)
    }
}

/// Shows `Store.notice`. Sheets need their own; alerts can't present under one.
/// Only an active window takes a new notice, so on Mac it shows once, in the window in use.
private struct NoticeAlert: ViewModifier {
    @Environment(Store.self) private var store
    @Environment(\.appearsActive) private var appearsActive
    @State private var shown: Store.Notice?

    func body(content: Content) -> some View {
        content
            .alert(shown?.title ?? "", isPresented: Binding(
                get: { shown != nil },
                set: { if !$0 { shown = nil; store.notice = nil } }
            ), presenting: shown) { _ in
                Button("OK") {}
            } message: { n in
                Text(n.message)
            }
            .onChange(of: store.notice?.id, initial: true) { update() }
            .onChange(of: appearsActive) { update() }
    }

    /// Kept once shown, so the alert stays up if the window stops looking active.
    private func update() {
        if store.notice == nil {
            shown = nil
        } else if appearsActive {
            shown = store.notice
        }
    }
}

extension View {
    func noticeAlert() -> some View { modifier(NoticeAlert()) }

    func cardScreen() -> some View {
        background(Color.screenBackground)
    }

    /// Small centered title on iPhone; Mac titles are already inline.
    func inlineTitle() -> some View {
        #if os(iOS)
        navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }

    /// Mac draws buttons in forms with a border; rows should look like rows.
    func rowButtonStyle() -> some View {
        #if os(macOS)
        buttonStyle(.plain)
        #else
        self
        #endif
    }

    func groupedList() -> some View {
        #if os(iOS)
        listStyle(.insetGrouped)
        #else
        listStyle(.inset)
        #endif
    }
}

#if os(iOS)
let thisDevice = "iPhone"
#else
let thisDevice = "Mac"
#endif

// System colors that differ between UIKit and AppKit.
extension Color {
    #if os(iOS)
    static let screenBackground = Color(.systemGroupedBackground)
    static let cardBackground = Color(.secondarySystemGroupedBackground)
    static let subtleFill = Color(.tertiarySystemFill)
    static let mutedFill = Color(.systemGray3)
    static let restFill = Color(.systemGray4)
    #else
    // Like iOS grouped colors: cards a step lighter than the window.
    static let screenBackground = Color(nsColor: NSColor(name: nil) {
        $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 0.11, alpha: 1) : NSColor(white: 0.95, alpha: 1)
    })
    static let cardBackground = Color(nsColor: NSColor(name: nil) {
        $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 0.17, alpha: 1) : .white
    })
    static let subtleFill = Color(nsColor: .tertiarySystemFill)
    static let mutedFill = Color(nsColor: .systemGray)
    static let restFill = Color(nsColor: .tertiaryLabelColor)
    #endif
}

/// Inflows green, transfers muted.
struct AmountText: View {
    let txn: Txn

    var body: some View {
        Text(formatMoney(txn.amountCents))
            .monospacedDigit()
            .fontWeight(.semibold)
            .foregroundStyle(txn.isTransfer ? AnyShapeStyle(.secondary)
                             : txn.amountCents > 0 ? AnyShapeStyle(.green) : AnyShapeStyle(.primary))
    }
}

extension Day {
    /// "Today", "Yesterday", or "Mon, Nov 17".
    var relativeTitle: String {
        let today = Day.today()
        if self == today { return "Today" }
        if self == today - 1 { return "Yesterday" }
        let sameYear = components.year == today.components.year
        return date().formatted(sameYear ? .dateTime.weekday(.abbreviated).month(.abbreviated).day()
                                         : .dateTime.month(.abbreviated).day().year())
    }

    var monthTitle: String { date().formatted(.dateTime.month(.wide)) }
    var yearTitle: String { String(components.year) }
}
