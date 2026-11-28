import Foundation

// MARK: - Background Item Source

enum BackgroundItemSource: String, Codable, Sendable, CaseIterable, Identifiable {
    case btm = "BTM"
    case launchdFile = "Launchd File"
    case cron = "Cron"
    case loginHook = "Login Hook"

    var id: String { rawValue }
}

// MARK: - Background Item Decision

enum BackgroundItemDecision: String, Codable, Sendable {
    case undecided
    case keep
    case remove
}

// MARK: - Background Item
/// A single record from `sfltool dumpbtm` (Background Task Manager database).
struct BackgroundItem: Identifiable, Codable, Hashable, Sendable {
    let uuid: String
    let name: String
    let developerName: String?
    let teamIdentifier: String?
    let type: String
    let flags: [String]
    let disposition: [String]
    let identifier: String
    let url: String?
    let executablePath: String?
    let generation: Int
    let lastUse: String?
    let bundleIDs: [String]
    let parentIdentifier: String?
    let embeddedItemIdentifiers: [String]
    let rawBlock: String
    /// Where this item was discovered. Default keeps BTM records simple.
    let source: BackgroundItemSource
    /// Plist-derived schedule / purpose, filled by the collector.
    var plistSummary: String?

    var id: String { uuid.isEmpty ? identifier : uuid }

    init(
        uuid: String,
        name: String,
        developerName: String?,
        teamIdentifier: String?,
        type: String,
        flags: [String],
        disposition: [String],
        identifier: String,
        url: String?,
        executablePath: String?,
        generation: Int,
        lastUse: String?,
        bundleIDs: [String],
        parentIdentifier: String?,
        embeddedItemIdentifiers: [String],
        rawBlock: String,
        source: BackgroundItemSource = .btm,
        plistSummary: String? = nil
    ) {
        self.uuid = uuid
        self.name = name
        self.developerName = developerName
        self.teamIdentifier = teamIdentifier
        self.type = type
        self.flags = flags
        self.disposition = disposition
        self.identifier = identifier
        self.url = url
        self.executablePath = executablePath
        self.generation = generation
        self.lastUse = lastUse
        self.bundleIDs = bundleIDs
        self.parentIdentifier = parentIdentifier
        self.embeddedItemIdentifiers = embeddedItemIdentifiers
        self.rawBlock = rawBlock
        self.source = source
        self.plistSummary = plistSummary
    }

    // MARK: - Derived state

    var isEnabled: Bool { disposition.contains("enabled") }
    var isAllowed: Bool { disposition.contains("allowed") }

    var isApple: Bool {
        if teamIdentifier == "Apple Computer, Inc." || teamIdentifier == "Apple Inc." { return true }
        if identifier.hasPrefix("com.apple.") { return true }
        if let dev = developerName?.lowercased(), dev.contains("apple") { return true }
        if let u = url?.lowercased() {
            if u.hasPrefix("/system/library/") || u.hasPrefix("/usr/libexec/") { return true }
        }
        return false
    }

    var isLaunchJob: Bool {
        guard let u = url?.lowercased() else { return false }
        return u.hasSuffix(".plist") &&
            (u.contains("launchagents") || u.contains("launchdaemons"))
    }

    /// launchd domain used by `launchctl` commands.
    var launchDomain: String {
        guard let u = url?.lowercased() else { return "unknown" }
        if u.hasPrefix("/library/launchdaemons") { return "system" }
        if u.hasPrefix("/system/library/launch") { return "system" }
        if u.contains("/launchagents") { return "user" }
        return "unknown"
    }

    /// The launchd label used by `launchctl` (stripped of the numeric BTM prefix).
    var launchLabel: String {
        if let u = url, u.hasSuffix(".plist") {
            return (u as NSString).lastPathComponent.replacingOccurrences(of: ".plist", with: "")
        }
        let parts = identifier.split(separator: ".", maxSplits: 1)
        if parts.count == 2, Int(parts[0]) != nil { return String(parts[1]) }
        return identifier
    }

    var category: String {
        let haystack = [name, identifier, parentIdentifier ?? ""]
            .joined(separator: " ")
            .lowercased()
        let bundle = bundleIDs.joined(separator: " ").lowercased()

        func matches(_ words: [String]) -> Bool {
            words.contains { w in haystack.contains(w) || bundle.contains(w) }
        }

        if matches(["adobe", "creative cloud", "photoshop", "illustrator", "final cut", "office"]) { return "office/creative" }
        if matches(["resolve", "davinci", "blackmagic", "streamdeck", "obs", "ecamm", "video", "audio", "midi", "aja"]) { return "streaming/video" }
        if matches(["istat", "apex", "monitor", "stats", "fan", "hardware"]) { return "monitoring" }
        if matches(["codex", "homebrew", "daemon", "server", "syncthing", "ssh", "docker", "postgres"]) { return "dev/server" }
        if matches(["wacom", "tablet", "tangent", "kensington", "logitech"]) { return "peripherals" }
        return "other/unknown"
    }

    var purpose: String {
        let label = name.isEmpty ? identifier : name
        switch category {
        case "office/creative": return "Creative-suite updater or background helper for \(label)."
        case "streaming/video": return "Video/audio or streaming hardware helper for \(label)."
        case "monitoring": return "System monitoring helper for \(label)."
        case "dev/server": return "Developer tool or local server launched by \(label)."
        case "peripherals": return "Driver or helper for a connected peripheral (\(label))."
        default: return "Background item registered by \(developerName ?? "an unknown developer")."
        }
    }

    var healthWarnings: [String] {
        var warnings: [String] = []
        if flags.contains("legacy") && isEnabled {
            warnings.append("Legacy launchd job — may respawn if not disabled as well as booted out.")
        }
        if let path = executablePath, !path.isEmpty, path != "(null)" {
            if !FileManager.default.fileExists(atPath: path) {
                warnings.append("Executable is missing: \(path)")
            }
        }
        if flags.contains("curated") {
            warnings.append("Apple-curated item — changing it may affect system features.")
        }
        if disposition.contains("disallowed") {
            warnings.append("Already disallowed by the system.")
        }
        return warnings
    }

    /// Commands needed to disable this item, for the dry-run preview / script.
    var disableCommands: [String] {
        guard isEnabled else { return [] }
        guard isLaunchJob else {
            switch source {
            case .cron:
                return ["# Cron job — remove with: crontab -e (user) or edit \(url ?? "/etc/crontab") (system)"]
            case .loginHook:
                return ["# Login hook — remove with: sudo defaults delete com.apple.loginwindow \(identifier)"]
            default:
                return ["# Not a launchd job — manage in System Settings → General → Login Items: \(name)"]
            }
        }
        let label = launchLabel
        switch launchDomain {
        case "user":
            return [
                "launchctl bootout gui/$(id -u)/\(label) 2>/dev/null || true",
                "launchctl disable gui/$(id -u)/\(label) 2>/dev/null || true"
            ]
        case "system":
            return [
                "sudo launchctl bootout system/\(label) 2>/dev/null || true",
                "sudo launchctl disable system/\(label) 2>/dev/null || true"
            ]
        default:
            return ["# Unknown launchd domain for \(name) — review manually"]
        }
    }

    var enableCommands: [String] {
        guard isLaunchJob else { return [] }
        let label = launchLabel
        switch launchDomain {
        case "user":
            return [
                "launchctl enable gui/$(id -u)/\(label) 2>/dev/null || true",
                "launchctl bootstrap gui/$(id -u)/\(url ?? "") 2>/dev/null || true"
            ]
        case "system":
            return [
                "sudo launchctl enable system/\(label) 2>/dev/null || true",
                "sudo launchctl bootstrap system/\(url ?? "") 2>/dev/null || true"
            ]
        default:
            return []
        }
    }
}

// MARK: - Snapshot

struct BackgroundItemSnapshot: Sendable {
    let items: [BackgroundItem]
    let rawDump: String
    let scannedAt: Date
}
