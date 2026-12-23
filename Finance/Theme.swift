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
            .accessibilityHidden(true) // The category's name is next to it.
    }
}

struct AmountPill: View {
    let cents: Cents
    var tint: Color = .gray

    var body: some View {
        Text(formatMoney(cents))
            .font(.callout.weight(.semibold))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.5)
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

/// Goes in an HStack: a title with an amount at the end of the line, or below it at
/// accessibility text sizes, where both don't fit next to each other.
struct TitleAndAmount<Title: View, Amount: View>: View {
    @Environment(\.dynamicTypeSize) private var textSize
    var minGap: CGFloat?
    @ViewBuilder var title: Title
    @ViewBuilder var amount: Amount

    var body: some View {
        if textSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                title
                amount
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            title
            Spacer(minLength: minGap)
            amount
        }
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

extension EnvironmentValues {
    /// How many sheets with a notice alert of their own are over the view that has one.
    @Entry fileprivate var sheetsAbove: Binding<Int>?
}

/// Shows `Store.notice`. Every sheet needs its own: an alert from the view under a sheet closes
/// the sheet, so only the one in front takes a notice.
/// Only an active window takes a new notice, so on Mac it shows once, in the window in use.
private struct NoticeAlert: ViewModifier {
    @Environment(Store.self) private var store
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.sheetsAbove) private var sheetsAboveParent
    @State private var sheetsAbove = 0
    @State private var shown: Store.Notice?

    func body(content: Content) -> some View {
        content
            .environment(\.sheetsAbove, $sheetsAbove)
            .alert(shown?.title ?? "", isPresented: Binding(
                get: { shown != nil },
                set: { if !$0 { shown = nil } }
            ), presenting: shown) { _ in
                // Not when the alert goes away: a sheet that closes takes it along unread, and
                // then the view behind the sheet shows it.
                Button("OK") { store.notice = nil }
            } message: { n in
                Text(n.message)
            }
            // Not at once: a sheet that starts to close in the same moment would stay open for
            // good if it showed an alert. The view behind it takes the notice when it is gone.
            .onChange(of: store.notice?.id, initial: true) { Task { update() } }
            .onChange(of: appearsActive) { update() }
            .onChange(of: sheetsAbove) { update() }
            .onAppear { sheetsAboveParent?.wrappedValue += 1 }
            .onDisappear { sheetsAboveParent?.wrappedValue -= 1 }
    }

    /// Kept once shown, so the alert stays up if the window stops looking active.
    private func update() {
        if store.notice == nil {
            shown = nil
        } else if appearsActive, sheetsAbove == 0 {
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
    @Environment(\.dynamicTypeSize) private var textSize
    let txn: Txn

    var body: some View {
        Text(formatMoney(txn.amountCents))
            .monospacedDigit()
            .fontWeight(.semibold)
            .foregroundStyle(txn.isTransfer ? AnyShapeStyle(.secondary)
                             : txn.amountCents > 0 ? AnyShapeStyle(.green) : AnyShapeStyle(.primary))
            // Large text wraps it in the middle of the number. Smaller sizes stay as they are:
            // any of these changes how the row divides its width.
            .lineLimit(textSize.isAccessibilitySize ? 1 : nil)
            .minimumScaleFactor(textSize.isAccessibilitySize ? 0.5 : 1)
            .fixedSize(horizontal: textSize == .xxxLarge, vertical: false)
    }
}

extension Day {
    /// "Today", "Yesterday", or "Mon, Nov 17".
    func relativeTitle(today: Day) -> String {
        if self == today { return "Today" }
        if self == today - 1 { return "Yesterday" }
        let sameYear = components.year == today.components.year
        return formatted(sameYear ? .dateTime.weekday(.abbreviated).month(.abbreviated).day()
                                  : .dateTime.month(.abbreviated).day().year())
    }

    var monthTitle: String { formatted(.dateTime.month(.wide)) }
    var yearTitle: String { String(components.year) }
}
