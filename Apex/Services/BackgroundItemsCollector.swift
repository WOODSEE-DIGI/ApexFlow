import Foundation

// MARK: - Background Items Collector
/// Reads the macOS Background Task Manager database with `sfltool dumpbtm`
/// and enriches each record with plist-derived schedule information.
actor BackgroundItemsCollector {
    static let shared = BackgroundItemsCollector()

    init() {}

    func collect() async -> BackgroundItemSnapshot {
        let dump = await runDump()
        var items = parse(dump).map { enrich($0) }

        // Bring in on-disk launchd plists and cron jobs that BTM does not
        // report. Skip plists already represented by a BTM record.
        let knownLabels = Set(items.map(\.launchLabel))
        let filesystem = await collectLaunchdFiles().filter { !knownLabels.contains($0.launchLabel) }
        items.append(contentsOf: filesystem)
        items.append(contentsOf: await collectCronJobs())
        items.append(contentsOf: await collectLoginHooks())

        return BackgroundItemSnapshot(items: items, rawDump: dump, scannedAt: Date())
    }

    // MARK: - Running sfltool

    private func runDump() async -> String {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/sfltool")
        task.arguments = ["dumpbtm"]

        let stdout = Pipe()
        let stderr = Pipe()
        task.standardOutput = stdout
        task.standardError = stderr

        do {
            try task.run()
        } catch {
            return ""
        }

        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    // MARK: - Parsing

    private struct RawItem {
        var fields: [String: String] = [:]
        var embedded: [String] = []
        var raw: String = ""
    }

    private func parse(_ dump: String) -> [BackgroundItem] {
        let lines = dump.components(separatedBy: .newlines)
        var blocks: [RawItem] = []
        var current: RawItem?
        var collectingEmbedded = false

        func flush() {
            if var item = current {
                item.raw = item.raw.trimmingCharacters(in: .whitespacesAndNewlines)
                blocks.append(item)
            }
            current = nil
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }

            // New item:  #12:
            if trimmed.hasPrefix("#"), trimmed.hasSuffix(":"),
               trimmed.dropFirst().dropLast().trimmingCharacters(in: .whitespaces).allSatisfy(\.isNumber) {
                flush()
                current = RawItem()
                collectingEmbedded = false
                current?.raw = line
                continue
            }

            guard var item = current else { continue }
            item.raw += "\n" + line

            if collectingEmbedded {
                if trimmed.hasPrefix("#"), let colon = trimmed.firstIndex(of: ":") {
                    let value = String(trimmed[trimmed.index(after: colon)...])
                        .trimmingCharacters(in: .whitespaces)
                    if !value.isEmpty { item.embedded.append(value) }
                    current = item
                    continue
                } else if trimmed.contains(":") {
                    collectingEmbedded = false
                }
            }

            guard let colon = findKeyColon(trimmed) else {
                current = item
                continue
            }
            let key = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            item.fields[key] = value

            if key == "Embedded Item Identifiers" {
                collectingEmbedded = true
            }
            current = item
        }
        flush()

        return blocks.compactMap { raw -> BackgroundItem? in
            let f = raw.fields
            let uuid = f["UUID"] ?? ""
            let name = clean(f["Name"] ?? "")
            let identifier = clean(f["Identifier"] ?? "")
            if uuid.isEmpty && name.isEmpty && identifier.isEmpty { return nil }

            let disposition = parseBracketList(f["Disposition"] ?? "")
            let flags = parseBracketList(f["Flags"] ?? "")
            let bundleIDs = parseBracketList(f["Assoc. Bundle IDs"] ?? "")

            return BackgroundItem(
                uuid: uuid,
                name: name,
                developerName: optionalClean(f["Developer Name"]),
                teamIdentifier: optionalClean(f["Team Identifier"]),
                type: clean(f["Type"] ?? ""),
                flags: flags,
                disposition: disposition,
                identifier: identifier,
                url: optionalClean(f["URL"]),
                executablePath: optionalClean(f["Executable Path"]),
                generation: Int(f["Generation"] ?? "") ?? 0,
                lastUse: optionalClean(f["Last Use"]),
                bundleIDs: bundleIDs,
                parentIdentifier: optionalClean(f["Parent Identifier"]),
                embeddedItemIdentifiers: raw.embedded,
                rawBlock: raw.raw
            )
        }
    }

    /// Finds the colon that separates a `Key: Value` line, while allowing
    /// spaces in the key (e.g. "Developer Name", "Assoc. Bundle IDs").
    private func findKeyColon(_ line: String) -> String.Index? {
        var lastSpaceBeforeColon: String.Index?
        var i = line.startIndex
        while i < line.endIndex {
            let ch = line[i]
            if ch == ":" { return lastSpaceBeforeColon ?? i }
            if ch == " " { lastSpaceBeforeColon = i }
            i = line.index(after: i)
        }
        return nil
    }

    private func parseBracketList(_ text: String) -> [String] {
        var cleaned = text.trimmingCharacters(in: .whitespaces)
        if cleaned.hasPrefix("[") { cleaned.removeFirst() }
        if cleaned.hasSuffix("]") { cleaned.removeLast() }
        if cleaned.trimmingCharacters(in: .whitespaces).isEmpty { return [] }
        return cleaned
            .components(separatedBy: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0 != "  " }
    }

    private func clean(_ value: String) -> String {
        let v = value.trimmingCharacters(in: .whitespaces)
        return (v == "(null)" || v.isEmpty) ? "" : v
    }

    private func optionalClean(_ value: String?) -> String? {
        guard let value else { return nil }
        let v = clean(value)
        return v.isEmpty ? nil : v
    }

    // MARK: - On-disk launchd plists

    private func collectLaunchdFiles() async -> [BackgroundItem] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let directories = [
            ("/Library/LaunchDaemons", "system"),
            ("/Library/LaunchAgents", "user"),
            ("\(home)/Library/LaunchAgents", "user"),
            ("/System/Library/LaunchDaemons", "system"),
            ("/System/Library/LaunchAgents", "system")
        ]

        var results: [BackgroundItem] = []
        for (dir, scope) in directories {
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for name in names where name.hasSuffix(".plist") {
                let path = "\(dir)/\(name)"
                guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                      let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
                else { continue }

                let label = plist["Label"] as? String ?? name.replacingOccurrences(of: ".plist", with: "")
                let disabled = (plist["Disabled"] as? Bool ?? false)
                let program = (plist["Program"] as? String)
                    ?? (plist["ProgramArguments"] as? [String])?.first
                    ?? ""

                var schedule: [String] = []
                if let interval = plist["StartInterval"] as? Int {
                    schedule.append(interval >= 3600 ? "Every \(interval / 3600)h" : "Every \(interval)s")
                }
                if plist["StartCalendarInterval"] != nil { schedule.append("Calendar schedule") }
                if plist["RunAtLoad"] as? Bool == true { schedule.append("Runs at load") }
                if plist["KeepAlive"] as? Bool == true { schedule.append("KeepAlive") }

                let raw = "Label: \(label)\nProgram: \(program)\nPath: \(path)\nSchedule: \(schedule.joined(separator: ", "))"
                let item = BackgroundItem(
                    uuid: "plist-\(path)",
                    name: label,
                    developerName: scope == "system" ? "Apple" : nil,
                    teamIdentifier: nil,
                    type: scope == "system" ? "system launchd plist" : "launchd plist",
                    flags: scope == "system" ? ["curated"] : [],
                    disposition: disabled ? ["disabled", "allowed"] : ["enabled", "allowed"],
                    identifier: label,
                    url: path,
                    executablePath: program.isEmpty ? nil : program,
                    generation: 0,
                    lastUse: nil,
                    bundleIDs: [],
                    parentIdentifier: nil,
                    embeddedItemIdentifiers: [],
                    rawBlock: raw,
                    source: .launchdFile,
                    plistSummary: schedule.isEmpty ? nil : schedule.joined(separator: ". ")
                )
                results.append(item)
            }
        }
        return results
    }

    // MARK: - Cron jobs

    private func collectCronJobs() async -> [BackgroundItem] {
        let output = await run(executable: "/usr/bin/crontab", arguments: ["-l"])
        guard !output.isEmpty else { return [] }

        var results: [BackgroundItem] = []
        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), !trimmed.contains("=") else { continue }
            let parts = trimmed.components(separatedBy: .whitespaces)
            guard parts.count >= 6 else { continue }
            let schedule = parts.prefix(5).joined(separator: " ")
            let command = parts.dropFirst(5).joined(separator: " ")
            let name = command.components(separatedBy: " ").first ?? "cron job"
            results.append(BackgroundItem(
                uuid: "cron-\(trimmed.hashValue)",
                name: name,
                developerName: "User crontab",
                teamIdentifier: nil,
                type: "cron job",
                flags: [],
                disposition: ["enabled"],
                identifier: "cron: \(schedule)",
                url: "crontab -l",
                executablePath: nil,
                generation: 0,
                lastUse: nil,
                bundleIDs: [],
                parentIdentifier: nil,
                embeddedItemIdentifiers: [],
                rawBlock: trimmed,
                source: .cron,
                plistSummary: "Schedule: \(schedule)"
            ))
        }
        return results
    }

    // MARK: - Login hooks

    private func collectLoginHooks() async -> [BackgroundItem] {
        var results: [BackgroundItem] = []
        for key in ["LoginHook", "LogoutHook"] {
            let output = await run(executable: "/usr/bin/defaults", arguments: ["read", "com.apple.loginwindow", key])
            let value = output.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, !value.contains("does not exist") else { continue }
            results.append(BackgroundItem(
                uuid: "hook-\(key)",
                name: key,
                developerName: "System loginwindow",
                teamIdentifier: nil,
                type: "login hook",
                flags: ["legacy"],
                disposition: ["enabled"],
                identifier: key,
                url: value,
                executablePath: value,
                generation: 0,
                lastUse: nil,
                bundleIDs: [],
                parentIdentifier: nil,
                embeddedItemIdentifiers: [],
                rawBlock: "\(key): \(value)",
                source: .loginHook,
                plistSummary: "Runs on \(key == "LoginHook" ? "login" : "logout")."
            ))
        }
        return results
    }

    private func run(executable: String, arguments: [String]) async -> String {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    // MARK: - Plist enrichment

    private func enrich(_ item: BackgroundItem) -> BackgroundItem {
        var copy = item
        guard let path = item.url,
              let url = URL(string: path) else { return copy }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              let data = try? Data(contentsOf: url),
              let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
        else { return copy }

        var parts: [String] = []

        if let program = plist["Program"] as? String {
            parts.append("Runs \(program)")
        } else if let args = plist["ProgramArguments"] as? [String], let first = args.first {
            parts.append("Runs \(first)")
            if args.count > 1 {
                parts.append("Args: \(args.dropFirst().joined(separator: " "))")
            }
        }

        if let interval = plist["StartInterval"] as? Int {
            parts.append(interval >= 3600 ? "Every \(interval / 3600)h" : "Every \(interval)s")
        }
        if let calendar = plist["StartCalendarInterval"] as? [String: Any] {
            parts.append("Scheduled: \(calendar.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
        }
        if let keepAlive = plist["KeepAlive"] as? Bool, keepAlive {
            parts.append("KeepAlive — respawns automatically")
        } else if plist["KeepAlive"] is [String: Any] {
            parts.append("Conditional KeepAlive")
        }
        if let runAtLoad = plist["RunAtLoad"] as? Bool, runAtLoad {
            parts.append("Runs at load")
        }
        if let once = plist["LaunchOnlyOnce"] as? Bool, once {
            parts.append("Runs once only")
        }

        copy.plistSummary = parts.isEmpty ? "Plist found; no schedule keys." : parts.joined(separator: ". ")
        return copy
    }
}
