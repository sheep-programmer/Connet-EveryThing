macOS capture bridge
====================

`Capture.swift` exposes only the C functions in `capture.h`. Cargo's `build.rs`
compiles it with the locally installed Xcode `swiftc` and archives it with `ar`.
No package-manager or downloaded Swift dependencies are needed. Other targets
return from the build script before invoking Xcode.

The screen preflight uses `CGPreflightScreenCaptureAccess` (macOS 10.15). The
system audio path uses ScreenCaptureKit's `capturesAudio`, `sampleRate` and
`channelCount` (macOS 13). Every SCK use is behind an availability guard. Audio
fails closed on older systems. The bridge never calls a request-access API.
Source enumeration is attempted only after a successful screen preflight; it
does not open an audio input. The audio path registers only `.audio` output.
On macOS 15+ `captureMicrophone` is explicitly disabled.
`excludesCurrentProcessAudio` is true: audio played by this CET process is
excluded so received remote audio cannot be captured and sent back during
mutual control. Playback in another process (including the acceptance test's
`afplay` source) remains eligible.

Screen frames
-------------

Frames also require macOS 13+ and existing screen-recording authorization.
macOS 14+ uses `SCScreenshotManager.captureImage`; macOS 13 uses the first
complete `.screen` sample from `SCStream`, converted with VideoToolbox.
The main display is selected when present among shareable displays, otherwise
an actual shareable display is selected. There is no `screencapture`, `sips`,
shell command, temporary image file, or child-exit-status dependency in this
path. This matters inside Flutter/Dart, whose SIGCHLD handling can reap Rust
subprocesses before `Command::try_wait` observes them.

CoreGraphics scales the owned image with both axes at most 1280 pixels and
ImageIO produces a complete JPEG with its real dimensions. The output limit
is `min(requested_limit, 1200000)` bytes, matching the API frame ceiling. The
encoder tries smaller images/quality within a fixed set and fails if no
complete JPEG fits. It never returns a truncated image or a placeholder.
The frame ABI resets length and dimensions to zero on failure.

Only worker threads can capture. The four-second deadline covers source
discovery, acquisition and JPEG encoding; a macOS 13 stream has a separate
two-second maximum stop-acknowledgement wait. Authorization is rechecked
before discovery/start, on each sample/completion, while waiting (100 ms),
through encoding and before publication. Timeout/revocation seals the owned
state; late discovery cannot start capture and late one-shot pixels are
discarded. The streaming path synchronously detaches output, then stops after
start completion, including a late start after the caller's timeout. A failed
or absent stop acknowledgement returns an error. No asynchronous closure holds
Rust output pointers. The core must still validate the session's authorization
epoch before delivering the result.

System playback
---------------

Support is a fast, synchronous, thread-independent prerequisite check. Each
call reads the macOS version, `CGPreflightScreenCaptureAccess`, and the active
display count from `CGGetActiveDisplayList`. It does not enumerate SCK sources,
open a stream, dispatch callbacks, wait, or cache authorization. CoreInfo and
Workspace can call it from the main thread. The support ABI's former timeout
parameter is retained for compatibility and ignored for all values; Rust passes
zero. Success means these prerequisites are met, not that a shareable source
has already been opened.

Only capture requires a worker thread; main-thread capture fails explicitly.
Capture performs the real SCShareableContent enumeration after checking
existing authorization. Missing shareable sources, enumeration failure,
revocation, stream startup failure or absent audio samples produce a runtime
error. Capture uses a `(seconds + 5)` second deadline, including discovery, plus
at most two seconds to acknowledge stopping.

The bridge owns its callback state and PCM buffer. It never retains the
caller's pointer. The maximum accepted duration is 30 seconds, with at most
`seconds * 192000` PCM bytes (also bounded by 8 MiB). Native Float32 planar or
interleaved samples are converted to interleaved signed little-endian 16-bit
stereo, with no resampling or microphone fallback. Invalid formats and
non-finite samples fail. Real captured silence is valid; absent samples are an
error.

Timeout, delegate failure or permission revocation seals the state and discards
partial PCM. The receiver is detached synchronously and SCStream is stopped.
Timed-out source enumeration cannot subsequently create a stream. If an
in-flight start completes late, its completion stops that stream again.
Permission is checked in each audio callback, every 100 ms while running,
after stop, and again by Rust before returning. OS stop failure or missing
acknowledgement is reported as an error; no audio is returned in that case.
The caller still needs to validate its session/authorization epoch before
publishing the clip to a remote peer.

Linking and deployment
----------------------

The default minimum is macOS 10.15 on x86_64 (Apple silicon starts at macOS 11).
`MACOSX_DEPLOYMENT_TARGET` can override it. At those targets the SDK marks all
SCK symbols as weak imports, so Apple's linker emits `LC_LOAD_WEAK_DYLIB` for
ScreenCaptureKit. Stable Rust does not support a `+weak` framework modifier.
The native tests verify the resulting Mach-O command rather than assuming it.

Swift object files carry autolink options for the runtime and compatibility
libraries they actually require. The build script propagates the local
toolchain and SDK Swift library search paths to Rust's linker. The current
Xcode toolchain's compatibility archives are linked statically; dynamic Swift
load commands point at `/usr/lib/swift`, not an Xcode installation or a custom
shim dylib. A consumer of the Cargo crate requires no separately shipped shim.
A consumer that manually links an exported Rust `.a` with clang still needs
the same SDK/toolchain Swift search paths; Cargo metadata is not part of that
standalone archive.

The no-permission test verifies both the Swift-driver link and a clang-only
static-archive C host for arm64 and x86_64. It checks minimum OS, weak SCK
loading and runtime paths. It runs only the current architecture's test host.
This is a link/deployment check, not execution on a physical macOS 10.15 host.

Verification
-------------

From the workspace root:

```sh
python3 crates/cet-display/native/macos/test_native.py
cargo test --offline -p cet-display -- --test-threads=1
MACOSX_DEPLOYMENT_TARGET=10.15 cargo test --offline -p cet-display \
  --target x86_64-apple-darwin --no-run
cargo check --offline -p cet-display --target aarch64-linux-android
cargo clippy --offline -p cet-display --all-targets -- -D warnings
CET_REQUIRE_DISPLAY_TESTS=1 cargo test --offline -p cet-display \
  --test macos_embedded_frame -- --nocapture
```

`test_native.py` never enumerates SCK sources, opens a stream or requests
permission. It checks the actual SCStream configuration excludes this process
and keeps microphone capture disabled. It checks support against the current version, authorization and
active displays on both main and background threads, including zero and maximum
legacy timeout arguments. Repeated background checks must finish while the main
thread is blocked, without a callback dependency. It also tests real CGImage
JPEG encoding/decoding and byte/dimension bounds, CoreVideo/CoreMedia first-frame
conversion, idle-frame rejection, encoding expiry, late frame completion,
stream start/stop races, PCM conversion and ABI bounds. The
crate's existing integration tests may capture a real screen frame when the
host is already authorized.
`macos_embedded_frame` installs Darwin's auto-reaping SIGCHLD policy in its own
test executable and captures a real native frame under the API byte limit.
The old subprocess driver fails this test with ECHILD. With the environment
flag above, missing pre-existing display permission is a failure, never a skip.
No test requests permission or launches/operates the app UI.

The system-playback acceptance test is ignored by default. The parent task
owns device/UI/end-to-end acceptance. Once a known sound is already playing
and the test host has existing screen-recording permission, it can run:

```sh
cargo test --offline -p cet-display \
  audio::tests::macos_captures_real_system_playback_as_bounded_stereo_pcm \
  -- --ignored --exact --test-threads=1
```

This opt-in test checks a nonzero captured signal and exact PCM format/bounds;
it does not play sound or grant permission itself.

Primary SDK references checked locally: `ScreenCaptureKit/SCScreenshotManager.h`,
`ScreenCaptureKit/SCStream.h`, `VideoToolbox/VTUtilities.h`,
`ImageIO/CGImageDestination.h`,
`ScreenCaptureKit/SCShareableContent.h`, `CoreGraphics/CGWindow.h`,
`CoreGraphics/CGDirectDisplay.h`, and
`CoreMedia/CMSampleBuffer.h` in the active macOS SDK.
