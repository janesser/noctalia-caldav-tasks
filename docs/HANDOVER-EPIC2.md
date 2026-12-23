# Handover — Epic 2 verification loop (target machine)

Status: **Epic 2 is committed and pushed** to the plugin source Noctalia pulls from
(`janesser` remote → `github.com/janesser/noctalia-caldav-tasks`, main at `c7c1aae`).
Local main == remote main (fd154df → c7c1aae, 4 commits).

## What was done (local static pass — NOT verified live)

| Story | Commit | Changes |
|---|---|---|
| 2.1 layout | `fd154df` | Static ~640px panel width (was 480); selection cursor (fill ≥0.12 + left accent bar + radius); two-line board cards; contrast floors on lane counts / empty placeholder |
| 2.2 keyboard | `a2ab42d` | capture_keys += tab, shift+tab, d (and c in 2.4); Tab/Shift-Tab cycles READY→IN_PROGRESS→DONE→READY via existing write paths; D pins inline description line on selected board card (hover shows description tooltip); DESCRIPTION carried through fetch_tasks.py |
| 2.3 composer/focus | `624a6b4` | Composer draft retained on add failure; editor Done/Enter rollback keeps title/due draft on write failure; temp-task guards |
| 2.4 done rows | `c7c1aae` | Removed 30s timer + Undo button + recent window; done rows derived from server state (dimmed, "Done" marker); clear-done via header + `c` key |

## What is NOT verified (needs the target machine)

1. **Live render** — cursor visibility, two-line cards, ~640px surface (list inner column stays ~420px centered), lane counts legible.
2. **Chord delivery** — `tab` / `shift+tab` / `d` / `c` are declared in capture_keys; unverified that the host delivers them (the earlier quick-lens noted this as unverified; it is the ONE open item).
3. **Behavioral flows** — Tab cycle counts updating, D tooltip/inline line, add/edit failure paths, done-row lifecycle (persists dimmed, clears on reopen via status cycle or `c`).
4. **Live CalDAV write path** — every state change goes through the existing updateTask pattern; unverified end-to-end here.

## How to verify on the target machine (safe order)

1. Update + reload: `noctalia msg plugins update caldav-tasks` → restart Noctalia (or reopen the panel). Check the install checkout (`~/.local/state/noctalia/plugins/sources/caldav-tasks/repo`) is at `c7c1aae` via `git log --oneline -4`.
2. Static checks (safe, no key injection): read plugin.toml capture_keys (expect tab, shift+tab, d, c); grep panel.luau for Tab/Shift-Tab dispatch and the Done marker — all four stories visible.
3. Visual check by eye only: open panel, list + board views side by side (`v` toggles view — pressing `v` is safe... **do not** press Enter/Tab on real tasks).
4. If visual checks pass → done. If anything looks wrong → record the exact symptom and which check failed; do NOT inject keys into the live panel (Enter/Tab complete or add real tasks on the actual CalDAV calendar). xdotool injection is not scoped reliably to the panel.
5. After the loop closes, mark `docs/HANDOVER-EPIC2.md` done with the verification result (or update it in place) and push.

## Guardrails for the next agent

- Do NOT press Enter/Tab/Space into the live panel — those write real tasks to the user's calendar. Only `v` / screenshot checks.
- Never push to `origin` (tomassplatch, public upstream). The plugin source is the janesser fork only.
- Any new finding → keep a close loop: fix → verify → re-check, one story at a time, commit+push after each verified fix.
