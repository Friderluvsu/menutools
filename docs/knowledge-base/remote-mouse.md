# Phone Mouse

Files: `Sources/MenuTools/Features/RemoteMouse/` — `RemoteMouseServer.swift` (server + `MouseInjector`), `RemoteMousePage.swift` (touchpad HTML), `RemoteMouseManager.swift` (settings, tunnel). UI: `RemoteMouseSettingsCard` in `SettingsTabView.swift`.

## Server
- `NWListener` on TCP 127.0.0.1:8765 only (`requiredLocalEndpoint`), `noDelay`. Own serial queue; events are posted from it.
- `GET /<token>` → page (`no-store`, `no-referrer`, connection closed). `GET /<token>/ws` with `Sec-WebSocket-Key` → 101 upgrade. Anything else → 404 / 405.
- WebSocket: masked client frames only, payload ≤ 4096, no 64-bit lengths; text = command, ping → pong, close → drop.
- Token: 16 chars, stored in `UserDefaults` `RemoteMouse.Token`. Other key: `RemoteMouse.Enabled`.

## Protocol (text frames)
| Command | Effect |
|---|---|
| `m dx dy` | Move by points (float); `leftMouseDragged` while held. Clamped to the display the cursor is on. |
| `s dx dy` | Pixel scroll (`wheel1 = dy`, `wheel2 = dx`), touchscreen direction. |
| `c l` / `c r` | Left / right click. Left clicks within 0.45 s raise `mouseEventClickState` (double, triple). |
| `d` / `u` | Left button down / up (drag). Released automatically on disconnect. |

## Page gestures
One finger moves (speed slider × light acceleration), tap = left click, two-finger move = scroll, two-finger tap = right click, double tap then move = drag. `L` holds the button, `R` right-clicks. Moves are coalesced per animation frame. Auto-reconnects every 1 s.

## Reach
One path for every network, home Wi-Fi included: `cloudflared tunnel --no-autoupdate --url http://127.0.0.1:8765`. The URL is parsed from its log (`https://*.trycloudflare.com`, not `api.`) and is new on each start. Requires `brew install cloudflared` and internet on both ends. Latency is higher than a direct LAN link. If the tunnel exits, the feature stops with "Tunnel stopped"; toggle Enabled to retry.

## Notes
- Needs Accessibility to post events (`CGPreflightPostEventAccess`); the card shows a grant button otherwise.
- Quick tunnels can fail if `~/.cloudflared/config.yml` defines a named tunnel.
