# AwWatcherNPP in-app probe

Asserts live heartbeat delivery end to end: plugin samples the open file →
worker POSTs to a mini aw-server the probe runs on `127.0.0.1:5666`.

## Prerequisites (before launching the app)

1. Install the plugin dylib:
   `plugins/AwWatcherNPP/AwWatcherNPP.dylib` (from `build/`).
2. Install the compiled probe:
   `plugins/AwProbe/AwProbe.dylib`.
3. Seed the plugin config so the plugin targets the test port with a 1 s
   heartbeat and an idle window that cannot trip during automation — write
   `plugins/Config/AwWatcherNPP.json`:

   ```json
   {"Enabled": true, "PayloadMode": "strict", "IncludeFile": true,
    "IncludeProjectPath": false, "IncludeLanguage": true,
    "IncludeFilename": false, "IncludeProjectName": false,
    "Port": 5600, "Testing": true, "FrequencySeconds": 1,
    "PulseTimeSeconds": 2, "IdleSeconds": 3600, "QueueCapacity": 1000,
    "Languages": {}}
   ```

   (`Testing: true` + default port = effective port **5666**.)
4. Fixtures: `mkdir -p /tmp/claude-502/aw-probe` and create
   `/tmp/claude-502/aw-probe/aw-test.c` (any contents; the probe overwrites).
5. The app must be FRONTMOST while the probe runs (the plugin samples only
   while active); `IdleSeconds: 3600` neutralizes the idle gate.

## Build the probe

```sh
clang++ -std=c++17 -fobjc-arc -ObjC++ -dynamiclib -O2 \
  -arch arm64 -arch x86_64 \
  -I ../../notepad-plus-plus-macos/src \
  -I ../../notepad-plus-plus-macos/scintilla/include \
  -I ../tests \
  -framework Cocoa AwProbe.mm -o AwProbe.dylib
```

(from `probe/`; already verified to compile.)

## Run

Launch the app frontmost, wait ~12 s for `/tmp/claude-502/aw-probe/aw-probe-done`,
then read `/tmp/claude-502/aw-probe/aw-probe.log`.

## Expected PASS list (9)

1. mini aw-server started on 127.0.0.1:5666
2. DOOPEN aw-test.c
3. bucket was created with the hostname bucket id
4. bucket type is app.editor.activity
5. at least two heartbeats arrived
6. first heartbeat starts an interval (pulsetime=0)
7. heartbeat data.file carries the open file
8. heartbeat title is the basename
9. heartbeat language is non-empty

`RESULT: ALL PASS` on the last line.

## Cleanup

Remove `plugins/AwProbe/`, `plugins/Config/AwWatcherNPP.json` (+ any
`AwWatcherNPP.log` beside it), and `/tmp/claude-502/aw-probe/`.
