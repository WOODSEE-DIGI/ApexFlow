import Foundation
import AppKit

// MARK: - Background Item Manager
/// Safe management layer for background items. Never executes destructive
/// commands without an explicit reviewed plan; always makes a timestamped
/// backup first and generates an undo script.
@MainActor
final class BackgroundItemManager {
    static let shared = BackgroundItemManager()

    private let fileManager = FileManager.default

    private init() {}

    // MARK: - Plan

    struct ApplyPlan {
        let items: [BackgroundItem]
        let userCommands: [String]
        let systemCommands: [String]
        let manualItems: [BackgroundItem]
        var requiresAdmin: Bool { !systemCommands.isEmpty }
        var commandCount: Int { userCommands.count + systemCommands.count }
    }

    func plan(for items: [BackgroundItem]) -> ApplyPlan {
        var user: [String] = []
        var system: [String] = []
        var manual: [BackgroundItem] = []

        for item in items {
            guard item.isEnabled else { continue }
            guard item.isLaunchJob else {
                manual.append(item)
                continue
            }
            switch item.launchDomain {
            case "user": user.append(contentsOf: item.disableCommands)
            case "system": system.append(contentsOf: item.disableCommands)
            default: manual.append(item)
            }
        }

        return ApplyPlan(
            items: items,
            userCommands: user,
            systemCommands: system,
            manualItems: manual
        )
    }

    // MARK: - Backup

    struct BackupRecord: Codable {
        let createdAt: Date
        let rawDump: String
        let decisions: [String: BackgroundItemDecision]
        let items: [BackupItem]
        let commands: [String]

        struct BackupItem: Codable {
            let id: String
            let name: String
            let identifier: String
            let url: String?
            let enabled: Bool
            let launchDomain: String
            let launchLabel: String
            let restoreCommands: [String]
        }
    }

    /// Always called before any change. Writes a timestamped snapshot so the
    /// user can undo or inspect exactly what was present beforehand.
    @discardableResult
    func makeBackup(data: BackgroundItemData, plan: ApplyPlan) -> URL? {
        let stamp = Self.timestamp()
        let record = BackupRecord(
            createdAt: Date(),
            rawDump: data.rawDump,
            decisions: data.decisions,
            items: plan.items.map { item in
                BackupRecord.BackupItem(
                    id: item.id,
                    name: item.name,
                    identifier: item.identifier,
                    url: item.url,
                    enabled: item.isEnabled,
                    launchDomain: item.launchDomain,
                    launchLabel: item.launchLabel,
                    restoreCommands: item.enableCommands
                )
            },
            commands: plan.userCommands + plan.systemCommands
        )
        guard let json = try? JSONEncoder().encode(record) else { return nil }
        let url = Self.backupDirectory.appendingPathComponent("btm-backup-\(stamp).json")
        try? fileManager.createDirectory(at: Self.backupDirectory, withIntermediateDirectories: true)
        try? json.write(to: url, options: .atomic)
        return url
    }

    var latestBackupURL: URL? {
        guard let files = try? fileManager.contentsOfDirectory(at: Self.backupDirectory, includingPropertiesForKeys: [.creationDateKey]),
              !files.isEmpty else { return nil }
        return files
            .filter { $0.lastPathComponent.hasPrefix("btm-backup-") && $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            .first
    }

    // MARK: - Apply

    struct ApplyResult {
        let backupURL: URL?
        let scriptURL: URL?
        let executedCount: Int
        let failedCommands: [String]
        let manualCount: Int
    }

    /// Applies the reviewed plan. User-domain commands run directly; anything
    /// needing admin is written to a script the user can inspect and run.
    func apply(plan: ApplyPlan, data: BackgroundItemData) -> ApplyResult {
        let backup = makeBackup(data: data, plan: plan)

        var failures: [String] = []
        var executed = 0
        for command in plan.userCommands {
            let result = Self.runShell(command)
            if result.exitCode == 0 { executed += 1 }
            else { failures.append("\(command) → \(result.output)") }
        }

        var scriptLines: [String] = [
            "#!/bin/bash",
            "# Apex Flow — background item changes",
            "# Generated \(Self.timestamp()). Review before running.",
            "set -u",
            ""
        ]
        scriptLines.append(contentsOf: plan.systemCommands)
        if !plan.manualItems.isEmpty {
            scriptLines.append("")
            scriptLines.append("# Manage these in System Settings → General → Login Items:")
            for item in plan.manualItems {
                scriptLines.append("# \(item.name) — \(item.identifier)")
            }
        }
        scriptLines.append("")
        scriptLines.append("echo \"Done. Verify with: sfltool dumpbtm\"")

        let scriptURL = Self.backupDirectory.appendingPathComponent("apply-\(Self.timestamp()).sh")
        let script = scriptLines.joined(separator: "\n")
        try? fileManager.createDirectory(at: Self.backupDirectory, withIntermediateDirectories: true)
        try? script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try? fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let result = ApplyResult(
            backupURL: backup,
            scriptURL: scriptURL,
            executedCount: executed,
            failedCommands: failures,
            manualCount: plan.manualItems.count
        )
        data.writeCompanionStatus()
        return result
    }

    // MARK: - Undo

    /// Restores the most recent backup. Re-enables user-domain jobs directly
    /// and writes an undo script for anything that needed admin.
    func undo() -> ApplyResult? {
        guard let url = latestBackupURL,
              let data = try? Data(contentsOf: url),
              let record = try? JSONDecoder().decode(BackupRecord.self, from: data) else { return nil }

        var failures: [String] = []
        var executed = 0
        var undoCommands: [String] = ["#!/bin/bash", "# Apex Flow — undo background item changes", "set -u", ""]

        for item in record.items where !item.enabled {
            for command in item.restoreCommands {
                if item.launchDomain == "user" {
                    let result = Self.runShell(command)
                    if result.exitCode == 0 { executed += 1 }
                    else { failures.append("\(command) → \(result.output)") }
                } else {
                    undoCommands.append(command)
                }
            }
        }

        undoCommands.append("")
        undoCommands.append("echo \"Restore complete. Verify with: sfltool dumpbtm\"")
        let scriptURL = Self.backupDirectory.appendingPathComponent("undo-\(Self.timestamp()).sh")
        let script = undoCommands.joined(separator: "\n")
        try? script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try? fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        return ApplyResult(
            backupURL: url,
            scriptURL: scriptURL,
            executedCount: executed,
            failedCommands: failures,
            manualCount: 0
        )
    }

    // MARK: - Helpers

    private static func runShell(_ command: String) -> (exitCode: Int32, output: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/bash")
        task.arguments = ["-lc", command]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        do { try task.run() } catch { return (-1, error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        let output = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (task.terminationStatus, output.isEmpty ? "ok" : output)
    }

    static var backupDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("WOODSEE-DIGI/ApexFlow/background-item-backups")
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }

    func revealBackups() {
        NSWorkspace.shared.open(Self.backupDirectory)
    }
}
