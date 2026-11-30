import Foundation
import SwiftUI

// MARK: - Canvas Grid

/// The Apex workspace grid: 12 columns × 8 rows with gutters.
/// Tiles occupy whole cell spans and cannot overlap.
enum ApexCanvasGrid {
    static let cols = 12
    static let rows = 14
    static let gap: Double = 8

    static func cellSize(in canvas: CGSize) -> CGSize {
        CGSize(
            width: (Double(canvas.width) - gap * Double(cols + 1)) / Double(cols),
            height: (Double(canvas.height) - gap * Double(rows + 1)) / Double(rows)
        )
    }

    static func frame(col: Int, row: Int, colSpan: Int, rowSpan: Int, in canvas: CGSize) -> CGRect {
        let cell = cellSize(in: canvas)
        let x = gap + Double(col) * (cell.width + gap)
        let y = gap + Double(row) * (cell.height + gap)
        let w = Double(colSpan) * cell.width + Double(colSpan - 1) * gap
        let h = Double(rowSpan) * cell.height + Double(rowSpan - 1) * gap
        return CGRect(x: x, y: y, width: w, height: h)
    }

    static func cell(at point: CGPoint, in canvas: CGSize) -> (col: Int, row: Int) {
        let cell = cellSize(in: canvas)
        // Round to the nearest cell centre instead of flooring, so tiles snap
        // to the closest grid position rather than always favouring the top/left.
        let col = Int(((Double(point.x) - gap) / (cell.width + gap)).rounded())
        let row = Int(((Double(point.y) - gap) / (cell.height + gap)).rounded())
        return (min(max(0, col), cols - 1), min(max(0, row), rows - 1))
    }

    static func spansIntersect(_ a: (col: Int, row: Int, colSpan: Int, rowSpan: Int),
                               _ b: (col: Int, row: Int, colSpan: Int, rowSpan: Int)) -> Bool {
        a.col < b.col + b.colSpan && b.col < a.col + a.colSpan
            && a.row < b.row + b.rowSpan && b.row < a.row + a.rowSpan
    }
}

// MARK: - Canvas Tile

struct ApexCanvasTile: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var kind: ApexPanelKind
    var col: Int
    var row: Int
    var colSpan: Int
    var rowSpan: Int
    var z: Int

    var cellSpan: (col: Int, row: Int, colSpan: Int, rowSpan: Int) { (col, row, colSpan, rowSpan) }

    func frame(in canvas: CGSize) -> CGRect {
        ApexCanvasGrid.frame(col: col, row: row, colSpan: colSpan, rowSpan: rowSpan, in: canvas)
    }

    var minColSpan: Int {
        let width = kind.minWidth
        return width > 500 ? 7 : width > 400 ? 6 : width > 300 ? 5 : 4
    }
    var minRowSpan: Int { 2 }
}

// MARK: - Workspace Layout State

/// Tracks the tiled workspace for Apex Flow: a collection of category pages,
/// each a movable/resizable canvas, plus a Favorites page for pinned panels.
@Observable
@MainActor
final class ApexWorkspaceLayoutState {
    static let shared = ApexWorkspaceLayoutState()

    private(set) var pages: [ApexPage] = []
    var activePageID: UUID = UUID()
    var isLocked = false
    private(set) var savedLayoutNames: [String] = []
    private(set) var currentLayoutName: String? = nil
    private(set) var highlightedKinds: Set<ApexPanelKind> = []

    private let defaultsKey = "apex.workspace.layout.v2"
    private let pagesKey = "apex.workspace.pages.v1"
    private let legacySavedLayoutsKey = "apex.workspace.savedLayouts.v1"
    private let savedLayoutsKey = "apex.workspace.savedLayouts.v2"
    private let pageScopeMigrationKey = "apex.workspace.pageScopeMigration.v1"
    private var highlightTimer: Timer?

    /// Tiles of the currently active page. All existing tile operations work
    /// unchanged because this computed property writes back to the page array.
    var tiles: [ApexCanvasTile] {
        get { pages.first { $0.id == activePageID }?.tiles ?? [] }
        set {
            guard let idx = pages.firstIndex(where: { $0.id == activePageID }) else { return }
            pages[idx].tiles = newValue
            savePages()
        }
    }

    var activePage: ApexPage? { pages.first { $0.id == activePageID } }
    var activePageKind: ApexPageKind { activePage?.kind ?? .system }

    init() {
        applyPageScopeMigrationIfNeeded()
        loadSavedLayoutNames()
        migrateOrLoadPages()
    }

    /// One-time migration: reset every page to defaults, keep only the three
    /// WDS layouts, bind them to Favorites, and drop all legacy saved layouts.
    /// This makes saved layouts page-scoped so one page cannot overwrite another.
    private func applyPageScopeMigrationIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: pageScopeMigrationKey) else { return }

        // Saved layouts → only WDS1/2/3, all bound to the Favorites page.
        let keep = ["WDS1", "WDS2", "WDS3"]
        if let legacy = UserDefaults.standard.object(forKey: legacySavedLayoutsKey) as? [String: Data] {
            var migrated: [String: Data] = [:]
            for name in keep {
                guard let data = legacy[name] else { continue }
                let tiles = Self.decodeTilesTolerantly(data)
                guard !tiles.isEmpty else { continue }
                let saved = SavedLayout(name: name, pageKind: .custom, tiles: tiles)
                if let encoded = try? JSONEncoder().encode(saved) { migrated[name] = encoded }
            }
            UserDefaults.standard.set(migrated, forKey: savedLayoutsKey)
        }
        UserDefaults.standard.removeObject(forKey: legacySavedLayoutsKey)

        // Pages → clean defaults. Clear the legacy single-canvas key too so it
        // cannot be re-imported into Favorites on the next launch.
        UserDefaults.standard.removeObject(forKey: pagesKey)
        UserDefaults.standard.removeObject(forKey: defaultsKey)
        UserDefaults.standard.set(true, forKey: pageScopeMigrationKey)
    }

    private static func decodeTilesTolerantly(_ data: Data) -> [ApexCanvasTile] {
        if let decoded = try? JSONDecoder().decode([ApexCanvasTile].self, from: data) { return decoded }
        guard let jsonArray = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return jsonArray.compactMap { dict in
            guard let tileData = try? JSONSerialization.data(withJSONObject: dict),
                  let tile = try? JSONDecoder().decode(ApexCanvasTile.self, from: tileData)
            else { return nil }
            return tile
        }
    }

    // MARK: - Pages

    func page(for kind: ApexPageKind) -> ApexPage? { pages.first { $0.kind == kind } }

    func selectPage(_ kind: ApexPageKind) {
        guard let page = page(for: kind) else { return }
        activePageID = page.id
        currentLayoutName = nil
    }

    /// Shows the page that normally contains a panel, then flashes it.
    func activatePage(containing kind: ApexPanelKind) {
        for page in pages where page.kind.allowedPanels.contains(kind) {
            if page.tiles.contains(where: { $0.kind == kind }) {
                activePageID = page.id
                return
            }
        }
    }

    func resetActivePage() {
        guard let idx = pages.firstIndex(where: { $0.id == activePageID }) else { return }
        let defaultTiles = pages[idx].kind.defaultTiles
        pages[idx].tiles = defaultTiles
        clampTilesToCanvas(CGSize(width: 1200, height: 1000))
        currentLayoutName = nil
        savePages()
    }

    func resetAllPages() {
        pages = ApexPageKind.allCases.map { kind in
            ApexPage(kind: kind, name: kind.title, tiles: kind.defaultTiles)
        }
        if let first = pages.first { activePageID = first.id }
        clampTilesToCanvas(CGSize(width: 1200, height: 1000))
        currentLayoutName = nil
        savePages()
    }

    // MARK: - Favorites

    func isPinned(_ kind: ApexPanelKind) -> Bool {
        page(for: .custom)?.tiles.contains { $0.kind == kind } ?? false
    }

    /// Pins a live duplicate of a panel to the Favorites page, or removes it.
    func togglePin(_ kind: ApexPanelKind) {
        guard let idx = pages.firstIndex(where: { $0.kind == .custom }) else { return }
        if let tileIdx = pages[idx].tiles.firstIndex(where: { $0.kind == kind }) {
            pages[idx].tiles.remove(at: tileIdx)
        } else {
            guard let spot = placementFor(kind, in: pages[idx].tiles) else { return }
            pages[idx].tiles.append(ApexCanvasTile(
                kind: kind,
                col: spot.col, row: spot.row,
                colSpan: spot.colSpan, rowSpan: spot.rowSpan,
                z: (pages[idx].tiles.map(\.z).max() ?? 0) + 1
            ))
        }
        savePages()
    }

    private func placementFor(_ kind: ApexPanelKind, in tiles: [ApexCanvasTile]) -> (col: Int, row: Int, colSpan: Int, rowSpan: Int)? {
        let preferred = kind.preferredSpan
        let colSpan = min(preferred.col, ApexCanvasGrid.cols)
        let rowSpan = min(preferred.row, ApexCanvasGrid.rows)
        for row in 0...(ApexCanvasGrid.rows - rowSpan) {
            for col in 0...(ApexCanvasGrid.cols - colSpan) {
                let candidate = (col, row, colSpan, rowSpan)
                if !tiles.contains(where: { ApexCanvasGrid.spansIntersect($0.cellSpan, candidate) }) { return candidate }
            }
        }
        return nil
    }

    // MARK: - Default layout (compatibility)

    func resetDefaultLayout() {
        resetActivePage()
    }

    // MARK: - Queries

    func tile(id: UUID) -> ApexCanvasTile? {
        tiles.first { $0.id == id }
    }

    func tile(containing kind: ApexPanelKind) -> ApexCanvasTile? {
        tiles.first { $0.kind == kind }
    }

    func isOpen(_ kind: ApexPanelKind) -> Bool {
        tiles.contains { $0.kind == kind }
    }

    // MARK: - Open / close

    func open(_ kind: ApexPanelKind) {
        guard !isOpen(kind) else { return }
        guard let spot = bestPlacement(preferred: kind.preferredSpan, minColSpan: minSpan(kind).col, minRowSpan: minSpan(kind).row) else { return }
        tiles.append(ApexCanvasTile(
            kind: kind,
            col: spot.col, row: spot.row,
            colSpan: spot.colSpan, rowSpan: spot.rowSpan,
            z: nextZ()
        ))
        savePages()
    }

    func close(_ kind: ApexPanelKind) {
        tiles.removeAll { $0.kind == kind }
        savePages()
    }

    func toggle(_ kind: ApexPanelKind) {
        if isOpen(kind) { close(kind) } else { open(kind) }
    }

    // MARK: - Move / resize

    func moveTile(_ id: UUID, toCol col: Int, row: Int) {
        guard let idx = tiles.firstIndex(where: { $0.id == id }) else { return }
        let span = tiles[idx].cellSpan
        let col = min(max(0, col), ApexCanvasGrid.cols - span.colSpan)
        let row = min(max(0, row), ApexCanvasGrid.rows - span.rowSpan)
        tiles[idx].col = col
        tiles[idx].row = row
        savePages()
    }

    func resizeTileSpan(_ id: UUID, colSpan: Int, rowSpan: Int) {
        guard let idx = tiles.firstIndex(where: { $0.id == id }) else { return }
        let tile = tiles[idx]
        let newColSpan = max(tile.minColSpan, min(ApexCanvasGrid.cols - tile.col, colSpan))
        let newRowSpan = max(tile.minRowSpan, min(ApexCanvasGrid.rows - tile.row, rowSpan))
        tiles[idx].colSpan = newColSpan
        tiles[idx].rowSpan = newRowSpan
        savePages()
    }

    func swapTiles(_ idA: UUID, _ idB: UUID) {
        guard let idxA = tiles.firstIndex(where: { $0.id == idA }),
              let idxB = tiles.firstIndex(where: { $0.id == idB }) else { return }
        let a = tiles[idxA]
        let b = tiles[idxB]
        tiles[idxA].col = b.col
        tiles[idxA].row = b.row
        tiles[idxB].col = a.col
        tiles[idxB].row = a.row
        bringTileToFront(idA)
        savePages()
    }

    func bringTileToFront(_ id: UUID) {
        guard let idx = tiles.firstIndex(where: { $0.id == id }) else { return }
        let maxZ = tiles.map(\.z).max() ?? 0
        tiles[idx].z = maxZ + 1
    }

    // MARK: - Highlighting

    func highlightPanel(_ kind: ApexPanelKind, for duration: TimeInterval = 5.0) {
        highlightedKinds.insert(kind)
        highlightTimer?.invalidate()
        highlightTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.highlightedKinds.remove(kind)
            }
        }
    }

    func clearHighlights() {
        highlightedKinds.removeAll()
        highlightTimer?.invalidate()
        highlightTimer = nil
    }

    func clampTilesToCanvas(_ size: CGSize) {
        for idx in tiles.indices {
            tiles[idx].col = min(tiles[idx].col, ApexCanvasGrid.cols - max(tiles[idx].minColSpan, tiles[idx].colSpan))
            tiles[idx].row = min(tiles[idx].row, ApexCanvasGrid.rows - max(tiles[idx].minRowSpan, tiles[idx].rowSpan))
            tiles[idx].colSpan = min(tiles[idx].colSpan, ApexCanvasGrid.cols - tiles[idx].col)
            tiles[idx].rowSpan = min(tiles[idx].rowSpan, ApexCanvasGrid.rows - tiles[idx].row)
            tiles[idx].col = max(0, tiles[idx].col)
            tiles[idx].row = max(0, tiles[idx].row)
        }
    }

    // MARK: - Placement helpers

    private func minSpan(_ kind: ApexPanelKind) -> (col: Int, row: Int) {
        let tile = ApexCanvasTile(kind: kind, col: 0, row: 0, colSpan: 1, rowSpan: 1, z: 0)
        return (tile.minColSpan, tile.minRowSpan)
    }

    private func nextZ() -> Int {
        (tiles.map(\.z).max() ?? 0) + 1
    }

    private func bestPlacement(preferred: (col: Int, row: Int), minColSpan: Int, minRowSpan: Int) -> (col: Int, row: Int, colSpan: Int, rowSpan: Int)? {
        let colSpan = min(preferred.col, ApexCanvasGrid.cols)
        let rowSpan = min(preferred.row, ApexCanvasGrid.rows)
        // Scan top-left for a free spot that fits the preferred span.
        for row in 0...(ApexCanvasGrid.rows - rowSpan) {
            for col in 0...(ApexCanvasGrid.cols - colSpan) {
                let candidate = (col: col, row: row, colSpan: colSpan, rowSpan: rowSpan)
                if !tiles.contains(where: { ApexCanvasGrid.spansIntersect($0.cellSpan, candidate) }) {
                    return candidate
                }
            }
        }
        // Fall back to the smallest span.
        for row in 0...(ApexCanvasGrid.rows - minRowSpan) {
            for col in 0...(ApexCanvasGrid.cols - minColSpan) {
                let candidate = (col: col, row: row, colSpan: minColSpan, rowSpan: minRowSpan)
                if !tiles.contains(where: { ApexCanvasGrid.spansIntersect($0.cellSpan, candidate) }) {
                    return candidate
                }
            }
        }
        return nil
    }

    // MARK: - Saved layouts (page-scoped)

    /// Saved layouts are bound to the active page. Loading one restores only
    /// that page, so a layout can never overwrite a different page.
    func savedLayout(named name: String) -> SavedLayout? {
        guard let data = savedLayoutsDictionary()[name] else { return nil }
        return try? JSONDecoder().decode(SavedLayout.self, from: data)
    }

    func saveCurrentLayout(as name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let saved = SavedLayout(name: trimmed, pageKind: activePageKind, tiles: tiles)
        guard let data = try? JSONEncoder().encode(saved) else { return }
        var layouts = savedLayoutsDictionary()
        layouts[trimmed] = data
        UserDefaults.standard.set(layouts, forKey: savedLayoutsKey)
        loadSavedLayoutNames()
        currentLayoutName = trimmed
    }

    func loadLayout(named name: String) {
        guard let saved = savedLayout(named: name) else { return }
        guard let pageIdx = pages.firstIndex(where: { $0.kind == saved.pageKind }) else { return }

        // Apply only to the page this layout was saved for.
        pages[pageIdx].tiles = saved.tiles
        activePageID = pages[pageIdx].id
        currentLayoutName = name
        clampTilesToCanvas(CGSize(width: 1200, height: 1000))
        savePages()
    }

    func deleteLayout(named name: String) {
        var layouts = savedLayoutsDictionary()
        layouts.removeValue(forKey: name)
        UserDefaults.standard.set(layouts, forKey: savedLayoutsKey)
        loadSavedLayoutNames()
        if currentLayoutName == name {
            currentLayoutName = nil
        }
    }

    private func savedLayoutsDictionary() -> [String: Data] {
        (UserDefaults.standard.object(forKey: savedLayoutsKey) as? [String: Data]) ?? [:]
    }

    private func loadSavedLayoutNames() {
        savedLayoutNames = Array(savedLayoutsDictionary().keys).sorted()
    }

    // MARK: - Persistence

    private func savePages() {
        guard let data = try? JSONEncoder().encode(pages) else { return }
        UserDefaults.standard.set(data, forKey: pagesKey)
    }

    /// Loads pages, or migrates the old single-canvas layout into Favorites.
    private func migrateOrLoadPages() {
        if let data = UserDefaults.standard.data(forKey: pagesKey),
           let decoded = try? JSONDecoder().decode([ApexPage].self, from: data),
           !decoded.isEmpty {
            pages = decoded
            activePageID = decoded.first { $0.kind == .system }?.id ?? decoded[0].id
            return
        }

        var newPages = ApexPageKind.allCases.map { kind -> ApexPage in
            var page = ApexPage(kind: kind, name: kind.title)
            page.tiles = kind.defaultTiles
            return page
        }

        // Preserve an existing customised canvas by moving it to Favorites.
        if let old = UserDefaults.standard.data(forKey: defaultsKey),
           let oldTiles = try? JSONDecoder().decode([ApexCanvasTile].self, from: old),
           !oldTiles.isEmpty,
           let favIdx = newPages.firstIndex(where: { $0.kind == .custom }) {
            newPages[favIdx].tiles = oldTiles
        }

        pages = newPages
        activePageID = newPages[0].id
        savePages()
    }
}
