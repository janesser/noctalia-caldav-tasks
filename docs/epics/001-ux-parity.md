---
title: "UX Parity with omarchy-todo (ToDoma) — List/Kanban, keyboard-first"
epic: 1
status: done
stepsCompleted: [1]
inputDocuments: ["README.md", "caldav-tasks/*.luau", "https://github.com/TheMogli/ToDoma"]
---

# Epic 1 — Match the panel UX of ToDoma (omarchy-todo)

## Context

Current plugin is a single list view with an inline tag editor, quick-date chips and a
done-row timer. The user previously used **TheMogli/ToDoma** and wants this plugin's UX to
feel like it: panel polish plus **List/Kanban views with drag reordering**, in a
**keyboard-first** fashion.

Out of scope (deliberately): subtasks, priorities, reminders/notifications, pinned board,
settings window — recorded as later epics, not this one.

## Scope

In:
- List view polish (panel layout, hover actions, clear-done, done section)
- Kanban/board view toggled from the panel header
- Drag reordering in list view
- Full keyboard control of the panel (no mouse required)

Out: subtasks, priorities, reminders, calendar picker, pinned board.

## Functional requirements

FR1: The panel opens into a **List** or **Board** view; toggle via header button + key (`v`).
FR2: List view keeps the current add/complete/edit/delete flow but gains hover actions and a clear-done control.
FR3: Board view groups open tasks by due bucket — Overdue, Today, This week, Later, No date — as columns; each column shows a count.
FR4: In list view, drag the row body to reorder; order persists (stored in plugin state) and survives panel close/reopen.
FR5: Every action is reachable from the keyboard: Up/Down or j/k move selection, Enter completes/toggles done, e edits, d deletes, c clears done, v toggles view, g jumps back to composer.
FR6: Selection is visible (highlight + focus) and follows the active panel; Escape returns to the composer field.
FR7: Board columns are keyboard-navigable (focus column → focus card → Enter completes).
FR8: Done tasks remain dimmed at the end of list view until their 30s timer expires, with Undo.
FR9: Theme-aware tokens only — no hardcoded colors (already partly true; must be verified in both views).

NFR1: Reordering and view state persist across restarts via plugin state/data dir (not just memory).
NFR2: Keyboard navigation never requires a second round-trip to the CalDAV server beyond the existing sync cadence.
NFR3: Drag and keyboard paths both work on touch-less machines; hover actions are an enhancement, not required.

Additional requirements (architecture/tech):
- Reuse panel.luau + noctalia ui primitives; no new dependencies.
- Reorder state stored in the plugin's data directory alongside tasks cache (JSON), keyed by task href.
- Board lanes are derived from task due dates at render time — no extra server writes.

## Stories

### Story 1.1 — List view polish + clear-done + hover actions
AC: header has clear-done button with count; rows show hover complete/edit/delete glyphs (keyboard unchanged); done rows dimmed with Undo as today; panel still works mouseless.

### Story 1.2 — Keyboard navigation model
AC: arrow/j/k move selection through visible open tasks + done rows; Enter toggles complete; e opens editor; d deletes (undoable via existing done row); g returns focus to composer; Platform Esc dismisses the panel (cannot be captured); `g` returns focus to composer; selection highlight uses theme token; no text field steals keys unintentionally. Requires manifest capture_keys + global onKey (printable keys never reach onKey while a ui.input is focused — use explicit focus management for `g`).

### Story 1.3 — Board view
AC: `v` toggles; columns Overdue/Today/This week/Later/No date with counts; cards clickable/completable; keyboard-focusable column→card navigation; done rows not shown in board (completed tasks stay in list); theme-aware.

### Story 1.4 — Drag reorder in list view
AC: drag row body → insertion line; drop persists order by href; render honors stored order; works without mouse via keyboard? (keyboard reorder is a stretch goal: `Ctrl+Up/Down` move selection instead).

### Story 1.5 — Persistence + polish pass
AC: view mode and list order persisted across close/reopen and restart; visual check in both themes; README screenshots updated.

## Notes for the dev agent
- panel.luau is one ~1000-line file today; splitting into views/components is optional but keep `noctalia.state` contract intact.
- Kanban columns derive from due dates; do not write derived order to the CalDAV server (it would corrupt iCalendar).

## Status (2026-12-21)
All five stories built via bmad-build-auto (oneshot route each):
1.1 list polish + clear-done ✓ · 1.2 keyboard nav ✓ · 1.3 board view ✓ · 1.4 drag reorder ✓ · 1.5 persistence ✓.

Deferred / not verified here:
- Keyboard Enter to complete a row (captured `return` would race the focused composer; deferred — needs a live noctalia check) — epic FR5 partly unmet.
- Delete glyph + real server delete path (no iCalendar mutation exists; Story 1.2 recorded as deferral).
- Board columns at panel width: cards render in lanes but the 420px panel keeps narrow columns; full-width kanban needs a wider panel (deferred).
- README screenshots not refreshed — no live panel available in this session.
- Unverified in live Noctalia: `close` glyph, selection highlight fill, board layout.

## Amendment (2026-12-21): board lanes READY / IN_PROGRESS / DONE
User request after v0.3.0 shipped: the 5 due-date buckets were not useful — columns now follow task STATUS instead (READY / IN_PROGRESS / DONE), matching ToDoma's kanban shape. fetch_tasks.py carries `status` through; board includes done tasks in DONE; card buttons complete/reopen and toggle in-progress via the same updateTask write path (setInProgress/setNotInProgress edit fns, same GET→edit→PUT + If-Match pattern). Spine AD-3 amended accordingly.

## Amendment (2026-12-21): board cards text-only + drag&drop lanes + Enter binding
User request after v0.3.2: remove all buttons from cards — task text only; tasks move between READY/IN_PROGRESS/DONE by drag&drop (whole-card dragSource, lane dropZones) and bindings (Enter completes/reopens the selected card via existing write paths). v0.3.3.
