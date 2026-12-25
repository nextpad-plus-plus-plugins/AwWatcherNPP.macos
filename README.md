# AwWatcherNPP (macOS)

macOS port of **ActivityWatch for Notepad++** (`aw-watcher-notepadpp`) by
Filip Vrba (BSD 3-Clause; plugin integration originally adapted from the
WakaTime Notepad++ plugin by Alan Hamlett) for Nextpad++: records active
file, project and language heartbeats to a local
[ActivityWatch](https://activitywatch.net) server (loopback REST, normally
port 5600) while the editor is frontmost and the user is not idle. No
document contents are captured, and nothing leaves the machine.

The Windows plugin is C#/.NET 4.8; this is a clean ObjC++ rewrite of the
same behavior (~same heartbeat protocol, config format and privacy model).

## What's in the port

- **Protocol**: bucket create/verify (`app.editor.activity`,
  `aw-watcher-notepadpp_<hostname>`), heartbeats with `pulsetime` merging,
  interval restarts after gaps, 304/404 handling — matching the Windows
  client byte-for-byte where the server can tell.
- **Delivery**: one background sender preserves event order; bounded
  in-memory queue (drop-newest on overflow, the next event after a gap
  starts a new interval), 1→30 s exponential backoff while the server is
  away, backlog preserved across settings changes.
- **Sampling**: 1 s timer plus NPPN_FILESAVED / NPPN_BUFFERACTIVATED /
  NPPN_LANGCHANGED / SCN_CHARADDED / SCN_UPDATEUI / SCN_MODIFIED, throttled
  by the configured heartbeat interval.
- **Privacy controls**: strict/extended payload modes, individual
  file/project/language/filename/project-name toggles, custom
  extension→language overrides — identical semantics and validation rules.
- **Settings**: `AwWatcherNPP.json` in the host's plugin config directory,
  same PascalCase keys as Windows, so a config carried over from Windows
  loads unchanged. Invalid settings disable tracking and are never silently
  reset. Settings dialog (AppKit) mirrors the Windows form, including the
  editable language-override table and live endpoint preview.
- **Status & log**: Plugins → ActivityWatch → Status shows delivery state,
  queue depth and drops; a bounded `AwWatcherNPP.log` beside the config
  never contains paths or document contents.

## Deliberate divergences

- **Foreground/idle detection**: Windows uses `GetForegroundWindow` +
  `GetLastInputInfo`; here, foreground = the app is active
  (`NSApp.isActive`) and idle = seconds since the last session input event
  (`CGEventSourceSecondsSinceLastEventType`, no extra permissions). Same
  intent, OS-native signals.
- **Unsaved tabs**: on hosts before Nextpad++ 1.1.5 the tab name of an
  untitled buffer is not available to plugins, so unsaved-tab activity is
  skipped there; on 1.1.5+ unsaved tabs track with their tab label and
  `[unsaved]` titles, as on Windows. (Same binary, no gating needed — the
  fallback query simply starts answering.)
- **Hostname** comes from `gethostname(2)` (typically `name.local`), the
  same source other macOS ActivityWatch watchers use, so events land in a
  matching bucket family.
- `Process.Start` on the dashboard URL becomes `NSWorkspace openURL`.

## Build

```sh
cmake -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build -j8
cmake --install build
```

Universal (Apple Silicon + Intel), macOS 11+, version 1.0.0.

## Tests

- `tests/harness.mm` — 44 offline checks (tracker throttling, VCS-root
  resolution incl. worktree `.git` files, settings round-trip + validation,
  client protocol against a loopback mini aw-server, worker
  ordering/backoff/overflow).
- `probe/` — in-app probe + `PROBE.md` run recipe (9 checks).
