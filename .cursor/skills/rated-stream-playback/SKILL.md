---
name: rated-stream-playback
description: >-
  Start, verify, and seek Rated coach stream playback on an already-booted iOS
  Simulator. Use when the user asks to play/check/rewind a stream, load
  playback on the sim, or debug AVPlayer stalls vs coach streamd.
---

# Rated stream playback (sim)

Get **active** video playing in Rated on a local sim without cold-booting devices.

## Defaults

- **Hot-load only** — reuse the booted sim; do not erase/boot a new one.
- **Prefer local bytes for AVPlayer** — `file://` cache or SSH tunnel to streamd. Funnel is too slow for the Blu-ray rip (~0.2–1 MB/s vs ~2+ MB/s needed).
- **Proof** — screenshot + non-black center pixels, or Now Playing `Duration`/`ElapsedTime` with `PlaybackRate=1`.

## Topology

| Piece | Where | Notes |
|-------|--------|--------|
| `streamd` | coach `100.83.52.15:8021` | libtorrent → `/files/{hash}` ranges |
| API proxy | Funnel `…ts.net:8443/stream-files/{hash}` | fine for status; weak for playback |
| App | `com.iamjasonbian.rated` | `-play-stream <url>` opens fullscreen AVPlayer |
| Ready hash (CRA 1080p) | `8b4e24d853406ec09ceaeede854777ff0c7abcf3` | update when testing another title |

SSH: `jasonzb@coach-in-a-cave`. Tunnel if needed:

```bash
ssh -fN -o ExitOnForwardFailure=yes -L 18021:100.83.52.15:8021 jasonzb@coach-in-a-cave
```

## Play (happy path)

```bash
# from this skill directory (personal: ~/.cursor/skills/rated-stream-playback)
./scripts/play-on-sim.sh          # local file cache (preferred)
./scripts/play-on-sim.sh tunnel   # SSH tunnel → streamd
./scripts/play-on-sim.sh <url>
```

Manual equivalent:

1. Confirm coach: `curl -fsS http://127.0.0.1:18021/streams` (or Funnel `/streams/{hash}`) → `ready`.
2. Prefer local cache under the app container `Documents/cra.mp4` (or serve `/tmp/rated-stream-serve/cra.mp4`).
3. `simctl terminate` + `simctl launch … -play-stream <url>` on the **booted** UDID.
4. Wait ~6–10s; screenshot; require colorful/non-black center band (not the crossed-out play icon).

## Check

- Coach index `status=ready`, Funnel status has `url`.
- Sim: pause icon + advancing timecode, or logs with `PlaybackRate = 1` and real `ElapsedTime`.
- Black frame + `--:--` / `NSURLError -1008` ⇒ path too slow (Funnel) or bad mp4 (moov/offsets) — switch to tunnel/`file://`.

## Seek on open player

Controls visible: Swift/`CGEvent` click Simulator window **−10** N times (`N = seconds/10`), then center **Play**. Window via `CGWindowList` owner `Simulator`, name contains `iPhone`. Do not relaunch (that resets the pointer).

## Smooth playback (product)

1. App should hit streamd on **tailnet** (Tailscale Serve/ACL), not Funnel, for media.
2. Keep Funnel for status/POST if needed; rewrite play URL to tailnet or local cache.
3. Optional: lower-bitrate derivative for WAN; full rip for on-LAN/`file://`.

## Anti-patterns

- Booting a second sim or full clean install to “just play”
- Using Funnel `/stream-files` as the AVPlayer URL on a remote Mac
- Marking sparse/incomplete files ready (streamd must use complete+faststart checks)
