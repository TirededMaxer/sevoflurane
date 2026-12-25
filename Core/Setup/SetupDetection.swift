import Foundation

/// What can be learned about this machine without touching anything: the
/// facts the first-run assistant and `sevo doctor` both read.
nonisolated struct SetupDetection: Sendable, Equatable {
    struct CrossOver: Sendable, Equatable {
        let version: String
        let licensed: Bool
        let expires: String?
        /// An installed CrossOver whose trial ran out cannot launch bottles,
        /// so the wizard treats it as unavailable.
        let trialExpired: Bool
    }

    struct Bottle: Sendable, Equatable {
        let name: String
        let url: URL
        let hasSteam: Bool
    }

    let rosetta: Bool
    let crossover: CrossOver?
    let bottles: [Bottle]
    let managedEngineVersions: [String]
    /// CodeWeavers' preview app, which shares the stable app's license.
    var crossoverPreview: CrossOver?

    /// Every bottle with a Steam install.
    var steamBottles: [Bottle] {
        bottles.filter(\.hasSteam)
    }

    var usableCrossOver: CrossOver? {
        guard let crossover, crossover.licensed || !crossover.trialExpired else {
            return nil
        }
        return crossover
    }

    var usableCrossOverPreview: CrossOver? {
        guard let crossoverPreview,
              crossoverPreview.licensed || !crossoverPreview.trialExpired else {
            return nil
        }
        return crossoverPreview
    }

    var hasEngine: Bool {
        usableCrossOver != nil || usableCrossOverPreview != nil
            || !managedEngineVersions.isEmpty
    }
}

nonisolated extension SetupDetection.CrossOver {
    /// The engine's name with its version: "CrossOver 26.3".
    var label: String {
        String(localized: "CrossOver \(version)")
    }

    /// Its license in a word: "Licensed." or "Trial."
    var licenseWord: String {
        InterfaceCopy.localized(licensed ? "Licensed." : "Trial.")
    }
}

nonisolated enum SetupProbe {
    static let crossoverApp = URL(fileURLWithPath: "/Applications/CrossOver.app")
    static let crossoverPreviewApp = URL(fileURLWithPath: "/Applications/CrossOver Preview.app")
    static let crossoverBottles = SteamBottle.bottlesRoot
    static let managedEngines = Engine.managedRoot
    private static let licensePath = "Library/Preferences/com.codeweavers.CrossOver.license"
    private static let preferences = UserHome.url
        .appendingPathComponent("Library/Preferences/com.codeweavers.CrossOver.plist")
    private static let trialDays = 14.0

    static func detect() async -> SetupDetection {
        await SetupDetection(
            rosetta: rosettaWorks(),
            crossover: crossoverInfo(),
            bottles: bottles(),
            managedEngineVersions: managedEngineVersions(),
            crossoverPreview: crossoverInfo(at: crossoverPreviewApp),
        )
    }

    /// Whether x86_64 code runs; always true on an Intel Mac.
    static func rosettaWorks() async -> Bool {
        guard MacHardware.isAppleSilicon else { return true }
        let result = await Subprocess.run(
            "/usr/bin/arch", ["-x86_64", "/usr/bin/true"], capture: .none, timeout: .seconds(10),
        )
        return result.status == 0
    }

    /// Trial state comes from FirstRunDate; the Preview app shares the
    /// license and first-run record with the stable one.
    static func crossoverInfo(
        at app: URL = crossoverApp,
    ) -> SetupDetection.CrossOver? {
        let infoPlist = app.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: infoPlist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil)
              as? [String: Any] else { return nil }
        let version = info["CFBundleShortVersionString"] as? String ?? "?"

        let config = app.appendingPathComponent("Contents/SharedSupport/CrossOver/etc/CrossOver.conf")
        let build = buildDate(from: (try? String(contentsOf: config, encoding: .utf8)) ?? "")
        let (licensed, expires) = licenseStatus(
            user: UserHome.url.appendingPathComponent(licensePath),
            system: URL(fileURLWithPath: "/" + licensePath),
            build: build,
        )

        var trialExpired = false
        if !licensed,
           let prefs = try? PropertyListSerialization.propertyList(
               from: Data(contentsOf: preferences), format: nil,
           ) as? [String: Any],
           let firstRun = prefs["FirstRunDate"] as? Date {
            trialExpired = Date.now.timeIntervalSince(firstRun) > trialDays * 86_400
        }
        return SetupDetection.CrossOver(
            version: version,
            licensed: licensed,
            expires: expires,
            trialExpired: trialExpired,
        )
    }

    /// CrossOver supports both per-user and all-users activation. An old
    /// user record should not hide a covered machine-wide installation.
    static func licenseStatus(user: URL, system: URL, build: Date?) -> (licensed: Bool, expires: String?) {
        var expires: String?
        for url in [user, system] {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let status = parseLicense(text, build: build)
            if status.licensed { return status }
            expires = expires ?? status.expires
        }
        return (false, expires)
    }

    /// Use the installed product's UTC build day, not the file's copy date.
    static func buildDate(from config: String) -> Date? {
        guard let stamp = fields(in: config)["crossover.buildtimestamp"] else { return nil }
        return utcDate(stamp, format: "yyyyMMdd'T'HHmmss'Z'")
    }

    /// The support end date limits upgrades. A covered build remains usable
    /// after that day. CrossOver itself performs activation checks at launch.
    static func parseLicense(_ text: String, build: Date? = nil) -> (licensed: Bool, expires: String?) {
        let entries = fields(in: text)
        let expires = entries["crossmac.expires"]
        guard let id = entries["license.id"], !id.isEmpty else { return (false, expires) }
        guard let expires else {
            // Older perpetual records may only contain an ID.
            return (entries["crossmac"] != nil || entries["crosslin"] == nil, nil)
        }
        guard let end = utcDate(expires, format: "yyyy/MM/dd") else { return (false, expires) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        // If build metadata is absent, only infer coverage during support.
        return (calendar.compare(build ?? .now, to: end, toGranularity: .day) != .orderedDescending, expires)
    }

    private static func utcDate(_ value: String, format: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .gmt
        formatter.dateFormat = format
        return formatter.date(from: value)
    }

    /// Both files use INI sections. CrossOver.conf also quotes keys and values.
    private static func fields(in text: String) -> [String: String] {
        let trim = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"\u{FEFF}"))
        var section = ""
        var result: [String: String] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: trim)
            if line.hasPrefix("["), line.hasSuffix("]") {
                section = line.dropFirst().dropLast().lowercased()
                result[section] = ""
            } else if let separator = line.firstIndex(of: "=") {
                let key = line[..<separator].trimmingCharacters(in: trim).lowercased()
                result[section + "." + key] = line[line.index(after: separator)...].trimmingCharacters(in: trim)
            }
        }
        return result
    }

    /// CrossOver's bottles (marked by `cxbottle.conf`) and the managed
    /// engine's prefixes (marked by `system.reg`), in one list.
    static func bottles() -> [SetupDetection.Bottle] {
        // wineserver saves system.reg within seconds even of a killed boot;
        // `SetupEnvironment.bottleIsComplete` judges whether it finished.
        bottles(under: crossoverBottles, marker: "cxbottle.conf")
            + bottles(under: Engine.previewBottlesRoot, marker: "cxbottle.conf")
            + bottles(under: Engine.managedBottlesRoot, marker: "system.reg")
    }

    /// The bottles under the engine's own root.
    static func bottles(for engine: Engine) -> [SetupDetection.Bottle] {
        bottles(
            under: engine.bottlesRoot,
            marker: engine.isCrossOver ? "cxbottle.conf" : "system.reg",
        )
    }

    private static func bottles(under root: URL, marker: String) -> [SetupDetection.Bottle] {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: root.path) else {
            return []
        }
        let current = SteamBottle.name
        return names.sorted().compactMap { name in
            // The configured bottle counts whatever its name.
            guard name == current || !isSetAside(name) else { return nil }
            let url = root.appendingPathComponent(name)
            guard manager.fileExists(atPath: url.appendingPathComponent(marker).path) else {
                return nil
            }
            let steamDLL = SteamBottle.steamRoot(inBottle: url)
                .appendingPathComponent("steamclient64.dll")
            return SetupDetection.Bottle(
                name: name,
                url: url,
                hasSteam: manager.fileExists(atPath: steamDLL.path),
            )
        }
    }

    /// Whether a folder's name marks a set-aside bottle: hidden, or a
    /// retiring suffix (`Steam.discard`, `Steam.stub-1308`, `Steam.old`).
    /// Only the name can tell, since its contents may be a whole prefix.
    static func isSetAside(_ name: String) -> Bool {
        if name.hasPrefix(".") { return true }
        let suffix = (name as NSString).pathExtension.lowercased()
        guard let word = suffix.split(separator: "-", maxSplits: 1).first else { return false }
        return setAsideSuffixes.contains(String(word))
    }

    /// The words a set-aside suffix starts with; `stub-1308` counts as `stub`.
    private static let setAsideSuffixes: Set<String> = [
        "discard", "discarded", "stub", "quarantine", "quarantined", "old", "bak", "backup",
        "orig", "tmp", "partial", "broken", "trash",
    ]

    /// Installed engines whose wineserver this Mac runs, oldest first by
    /// ``Engine/isOlderVersion(_:than:)`` (`dormison-r2` before `dormison-r10`,
    /// `dormison-b11` between `dormison-r10` and `dormison-r11`).
    static func managedEngineVersions() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: managedEngines.path)) ?? [])
            .filter { !$0.hasPrefix(".") }
            .filter { Engine.serverRuns(inEngineAt: managedEngines.appendingPathComponent($0)) }
            .sorted(by: Engine.isOlderVersion)
    }
}
