# mac-orphan-cleaner

Kill only true orphaned WebKit processes on macOS, without killing live tabs.

## Why this exists

WebKit WebContent processes for a live tab and for a dead tab look identical from `ps`. CPU-delta and network checks cannot tell them apart (video decode overlaps orphan CPU, networking lives in a separate process). So this script does not guess per-process liveness alone.

## How it works (v3.3)

1. **Memory-pressure gate:** reclaimable memory (free + inactive + speculative) must be below 2 GB, otherwise the whole run is skipped. Live tabs are safe when memory is fine.
2. **Safari closed:** remaining Safari-owned WebContent is by definition orphaned. Ownership is checked with `launchctl procinfo` (responsible path), Mail and system services are never touched.
3. **Three run-level guards:** Safari frontmost, user active in the last 15 min (HID idle), or GPU busy in the last 12s — any one skips the run.
4. **Per-process kill:** only if CPU delta < 1s in 12s, RSS > 500 MB, age > 15 min.
5. **Swap fallback:** if swap grew since last run, kill all WebContent (original user rule, unchanged).

## Usage

```bash
# build the frontmost helper once
swiftc frontmost.swift -o ~/bin/frontmost
# dry run
./mac-webkit-cleanup.sh --dry-run
# run every 15 min via launchd (see script header for the plist)
```

Log: `~/webkit-cleanup.log`, swap baseline: `~/webkit-cleanup-swap.state`
