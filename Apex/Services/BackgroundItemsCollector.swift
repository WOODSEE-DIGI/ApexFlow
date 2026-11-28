import Foundation

// MARK: - Background Items Collector
/// Reads the macOS Background Task Manager database with `sfltool dumpbtm`
/// and enriches each record with plist-derived schedule information.
actor BackgroundItemsCollector {
    static let shared = BackgroundItemsCollector()

    init() {}

    func collect() async -> BackgroundItemSnapshot {
        let dump = await runDump()
        let items = parse(dump).map { enrich($0) }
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
