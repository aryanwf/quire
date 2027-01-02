import Foundation

/// Values that were filled in and aren't on the page yet, from the oldest to the newest. They are stored one after the other,
/// and until the page shows them, this says what every field holds.
struct WaitingFields: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case waiting, storing
        /// In the file, but the picture of the page is still the old one.
        case stored
        /// It needs an answer first.
        case held
    }

    struct Item: Identifiable, Equatable, Sendable {
        let id: Int
        let field: FormField
        let value: FieldValue
        fileprivate(set) var state = State.waiting
    }

    private(set) var items: [Item] = []
    private var count = 0

    /// A newer value of the same field takes the place of one that isn't being stored yet. Switches of a group change each
    /// other, so each of their steps counts.
    @discardableResult
    mutating func add(_ value: FieldValue, for field: FormField) -> Int {
        count += 1
        if !field.kind.isSwitch { items.removeAll { $0.field.number == field.number && ($0.state == .waiting || $0.state == .held) } }
        items.append(Item(id: count, field: field, value: value))
        return count
    }

    /// The one to store now. What is held only holds up later values of the same field.
    var next: Item? {
        var held: Set<Int> = []
        for item in items {
            if item.state == .held { held.insert(item.field.number) }
            if item.state == .waiting, !held.contains(item.field.number) { return item }
        }
        return nil
    }

    /// Nothing is on its way to the file. What is held stays.
    var isQuiet: Bool { next == nil && !items.contains { $0.state == .storing } }
    var held: [Item] { items.filter { $0.state == .held } }
    var unstored: [Item] { items.filter { $0.state != .stored } }

    func item(_ id: Int) -> Item? { items.first { $0.id == id } }

    mutating func set(_ id: Int, to state: State) {
        if let index = items.firstIndex(where: { $0.id == id }) { items[index].state = state }
    }

    mutating func remove(_ id: Int) { items.removeAll { $0.id == id } }
    mutating func removeAll() { items = [] }

    /// Everything that is held gets another chance.
    mutating func retry() { for index in items.indices where items[index].state == .held { items[index].state = .waiting } }

    // MARK: What the page shows

    /// The fields among these whose value isn't what the picture of the page shows.
    func changed(among fields: [FormField]) -> [FormField] {
        guard !items.isEmpty else { return [] }
        let numbers = Set(items.map(\.field.number))
        return fields.filter { numbers.contains($0.number) }
    }

    /// What was filled in last, or nil if the file says it.
    func value(of field: FormField) -> FieldValue? {
        let own = items.filter { $0.field.number == field.number }
        guard field.kind.isSwitch else { return own.last?.value }
        guard !own.isEmpty else { return nil }
        return .isOn(own.reduce(field.isOn) { isOn, item in
            guard case .isOn(let now) = item.value else { return isOn }
            // Two places with the same meaning go together, and turning one on turns the others off.
            if item.field.id == field.id || (!field.choice.isEmpty && item.field.choice == field.choice) { return now }
            return now ? false : isOn
        })
    }

    func isOn(_ field: FormField) -> Bool {
        if case .isOn(let isOn)? = value(of: field) { return isOn }
        return field.isOn
    }

    func options(of field: FormField) -> [Int] {
        switch value(of: field) {
        case .options(let options)?: return options
        case nil: return field.selected
        default: return []
        }
    }

    func text(of field: FormField) -> String {
        switch value(of: field) {
        case .text(let text)?: return text
        case .options(let options)?: return options.filter(field.options.indices.contains).map { field.options[$0] }.joined(separator: field.kind == .list ? "\n" : ", ")
        default: return field.value
        }
    }
}
