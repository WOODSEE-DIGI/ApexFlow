# Background Items / Login Items Panel

Brief carried over from the 2026-11-28 manual session. This file is the source of truth for the Apex Flow panel implementation.

## Manual workflow we productised

```bash
sfltool dumpbtm                      # full BTM inventory (no elevation needed)
# → timestamped backup
# → filter Apple entries
# → parse plists for purpose / schedule
# → Keep / Remove decisions
# → launchctl bootout / disable at user + system domains
# → verification: sfltool dumpbtm again
```

Files produced on 2026-11-28 (in `~/Documents/OBS/`):
- `login_items_inventory.md` / `.csv` — 411 rows including embedded items, auto-category, created, last use, file access
- `login_items_third_party.csv` / `.md`, `login_items_third_party_explained.csv`
- `login_items_decisions.csv` — Keep/Remove checkboxes
- `btm_backup_*.txt` — raw `sfltool dumpbtm` backups

Note: **Last Use was reset by the reboot**; file-access date was used as a proxy.

## Gotchas discovered

- `Boot-out failed: 3` is harmless.
- QuickLook / Spotlight plug-ins and legacy login-item apps are **not** launchctl jobs — they must be managed in System Settings → General → Login Items. The panel flags these as manual.
- Broken Directory Services can make System Settings hang (fixed on 2026-11-28 by reboot after a macOS update).
- `launchctl disable system/...` and `bootout system/...` require admin; those commands go to a reviewable script, never auto-executed.

## Panel spec (implemented)

- Sources brought together: BTM records (`sfltool dumpbtm`), on-disk launchd plists (user + system, registered ones deduped by label), user crontab jobs, and login/logout hooks. A Source column and filter separate them.
- Inventory table: item, developer, type, category, source, domain, enabled state, Keep and Remove checkboxes.
- Third-party-only filter, enabled-only filter, text search.
- Detail pane: auto-generated purpose, plist-derived schedule, raw BTM record, health warnings.
- Health warnings: duplicates, stale executables, KeepAlive/legacy respawns, curated Apple items, already-disallowed items.
- Dry run by default: the Apply button only opens a review sheet showing every command.
- Automatic timestamped backup (raw dump + decisions + commands) before any change.
- One-click undo re-enables user-domain jobs and writes an admin undo script.
- Menu-bar companion data: `~/Library/Application Support/WOODSEE-DIGI/ApexFlow/background-items-status.json` with total/enabled/thirdParty/markedRemove/newItems/lastScan.
- 15-minute background rescan in `SystemMonitor` keeps companion counts fresh.

## Machine state as of 2026-11-28

- 346 top-level BTM records in the current dump (411 including embedded items).
- Already removed: `omlx` ×2, Hermes.
- Already disabled at user and system domains (with BTM backups): Codex, ATTO, Sony AXS, AJA, Kensington, Tangent, Wacom, Adobe, MotionVFX, Meld, Prosoft.
- Kept: PostgreSQL `resolvedb` (DaVinci Resolve database), Render.
- 45 other enabled items remain marked remove/review in `login_items_decisions.csv` and were **not** applied. Conflicts to respect: iStatistica Core Helper and Ecamm background tasks were marked remove even though the user still uses those apps.
- iStat / iStatistica are being replaced by Apex Flow; do not mark them remove without asking.

## Implementation files

- `Apex/Models/BackgroundItem.swift` — model, derived state, commands
- `Apex/Services/BackgroundItemsCollector.swift` — `sfltool dumpbtm` parser + plist enrichment
- `Apex/Models/BackgroundItemData.swift` — observable store, decisions, companion status
- `Apex/Services/BackgroundItemManager.swift` — dry-run plan, backup, apply, undo
- `Apex/Views/BackgroundItemsView.swift` — panel UI
