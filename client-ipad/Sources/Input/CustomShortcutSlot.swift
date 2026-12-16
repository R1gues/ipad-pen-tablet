import Foundation

enum ShortcutTriggerMode: String, Codable, CaseIterable, Sendable {
    case tap
    case hold

    var title: String {
        switch self {
        case .tap: "Tap"
        case .hold: "Hold"
        }
    }
}

struct WindowsKeyOption: Identifiable, Hashable, Sendable {
    let vkCode: UInt16
    let name: String
    let category: String

    var id: UInt16 { vkCode }
}

enum WindowsKeyCatalog {
    static let categories: [String] = [
        "Letters",
        "Numbers",
        "Function",
        "Control",
        "Symbols",
        "Navigation",
        "Arrows",
        "Numpad",
    ]

    static let allKeys: [WindowsKeyOption] = {
        var list: [WindowsKeyOption] = []

        // A-Z (0x41..0x5A)
        for offset in 0..<26 {
            let scalar = UnicodeScalar(0x41 + offset)!
            list.append(
                WindowsKeyOption(
                    vkCode: UInt16(0x41 + offset),
                    name: String(scalar),
                    category: "Letters"
                )
            )
        }

        // 0-9 (0x30..0x39)
        for digit in 0..<10 {
            list.append(
                WindowsKeyOption(
                    vkCode: UInt16(0x30 + digit),
                    name: "\(digit)",
                    category: "Numbers"
                )
            )
        }

        // F1-F12 (0x70..0x7B)
        for idx in 0..<12 {
            list.append(
                WindowsKeyOption(
                    vkCode: UInt16(0x70 + idx),
                    name: "F\(idx + 1)",
                    category: "Function"
                )
            )
        }

        // Control & Editing
        list.append(contentsOf: [
            WindowsKeyOption(vkCode: 0x20, name: "Space", category: "Control"),
            WindowsKeyOption(vkCode: 0x09, name: "Tab", category: "Control"),
            WindowsKeyOption(vkCode: 0x0D, name: "Enter", category: "Control"),
            WindowsKeyOption(vkCode: 0x1B, name: "Esc", category: "Control"),
            WindowsKeyOption(vkCode: 0x08, name: "Bksp", category: "Control"),
            WindowsKeyOption(vkCode: 0x2E, name: "Del", category: "Control"),
        ])

        // Symbols
        list.append(contentsOf: [
            WindowsKeyOption(vkCode: 0xC0, name: "`", category: "Symbols"),
            WindowsKeyOption(vkCode: 0xDB, name: "[", category: "Symbols"),
            WindowsKeyOption(vkCode: 0xDD, name: "]", category: "Symbols"),
            WindowsKeyOption(vkCode: 0xBA, name: ";", category: "Symbols"),
            WindowsKeyOption(vkCode: 0xDE, name: "'", category: "Symbols"),
            WindowsKeyOption(vkCode: 0xDC, name: "\\", category: "Symbols"),
            WindowsKeyOption(vkCode: 0xBD, name: "-", category: "Symbols"),
            WindowsKeyOption(vkCode: 0xBB, name: "=", category: "Symbols"),
            WindowsKeyOption(vkCode: 0xBC, name: ",", category: "Symbols"),
            WindowsKeyOption(vkCode: 0xBE, name: ".", category: "Symbols"),
            WindowsKeyOption(vkCode: 0xBF, name: "/", category: "Symbols"),
        ])

        // Navigation
        list.append(contentsOf: [
            WindowsKeyOption(vkCode: 0x24, name: "Home", category: "Navigation"),
            WindowsKeyOption(vkCode: 0x23, name: "End", category: "Navigation"),
            WindowsKeyOption(vkCode: 0x21, name: "PgUp", category: "Navigation"),
            WindowsKeyOption(vkCode: 0x22, name: "PgDn", category: "Navigation"),
            WindowsKeyOption(vkCode: 0x2D, name: "Ins", category: "Navigation"),
            WindowsKeyOption(vkCode: 0x2C, name: "PrtSc", category: "Navigation"),
            WindowsKeyOption(vkCode: 0x14, name: "Caps", category: "Navigation"),
        ])

        // Arrows
        list.append(contentsOf: [
            WindowsKeyOption(vkCode: 0x25, name: "Left", category: "Arrows"),
            WindowsKeyOption(vkCode: 0x26, name: "Up", category: "Arrows"),
            WindowsKeyOption(vkCode: 0x27, name: "Right", category: "Arrows"),
            WindowsKeyOption(vkCode: 0x28, name: "Down", category: "Arrows"),
        ])

        // Numpad
        for digit in 0..<10 {
            list.append(
                WindowsKeyOption(
                    vkCode: UInt16(0x60 + digit),
                    name: "Num\(digit)",
                    category: "Numpad"
                )
            )
        }
        list.append(contentsOf: [
            WindowsKeyOption(vkCode: 0x6B, name: "Num+", category: "Numpad"),
            WindowsKeyOption(vkCode: 0x6D, name: "Num-", category: "Numpad"),
            WindowsKeyOption(vkCode: 0x6A, name: "Num*", category: "Numpad"),
            WindowsKeyOption(vkCode: 0x6F, name: "Num/", category: "Numpad"),
            WindowsKeyOption(vkCode: 0x6E, name: "Num.", category: "Numpad"),
        ])

        return list
    }()

    static func keys(in category: String) -> [WindowsKeyOption] {
        allKeys.filter { $0.category == category }
    }

    static func keyName(for vkCode: UInt16) -> String? {
        allKeys.first { $0.vkCode == vkCode }?.name
    }
}

struct CustomShortcutSlot: Identifiable, Codable, Equatable, Sendable {
    let id: Int
    var label: String
    var vkCode: UInt16
    var useCtrl: Bool
    var useShift: Bool
    var useAlt: Bool
    var mode: ShortcutTriggerMode

    static func empty(id: Int) -> CustomShortcutSlot {
        CustomShortcutSlot(
            id: id,
            label: "",
            vkCode: 0,
            useCtrl: false,
            useShift: false,
            useAlt: false,
            mode: .tap
        )
    }

    var isBound: Bool {
        vkCode != 0 || useCtrl || useShift || useAlt
    }

    var modifiersMask: UInt8 {
        var mask: UInt8 = 0
        if useCtrl { mask |= ActionEventPacket.modCtrl }
        if useShift { mask |= ActionEventPacket.modShift }
        if useAlt { mask |= ActionEventPacket.modAlt }
        return mask
    }

    var comboDescription: String {
        guard isBound else { return "Unbound" }
        var parts: [String] = []
        if useCtrl { parts.append("Ctrl") }
        if useShift { parts.append("Shift") }
        if useAlt { parts.append("Alt") }
        if let key = WindowsKeyCatalog.keyName(for: vkCode) {
            parts.append(key)
        }
        return parts.joined(separator: "+")
    }

    var displayTitle: String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        guard isBound else {
            return "\(id + 1)"
        }
        var compact = ""
        if useCtrl { compact += "C+" }
        if useShift { compact += "S+" }
        if useAlt { compact += "A+" }
        if let key = WindowsKeyCatalog.keyName(for: vkCode) {
            compact += key
        } else if compact.hasSuffix("+") {
            compact.removeLast()
        }
        return compact
    }
}

enum CustomShortcutStore {
    static let slotCount = 8
    private static let storageKey = "com.local.ipadpentablet.customShortcuts.v1"

    static func load() -> [CustomShortcutSlot] {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([CustomShortcutSlot].self, from: data),
              decoded.count == slotCount
        else {
            return (0..<slotCount).map { CustomShortcutSlot.empty(id: $0) }
        }
        return decoded
    }

    static func save(_ slots: [CustomShortcutSlot]) {
        if let data = try? JSONEncoder().encode(slots) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }
}
