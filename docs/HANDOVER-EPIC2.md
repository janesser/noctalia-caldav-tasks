# Handover — Epic 2 verification loop (target machine)

Status: **Epic 2 verified live on the target machine** (board view, visual pass).
main at `9525195` (Epic 2 + fix commit `9525195`; was `c7c1aae` before the syntax fix).

## Fixed during verification

- **Panel failed to load at all** — line 1151 of panel.luau used `elsif` (not a valid
  Luau keyword). The whole plugin silently did nothing: blank black surface on every
  open. One-character fix (`elsif` → `elseif`), committed as `9525195` and pushed to the
  janesser fork. This is why Epic 2 was never live-verified before.

## What was verified (target machine, 2026-12-23)

| Check | Result |
|---|---|
| Install checkout at `9525195`, clean working tree | PASS |
| plugin.toml capture_keys = tab, shift+tab, d, c (+ up/down/j/k/e/g/v/return) | PASS |
| panel.luau loads + renders headless (lua stub harness) | PASS |
| Board view live-rendered after fix (Tasks header + count + Clear done + List toggle, composer input, READY/IN_PROGRESS/DONE lanes with tasks) | PASS |
| List view — same render path headlessly; board view is the user's saved preference so not forced open live | PARTIAL |

## Still NOT verified (needs a hands-on pass, by design — key injection not used)

1. **Chord delivery** — `tab` / `shift+tab` / `d` / `c`: still unverified end-to-end;
   pressing Tab on real tasks writes to the live calendar, so it was not exercised.
2. **Behavioral flows** — add/edit failure paths, done-row lifecycle (clear via `c` or
   reopen), D pinning/tooltip, Tab cycle counts.
3. **Live CalDAV write path** — end-to-end edits not exercised on purpose.

## How to finish the loop (hands-on, safe order)

1. Open the panel (list view: flip `viewMode` in `~/.local/state/noctalia/plugins/data/tomassplatch/caldav-tasks/view-state.json` to `"list"` and reopen — or press `v` while the panel is focused). Confirm list rows, two-line cards, ~640px surface, centered ~420px inner column.
2. Press `v` (safe) to toggle back if needed.
3. Only then exercise Tab/Shift-Tab on a throwaway task you are willing to cycle — never Enter/Space into the composer with real tasks pending.
4. Record results here and push. Do NOT press keys without scoping them to the panel.

## Guardrails for the next agent

- Do NOT press Enter/Tab/Space into the live panel — those write real tasks to the user's calendar. `v` / screenshot checks only from automation.
- Never push to `origin` (tomassplatch, public upstream). The plugin source is the janesser fork only.
- Any new finding → keep a close loop: fix → verify → re-check, one story at a time, commit+push after each verified fix.
