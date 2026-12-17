# Antigravity Sessions

Source: `Sources/MenuTools/Features/AntigravitySessions/` (`AntigravitySession`, `AntigravitySessionsManager`) and `Views/Components/AntigravitySessionsCard.swift`.

This is separate from AI Limits and from Claude / Cursor / Codex sessions. Live rows come from Antigravity’s conversation summary database while the IDE or the `agy` hub is running.

## Where sessions live

`~/.gemini/antigravity/conversation_summaries.db` (or `$ANTIGRAVITY_CONFIG_DIR/conversation_summaries.db`) for the IDE, and `~/.gemini/antigravity-cli/conversation_summaries.db` for the `agy` CLI, which keeps its own folder. Both have the same table, `conversation_summaries`, and are merged. The summaries name a folder, not a process, so a conversation gets the pid of the one `agy` running in its folder (two in one folder get none), which lets Terax open its terminal from the phone; an `agy` whose conversation is at rest keeps its latest conversation listed as a live row instead of an Ended row (Done after a finish, see below); a folder without a database is skipped, and each file is re-read only when it or its WAL changed. The query is read-only:

```sql
SELECT conversation_id, title, preview, status, not_fully_idle, killed,
       last_modified_time, last_user_input_time, workspace_uris,
       instr(raw_summary, 'ask_question')
FROM conversation_summaries
```

The database is opened only while Antigravity or `agy` is running, with a 200 ms busy timeout, and closed after each read. The connection is read-write with `PRAGMA query_only=ON`. A read-only connection cannot open this WAL file while the IDE holds it: `sqlite3_open` succeeds and the query then fails, so the scan would look empty and the previous chat would stay on the Ended row. A failed read keeps the previous rows. Killed conversations are skipped.

Nothing is listed unless a process whose path has a component containing `Antigravity` (the IDE bundle is `Antigravity IDE.app`), or whose basename is `agy`, is running. Quit the IDE (and the hub) and the card goes empty even if a row still says the run never finished.

## What counts as live

`status` values look like `CASCADE_RUN_STATUS_*`. MenuTools treats them as:

| State | Rule | Row |
|---|---|---|
| Running | status contains `RUNNING`, `BUSY` or `CANCEL`, or `not_fully_idle` is set | **Running** (green) |
| Needs the user | status contains `WAIT`, `INPUT` or `APPROVAL`, or `raw_summary` contains `ask_question` (the open question form, which leaves status as `RUNNING`), or the chat's own `conversations/<id>.db` has a waiting step (below) | **Input needed** (orange) |
| Idle | anything else, including `IDLE` / `UNSPECIFIED` with `not_fully_idle` clear | not listed |

## When a chat ends

MenuTools remembers a conversation after it has seen that conversation live. The set is stored in `~/Library/Application Support/MenuTools/antigravity-session-watch.json`, so it survives a relaunch during a long task.

On a later read, if that same row is still in the table and it is no longer live, the chat finished. MenuTools then:

- posts a notification titled **Antigravity finished**, body `name · project`
- adds an **Ended** row on the Antigravity card (blue, so it does not look like a chat that needs input), or, when the chat is still open in an `agy` (its live row is listed at rest), turns that live row **Done** (blue, "4m ago" in the uptime slot), as Claude does
- turns the lower-left segment of the menu bar ring blue until that row is checked

A Done row counts like Claude's: blue in the card tally, the menu bar ring, the hover peek, the Sessions summary border and the Terax link (`state: done`, `since` = finish). It clears when checked, when the chat runs or waits again (a new turn), or when it is no longer open (agy quit); it is saved as `finished` (conversation id to finish time) in `antigravity-session-watch.json`, and a file without that key loads with none. A turn that finishes in an `agy` under a shell Terax reported `paneSeen` for in the last 60 s, with the turn already running at that report (when MenuTools first saw it running, kept in memory), is born checked: no Done row and no notification.

Opening the panel or the Sessions page checks nothing, and the Sessions summary does not check anything either. An unchecked finish keeps the blue row and the blue segment, and stays at the top, until it is checked. A row is checked by clicking it (which also raises the window), by its ✓ button, by the card header's **Mark all checked** button, by clicking the **Antigravity finished** notification (the open chat's Done row first, else its Ended row), or, for a Done row, by Terax reporting the pane its `agy` runs in as seen (`paneSeen`). A checked Done row is a plain idle row. A checked Ended row turns grey, with a grey Ended label, and its ✕ removes it. In `antigravity-session-watch.json` the `seen` flag on an ended row means checked. The uptime slot shows when it finished: `just now`, `4m ago`, `2h ago`, `1d ago`. The first time a live conversation is waiting, MenuTools posts **Antigravity needs input** (same body) and, on that same read, turns the top segment orange while the panel stays closed. Orange stays until that conversation is no longer waiting. The id is stored in the watch file. A running conversation turns the lower-right segment green. Opening the panel does not clear orange or green. Unchecked Ended rows stay until checked and removed. If the same conversation id becomes live again, its Ended row is dropped so the card is not duplicated. Antigravity not running does not count as finished: the tracked ids stay until the summaries themselves go idle.

The watch starts at launch. While Antigravity is running, or while the panel is open, the read is every 2 s (tolerance 0.5 s). Otherwise it is every 15 s.

The card header uses Antigravity.app's icon when that app is installed, otherwise the `arrow.up.forward.circle` symbol. Its right side counts rows in the shared colors: green running, orange needs input, blue to check (unchecked finishes only). The dashboard omits this card when there are no live or ended rows. More than three live+ended rows across all providers collapse to a Sessions summary; click it for this full list.

## Fields the card shows

The row shows the chat name, the status word, a project chip and uptime. A chevron opens a details drawer (name, project, path, id, preview). Only one drawer is open across the session cards. Opening it animates the height.

| Column | Where |
|---|---|
| `title`, else `preview`, else project folder | Title, and the drawer |
| first `workspace_uris` path | Project chip is the last path component. The full path is in the drawer, with `$HOME` shortened to `~`. |
| `preview` | Drawer |
| conversation id | Drawer |
| `last_modified_time` | Uptime |

A click raises the Antigravity window whose title belongs to that project (`file — project`), using Accessibility when it is granted, then activates the app, and checks an ended row. The chevron does not raise the window or check the row.

## When it runs

`AppState` constructs the manager at launch. `onPopoverDidShow` (one turn after the panel is on screen) only speeds the poll. It checks nothing. Published arrays are replaced only when they differ.

A conversation present in both the IDE and CLI databases is listed once (the row with a process, then the more active one). Both `live` sessions and `facts` are deduplicated so active states (running/needs-input) consistently take precedence over idle states, preventing spurious finish notifications while an `agy` CLI agent is running. Folders are compared after `resolvingSymlinksInPath().standardized`, so `/private` prefixes and symlinks still match an `agy` process. Use `--antigravity-diagnose` to inspect detected processes, databases, and deduplicated live/facts state.

## Waiting steps (`conversations/<id>.db`)

A question or permission prompt in the agent (seen with the `agy` CLI) leaves the summary at `CASCADE_RUN_STATUS_RUNNING` and does not rewrite it, so the summary alone shows Running. Each chat has its own SQLite file next to the summaries database, `conversations/<id>.db`, with a `steps` table (`idx`, `step_type`, `status`, indexed on `status`). Step status values observed:

| status | meaning |
|---|---|
| 2 | running a tool |
| 3 | done |
| 6 | failed |
| 7 | stopped |
| 8 | generating (planner response) |
| 9 | waiting on the user (question, permission) |

For a chat the summary calls running, `AntigravitySummaryDB.hasWaitingStep()` takes the newest status-9 step; the chat is Input needed when it is within 8 of the last step and no later step is at 2 or 8. Old steps can stay at 2 or 9 forever (seen: a step left at 2 for a day), hence the window. The read is cached on the file's and WAL's mtime and size (`stepWaits`), so a chat that sits waiting costs one `stat` per poll. Only ids, types and statuses are read, never step payloads.

