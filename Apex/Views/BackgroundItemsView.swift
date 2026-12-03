import SwiftUI

// MARK: - Background Items View
/// Panel that inventories, explains and safely manages macOS background/login
/// items from the Background Task Manager database.
struct BackgroundItemsView: View {
    @Bindable var data = BackgroundItemData.shared
    @Environment(ThemeStore.self) private var theme

    @State private var selectedID: String?
    @State private var showingPlan = false
    @State private var applyResult: BackgroundItemManager.ApplyResult?

    private var filtered: [BackgroundItem] {
        var result = data.items
        if data.thirdPartyOnly { result = result.filter { !$0.isApple } }
        if data.showEnabledOnly { result = result.filter(\.isEnabled) }
        if let source = data.sourceFilter { result = result.filter { $0.source == source } }
        if !data.searchText.isEmpty {
            let q = data.searchText.lowercased()
            result = result.filter {
                $0.name.lowercased().contains(q) ||
                $0.identifier.lowercased().contains(q) ||
                ($0.developerName?.lowercased().contains(q) ?? false) ||
                ($0.purpose.lowercased().contains(q))
            }
        }
        return result
    }

    private var selectedItem: BackgroundItem? {
        data.items.first { $0.id == selectedID }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().background(theme.surface2)
            filterBar
            Divider().background(theme.surface2)
            table
            Divider().background(theme.surface2)
            footer
        }
        .background(theme.base)
        // No automatic scan here: sfltool requests admin rights and prompts
        // macOS on every launch. Only the explicit Scan button calls scan().
        .sheet(isPresented: $showingPlan) { planSheet }
        .alert(
            "Apply Result",
            isPresented: Binding(
                get: { applyResult != nil },
                set: { if !$0 { applyResult = nil } }
            )
        ) {
            Button("OK") { applyResult = nil }
        } message: {
            if let result = applyResult {
                Text("Backup saved: \(result.backupURL?.lastPathComponent ?? "none")\nExecuted \(result.executedCount) user-domain commands.\nManual items needing System Settings: \(result.manualCount).\nScript: \(result.scriptURL?.lastPathComponent ?? "none")")
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("BACKGROUND ITEMS")
                    .font(.system(size: 11, weight: .black, design: .monospaced))
                    .foregroundStyle(theme.text)
                Text("\(data.enabledCount) enabled · \(data.thirdPartyCount) third-party · \(data.removeCount) marked remove")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(theme.subtext1)
            }

            Spacer()

            if data.newItemCount > 0 {
                Button {
                    data.acknowledgeNewItems()
                } label: {
                    Text("\(data.newItemCount) NEW")
                        .font(.system(size: 9, weight: .black, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.orange)
                        .cornerRadius(4)
                }
                .buttonStyle(.plain)
                .help("Acknowledge new background items")
            }

            Button {
                Task { await data.scan() }
            } label: {
                Label("Scan", systemImage: "arrow.triangle.2.circlepath")
                    .font(.system(size: 10, design: .monospaced))
            }
            .buttonStyle(.bordered)
            .disabled(data.isScanning)

            Button {
                BackgroundItemManager.shared.revealBackups()
            } label: {
                Image(systemName: "folder")
                    .foregroundStyle(theme.subtext1)
            }
            .buttonStyle(.plain)
            .help("Show backups and scripts")
        }
        .padding(.horizontal, Theme.panelPadding)
        .padding(.vertical, 6)
    }

    // MARK: - Filters

    private var filterBar: some View {
        HStack(spacing: 10) {
            TextField("Search items", text: $data.searchText)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 220)

            Toggle("Third-party only", isOn: $data.thirdPartyOnly)
                .toggleStyle(.checkbox)
                .font(.system(size: 10, design: .monospaced))

            Toggle("Enabled only", isOn: $data.showEnabledOnly)
                .toggleStyle(.checkbox)
                .font(.system(size: 10, design: .monospaced))

            Picker("Source", selection: $data.sourceFilter) {
                Text("All").tag(nil as BackgroundItemSource?)
                ForEach(BackgroundItemSource.allCases, id: \.self) { source in
                    Text(source.rawValue).tag(source as BackgroundItemSource?)
                }
            }
            .pickerStyle(.menu)
            .frame(width: 110)

            Spacer()

            if data.isScanning {
                ProgressView().scaleEffect(0.6)
            } else if let error = data.errorMessage {
                Text(error).font(.system(size: 9, design: .monospaced)).foregroundStyle(.red)
            }
        }
        .padding(.horizontal, Theme.panelPadding)
        .padding(.vertical, 4)
    }

    // MARK: - Table

    private var table: some View {
        ScrollView([.vertical, .horizontal]) {
            LazyVStack(spacing: 0) {
                headerRow

                ForEach(filtered, id: \.id) { item in
                    itemRow(item)
                        .background(selectedID == item.id ? theme.surface1 : Color.clear)
                        .contentShape(Rectangle())
                        .onTapGesture { selectedID = item.id }
                }
            }
            .frame(minWidth: 720)
        }
        .overlay(alignment: .bottom) {
            if let item = selectedItem { detailPane(item) }
        }
    }

    private var headerRow: some View {
        HStack(spacing: 6) {
            Text("ITEM").frame(width: 220, alignment: .leading)
            Text("TYPE").frame(width: 120, alignment: .leading)
            Text("CATEGORY").frame(width: 100, alignment: .leading)
            Text("SOURCE").frame(width: 90, alignment: .leading)
            Text("DOMAIN").frame(width: 60, alignment: .leading)
            Text("STATE").frame(width: 60, alignment: .leading)
            Text("KEEP").frame(width: 40, alignment: .center)
            Text("REMOVE").frame(width: 50, alignment: .center)
            Spacer()
        }
        .font(.system(size: 9, weight: .black, design: .monospaced))
        .foregroundStyle(theme.subtext1)
        .padding(.horizontal, Theme.panelPadding)
        .padding(.vertical, 4)
        .background(theme.surface0.opacity(0.7))
    }

    private func itemRow(_ item: BackgroundItem) -> some View {
        let decision = data.decision(for: item)
        return HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text(item.name.isEmpty ? item.identifier : item.name)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(theme.text)
                    .lineLimit(1)
                Text(item.developerName ?? "Unknown developer")
                    .font(.system(size: 8, design: .monospaced))
                    .foregroundStyle(theme.subtext1)
                    .lineLimit(1)
            }
            .frame(width: 220, alignment: .leading)

            Text(item.type)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(theme.subtext0)
                .lineLimit(1)
                .frame(width: 120, alignment: .leading)

            Text(item.category)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(theme.panelAccent(for: .processes))
                .frame(width: 100, alignment: .leading)

            Text(item.source.rawValue)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(theme.panelAccent(for: .networkLeak))
                .frame(width: 90, alignment: .leading)

            Text(item.launchDomain)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(theme.subtext1)
                .frame(width: 60, alignment: .leading)

            Text(item.isEnabled ? "ON" : "off")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(item.isEnabled ? .green : theme.subtext1)
                .frame(width: 60, alignment: .leading)

            Checkbox(checked: decision == .keep) {
                data.setDecision(decision == .keep ? .undecided : .keep, for: item)
            }
            .frame(width: 40)

            Checkbox(checked: decision == .remove) {
                data.setDecision(decision == .remove ? .undecided : .remove, for: item)
            }
            .frame(width: 50)

            Spacer()
        }
        .padding(.horizontal, Theme.panelPadding)
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture { selectedID = item.id }
    }

    // MARK: - Detail pane

    private func detailPane(_ item: BackgroundItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("DETAIL: \(item.name.isEmpty ? item.identifier : item.name)")
                    .font(.system(size: 10, weight: .black, design: .monospaced))
                    .foregroundStyle(theme.text)
                Spacer()
                Button { selectedID = nil } label: {
                    Image(systemName: "xmark").font(.system(size: 9))
                }
                .buttonStyle(.plain)
            }

            Text(item.purpose)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(theme.subtext0)

            if let plist = item.plistSummary {
                Text("Plist: \(plist)")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(theme.subtext0)
            }

            if let url = item.url {
                Text("File: \(url)")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(theme.subtext1)
                    .lineLimit(2)
            }

            ForEach(item.healthWarnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.orange)
            }

            ScrollView(.vertical) {
                Text(item.rawBlock)
                    .font(.system(size: 8, design: .monospaced))
                    .foregroundStyle(theme.subtext1)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 100)
        }
        .padding(10)
        .background(theme.base.opacity(0.96))
        .overlay(Rectangle().stroke(theme.surface2, lineWidth: 1))
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 10) {
            if data.duplicateGroups.count > 0 {
                Label("\(data.duplicateGroups.count) duplicates", systemImage: "doc.on.doc")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.orange)
            }
            if data.staleExecutableCount > 0 {
                Label("\(data.staleExecutableCount) stale executables", systemImage: "exclamationmark.triangle")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.orange)
            }
            if data.keepAliveCount > 0 {
                Label("\(data.keepAliveCount) legacy jobs", systemImage: "repeat")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.orange)
            }

            Spacer()

            Button("Clear Decisions") { data.clearDecisions() }
                .font(.system(size: 9, design: .monospaced))
                .disabled(data.decisions.isEmpty)

            Button {
                guard !data.itemsMarkedRemove.isEmpty else { return }
                BackgroundUndo.performUndo(data: data)
            } label: {
                Label("Undo Last", systemImage: "arrow.uturn.backward")
                    .font(.system(size: 9, design: .monospaced))
            }
            .buttonStyle(.bordered)
            .disabled(BackgroundItemManager.shared.latestBackupURL == nil)

            Button {
                showingPlan = true
            } label: {
                Label("Apply \(data.removeCount) (Dry Run)", systemImage: "checkmark.shield")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .disabled(data.removeCount == 0)
        }
        .padding(.horizontal, Theme.panelPadding)
        .padding(.vertical, 6)
    }

    // MARK: - Dry-run sheet

    private var planSheet: some View {
        let plan = BackgroundItemManager.shared.plan(for: data.itemsMarkedRemove)
        return VStack(alignment: .leading, spacing: 10) {
            Text("Review changes (dry run)")
                .font(.system(size: 14, weight: .bold))

            Text("\(plan.items.count) item(s) marked remove. A timestamped backup will be created before anything runs. User-domain commands run directly; anything requiring admin is written to a script for you to review and run.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(plan.userCommands + plan.systemCommands, id: \.self) { command in
                        Text(command)
                            .font(.system(size: 9, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    ForEach(plan.manualItems, id: \.id) { item in
                        Text("# MANUAL: \(item.name) — \(item.identifier)")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(.orange)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 200)

            HStack {
                Button("Cancel") { showingPlan = false }
                Spacer()
                Button("Create Backup & Apply") {
                    applyResult = BackgroundItemManager.shared.apply(plan: plan, data: data)
                    showingPlan = false
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}

// MARK: - Undo helper

private enum BackgroundUndo {
    @MainActor
    static func performUndo(data: BackgroundItemData) {
        // Undo is handled by BackgroundItemManager; this wrapper keeps the
        // view simple and makes the action explicit.
        _ = BackgroundItemManager.shared.undo()
    }
}

// MARK: - Checkbox

private struct Checkbox: View {
    let checked: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .foregroundStyle(checked ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.plain)
    }
}
