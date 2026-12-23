// New categories and category icons.

import FinanceCore
import SwiftUI

/// Names a new category and picks its icon, or changes the icon or the name of an existing one.
struct CategoryEditor: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    /// The category to change; nil makes a new category.
    let category: FinanceCore.Category?
    /// Whether an existing category's name can be changed too.
    let renaming: Bool
    /// Called with the new category's id.
    var created: (Int64) -> Void = { _ in }
    @State private var name: String
    @State private var symbol: String?
    @State private var query = ""
    @State private var error: String?

    init(category: FinanceCore.Category?, name: String = "", renaming: Bool = false,
         created: @escaping (Int64) -> Void = { _ in }) {
        self.category = category
        self.renaming = renaming
        self.created = created
        _name = State(initialValue: category?.name ?? name)
    }

    private var builtIn: String { CategoryStyle.of(category?.name ?? "").symbol }
    private var current: String { symbol ?? category.flatMap { store.categoryIcons[$0.name] } ?? builtIn }

    private var matches: [IconChoice] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? IconChoice.all : IconChoice.all.filter { $0.terms.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let color = CategoryStyle.of(trimmed).color
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 14) {
                        IconTile(symbol: current, color: color, size: 44)
                        if category == nil || renaming {
                            TextField("Name", text: $name, prompt: Text("Category name"))
                                .labelsHidden()
                        } else {
                            Text(name).font(.headline)
                        }
                    }
                }
                if let error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                }
                Section("Icon") {
                    SearchRow(prompt: "Search icons", text: $query)
                    if matches.isEmpty {
                        ContentUnavailableView.search(text: query)
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 40), spacing: 10)], spacing: 10) {
                            ForEach(matches) { icon in
                                Button {
                                    symbol = icon.symbol
                                } label: {
                                    IconTile(symbol: icon.symbol, color: icon.symbol == current ? color : .gray, size: 40)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(icon.keywords)
                                .accessibilityAddTraits(icon.symbol == current ? .isSelected : [])
                            }
                        }
                        .padding(.vertical, 6)
                    }
                }
            }
            .formStyle(.grouped)
            .onChange(of: name) { error = nil }
            .navigationTitle(category == nil ? "New Category" : renaming ? "Rename Category" : "Change Icon")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(category == nil ? "Add" : "Done", systemImage: "checkmark") { save(trimmed) }
                        .disabled(trimmed.isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 520)
        #endif
        .noticeAlert()
    }

    private func save(_ trimmed: String) {
        if let category, renaming {
            do {
                try store.renameCategory(category, to: trimmed)
            } catch {
                self.error = error.localizedDescription
                return
            }
            // The icon moved along with the name; only a new pick changes it.
            if let symbol { store.setIcon(symbol == builtIn ? nil : symbol, for: trimmed) }
        } else if let category {
            store.setIcon(current == builtIn ? nil : current, for: category.name)
        } else if let id = store.addCategory(trimmed, kind: .expense), let made = store.category(id) {
            // An existing category with this name keeps its icon unless one was picked.
            if let symbol { store.setIcon(symbol == CategoryStyle.of(made.name).symbol ? nil : symbol, for: made.name) }
            created(id)
        }
        dismiss()
    }
}

/// A search box that sits in a list or form.
struct SearchRow: View {
    let prompt: String
    @Binding var text: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $text, prompt: Text(prompt))
                .labelsHidden()
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
            if !text.isEmpty {
                Button("Clear", systemImage: "xmark.circle.fill") { text = "" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// A symbol offered for categories, with words to search it by.
struct IconChoice: Identifiable {
    let symbol: String
    let keywords: String
    var id: String { symbol }
    var terms: String { "\(symbol) \(keywords)" }

    static let all: [IconChoice] = [
        // Food
        .init(symbol: "cart.fill", keywords: "groceries supermarket shopping"),
        .init(symbol: "basket.fill", keywords: "groceries market"),
        .init(symbol: "carrot.fill", keywords: "groceries produce vegetables food"),
        .init(symbol: "fish.fill", keywords: "seafood food"),
        .init(symbol: "fork.knife", keywords: "dining restaurant food eat"),
        .init(symbol: "takeoutbag.and.cup.and.straw.fill", keywords: "takeout fast food delivery"),
        .init(symbol: "cup.and.saucer.fill", keywords: "coffee cafe tea"),
        .init(symbol: "mug.fill", keywords: "coffee drink"),
        .init(symbol: "wineglass.fill", keywords: "wine bar alcohol drinks"),
        .init(symbol: "birthday.cake.fill", keywords: "cake dessert bakery party birthday"),
        .init(symbol: "popcorn.fill", keywords: "snacks movies"),
        // Transport
        .init(symbol: "car.fill", keywords: "auto transport car"),
        .init(symbol: "fuelpump.fill", keywords: "gas fuel"),
        .init(symbol: "ev.charger.fill", keywords: "charging electric car"),
        .init(symbol: "parkingsign.circle.fill", keywords: "parking"),
        .init(symbol: "bus.fill", keywords: "transit bus public transport"),
        .init(symbol: "tram.fill", keywords: "train subway transit metro"),
        .init(symbol: "airplane", keywords: "flights travel airline"),
        .init(symbol: "bicycle", keywords: "bike cycling"),
        .init(symbol: "scooter", keywords: "scooter"),
        .init(symbol: "sailboat.fill", keywords: "boat sailing"),
        // Home and bills
        .init(symbol: "house.fill", keywords: "rent mortgage home housing"),
        .init(symbol: "building.2.fill", keywords: "apartment office building"),
        .init(symbol: "bed.double.fill", keywords: "hotel lodging bedroom"),
        .init(symbol: "sofa.fill", keywords: "furniture home"),
        .init(symbol: "hammer.fill", keywords: "home repair improvement tools"),
        .init(symbol: "wrench.and.screwdriver.fill", keywords: "repair maintenance tools"),
        .init(symbol: "paintbrush.fill", keywords: "paint decor"),
        .init(symbol: "washer.fill", keywords: "laundry cleaning"),
        .init(symbol: "trash.fill", keywords: "trash garbage waste"),
        .init(symbol: "lightbulb.fill", keywords: "electricity utilities power"),
        .init(symbol: "bolt.fill", keywords: "utilities electric power energy"),
        .init(symbol: "drop.fill", keywords: "water utilities"),
        .init(symbol: "flame.fill", keywords: "gas heating utilities"),
        .init(symbol: "wifi", keywords: "internet broadband"),
        .init(symbol: "phone.fill", keywords: "phone bill mobile"),
        .init(symbol: "iphone", keywords: "phone mobile cell"),
        // Shopping
        .init(symbol: "bag.fill", keywords: "shopping store retail"),
        .init(symbol: "shippingbox.fill", keywords: "packages online orders delivery"),
        .init(symbol: "tshirt.fill", keywords: "clothing clothes apparel"),
        .init(symbol: "eyeglasses", keywords: "glasses optical vision"),
        .init(symbol: "crown.fill", keywords: "luxury jewelry"),
        .init(symbol: "laptopcomputer", keywords: "electronics computer tech"),
        .init(symbol: "tv.fill", keywords: "tv electronics streaming"),
        .init(symbol: "headphones", keywords: "audio music electronics"),
        .init(symbol: "camera.fill", keywords: "photography camera"),
        // Fun
        .init(symbol: "play.rectangle.fill", keywords: "subscriptions streaming video"),
        .init(symbol: "gamecontroller.fill", keywords: "games gaming entertainment"),
        .init(symbol: "music.note", keywords: "music concerts"),
        .init(symbol: "film.fill", keywords: "movies cinema film"),
        .init(symbol: "ticket.fill", keywords: "tickets events concerts"),
        .init(symbol: "theatermasks.fill", keywords: "theater arts shows"),
        .init(symbol: "book.fill", keywords: "books reading"),
        .init(symbol: "newspaper.fill", keywords: "news magazines subscriptions"),
        .init(symbol: "paintpalette.fill", keywords: "art hobbies crafts"),
        .init(symbol: "puzzlepiece.fill", keywords: "hobbies toys"),
        .init(symbol: "sportscourt.fill", keywords: "sports"),
        .init(symbol: "tennisball.fill", keywords: "sports tennis"),
        .init(symbol: "figure.pool.swim", keywords: "swimming pool sports"),
        .init(symbol: "figure.run", keywords: "fitness running exercise"),
        .init(symbol: "dumbbell.fill", keywords: "gym fitness workout"),
        // Health and care
        .init(symbol: "cross.case.fill", keywords: "healthcare medical doctor"),
        .init(symbol: "cross.fill", keywords: "medical hospital"),
        .init(symbol: "stethoscope", keywords: "doctor medical health"),
        .init(symbol: "pills.fill", keywords: "pharmacy medicine prescriptions"),
        .init(symbol: "brain.head.profile", keywords: "therapy mental health"),
        .init(symbol: "heart.fill", keywords: "health love dating"),
        .init(symbol: "sparkles", keywords: "personal care beauty"),
        .init(symbol: "scissors", keywords: "haircut salon barber"),
        .init(symbol: "comb.fill", keywords: "hair beauty grooming"),
        .init(symbol: "hands.and.sparkles.fill", keywords: "spa self care cleaning"),
        // People and pets
        .init(symbol: "person.fill", keywords: "personal self"),
        .init(symbol: "person.2.fill", keywords: "family friends people"),
        .init(symbol: "figure.and.child.holdinghands", keywords: "kids children childcare family"),
        .init(symbol: "stroller.fill", keywords: "baby childcare"),
        .init(symbol: "pawprint.fill", keywords: "pets animals vet"),
        .init(symbol: "dog.fill", keywords: "dog pets"),
        .init(symbol: "cat.fill", keywords: "cat pets"),
        .init(symbol: "gift.fill", keywords: "gifts donations presents"),
        .init(symbol: "hand.raised.fill", keywords: "charity donations"),
        // Work and school
        .init(symbol: "graduationcap.fill", keywords: "education school tuition college"),
        .init(symbol: "backpack.fill", keywords: "school supplies"),
        .init(symbol: "pencil", keywords: "office supplies stationery"),
        .init(symbol: "briefcase.fill", keywords: "work business job"),
        .init(symbol: "envelope.fill", keywords: "mail postage shipping"),
        .init(symbol: "doc.text.fill", keywords: "documents bills loans"),
        // Money
        .init(symbol: "dollarsign", keywords: "income money salary pay"),
        .init(symbol: "banknote.fill", keywords: "cash atm money"),
        .init(symbol: "creditcard.fill", keywords: "credit card payment"),
        .init(symbol: "building.columns.fill", keywords: "bank taxes government"),
        .init(symbol: "percent", keywords: "fees interest"),
        .init(symbol: "chart.line.uptrend.xyaxis", keywords: "investing stocks savings"),
        .init(symbol: "chart.pie.fill", keywords: "budget savings"),
        .init(symbol: "arrow.left.arrow.right", keywords: "transfers"),
        .init(symbol: "arrow.triangle.2.circlepath", keywords: "recurring refunds subscriptions"),
        .init(symbol: "umbrella.fill", keywords: "insurance"),
        .init(symbol: "shield.fill", keywords: "insurance security protection"),
        .init(symbol: "lock.fill", keywords: "security storage"),
        // Travel and outdoors
        .init(symbol: "suitcase.rolling.fill", keywords: "travel vacation luggage"),
        .init(symbol: "globe.americas.fill", keywords: "travel international"),
        .init(symbol: "map.fill", keywords: "travel trips"),
        .init(symbol: "beach.umbrella.fill", keywords: "vacation beach holiday"),
        .init(symbol: "tent.fill", keywords: "camping outdoors"),
        .init(symbol: "leaf.fill", keywords: "garden plants nature"),
        .init(symbol: "tree.fill", keywords: "garden outdoors"),
        .init(symbol: "sun.max.fill", keywords: "summer outdoors"),
        .init(symbol: "snowflake", keywords: "winter skiing"),
        // Other
        .init(symbol: "tag.fill", keywords: "tag label other"),
        .init(symbol: "star.fill", keywords: "favorite special"),
        .init(symbol: "flag.fill", keywords: "goals"),
        .init(symbol: "bell.fill", keywords: "alerts reminders"),
        .init(symbol: "calendar", keywords: "events monthly"),
        .init(symbol: "clock.fill", keywords: "time"),
        .init(symbol: "ellipsis", keywords: "other misc"),
    ]
}
