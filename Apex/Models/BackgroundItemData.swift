import Foundation
import Observation

// MARK: - Background Item Data
/// Observable store for the Background Items panel. Holds the latest BTM
/// inventory, user Keep/Remove decisions, filters, and companion status.
@Observable
@MainActor
final class BackgroundItemData {
    static let shared = BackgroundItemData()

    private let collector = BackgroundItemsCollector()
    private let decisionsKey = "apex.backgroundItems.decisions.v1"
    private let seenKey = "apex.backgroundItems.seen.v1"

    private(set) var items: [BackgroundItem] = []
    private(set) var rawDump: String = ""
    private(set) var lastScanDate: Date?
    private(set) var isScanning = false
    private(set) var errorMessage: String?

    var thirdPartyOnly = true
    var searchText = ""
    var showEnabledOnly = false
    var sourceFilter: BackgroundItemSource? = nil
    private(set) var decisions: [String: BackgroundItemDecision] = [:]

    /// Number of newly-detected items since the last acknowledged scan.
    private(set) var newItemCount = 0
    private var knownUUIDs: Set<String> = []

    private init() {
        loadDecisions()
        if let data = UserDefaults.standard.data(forKey: seenKey),
           let decoded = try? JSONDecoder().decode(Set<String>.self, from: data) {
            knownUUIDs = decoded
        }
    }

    // MARK: - Scanning

    func scan() async {
        guard !isScanning else { return }
        isScanning = true
        errorMessage = nil
        let snapshot = await collector.collect()
        items = snapshot.items
        rawDump = snapshot.rawDump
        lastScanDate = snapshot.scannedAt
        isScanning = false

        let current = Set(items.map(\.id))
        if !knownUUIDs.isEmpty {
            newItemCount = current.subtracting(knownUUIDs).count
        }
        knownUUIDs = current
        saveSeen()
        writeCompanionStatus()
    }

    func acknowledgeNewItems() {
        newItemCount = 0
        writeCompanionStatus()
    }

    // MARK: - Decisions

    func decision(for item: BackgroundItem) -> BackgroundItemDecision {
        decisions[item.id] ?? .undecided
    }

    func setDecision(_ decision: BackgroundItemDecision, for item: BackgroundItem) {
        decisions[item.id] = decision
        saveDecisions()
        writeCompanionStatus()
    }

    func clearDecisions() {
        decisions.removeAll()
        saveDecisions()
        writeCompanionStatus()
    }

    var itemsMarkedRemove: [BackgroundItem] {
        items.filter { decision(for: $0) == .remove }
    }

    // MARK: - Counts

    var totalCount: Int { items.count }
    var enabledCount: Int { items.filter(\.isEnabled).count }
    var thirdPartyCount: Int { items.filter { !$0.isApple }.count }
    var removeCount: Int { itemsMarkedRemove.count }

    var duplicateGroups: [String: Int] {
        var counts: [String: Int] = [:]
        for item in items where !item.identifier.isEmpty {
            counts[item.identifier, default: 0] += 1
        }
        return counts.filter { $0.value > 1 }
    }

    var staleExecutableCount: Int {
        items.filter { item in
            guard let path = item.executablePath, !path.isEmpty, path != "(null)" else { return false }
            return !FileManager.default.fileExists(atPath: path)
        }.count
    }

    var keepAliveCount: Int {
        items.filter { $0.flags.contains("legacy") && $0.isEnabled }.count
    }

    // MARK: - Companion status
    /// Writes a small JSON status file so a menu-bar companion can display
    /// counts and new-item alerts without launching the main app.
    func writeCompanionStatus() {
        let payload: [String: Any] = [
            "total": totalCount,
            "enabled": enabledCount,
            "thirdParty": thirdPartyCount,
            "markedRemove": removeCount,
            "newItems": newItemCount,
            "lastScan": lastScanDate?.timeIntervalSince1970 ?? 0
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: .prettyPrinted) else { return }
        let url = Self.companionURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    static var companionURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport
            .appendingPathComponent("WOODSEE-DIGI/ApexFlow")
            .appendingPathComponent("background-items-status.json")
    }

    // MARK: - Persistence

    private func loadDecisions() {
        guard let data = UserDefaults.standard.data(forKey: decisionsKey),
              let decoded = try? JSONDecoder().decode([String: BackgroundItemDecision].self, from: data)
        else { return }
        decisions = decoded
    }

    private func saveDecisions() {
        guard let data = try? JSONEncoder().encode(decisions) else { return }
        UserDefaults.standard.set(data, forKey: decisionsKey)
    }

    private func saveSeen() {
        guard let data = try? JSONEncoder().encode(knownUUIDs) else { return }
        UserDefaults.standard.set(data, forKey: seenKey)
    }
}
