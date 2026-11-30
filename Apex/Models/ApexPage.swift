import Foundation

// MARK: - Page Kind

enum ApexPageKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case system
    case security
    case hardware
    case ai
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system:    return "System"
        case .security:  return "Security"
        case .hardware:  return "Hardware"
        case .ai:        return "AI"
        case .custom:    return "Favorites"
        }
    }

    var icon: String {
        switch self {
        case .system:    return "gauge"
        case .security:  return "shield.lefthalf.filled"
        case .hardware:  return "cpu"
        case .ai:        return "sparkles"
        case .custom:    return "star"
        }
    }

    /// Panels that belong on this page. Favorites accepts every panel kind.
    var allowedPanels: [ApexPanelKind] {
        switch self {
        case .system:    return [.cpu, .memory, .network, .processes]
        case .security:  return [.networkLeak, .backgroundItems, .malware]
        case .hardware:  return [.connectivity, .diskHealth]
        case .ai:        return [.aiModel]
        case .custom:    return ApexPanelKind.allCases
        }
    }

    /// Default tiles used when a page is first created.
    var defaultTiles: [ApexCanvasTile] {
        func tile(_ kind: ApexPanelKind, _ col: Int, _ row: Int, _ colSpan: Int, _ rowSpan: Int, _ z: Int) -> ApexCanvasTile {
            ApexCanvasTile(kind: kind, col: col, row: row, colSpan: colSpan, rowSpan: rowSpan, z: z)
        }
        switch self {
        case .system:
            return [
                tile(.cpu, 0, 0, 12, 2, 1),
                tile(.memory, 0, 2, 6, 4, 2),
                tile(.network, 6, 2, 6, 4, 3),
                tile(.processes, 0, 6, 12, 3, 4)
            ]
        case .security:
            return [
                tile(.networkLeak, 0, 0, 6, 4, 1),
                tile(.backgroundItems, 6, 0, 6, 4, 2),
                tile(.malware, 0, 4, 12, 3, 3)
            ]
        case .hardware:
            return [
                tile(.connectivity, 0, 0, 12, 4, 1),
                tile(.diskHealth, 0, 4, 12, 3, 2)
            ]
        case .ai:
            return [tile(.aiModel, 0, 0, 12, 4, 1)]
        case .custom:
            return []
        }
    }
}

// MARK: - Page

struct ApexPage: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var kind: ApexPageKind
    var name: String
    var tiles: [ApexCanvasTile] = []
}

// MARK: - Saved Layout
/// A saved arrangement bound to one page. Loading it restores only that page;
/// it can never overwrite a different page.
struct SavedLayout: Codable, Hashable, Sendable {
    var name: String
    var pageKind: ApexPageKind
    var tiles: [ApexCanvasTile]
}
