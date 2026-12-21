---
title: "Architecture Spine — Epic 1 (UX parity: List/Kanban, keyboard-first)"
epic: 1
altitude: epic
status: final
updated: 2026-12-21
---

# Epic 1 spine

## Paradigm
Noctalia plugin (Luau UI + Python helper). Three units, unchanged boundaries:
service (sync/publish) → panel (render/interact) → widget (bar count); Python helper for network.
Epic 1 adds **no new unit** — view state moves from panel memory into one plugin-local file.

## Invariants

- AD-1 **State ownership**: `tasks`, `dav`, `status`/`statusKind` stay published by service.luau only; panel reads via `noctalia.state.watch`. Panel never writes tasks/dav state. [ADOPTED — existing reality]
- AD-2 **View-state ownership + schema**: one JSON file in `noctalia.pluginDataDir()` (next to `cache.json`, e.g. `view-state.json`), written only by the panel's view-state module (single owner), shape:
  `{ "version": 1, "viewMode": "list" | "board", "order": [href, ...] }`.
  On read: unknown/temp hrefs are dropped; missing hrefs appended at end in current-render order. Written on every change of viewMode or order. Selection is **not** persisted (memory only). [ADOPTED — Epic 1 Story 1.5]
- AD-3 **Board lanes derived at render**: READY = open and status != IN-PROCESS; IN_PROGRESS = STATUS:IN-PROCESS (open); DONE = completed/cancelled. Lanes are computed from the task's `status` field (carried through fetch_tasks.py) at render time — done tasks appear in DONE. Never written to CalDAV as derived truth. [ADOPTED — Epic 1 Story 1.3, amended 2026-12-21 by user request]
- AD-4 **Order mutation path**: list order changes only via one function (`setOrder()`); drag and keyboard (Ctrl+Up/Down once implemented) both call it. It persists to view-state.json (AD-2) and never writes iCalendar. Order is re-applied on every render / tasks watch — no one-shot application at open. [ADOPTED]
- AD-5 **Selection model + keyboard contract**: selection is a single task href, held in panel memory only, identical semantics in both views (flat list of visible cards; board column order is fixed Overdue→Today→This week→Later→No date). Keys: Up/Down(j/k) move selection, Enter toggles done, `e` edits, `d` deletes (→ done row + undo), `c` clears done, `v` toggles view, `g` returns focus to composer. **Esc is NOT in the contract** — the platform always captures it as panel-dismiss; do not attempt to bind it. Keyboard requires a manifest `capture_keys` addition and a global `onKey` handler (plugin_api 26 ✓); plain printable keys never reach `onKey` while a ui.input is focused, so composer focus relies on explicit focus management via `g`. [ADOPTED]
- AD-6 **Theme tokens only**: no hardcoded colors/fonts; both views use existing ui primitives' token coloring. [ADOPTED — existing reality]
- AD-7 **Sync cadence unchanged**: keyboard navigation never triggers a sync beyond the existing refreshRequest path; done-row timer stays second-ticked in panel only (memory). [ADOPTED — existing reality]

## Deferred (won't decide here)
Subtasks, priorities, reminders/notifications, pinned board, settings window, calendar picker, recurring-task handling (README already defers these); per-story detail belongs in stories.

## Assumptions [ASSUMPTION]
- Done rows keep their 30s timer in panel memory; only viewMode + order persist.
- Board cards are completable via the same `completeTask()` path as list rows (no new mutation path).
