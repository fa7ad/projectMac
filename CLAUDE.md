# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A native macOS music visualizer (SwiftUI + AppKit). It taps any running app's audio
output via a CoreAudio process tap (macOS 14.2+, `AudioHardwareCreateProcessTap`) and
feeds the PCM into libprojectM 4.x (built from source for OpenGL ES, called directly from
Swift via a C bridging header) for MilkDrop-style rendering, through ANGLE (OpenGL ES on
Metal), with frames put on screen by Metal. This is a personal build, not intended for
general use.

## Commands

All build scripts live in `scripts/` and source `scripts/lib.sh`. Put anything more
than one script needs in `lib.sh` rather than duplicating it. Every script works from
any working directory.

Build (regenerates the Xcode project via XcodeGen, then builds):
```bash
./scripts/build.sh              # Debug
./scripts/build.sh Release      # Release
./scripts/build.sh --unsigned   # skip code signing (what CI uses)
./scripts/build.sh --with-deps  # build libprojectM + fetch resources first
./scripts/build.sh --run        # launch the app after building
./scripts/build.sh --help
```

`project.yml` is the source of truth for the Xcode project. Never hand-edit
`projectMac.xcodeproj`, edit `project.yml` and re-run `xcodegen generate` (or
`scripts/build.sh`, which does this automatically).

Fetch preset/texture assets (not vendored, gitignored, run once before first build or
whenever presets need refreshing):
```bash
./scripts/fetch-resources.sh
```
`scripts/build.sh` and `scripts/package.sh` call this automatically when the directories
are missing (`ensure_resources` in `scripts/lib.sh`). The guard tests directory
*existence*, not contents — CI relies on that to skip the fetch with empty placeholders.

Update the vendored SPFKTempo tempo engine (`SceneStream/SPFKTempo/`, pinned in
`scripts/spfktempo.rev`):
```bash
./scripts/sync-spfktempo.sh --check   # has upstream moved?
./scripts/sync-spfktempo.sh [rev]     # pull it in, then build and re-test tempo
```
It replaces the upstream files and keeps our `BpmDetection+Live.swift`, which reads the
engine's internal state, so an upstream rename surfaces as a compile error there.

Package a Release build into `dist/`:
```bash
./scripts/package.sh [version]            # DMG (version defaults to `git describe`)
./scripts/package.sh [version] --no-dmg   # projectMac-<version>.app instead
./scripts/package.sh --install            # also replace /Applications/projectMac.app
./scripts/package.sh v1.0.0 --sign-notarize  # Developer ID + notarized + stapled DMG
```
Pushing a `v*` tag runs `scripts/package.sh` in CI
(`.github/workflows/release.yml`) and attaches the DMG to a GitHub Release. That DMG is ad-hoc signed; for a public release, run
`--sign-notarize` locally and replace it (`gh release upload <tag> <dmg> --clobber`).
`.github/workflows/build.yml` runs on every push/PR to `main` as a compile-only check
(`scripts/build.sh --unsigned`). Both workflows share libprojectM's build/cache step via
the `.github/actions/setup-build` composite action.

There is no automated test suite in this project (no test target in `project.yml`).
Verification is interactive: build, run via `open projectMac.xcodeproj` or
`scripts/build.sh` + launch, and exercise the feature by hand (audio tap selection,
preset navigation, settings, fullscreen).

libprojectM comes from upstream master: `PROJECTM_REPO`/`PROJECTM_REF` in `scripts/lib.sh`.
It needs projectm#1044 (batched custom-shape draw calls; one preset went from 15 to ~58 fps on
macOS's OpenGL-over-Metal layer), so don't pin it to a release older than that. `deps.sh`
fetches that ref and checks it out detached.

Both native dependencies must be built from source into `$PREFIX` (default `/usr/local`)
before the app can link. `./scripts/deps.sh` does it (set `PREFIX` to install elsewhere,
`DEPLOYMENT_TARGET` to change the minimum OS; needs `brew install cmake ninja glm`):
- libprojectM 4.x (Homebrew's `projectm` cask is 3.1.x with an old C++ API): clones/updates
  `vendor/projectm`, builds it static, *for OpenGL ES* (`ENABLE_GLES`), with the playlist
  library.
- ANGLE (OpenGL ES on Metal): vcpkg's `angle[metal]` port, static, at the vcpkg commit
  pinned as `VCPKG_REF` in `scripts/lib.sh` (the port pins ANGLE's revision; bump it to
  update ANGLE). vcpkg's own default macOS triplet targets the build machine's OS, hence
  `scripts/triplets/arm64-osx-projectmac.cmake` (static, `DEPLOYMENT_TARGET`). It installs
  the `EGL`/`GLES2`/`GLES3`/`KHR` headers and `libEGL_angle.a`, `libGLESv2_angle.a`,
  `libANGLE.a` (renamed from vcpkg's `ANGLE.a` so `-l` finds it), but not vcpkg's static
  `libz.a`, which would shadow the system zlib in `$PREFIX/lib`; the app links the
  system's `-lz`.

The CI composite action `.github/actions/setup-build` runs the same script, so the build
invocations live in one place only. Its cache key is the projectM ref's commit SHA, the
vcpkg commit, and a hash of `deps.sh` and the triplet. Switching to ANGLE was measured
first (render time per frame at 1280×720, M4 Pro, CGL → ANGLE): idle 1.25 → 0.51 ms, ants
on acid 11.4 → 2.6 ms, phlegmployant 54 → 8.1 ms (commit `bc5bdb4` has the benchmark).

`project.yml` writes its search paths as `$(PROJECTM_PREFIX)/{include,lib}` and
`xcode_build` passes `PROJECTM_PREFIX=$PREFIX` on the xcodebuild command line, so
`PREFIX` is the only knob. CI must keep it off `/usr/local`: `actions/cache` restores
without sudo, so caching a `/usr/local` prefix fails extraction on every run
(`Cannot mkdir: Permission denied`) and rebuilds the library each time.

## Architecture

### Threading model: the most important constraint in this codebase

Three threads touch shared state, each with different rules:

- **Main thread (SwiftUI/AppKit)**: menu commands, `@Observable` state updates,
  `AppCoordinator`, settings changes.
- **Render thread** (`ProjectMGLView.startDisplayLink`: its own high-priority thread and run
  loop running a *screen's* `CADisplayLink`, `NSScreen.displayLink(target:selector:)`; a
  view's link can stop while the view is covered, and the borderless cover covers the main
  window, so that would freeze every window): calls
  `AudioFeed.drainInto()` then `projectm_opengl_render_frame_fbo()`, then presents the
  frame with Metal. Every GL call, on any thread, goes inside `GLContext.withCurrent`: an
  EGL context can be current on only one thread at a time (unlike CGL), so that makes it
  current, holds the context's lock, and releases it again. It must never touch
  AppKit/SwiftUI directly (hence `DispatchQueue.main.async` when updating `RenderStats`).
  `renderFrame` and its helpers are `nonisolated`, and the view state they share is
  `nonisolated(unsafe)` (safe by construction, see the comment on `ProjectMGLView`): the link
  calls an `@objc` selector, and Swift checks at runtime that a main-actor method really runs
  on main, so they can't stay main-actor isolated.
- **CoreAudio HAL I/O thread** (real-time, in `ProcessTapController`'s IOProc callback):
  zero allocations, zero Objective-C messaging, zero locks/blocking. Samples are written
  into `AudioFeed`'s lock-free SPSC ring buffer (single-producer: IOProc; single-consumer:
  render thread) rather than processed synchronously.

Any change touching audio capture or rendering needs to respect which thread it runs on.

### Core flow

```
CoreAudio HAL I/O thread (process tap) → AudioFeed ring buffer → render thread → projectm_pcm_add_float → projectm_opengl_render_frame_fbo (GL ES via ANGLE, into
the scene texture) → MTLSharedEvent handoff (GPU-side) → MetalPresenter (one Metal command
buffer: the main window and every mirror)
```

`PresetManager` calls (`nextPreset`/`prevPreset`/etc.) run inside the same
`GLContext.withCurrent` the render loop uses, since they can trigger preset loads that
touch GL resources; this avoids racing the render on the render thread. Playlist
calls must only happen on the main thread.

### Key types and where state lives

- **`AppCoordinator`** (`AppCoordinator.swift`): the central `@Observable` hub. Created
  once at app launch; owns `AudioAppMonitor`, `AudioFeed`, and `RenderStats`
  immediately. Its `PresetManager` is `nil` until `ProjectMGLView.setUp()` runs (the first
  time the view is in a window; it creates the GL context), at which point the view calls
  `coordinator.attach(presetManager:)`. Both the `NSViewRepresentable` and the SwiftUI
  `.commands` menu block read this same instance, so bare-key shortcuts (handled in
  `ProjectMGLView.keyDown`) and menu shortcuts drive identical state without duplication.
  Startup order in `setUp()` matters: `attach()` wires the preset-changed
  callback *before* `PresetManager.start()` loads the first preset (so the initial load
  is observed, not just later next/prev calls), and `applyPersistedSettings()` runs
  *after* `start()` (so the playlist already exists when settings like shuffle apply).
  Because one coordinator holds exactly one `PresetManager`, the app is a single-window
  app: `projectMacApp` uses a `Window` scene (not `WindowGroup`) and disables window
  tabbing, so no second `ProjectMGLView` can make a second projectM (mirror windows are not
  `ProjectMGLView`s and only present its texture).

- **`SceneGL` module** (`SceneGL/`, a static library target in `project.yml`, linked into the
  app): *every* GL and EGL call lives here, and nowhere in the app target. AppKit, QuartzCore
  and CoreVideo pull Apple's deprecated OpenGL headers into any target that imports them,
  and since the whole target shares one Clang context (the bridging header), Clang merges
  those declarations with ANGLE's: the calls still link to ANGLE, but they carry Apple's
  deprecation and its view of the API. SceneGL imports only `Foundation`, `Metal`, `os` and
  `CANGLE` (`SceneGL/CANGLE/module.modulemap` over ANGLE's EGL/GLES3 headers, with the
  extension prototypes on), `internal`ly, and its public API uses Swift types only, so the
  app needs no GL headers at all. Never import AppKit, QuartzCore or CoreVideo in it. Meant
  to be shared with the iOS app. It holds `GLContext`, `SceneTexture` (incl. `upload` for
  the test pattern) and `SceneSampler` (the 32×32 OSC readback).

- **`GLContext` + `SceneTexture`** (`SceneGL/`): the one OpenGL ES 3.0
  context, ANGLE on its Metal backend, with *no window surface* (surfaceless). Its Metal
  device is ANGLE's (queried via `EGL_ANGLE_device_metal`). `SceneTexture` is a Metal
  texture (`rgba8Unorm`, private) that GL also sees, through an EGLImage
  (`EGL_ANGLE_metal_texture_client_buffer` + `glEGLImageTargetTexture2DOES`), attached to
  an FBO projectM renders into. GL row 0 is Metal row 0, so the bottom of the picture is
  row 0 in both; the presenter's uv is in those terms and needs no flip (the span test
  pattern's corners confirm it). Create and drop `SceneTexture`s inside `withCurrent`.
  This ANGLE has no float window configs or colour-space extensions, which is why frames
  reach the screen through Metal rather than EGL window surfaces (HDR needs both).

- **`MetalPresenter`** (`Rendering/MetalPresenter.swift`): draws (a `SceneRegion` of) the
  scene texture, aspect-filled, into a view's `CAMetalLayer`, as one fullscreen triangle,
  with the HDR boost in the same shader. Its shader is a Swift string compiled at launch
  (`makeLibrary(source:)`), not a `.metal` file: Xcode now ships the Metal toolchain as a
  separate download, and this keeps building (and CI) free of it. ANGLE renders on its own
  Metal command queue, so the scene is handed between the two queues on the GPU through one
  `MTLSharedEvent` (`GLContext.signal`/`wait`, `EGL_ANGLE_metal_shared_event_sync`), with no
  CPU wait: GL signals `frameValue + 1` once the scene is drawn, the presenter's command
  buffer waits for it and signals `frameValue + 2` once it's done reading, and the next
  frame's GL waits (`eglWaitSync`) for that before drawing into the scene again. The GL wait
  is only issued for a value whose command buffer was committed (`metalDoneValue`), or a
  failed frame would stall GL forever. With OSC broadcasting on, `glReadPixels` still syncs
  the CPU each frame (a PBO would fix that if it ever matters). Layers are configured
  (`configure`) and sized (`resize`, drawable = backing size) on the main thread; the render
  thread only calls `nextDrawable`.

- **`ProjectMGLView`** (`Rendering/ProjectMGLView.swift`): a layer-backed `NSView` (its
  layer is a `CAMetalLayer`) owning the `GLContext`, the `projectm_handle` (created with
  `projectm_create_with_opengl_load_proc` and `eglGetProcAddress`), the scene texture, the
  display link, and input handling: keyboard
  shortcuts (`N`/`P`/`R`/`F`/`D`/`Q`/arrows/Escape, handled by the shared
  `handleVisualizerKey` in `Rendering/VisualizerKeys.swift`, which mirror windows call too) plus
  double-click to toggle fullscreen. Wrapped for SwiftUI via
  `ProjectMViewRepresentable`. `projectm_set_fps` is set once to a fixed `60` at
  creation, it's purely informational (fed to presets for their own calculations) and
  doesn't throttle the actual render cadence, which the display link drives at the
  display's native rate regardless.

- **Scene texture + `MirrorController`** (`Rendering/`): `ProjectMGLView` renders projectM
  into the scene texture (`projectm_opengl_render_frame_fbo`), then presents it to the
  window; color sampling reads that texture too (a GL blit down to 32×32 + `glReadPixels`).
  `MirrorController` mirrors it into extra
  ordinary windows (Display > New Mirror Window): drag one to another display and
  fullscreen it there (`F`/double-click). Each is a `MirrorGLView` with its own
  `CAMetalLayer`; the render thread presents an aspect-*fill* (centre-cropped) copy of its
  region into each, in the same command buffer as the main window (no GL, no shared
  contexts). The scene renders once, at the main window's shape grown to cover the
  largest mirror (`coverFactor`, so no mirror upscales; span uses its canvas instead); with `borderlessMode` (Settings: off / mirrors and span windows / all windows) `F`/double-click on a mirror instead
  resizes it to the whole screen frame at `.mainMenu + 1` while the app is active (covers the notch; drops to
  `.normal` when another app activates, so Cmd-Tab works; `MirrorWindow`
  overrides `canBecomeKey` and re-takes first responder, or `F` stops working); presets, audio and OSC stay single. A new mirror on another display goes straight to
  fullscreen. Mirrors the user opened are saved at quit (`savedMirrors`: display, windowed
  frame, fullscreen) and reopened at launch; one whose display is gone goes to a display
  with no window of ours, or is dropped. The *main* window gets
  borderless the same way, indirectly (`toggleMainFullscreen`; only in "all windows" mode, otherwise
  it uses native fullscreen): it's a SwiftUI window, so it
  can't be made `.borderless` and still be key, and a titled window can't cover the notch band
  (AppKit keeps it below it). So a borderless `MirrorWindow` (`isMainCover`) covers the main
  window's display showing its slice of the scene, and the main window stays underneath;
  closing the cover leaves "fullscreen". `ProjectMGLView` answers `toggleFullScreen:` itself and rebinds the green
  button, so the View menu item and the button follow the setting like F and double-click do. The overlays (`VisualizerOverlays`: debug, loading, audio error)
  are shown over it by a transparent child window hosting the same SwiftUI view, centred (a
  subview over the old `NSOpenGLView` ended up under its surface; over the Metal layer a
  subview would now work. A hosting view as the child's content view would shrink the
  window to its content, hence the container view).
  **Span mode** (Display > Span Across Displays, `MirrorController.setSpan`): the scene becomes
  one canvas; each display gets a `SceneRegion` slice of it, per the "Span layout" setting
  (`spanLayout`): `displays` (default) puts displays side by side at equal height, ordered by
  `frame.minX`, so nothing is cropped or empty; `arrangement` uses the `NSScreen` frames from
  System Settings (vertical offsets and gaps honoured, uncovered canvas not shown). Either way
  the canvas is the bounding box at the sharpest display's pixel density, and points are not
  physical sizes (no mm-based layout; judged not worth it). Span mode
  adopts the mirror windows the user opened on each other display (workflow: open mirrors,
  fullscreen them, fullscreen the main window, then span; `releaseSpanWindows` gives adopted
  windows their whole picture back) and only creates its own mirror for a display
  with none (`isSpanOwned`). That one is an ordinary mirror in every respect except that span
  closes it: it enters fullscreen through the same `toggleFullScreen` override, so the
  borderless setting decides borderless vs native Space (native leaves the black band under
  the notch), it follows the setting when flipped, and `F`/`Esc` work on it). `buildSpan` reconciles windows against
  one signature (layout, frames, tuning, adoptable mirrors, declined displays), so re-slicing
  never recreates windows needlessly. If the user closes a mirror while spanning, that display
  is "declined" (`spanDeclined`) and gets no replacement until span is toggled off and on. Per-display sizing (Settings > Span tuning, keyed by `NSScreen.spanKey`, a
  display UUID), applied in `tuned(_:screens:)`: first an automatic real-size factor
  (`physicalFactors`, from each display's reported EDID width per point, reference = the
  display with the smallest points; off via `spanPhysicalSize`, skipped if any display reports
  no size), then the user's picture size and vertical and horizontal shift on top (horizontal shift is the bezel/gap compensation: canvas between shifted slices is simply not shown). Slices grow away from the
  seam horizontally and upward from the bottom edge vertically (arrangements are
  bottom-aligned by default; growing about the centre made a 90% size need a +5% shift); a tuning-only change moves slices without rebuilding windows. The main
  window draws its own slice (`ProjectMGLView` reads `mirrorController.mainRegion`/`spanCanvas`
  inside the GL context), other displays get borderless span mirrors that `F` closes. Re-sliced
  when displays or the main window's display change. Display > Span Test Pattern
  (`SpanTestPattern`) replaces the preset on the scene texture with a grid and corner-to-corner
  diagonals, to judge seam alignment by eye through the exact same canvas/slice path. Earlier
  attempts at screen-bound overlay windows either covered the display or sank behind
  other apps, so don't go back to that.

- **HDR output** (`Rendering/HDR.swift`, opt-in, Settings, restart required; toggling
  it offers to relaunch, `AppCoordinator.relaunch`): with `hdrEnabled` every view's
  `CAMetalLayer` is `rgba16Float` + `wantsExtendedDynamicRangeContent` + an extended
  *linear* sRGB colour space (`MetalPresenter.configure`), and `MetalPresenter`'s shader
  (peak > 0): decodes sRGB to linear, then a luma-gated highlight gain up to
  `HDR.peak` (the "HDR boost" percentage of the display's headroom; blacks unchanged).
  Presets are 0...1, so the gain is what produces values above SDR white. The cap is the
  display's *potential* headroom (`maximumPotentialExtendedDynamicRangeColorComponentValue`,
  1 on SDR displays), not the current grant: where macOS grants less, the excess clips,
  and the user prefers that brighter-highlights look to no boost. The grant depends on the
  link: the LG UltraFine 4K over HDMI (no 10-bit at 4K60) never gets above 1, over
  USB-C/Thunderbolt it gets ~2.1 (potential 4), even at full brightness and with a DCI-P3
  profile; the built-in XDR grants up to 16 as its brightness goes down. (With the old
  `NSOpenGLView`, `wantsExtendedDynamicRangeOpenGLSurface` had to be set before the GL
  surface existed, or HDR seemed to depend on which display the window started on; the
  Metal layers are configured up front, so that's gone.) The debug overlay (`D`) shows granted/max per
  display. A 1 s main-thread timer reads it per window (main view and each mirror, which
  can move displays) into an `AtomicFloat` the render thread reads. It is not true 10-bit
  HDR: projectM renders into RGBA8 targets (upstream projectm#1024), so the gain stretches
  8-bit steps, hence "8-bit boost" in Settings/README; once that lands, make
  `SceneTexture` `rgba16Float` and drop the label. `HDR.isActive` is read once at launch
  (layers and the presenter's pipeline are set up for it), so mirrors use it too; making
  it live-switchable is not a goal.

- **`PresetMenu`** (`Presets/PresetMenu.swift`): search and browse for presets, appended to
  the SwiftUI-declared `CommandMenu("Presets")` (which holds next/prev/random). SwiftUI menus
  can't hold a text field, hence AppKit: an `NSSearchField` menu item whose matches are
  inserted live under it (Return picks the first), and Browse > one submenu per preset
  directory, filled only when opened. Don't make it a top-level item of our own: SwiftUI
  rebuilds the main menu on every key event and drops foreign items, which made the whole
  menu flicker in and out of the bar. Appended items are likewise wiped by those rebuilds, so
  `attach()` re-adds them whenever the menu bar starts tracking (and on main-menu changes);
  the host item itself is SwiftUI's and never vanishes. Re-reads the playlist on every open
  since shuffle changes indices.
- **`PresetManager`** (`Presets/PresetManager.swift`): owns the
  `projectm_playlist_handle` for one `projectm_handle` instance; runs
  next/prev/random/settings calls inside `GLContext.withCurrent`.

- **`ProcessTapController` + `TapResources`** (`Audio/`): tap lifecycle for one PID.
  Mute behavior is `.unmuted`: the tapped app keeps playing through its own normal
  output path untouched; the wrapping aggregate device exists only to give the tap's
  IOProc a clock source. `TapResources.destroy()` has a strict teardown order (stop
  device proc, destroy IOProc ID, destroy aggregate device, destroy process tap);
  violating it can leak HAL resources or crash on shutdown.

- **`AudioAppMonitor`** (`Audio/AudioAppMonitor.swift`): enumerates apps currently
  producing audio via `kAudioHardwarePropertyProcessObjectList`, debounced (50ms) since
  the HAL can fire the change notification several times in quick succession.

- **`AudioFeed`** (`Audio/AudioFeed.swift`): the lock-free SPSC ring buffer bridging
  the HAL I/O thread to the render thread. Drops samples on overflow rather than
  blocking, since visual latency from a full buffer isn't worth a real-time stall. Holds
  16384 frames (~370ms) and `drainInto` takes everything queued each frame, not
  projectM's 480-frame max: a cap there starved the drain (~35% of audio dropped) and
  wrecked tempo; projectM only keeps its newest 576 samples, so extra is harmless. Its
  read/write indices are `Synchronization.Atomic` with release/acquire ordering, so the
  sample stores an index publishes are visible before the index itself is — this is why
  the deployment target is 15.0 rather than the 14.2 that process taps alone would need.

- **`AppSettingsKeys`** (`Settings/AppSettingsKeys.swift`): single source of truth for
  UserDefaults keys and defaults, shared between `SettingsView`'s `@AppStorage`
  properties and `AppCoordinator.applyPersistedSettings()` so the two can't drift.
  Registered via `UserDefaults.standard.register(defaults:)` in `projectMacApp.init()`.

- **`Bridge/projectm-bridge.h`**: the C bridging header importing libprojectM's C API
  (`core.h`, `render_opengl.h`, `audio.h`, `parameters.h`, `playlist.h`), which include no
  GL headers; deliberately no GL here (see `SceneGL`). This is how Swift calls libprojectM
  directly with no Obj-C++ shim. The app target (not the project level, which SceneGL
  inherits) sets the bridging header and links projectM and ANGLE
  (`-lEGL_angle -lGLESv2_angle -lANGLE -lz`) plus Metal, QuartzCore, IOSurface and IOKit;
  not OpenGL.framework. `SWIFT_INCLUDE_PATHS` (project level) points at `SceneGL/CANGLE`
  for both targets.

- **`SceneStream/`** (`BeatDetector.swift`, `VisualOnsetDetector.swift`,
  `AudioBandAnalyzer.swift`, `DominantColor.swift`, `SceneReducer.swift`,
  `SceneStreamBroadcaster.swift`): streams tempo/phase (audio- and visual-derived),
  dominant-color, and frequency-band state as OSC messages over UDP
  (sent to `127.0.0.1:9000` by default; a single `ip:port` string in Settings, unvalidated, e.g. a LAN device) for any OSC-aware process to consume — e.g. Chataigne
  bridging to smart-home lighting, TouchDesigner, or another music-reactive consumer.
  Deliberately a generic OSC source with no consumer-specific logic: it broadcasts both
  audio- and visual-derived rate estimates side by side (a preset's on-screen cut rate
  often doesn't track the song's BPM) and lets each consumer arbitrate which to trust.
  Toggled by the "Broadcast" setting (off by default). Each frame's messages go out as one
  OSC bundle (a single datagram; `/projectmac/preset/name` is capped at 200 chars to keep it
  under the MTU; `EAGAIN` from the non-blocking socket is an intended drop, not surfaced).
  Addresses:
  `/projectmac/tempo/bpm`, `/projectmac/tempo/phase` (audio-side, from `BeatDetector`);
  `/projectmac/visual/bpm`, `/projectmac/visual/phase`, `/projectmac/visual/onset` (bang,
  visual-side, from `VisualOnsetDetector`); `/projectmac/scene/vibrant`,
  `/projectmac/scene/muted`, `/projectmac/scene/average` (h/s/v floats, 0.0-1.0, hue as a
  fraction of the circle — from `DominantColor`'s k-means); `/projectmac/scene/brightness`
  (Rec. 709 luma, 0.0-1.0 — not the same as HSV's `v`); `/projectmac/audio/bass`,
  `/projectmac/audio/mid`, `/projectmac/audio/treble` (FFT band energy, 0.0-1.0, from
  `AudioBandAnalyzer`); `/projectmac/preset/changed` (bang) + `/projectmac/preset/name`
  (string), forwarded from `PresetManager.onPresetChanged` on every preset switch. Raw RGB
  is not on the wire at all — HSV is what real downstream lighting protocols (DMX, Hue)
  want directly.
  - `BeatDetector`: two jobs, both on `SceneReducer`'s queue. Onsets: a causal
    energy-threshold detector (12ms blocks, rolling mean+stddev, refractory period)
    that drives `phase`. Tempo: the vendored SPFKTempo engine (`SceneStream/SPFKTempo/`,
    MIT, three-band spectral flux + autocorrelation + comb scoring) over a sliding 8s
    window, re-estimated twice a second, searched 40-300bpm, octave-folded into
    80-160 and held until a different estimate repeats 4 times (~2s). Tempo is timed by counting samples, so
    it needs the tap's real rate (`AudioFeed.sampleRate`) and every block, in order.
    The render thread hands each frame's drained PCM to `SceneReducer.pushAudio`, which
    is never dropped (unlike `processFrame`) and is reset via `resetAudio()` when
    broadcasting is re-enabled.
  - `SceneSampler.read` (SceneGL, called from `ProjectMGLView.renderFrame`) is the only GL-bound step
    (`glBlitFramebuffer` + `glReadPixels` into its 32×32 target) and
    (plus copying the frame's PCM) is all that still runs on the render thread; everything downstream of that
    raw pixel array — black-level exclusion, k-means, frame-diff, phase, FFT band
    split, OSC send — runs on `SceneReducer`'s own dedicated serial background queue,
    off the render thread entirely. `renderFrame` hands the pixel array to
    `SceneReducer.processFrame`, which reads the beat detector's BPM/phase on its own queue and drops
    (rather than backlogs) a frame's work if the queue is still busy with the
    previous one, via an `Atomic<Bool>` in-flight flag — the same "drop rather than
    block" policy `AudioFeed` uses for ring-buffer overflow.
  - `VisualOnsetDetector`: same detection shape as `BeatDetector` (rolling
    mean+stddev threshold, refractory period, rolling-median BPM/phase) but reduced
    from a per-frame mean-RGB frame-diff energy scalar instead of streaming audio
    blocks — kept as its own class since the two inputs are structurally different.
    Lives entirely on `SceneReducer`'s queue.
  - `DominantColor`: k-means (k=3) over the readback texels, RGB space, after
    discarding near-black texels (Ambilight/Hyperion-style black-level exclusion so a
    mostly-black MilkDrop frame doesn't waste clusters on the background). `vibrant`
    maximizes population×saturation (avoids returning something drab); `muted` is the
    largest surviving cluster by population. HSV conversion happens once, after
    selection, not per texel. The flat average (`average`) is also computed here and
    converted to HSV, replacing the old raw-RGB reduction.
  - `AudioBandAnalyzer`: bass/mid/treble via `vDSP_fft_zrip` (Accelerate — linked as
    its own framework dependency in `project.yml`) over a Hann-windowed downmix of the
    same PCM `BeatDetector` sees; runs entirely on `SceneReducer`'s queue.

### Signing & entitlements

Process taps require App Sandbox off and the
`com.apple.security.device.audio-input` entitlement; both already configured in
`project.yml`/`projectMac.entitlements`.

`Config/Signing.xcconfig` defaults to ad-hoc signing and optionally includes
`Config/Local.xcconfig` (gitignored, copied from `.example`) for a real team ID.

Keep signing settings out of `project.yml` — they get baked into the committed
`project.pbxproj`, and a project-level build setting there outranks the target's
xcconfig, so it would override `Local.xcconfig` instead of being overridden by it.
