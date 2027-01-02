import SwiftUI

struct KeyBar: Equatable, Sendable {
    struct Slot: Codable, Identifiable, Equatable, Sendable {
        let id: UUID
        let key: TerminalKey

        init(_ key: TerminalKey) {
            id = UUID()
            self.key = key
        }
    }

    private(set) var slots: [Slot]

    init() { slots = TerminalKey.standard.map(Slot.init) }

    init(saved: Data?) {
        self.init()
        if let slots = saved.flatMap({ try? JSONDecoder().decode([Slot].self, from: $0) }) { self.slots = slots }
    }

    var saved: Data? { try? JSONEncoder().encode(slots) }

    var unusedKeys: [TerminalKey.Group] {
        let used = Set(slots.map(\.key))
        return TerminalKey.catalog.compactMap { group in
            let keys = group.keys.filter { !used.contains($0) }
            return keys.isEmpty ? nil : TerminalKey.Group(title: group.title, keys: keys)
        }
    }

    func pages(of length: Int) -> [[Slot]] {
        stride(from: 0, to: slots.count, by: length).map { Array(slots[$0..<min($0 + length, slots.count)]) }
    }

    mutating func append(_ key: TerminalKey) { slots.append(Slot(key)) }
    mutating func insertFirst(_ key: TerminalKey.Custom) { slots.insert(Slot(.custom(key)), at: 0) }
    mutating func remove(at offsets: IndexSet) { slots.remove(atOffsets: offsets) }
    mutating func move(from offsets: IndexSet, to destination: Int) { slots.move(fromOffsets: offsets, toOffset: destination) }
}
