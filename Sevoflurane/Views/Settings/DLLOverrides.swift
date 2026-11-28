import Foundation

/// The libraries the active engine ships: the names winecfg's Libraries tab
/// offers for overrides.
enum BuiltinLibraries {
    /// Names without `.dll`, sorted, read from the engine's 64-bit modules.
    static func names(engine: Engine = .active) -> [String] {
        // A managed engine keeps Wine under `wine/`; CrossOver's tree is Wine's own.
        let files = ["wine/lib/wine/x86_64-windows", "lib/wine/x86_64-windows"]
            .lazy
            .compactMap { try? FileManager.default.contentsOfDirectory(atPath: engine.root.appendingPathComponent($0).path) }
            .first ?? []
        return files
            .filter { $0.hasSuffix(".dll") }
            .map { String($0.dropLast(".dll".count)) }
            .sorted()
    }

    /// A typed name as the registry spells it: lower case, no extension.
    static func normalized(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces).lowercased()
        return trimmed.hasSuffix(".dll") ? String(trimmed.dropLast(".dll".count)) : trimmed
    }
}

/// A DLL override table as ``KeyValueEditor`` edits it, for a bottle and for
/// a game: the same words over each level's own spelling of a load order.
enum DLLOverrideEditing {
    private static let orders = [
        (game: "n,b", bottle: "native,builtin", label: "Native, then built-in"),
        (game: "b,n", bottle: "builtin,native", label: "Built-in, then native"),
        (game: "n", bottle: "native", label: "Native only"),
        (game: "b", bottle: "builtin", label: "Built-in only"),
        (game: "", bottle: "disabled", label: "Disabled"),
    ]

    static let gameOrders = orders.map { SettingChoice(value: $0.game, label: $0.label) }
    static let bottleOrders = orders.map { SettingChoice(value: $0.bottle, label: $0.label) }

    /// Wine accepts abbreviated tokens and spaces around commas. Compare their
    /// meaning for the picker, while preserving unrecognized registry values.
    static func selection(for stored: String, inBottle: Bool) -> String {
        let tokens = stored.lowercased().components(separatedBy: ",").map {
            let token = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            switch token {
            case "native": return "n"
            case "builtin": return "b"
            default: return token
            }
        }
        let order = tokens == ["disabled"] ? "" : tokens.joined(separator: ",")
        guard let match = orders.first(where: { $0.game == order }) else { return stored }
        return inBottle ? match.bottle : match.game
    }

    static let rules = KeyValueEditor.Rules(
        normalize: { BuiltinLibraries.normalized($0) },
        removeLabel: { String(localized: "Remove the override for \($0)") },
    )

    static var prompt: String { String(localized: "Library, like dinput8") }
}
