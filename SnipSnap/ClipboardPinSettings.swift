import SnipSnapCore
import SwiftUI

struct ClipboardPinSettings: Equatable {
    static let nameLimit = 80
    static let numbers = 1...CommandNumberLayout.maxCount
    private static let key = "clipboardPinShortcuts"
    private static let namesKey = "clipboardPinNames"
    private(set) var assignments: [Int: UUID]
    private(set) var names: [UUID: String] = [:]

    mutating func name(_ entry: ClipboardEntry, _ name: String) {
        guard entry.isPinned else { return }
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        names[entry.id] = value.isEmpty ? nil : String(value.prefix(Self.nameLimit))
    }

    init(defaults: UserDefaults) {
        let saved = defaults.dictionary(forKey: Self.key) as? [String: String] ?? [:]
        assignments = [:]
        for (key, value) in defaults.dictionary(forKey: Self.namesKey) as? [String: String] ?? [:] {
            if let id = UUID(uuidString: key) { names[id] = value }
        }
        for number in Self.numbers {
            if let value = saved[String(number)], let id = UUID(uuidString: value), self.number(for: id) == nil {
                assignments[number] = id
            }
        }
    }

    func number(for id: UUID) -> Int? {
        assignments.first { $0.value == id }?.key
    }

    mutating func assign(_ number: Int?, to entry: ClipboardEntry) {
        guard entry.isPinned else { return }
        if let number, !Self.numbers.contains(number) || assignments[number] != nil { return }
        if let old = self.number(for: entry.id) { assignments[old] = nil }
        if let number { assignments[number] = entry.id }
    }

    mutating func reconcile(_ entries: [ClipboardEntry]) {
        let pins = entries.filter(\.isPinned)
        var currentNames: [UUID: String] = [:]
        for pin in pins {
            currentNames[pin.id] = names[pin.id] ?? pin.duplicateIDs.compactMap { names[$0] }.first
        }
        names = currentNames
        var updated: [Int: UUID] = [:]
        for number in assignments.keys.sorted() {
            guard let id = assignments[number],
                  let pin = pins.first(where: { $0.id == id || $0.duplicateIDs.contains(id) }),
                  !updated.values.contains(pin.id) else { continue }
            updated[number] = pin.id
        }
        assignments = updated
    }

    func save(to defaults: UserDefaults) {
        defaults.set(Dictionary(uniqueKeysWithValues: names.map { ($0.key.uuidString, $0.value) }), forKey: Self.namesKey)
        defaults.set(Dictionary(uniqueKeysWithValues: assignments.map { (String($0.key), $0.value.uuidString) }),
                     forKey: Self.key)
    }
}

struct ClipboardPinShortcutMenu: View {
    let entry: ClipboardEntry
    let history: ClipboardHistory

    var body: some View {
        Menu("Copy Pin Shortcut", systemImage: "command") {
            let current = history.pinSettings.number(for: entry.id)
            Button("None") { history.assignShortcut(nil, to: entry.id) }
                .disabled(current == nil)
            ForEach(ClipboardPinSettings.numbers, id: \.self) { number in
                let assigned = history.pinSettings.assignments[number] != nil
                Button {
                    history.assignShortcut(number, to: entry.id)
                } label: {
                    if current == number {
                        Label("⌥⌘\(number)", systemImage: "checkmark")
                    } else if assigned {
                        Text("⌥⌘\(number) · In use")
                    } else {
                        Text("⌥⌘\(number)")
                    }
                }
                .disabled(assigned)
            }
        }
    }
}
