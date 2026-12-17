# Window layouts

Code: `Features/WindowManager/WindowLayouts.swift` (model, `WindowLayoutManager`, engine) and `Views/Components/WindowLayoutsPage.swift` (Settings page, dashboard strip, zone menu).

## Model
- `LayoutZone`: `x`, `y`, `w`, `h` in units of the screen's visible area (0…1, origin top-left), `bundleID`, `appName`.
- `WindowLayoutPreset`: `id`, `name`, `zones`. Saved as JSON in UserDefaults `WindowLayoutPresets`.
- `LayoutTemplate`: halves, ⅓+⅔, ⅔+⅓, thirds, ½ + two, 2×2, full.
- The draft (the editor's zones) is in memory only.

## Screen
The target is the screen under the pointer at the time of the action. Its `visibleFrame` (no menu bar, no Dock) is converted to Accessibility coordinates (origin at the top-left of the primary screen). A zone's rectangle is rounded to whole points. No gaps between zones.

## Editor (Settings → Windows → Layouts)
- The small screen keeps the aspect of the visible area (clamped 1.2–2.4). Zones are drawn back to front.
- The dashed outline is the current window: the focused window of the last app activated that is not MenuTools (`NSWorkspace.didActivateApplicationNotification`). Its frame is read once when the page appears. While a zone is hovered the outline shows that zone.
- Zone menu: "Move <app> here" (sets that window's frame, focus does not change), running apps, "Other app…" (open panel on `/Applications`; the panel is reopened after it), Clear, Remove zone.
- Camera button: `CGWindowListCopyWindowInfo` on-screen windows, layer 0, regular apps, centre inside the visible area, at least 200×120 pt, front to back, at most 6. Edges within 3% of a twelfth snap to it. A window at least 85% under the ones in front is left out. No Accessibility and no window titles are read.
- Save keeps only zones with an app. An empty name becomes "App + App". A preset with the same name is replaced. A preset row's slider button loads it back into the editor.

## Apply
1. Each bundle id that is not running is launched with `NSWorkspace.openApplication` (`activates = false`). An id with no installed app is reported as "Not installed".
2. On the `MenuTools.WindowLayout` queue, per zone: wait for the app's window (0.15 s steps; 12 s for a launched app, 4 s otherwise). A hidden app is unhidden. A running app with no window is opened once more after 0.3 s, which makes most apps show one. Windows are the app's `AXStandardWindow`s, front to back; the n-th zone of the same app takes its n-th window.
3. The window is un-minimized, taken out of full screen (1 s wait), then position, size, position are set.
4. Launched apps get their frame set again 0.6 s later (many restore their saved frame after the first window shows).
5. Back to front: `AXRaise` on the window and `AXFrontmost` on the app, so the first zone's app ends in front.

Only one apply runs at a time. Results show in the page's status line.

## Limits
- Apps with a minimum window size larger than the zone keep their minimum.
- A second window is never created: a second zone for an app with one window reports "No window".
- Not checked live in the session that wrote it: launching closed apps, full-screen exit and multi-display placement need a manual run.
