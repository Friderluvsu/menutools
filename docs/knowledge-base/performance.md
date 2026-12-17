# Performance

Rules summary: `AGENTS.md` → "Performance Rules". This file holds the timer inventory, how to measure, and the measurement history.

## How to measure
- Use a release build (`make release` or `make run`). Close the panel, wait about 10 s, then sample.
- CPU: `ps -o %cpu= -p <pid>` or `top -l 3 -s 2 -pid <pid> -stats pid,cpu,mem`.
- Memory: `vmmap --summary <pid>` and read `Physical footprint` (and `peak`). Use this figure for comparisons. `ps` RSS includes shared framework pages and changes with uptime, so it is only a secondary signal.
- Panel lifecycle: `build/MenuTools.app/Contents/MacOS/MenuTools --panel-memory-diagnose [seconds]` (quit the running MenuTools first). It prints footprint and CPU time per phase.
- Object growth: `heap <pid>` twice and diff the class counts. The SwiftUI classes (`PropertyList.Element`, `AnyTrackedValue` dictionaries, `DisplayList.Item`) show whether the view graph grows.
- Keep the same conditions when comparing: same build configuration, panel state and uptime. A debug bundle (`make build`, `make preview`) is not comparable with a release bundle.

## Timer and watcher inventory

Verified against the source at the time of writing.

| Owner | Mechanism | Interval (tolerance) | Runs when |
|---|---|---|---|
| AILimitsManager | `Timer.scheduledTimer` | 300 s (30 s) | panel open (`onPopoverDidShow` / `onPopoverDidClose`) |
| ClaudeSessionsManager | directory watcher on `~/.claude/sessions`, plus a `Timer` on `.common` | 2.0 s (0.5 s) while a session file is present or the panel is open; 15 s (4.5 s) otherwise | from launch. The watcher sees sessions start and exit; the timer sees status rewrites inside an existing file. A new wait posts "Claude needs input" once |
| ClaudeTranscriptUsage | runs inside the Claude background tick above (never the synchronous read) | same 2 s / 15 s | per live session: a `stat` of the transcript, a read of only the bytes added since the last tick, and a listing of the `subagents` folder. The first pass reads the whole file (measured 2026-11-09, spot-checked: four live sessions, one with 36 subagent files, 1.5 s on the utility queue) |
| CodexRolloutUsage | inside the Codex refresh | same 2 s / 15 s | one `stat` per live thread; the last 256 KB of the rollout are re-read only when the file grew |
| CursorSessionsManager | `Timer` on `.common`, reading `composerHeaders` (+ cheap `composerData` json_extract for recent chats) | 2.0 s (0.5 s) while Cursor or a Cursor CLI is running or the panel is open; 15 s (4.5 s) otherwise | from launch. Read-only. A watched run notifies when active-generation signals clear. CLI processes are searched every 6 s; a live one costs a CPU sample and an open-file listing per poll |
| CodexSessionsManager | `Timer` on `.common`, walking live `codex` pids | 2.0 s (0.5 s) while a Codex process is live, a pid is tracked, or the panel is open; 15 s (4.5 s) otherwise | from launch. Process exit is the end |
| AntigravitySessionsManager | `Timer` on `.common`, reading the IDE's and the CLI's `conversation_summaries.db` | 2.0 s (0.5 s) while Antigravity/`agy` is running or the panel is open; 15 s (4.5 s) otherwise | from launch. Read-only. A watched conversation notifies when it goes idle |
| SystemMonitorManager | `Timer.publish` + one 0.7 s warm-up | 2.0 s (0.5 s) | from launch. Keeps the last 10 minutes for the stat graphs. Tile values publish only while the panel is open. The same tick reads disk capacity. Process CPU and footprint are walked only while the CPU or Memory detail page is open |
| NetworkBypassManager | `Timer.publish` | 5.0 s (1.5 s) | panel open. `scutil --nc status` only when a VPN id is known; a missing id is searched (`scutil --nc list`) at most every 5 min |
| SystemMonitorManager latency probe | `Timer.publish`, one `/sbin/ping` | 3 s (1 s) | only while the Network page is open |
| FanControlManager | `Timer.publish` | 2.0 s (0.6 s) foreground; 5.0 s (1.5 s) background | foreground: panel open. Background: only in curve mode while the panel is closed |
| ClipboardManager | `Timer.publish` on `NSPasteboard.changeCount` | 1.0 s (0.5 s) | always, from launch |
| UniversalControlManager | directory watcher on `~/Library/Preferences/ByHost` and a wake observer, plus a timer | 120 s (36 s) with the watcher; 15 s (4.5 s) if the watcher cannot open | only while auto-enable is on |
| BatteryManager | IOPS run-loop source; Low Power Mode notification | event-driven, 0.5 s coalescing | always, no polling |
| WindowManager | session event tap (`leftMouseDown`, plus `leftMouseUp` for maximize) | event-driven | when Accessibility is granted and a feature is on |
| ShelfManager | global `.leftMouseDragged` monitor, 50 ms throttle; `.leftMouseUp` / `.leftMouseDown` monitors only during a file drag | event-driven | when the shelf is enabled and "Show on file drag" is on |
| iMessage | keyDown event tap | event-driven | only while Messages is frontmost and the feature is on |
| AntiSleepManager | countdown `DispatchSourceTimer` (1 s in the last hour, otherwise aligned to the next minute label) | 1 s to 60 s | while a timed session runs |
| WindowManager animation | `DispatchSourceTimer` on `animationQueue` | 16 ms, 0.22 s total | during a window resize |
| ClipboardManager filter | Combine debounce | 120 ms | while the search text changes |
| AppDelegate | KVO on `NSApp.effectiveAppearance`; `DispatchSourceSignal` for SIGTERM | event-driven | always |
| Settings prewarm | one `asyncAfter` 0.6 s after the dashboard first appears, then a `Task` mounting one page per 40 ms after 350 ms | once per process | builds the Settings graph hidden; it stays mounted. Measured 2026-11-09 (release, `--render-preview` `Preview build`): Settings on the click cost 380–440 ms against 150–250 ms for the dashboard alone; the sample showed SwiftUI layout of the page graph, not one control. With the graph prebuilt the click only animates opacity |

Notes:
- Panel-scoped polling is started only by `AppState.onPopoverWillShow` (before the first layout; keep it under 2 ms) and `onPopoverDidShow` (one turn after the window is on screen; the session scans, SMC and permission reads go here) and stopped only by `onPopoverDidClose`. Do not start a new timer from a view's `onAppear`.
- The always-on items are cheap: one `changeCount` read per second, the event tap's window-bounds pre-check, and the shelf's throttled compare. Keep new always-on work at that level.
- Any new timer must set its tolerance explicitly.
- Session timers are added to `RunLoop.Mode.common`. A `.default`-mode timer does not fire while another app is tracking the mouse, which left the menu bar ring unchanged until the panel opened. `AppDelegate` also holds a `userInitiatedAllowingIdleSystemSleep` activity so App Nap does not defer those timers while no window is open.

## Baseline (before the overhaul)

Recorded earlier with a release build and the panel closed. This was `ps` RSS only; no footprint baseline exists.

- Idle CPU samples: 0.1, 0.1, 0.0, 0.3, 0.3, 0.1 (%). Range 0.0–0.3%.
- `ps` RSS: 31248–39536 KB (31–40 MB).

## Measurement history

| Date | Build | Measurement | Result |
|---|---|---|---|
| 2026-10-09 (before the fix round) | release | idle CPU, 10 samples | 0% every sample |
| 2026-10-09 (before the fix round) | release | `ps` RSS, panel closed | 87–90 MB during the first 30 s, 73–81 MB after |
| 2026-10-09 (before the fix round) | release | `vmmap --summary` | physical footprint 27.4 MB, peak 28.8 MB |
| 2026-10-09 (fix round, as reported) | release | `vmmap --summary` | physical footprint 11.5 MB (peak 11.9 MB) |
| 2026-10-09 (fix round, as reported) | release | `ps` RSS | 58–67 MB |
| 2026-10-09 (fix round, as reported) | release | idle CPU | 0.0% |
| 2026-10-09 (controlled comparison) | baseline `HEAD` release, panel closed, 12 s after launch | `vmmap --summary` | physical footprint 11.9 MB (peak 12.3 MB); RSS 69.1 MB; CPU 0.0% |
| 2026-10-09 (controlled comparison) | current release, panel closed, 12 s after launch | `vmmap --summary` | physical footprint 11.6 MB (peak 12.0 MB); RSS 63.1 MB; CPU 0.0% |
| 2026-10-09 (controlled comparison) | current release, panel open, 12 s after launch | `vmmap --summary` | physical footprint 31.0 MB (peak 32.9 MB); RSS 102.8 MB; CPU 0.0% |

The pre-fix cause was the panel and its SwiftUI graph being built at launch. The panel was then built on first open (`showPanel` calls `setupPanel`). Since 2026-11-14 it is built hidden 4 s after launch again (`prebuildPanel`), on purpose: the first click paid 0.3–1 s for the graph, and the user wants every open instant. The idle footprint is therefore the "panel open" figure (about 33 MB), not 11 MB. The controlled comparison found no idle physical-footprint regression against `HEAD` (11.6 MB current vs 11.9 MB baseline). Opening the dashboard adds about 19.4 MB in this sample (31.0 MB open vs 11.6 MB closed).

Comparison conditions: same Mac (macOS 27.2, arm64), release configuration, signed bundle, panel closed, fresh launch, and a 12 s wait before sampling. The baseline source was `HEAD` (`520af0e`), built in a temporary copy with the current `scripts/build.sh` and two toolchain-compatibility adjustments: SwiftPM tools version 5.9 and `MainActor.assumeIsolated` around the existing AppKit entry point. No feature code was changed in that copy. Since only one fresh-launch sample was taken per build, treat the 0.3 MB difference as effectively unchanged rather than a meaningful reduction.

RSS and footprint disagree (for example 63.1 MB RSS against 11.6 MB footprint in the controlled comparison). That is expected, because RSS counts shared pages. Compare footprints.

## Panel lifecycle audit (2026-10-10)

Release build, macOS 27.2, arm64.

| Phase | Footprint | CPU time |
|---|---|---|
| Launch, panel never opened (10 s idle) | 12.8–13.2 MB | 0.2 s total |
| Panel monitors ran 4 s, no UI | +3 MB (once +21 MB: first network fetches, not reproduced) | — |
| After 10 open/close cycles | 33–34 MB | — |
| Panel open 180 s with live polling | 33–34 MB, flat | 0.06 s for 180 s |
| Idle, panel closed (60 s, `top`) | — | 0.0%, ~0.1 idle wakeups/s, 3 threads |

- No leak while the panel is open: a `heap` diff across 150 s open went from 107.6k to 106.7k objects.
- No leak per open/close: 30 cycles moved the footprint by under 1 MB.
- Releasing the panel after close was tried and dropped. The hosting view deallocated, but the footprint did not fall, even after `malloc_zone_pressure_relief`: freed pages stay dirty in the malloc zone, and Swift type metadata and ObjC method caches (about 2 MB) stay for the life of the process. Rebuilding cost 50–80 ms on the next open.
- A 27 h instance (installed build of `a796370`) measured 64.8 MB footprint, but only 19.9 MB RSS (most of it compressed) and 195 s CPU in total (about 0.2% average). Its heap held 3–4 times more SwiftUI graph objects than a fresh open (for example 2904 against 780 `AnyTrackedValue` dictionaries). The source was not identified: Settings pages, pickers, the shelf panel and the clipboard HUD build view graphs on demand and keep them. Next step: run `leaks <pid>` and `heap <pid>` on a long-running instance before restarting it.

## Open-panel CPU fix (2026-11-05)

Measured with `sample` on a release build while the panel was open.
- Before: 40–60% CPU. The Sessions summary's neon border used a SwiftUI `repeatForever` rotation (three angular gradients plus a blur). It re-rendered and laid out the whole panel every frame, and kept doing so under stat pages, Sessions and Settings, where the dashboard stays mounted at zero opacity.
- First fix (30 fps `TimelineView`, paused off the dashboard): 15–25%.
- Now: about 3%. The border is a Core Animation rotation (`NeonBorderNSView`), so the window server animates it and SwiftUI does no per-frame work. It is removed while the dashboard is hidden (`\.dashboardOnScreen`) and under Reduce Motion.
- Session polls: `ProcessLookup` remembers the last matching pid, so a repeat check is one syscall instead of a walk over every process. Antigravity and Cursor misses are trusted for 4 s. The Antigravity scan reuses its last read while the database and WAL are unchanged (mtime and size). Cursor does the same, but a reused read expires after 10 s because its windows depend on the clock. Antigravity date formatters are built once.
- Stat pages: the Top list used `.contentTransition(.numericText())` on ranks and values. SwiftUI rasterises those rolls on the CPU (a blurred offscreen layer plus a colour-space conversion per frame), and the list re-ranks every 2 s. That alone was 25–45% CPU on the CPU page. The rows now update without the roll.

## Build and verification record

Reported for the fix round (2026-10-09):
- `make release`: exit 0, build 26.25 s.
- `make preview`: exit 0. The debug build took 10.11 s. `preview-dashboard.png`, `preview-settings.png` and `preview-anti-sleep.png` rendered.
- `--window-diagnose` at the last run: `accessibility_trusted=false session_tap_created=false`. Window controls were therefore inactive on that run. See `troubleshooting.md`.
- `--ai-limits-diagnose` at the last run: Claude login expired; Codex ok; Antigravity ok via the agy CLI (IDE not running). Statuses only.

This resume (2026-10-09): `make release` exited 0. The compiler emitted linker search-path warnings and one Swift `Sendable` warning; the app bundle was signed and produced successfully.

## Open items
- Find what grows the SwiftUI graph over a long session (see the 2026-10-10 audit).
- Repeat the comparison with multiple fresh launches if a smaller-than-1 MB memory change needs to be distinguished from run-to-run variation.

## Panel open latency (2026-11-14)

Measured with `--panel-open-diagnose` (release build, quiet machine, a dozen live session rows). Before: 350–750 ms from the click to the window, more on the first click. Causes, in order: building the Sessions page on every click of the own Sessions icon (220–500 ms; it was unmounted 0.25 s after closing), the window becoming key inside `makeKeyAndOrderFront` (a whole-tree SwiftUI re-layout, 60–90 ms with the dashboard showing), the synchronous session scans and SMC read in `onPopoverWillShow` (20–70 ms), and the first click building the panel (0.3–1 s).

Now: a same-page reopen is about 3 ms, a page switch 30–55 ms (the height change re-lays out the page stack). The key change and the scans run one turn after the first frame (`after_ms` in the diagnose, 30–80 ms, not visible). The Sessions page and Settings stay mounted; the panel is prebuilt 4 s after launch. Profiling note: `sample` and Instruments cannot attach to the signed bundle; copy it, re-sign ad hoc with the `com.apple.security.get-task-allow` entitlement, and sample that copy.

## Page switch and main-thread scans (2026-11-17)

Reported: closing the panel on the CPU page and then clicking the Sessions icon showed the CPU page for about 0.2 s before the Sessions list. Cause: the page request closed the stat page with its 0.2 s fade, which ran after the panel was already on screen (the header already said Sessions). Page requests now switch with no fade, and the closed stat page is unmounted at once.

Measured with `--panel-open-diagnose` (case E is this path):

| Step | Before | After |
| --- | --- | --- |
| Page switch to the dashboard, to first frame | 65–80 ms (layout, then a second layout on the window resize) | 25–40 ms (`presize`: the hidden window takes the page's last height first, one layout) |
| CPU page closed, Sessions icon, to the right page on screen | ~25–35 ms + 200 ms fade of the old page | 40–75 ms, no old page |
| `after_ms` (after the first frame) | 25–106 ms: fan SMC read 5–73 ms, Codex process walk 9–12 ms, Cursor up to 32 ms, Antigravity up to 17 ms | 7–11 ms (mostly the key change) |

The scans after the first frame still stalled the page fades, which SwiftUI animates on the main thread. Codex, Cursor and Antigravity now read on background work for timer ticks and the panel opening; the fan read has its own queue. What remains is SwiftUI's own update of the mounted page stack (dashboard, Sessions, Settings), about 30–45 ms per page switch, and the key change re-checking an `NSSlider` in hidden Settings (5–13 ms, after the first frame).

## Idle CPU with many live sessions (2026-11-30)

Reported as a general "make it smooth" audit. With 16 live Claude sessions (4 running), Cursor and two Antigravity chats, the panel closed, the app averaged about 7% CPU (17.5 CPU minutes in 4 h 12 min). `sample` showed the 2 s watch ticks, not the main thread: Claude session load (re-decoding every session file, `attributesOfItem` on every subagent meta: `lstat` + `getxattr`), a full `proc_pidpath` walk of ~800 processes per CLI query per tick, transcript usage listing and stat'ing every subagent transcript of every session, Cursor re-parsing the `composerHeaders` blob of a 6 GB `state.vscdb` every 10 s while unchanged, `DiskSampler.read` on every history tick (wakes the CacheDelete purgeable-space service) and ~36 SMC temperature keys at two SMC calls each.

| Steady state, panel closed | Before | After |
| --- | --- | --- |
| CPU (`ps` time over 2 min) | ~7% | ~1.9% |
| Our code in a 15 s `sample` | ~1,100 ms | ~250 ms |

Fixes: mtime caches for session files and subagent folder listings, plain `stat`; per-pid verdict cache in `ProcessLookup` (new pids only, matches re-verified, full walk every 30 s); subagent transcripts read only while the session is busy; Cursor scan reused without expiry while no chat is live and the file is unchanged; disk read only while the panel is open (15 s); answering SMC keys and key info cached. What remains is mostly the documented 2 s watch itself and the GPU counter (~8 ms per tick).

Memory: physical footprint about 94 MB with this many sessions, steady across readings; `heap` shows mostly the prebuilt SwiftUI graph (dashboard, Sessions page, six Settings pages; ~8.7k `.help` style elements). Message ids in transcript usage are now 64-bit hashes instead of strings.

## Clicks, dropdowns and animations (2026-12-10)

Reported as "make it feel smooth". Every button, tab, drawer, fold, stat tile, Settings tab and dropdown of the panel was clicked on a fresh release build, with real mouse events and no accessibility queries (an accessibility client makes SwiftUI keep an accessibility graph, which inflates every update). Measure: the worst main-thread frame delay in the 1.5 s after each click, from a display link on the panel (`MT_FRAME_LOG`, below).

| Click | Before | After |
| --- | --- | --- |
| Dashboard to Sessions | 375 ms | 35–100 ms |
| Sessions filter tabs | 66–349 ms | 17–83 ms |
| Session row details, open / close | 133 / 146 ms | 44–55 / 28 ms |
| Unfold ten idle sessions | 500–815 ms | 125–133 ms |
| Back to the dashboard | 223 ms | 25–50 ms |
| Stat pages, open / back | 165–200 / 98–185 ms | 38–93 / 23–43 ms |
| Settings, open | 383 ms | 50–77 ms |
| Settings tabs | 20–36 ms | 0–60 ms |

Two causes. Settings, kept mounted hidden so the gear click is a fade only, was part of the panel's SwiftUI graph, so every click and animation frame anywhere in the panel also updated its six pages (measured: removing it alone cut Sessions clicks to about a third). It now lives in its own hosting view (`IsolatedHost`, `Views/IsolatedHost.swift`), built once and updated only by what it observes; while hidden it takes no clicks (`hitTest` returns nil, so hidden AppKit controls such as the Port stepper cannot catch a click meant for a dashboard tile) and exposes no accessibility elements. Second, every session row built its detail drawer twice (a visible copy and a hidden one to measure) whether open or not, so 15 rows carried 30 detail lists, including log viewers reloading on a timer, and unfolding ten idle rows built twenty. The drawer content now exists only while open or folding shut (0.4 s); it measures the visible copy and eases open from the first measure.

Dropdowns: the converter's format menu (MP4 ...) opened only on its title text, not the rest of its box. The whole box is now the label (`.menuStyle(.button)` with a plain button style). All other menus (Settings pickers, provider visibility) opened and closed on the first click; Esc closes an open menu without closing the panel.

Profiling note: `sample` reported the main thread idle during these stalls while `top` showed 95% CPU; `xcrun xctrace record --template 'Time Profiler' --attach <pid>` (and the `SwiftUI` template for per-view update counts) showed the real work. Recording with `screencapture -v` and reading frame times with `ffprobe` confirms what a user sees.

Test hooks (`App/PanelFrameLog.swift`, inert unless set): `MT_PANEL_TOP_LEFT="x,y"` pins the panel's top-left corner (Cocoa screen points) so scripts can click fixed coordinates even when the status item sits behind the notch; `MT_FRAME_LOG=<path>` appends `epoch delay_ms` for each late display frame while the panel is on screen.

Left as is: the first unfold of idle rows still builds those rows (about 125 ms for ten); Settings keeps the height of its tallest page, so short pages (Network) show empty space under them, by design (switching tabs never resizes the window).
