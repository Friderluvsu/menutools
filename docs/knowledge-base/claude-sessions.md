# Claude Sessions

Source: `Sources/MenuTools/Features/ClaudeSessions/` (`ClaudeSession`, `ClaudeSessionsManager`) and `Views/Components/ClaudeSessionsCard.swift`.

This is separate from AI Limits. The usage OAuth token does not describe a running conversation. Claude Code itself writes one JSON file per live process.

## Where sessions live

`$CLAUDE_CONFIG_DIR/sessions/<pid>.json`, or `~/.claude/sessions/<pid>.json` when `CLAUDE_CONFIG_DIR` is unset. The file name is the process id. Claude removes it when that process exits. Files that do not end in `.json` (including the peer `.key` files) are ignored and never opened.

The card header uses Claude.app's icon (`/Applications/Claude.app`) when that app is installed, otherwise the `terminal` symbol. On the right of that header, and on the collapsed Sessions row, a colored count shows the mix: green running, orange needs input, gray idle. Every agent card uses those same colors. A row also carries a matching dot and tint. The dashboard omits this card when there are no live sessions. More than three live+ended rows across all providers collapse to a Sessions summary; click it for this full list.

## Fields the card shows

Decoded with every key optional except `pid` and `sessionId`. Unknown keys are ignored.

The row shows the chat name, the status word, a project chip and uptime. A chevron opens a details drawer. Only one drawer is open across the session cards. Opening it animates the height. A click on the row, not the chevron, reveals the terminal.

The drawer (`SessionDetailContent`, the same for every agent) starts with tiles for cost, tokens, context and model when the agent logs usage, then foldable sections: **Subagents** and **Shells** (Claude), whose headers keep their counts and ports while folded, and **Details**, whose folded header shows the path. Details groups its fields (`SessionDetailGroups`): path and id as rows with copy buttons (the path also with Show in Finder), the in / out and cache counts as a strip of figures, short facts (kind, entrypoint, version, pid, mode) as tags, and prose such as a preview under a caption. Sections start folded; Details starts open when it is the only section. The subagent and shell chips on the row open the drawer on their section, or close it when it already shows that. Fold state is kept per row in `SessionDetailSelection`, not in view state, because the drawer draws its content twice (once hidden, to measure it); a section folding in an open drawer eases the drawer's height. A section with more than six subagents or four shells shows the first ones and a **Show all N** button.

| JSON | Where |
|---|---|
| `name` | Title, and the drawer. Falls back to the project folder, then the session id. |
| `waitingFor` | Status on the right when the user must act, e.g. "input needed" or "permission prompt". Orange dot, label, and row tint. |
| `status` | Main-loop word only: `busy` (generating), `waiting` (blocked on the user), `idle` (prompt), `shell` (prompt, with a command it started in the background still running). **Running** (green) when `busy` / `running` / `working`, or when a subagent is still unfinished even if this field is `idle`. **Idle** (gray) only when the main loop is idle and no subagent is running. |
| `cwd` | Project chip is the last path component. The full path is in the drawer, with `$HOME` shortened to `~`. |
| `kind`, `entrypoint`, `version` | Drawer. `cli` is shown as `CLI`. |
| `pid`, `sessionId` | Drawer. |
| `startedAt` | Uptime, epoch milliseconds. |

Hover also lists those facts. A click walks the parent process chain and activates the first regular app (the terminal Claude is running in).

The row also shows a cost badge (`~$4.12`, an estimate at API rates) before the uptime, and the drawer adds Tokens, In / out, Cache, Cost, Model and Context rows summed from the session's transcript and subagent transcripts. See [session-usage.md](session-usage.md).

Claude Code writes `status` from the **main** loop (`running` → `busy`, `requires_action` → `waiting`, otherwise `idle`). Waiting on a subagent leaves the main loop idle, so the card also reads `$CLAUDE_CONFIG_DIR/projects/<cwd with / → ->/<sessionId>/subagents/*.meta.json`. A meta file without `"finished": true` counts as active work; the jsonl transcripts are not opened. `ClaudeSessionFiles.activeSubagentCount` counts every meta that passes the rule (not stopped by the user, meta or transcript changed in the last 10 minutes); the row shows that count as a green chip after the project (`⑂ 7`) and the drawer adds `Subagents · 7 running`.

## Liveness

`proc_pidpath` must succeed and the path must contain a directory component named `claude`. The shipped binary is named after its version (`2.1.316`), so the process name is not `claude`. A recycled pid that is some other process is not shown.

When Claude Code updates, old version binaries can be moved away (seen: `~/.Trash/2.1.326`) while those sessions keep running, so `proc_pidpath` no longer contains `claude`. In that case `ProcessLookup.isLiveClaude` falls back to `KERN_PROCARGS2`: the exec path and argv[0] the process was launched by (`~/.local/bin/claude`, `claude`) must contain a `claude` component or have the basename `claude`. `proc_name` is no help here: it returns the version.

## When it runs

The watcher and timer start at launch. While a session file is present, or while the panel is open, the read is every 2 s (tolerance 0.5 s). Otherwise it is every 15 s. The watcher sees files appear and disappear. A status rewrite inside an existing file does not change the directory, so the timer covers that. The published array is replaced only when the decoded sessions differ.

The first time a session needs input, MenuTools posts **Claude needs input**, body `name · project`, and on that same read turns the top segment of the menu bar ring orange while the panel stays closed. Orange stays until that session is no longer waiting. The pid is stored in `~/Library/Application Support/MenuTools/claude-session-watch.json`, so a relaunch does not post again for the same wait. A working session turns the lower-right segment green.

## Background commands

Claude's Bash tool runs each command in its own shell, a direct child of the Claude process whose script sources `~/.claude/shell-snapshots/snapshot-*.sh`. A command Claude starts in the background keeps that shell alive after the turn ends, and Claude comes back to it when it exits. Claude's `status` then reads `shell` instead of `idle` (seen with 2.1.336; a server started the same way reads the same), so while it reads `idle` or `shell`, `ClaudeBackgroundJobs.count(_:)` looks at those shells (read on every poll by `ClaudeBackgroundJobs.shells(under:)`, libproc and sysctl, no spawned tools): one whose process tree (at most 64 processes) holds a listening TCP socket is a **server** (a dev server, which never exits and never keeps the session working); any other is a **job** Claude waits on, and keeps the session Running ("Waiting on a background job") until it exits, so no Done is registered meanwhile. A job running longer than 30 minutes without a port (a watcher such as `tsc -w`) stops counting. Known gap: a server whose port is opened by a process outside the tree (`docker compose up`) counts as a job for those 30 minutes. The Terax link reports the job count (`jobs`), so Terax's phone shows such an agent working even though Terax saw the turn end. `--claude-jobs-diagnose` prints jobs and servers per live session.

Every shell is also shown, whatever the status, foreground commands included: a row gets a terminal chip with the count and the first listening port (green while one is a running command, grey when only servers are left; a click opens the Shells section), and the section lists each shell: the command Claude ran (the single-quoted argument of the script's `eval`, `command(fromScript:)`), the first program under it that is not a shell and its age, with a button per listening port (`http://localhost:<port>`, the first two). Clicking the row opens a window with the tail of the regular file on the shell's standard output (Claude's task output; the last 64 KiB, colour codes and carriage-return redraws removed, re-read each second only while the window is open, one window per file).

## Subagent list

The details of a Claude row list its subagents (`ClaudeSubagents.list`, read on every poll): running ones (no `finished` or `stoppedByUser` in the meta and a write in the last 10 minutes, the same rule as the count), then at most four that ended in the last 30 minutes. Each row shows the description Claude gave the task, how long it has run or when it ended, a tag with the agent type (and the model, `fable`, `claude-opus-5-5` read as "Opus 5.5", only when the subagents differ in it; a fork's `inherit` is left out), and its latest step; the tooltip adds the model and whether it runs in the background. Lists of more than three mixing kinds start with a count per kind ("20 general-purpose · 12 Explore"). The latest step is a tool call ("Bash  pnpm test", "Edit  ~/path") or the start of its last message. A transcript can be tens of megabytes, so only its first line (the prompt and start time, read once) and its end are read: the last 64 KiB, or the last 1 MiB when Claude's large request records leave no step there, re-read only when the file changed, and lines that are not conversation entries are skipped before JSON parsing. The green subagent chip opens the Subagents section, and clicking a row opens a window (right-click: transcript in Finder, copy task, step or id) with the prompt and the last 300 steps of the last 256 KiB (tool calls, messages, failed tool results), re-read every 2 s while open and the file changed. `--claude-jobs-diagnose` prints the subagents too.

## Finished runs (Done)

A Claude process stays open after a task, so the finish is the transition instead: a session that was Running (or waiting on input mid-run) and then holds Idle for 3 s is marked **Done** (blue status, "4m ago" in the uptime slot) and, after a run of at least 10 s, posts **Claude finished** (`name · project · ran 12m`); a quicker reply is Done without the notification, so it matches Terax, which marks every finished turn and turns the lower-left (blue) light on. Done clears when that session starts working again or its process exits. Run starts and Done marks are saved in `claude-session-watch.json`, so a relaunch mid-run still catches the finish. During the 3 s hold after a run that worked, the session is still shown Running everywhere (rows, tallies, menu bar lights, the Terax link: `ClaudeSessionsManager.settling`, `shownWorking`), so a finishing session goes straight from Running to Done instead of blinking Idle in between; a hold that ends without a finish (born checked) goes to Idle. Claude has no separate Ended row.

A Done row stays unchecked (blue) until the user checks it. Opening the panel or the Sessions page checks nothing. A row is checked by clicking it (which also brings the terminal forward), by its ✓ button, by the card header's **Mark all checked** button, by clicking the **Claude finished** notification, or by Terax reporting the finished turn in the pane the session runs in as seen (`paneSeen`, matched by the pane's shell pid). Terax often says so before the 3 s idle hold ends; a finish registered within 60 s of such a report under its shell, for a run that started (`runningSince`) by then, is born checked: no Done row and no notification. A checked Done row is a plain Idle row. The blue menu bar segment and the Sessions summary border follow unchecked Done rows only, and there is no expiry. Checking removes the pid from the `finished` list in `claude-session-watch.json`; an older file that saved `seen: true` loads as checked.

| Rule | Value |
|---|---|
| Counts as a run | `isWorking`, or `needsInput` once a run has started (a permission prompt is part of the run) |
| Finish | Idle (not working, not waiting) for `idleHold` = 3 s |
| Notification | Run length (start → first idle read) ≥ `minimumRun` = 10 s |
| Cleared | The same pid works again, or the session file goes away |
| Checked | Explicit only: row click, ✓ button, **Mark all checked**, the notification, or Terax `paneSeen` (`seen(underShell:at:)`, which checks and remembers the report for born-checked finishes). Opening the panel or the Sessions page does not check (`check(_:)`, `checkAll()`, `revealFinished(id:)`) |
