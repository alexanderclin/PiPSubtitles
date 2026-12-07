# PiPSubtitles

PiPSubtitles is a standalone dylib for YouTube with YouPiP, including apps run through LiveContainer. It uses the caption track selected in YouTube.

## Try captioned PiP

1. Enable YouPiP. Keep **Legacy PiP** or **Compatibility Mode** off.
2. In LiveContainer, import the matching `pipsubtitles.dylib` into YouTube's app-specific tweak folder. Replace any earlier copy of PiPSubtitles in that folder and use a single copy of YouPiP.
3. Open a captioned video, turn on **CC**, and wait for a caption to appear. Tap YouPiP's in-player button. To test swiping Home with the button enabled, also turn on **Unrestricted PiP Activation** in YouPiP.

PiPSubtitles uses YouTube's original PiP controller on systems exposing the native PiP presentation view. YouTube and AVKit handle video, audio, play, pause, and ±10 directly. PiP shows up to two lines. Each line has a background sized to its own text. The newest cue takes priority and can use the full caption width. An earlier overlapping cue can fill a spare row. Long individual cues reflow and scale to keep all their words visible. The overlay follows the video renderer's clock once it agrees with YouTube's media timeline. If that clock is unavailable, the overlay estimates progress between recent player updates for up to one observed update interval.

## PiP subtitle settings

Open **YouTube Settings → General** and tap **PiP Subtitles** at the bottom. In YTKACE, use YouTube's settings screen. Changes are saved for the app.

- **PiP captions** starts enabled and follows the player’s CC toggle and selected track. Turning CC off clears PiP subtitles.
- **Subtitle size** defaults to 100%, matched to the text size relative to the video in the YouTube player. Choose 75%, 90%, 100%, 115%, or 130%. Changes apply to the current PiP window and are saved for future videos.
- **Alignment** defaults to **Center**, which centers each line separately. Choose **Left** to start both lines at the same edge within a centered caption block.
- **Background opacity** adjusts the shading behind each line from 0% (transparent) to 100% (opaque). The default is 61%. Changes apply to the current PiP window and are saved for future videos.
- **Diagnostic logging** starts off. Enable it to write new events to `Documents/PiPSubtitles-log.txt` and the device console.

## Automatic PiP and playback controls

The button and Home gesture use YouPiP's normal activation settings on the native path. Legacy PiP and videos with CC off use the ordinary YouPiP window. On systems without the native presentation interface, the tweak uses the separate captioned player introduced in earlier builds. That player prepares its own media PiP layer and forwards playback commands.

Version 0.2.3 waits for the first captioned video surface to display, gives AVKit the frame's presentation size, and makes the surface visible for the transition into the floating window. The startup log records the request state and AVKit's result when available.

Version 0.2.4 mirrors YouTube's incoming video packets into an independent decoder while PiP is running. This lets new frames reach PiP when YouTube's inline surface is hidden. Captions advance with the video frames sent to PiP. The log records the first independently decoded frame and reports packet and decoder counts if the picture stalls.

Version 0.2.5 uses a compact caption block with regular-weight, left-aligned text. It keeps overlapping words together and gives caption lookup a 120 ms lead against the video's presentation time. PiP skip commands seek in YouTube's player and reset the PiP decoder queue around the jump.

Version 0.2.6 uses a caption block about half the picture width and shorter rolling phrases. On skip, it primes the decoder at the destination, retains the new keyframe through repeated flush notifications, and follows YouTube if it replaces its renderer. The seek log records whether video arrived at the destination, plus packet and decoder counts.

Version 0.2.7 acknowledges ±10 to AVKit when YouTube's playhead settles, then recovers the video feed separately. If a seek began during playback and YouTube pauses or stops sending video, the tweak requests playback through YouTube's own PiP player. The log records the acknowledgment, playback request, and first video at the new position.

The separate player mirrors the selected stream at its decoded frame dimensions and outputs up to 30 frames per second. It supports standard 8-bit pixel formats on iOS 15 and can convert other decoded formats on iOS 16 and later.

## What changed in 0.2.0

The 0.1.x releases established that YouTube's Format3 caption track was readable on device. The active video enqueue path carried compressed samples, so the original image-buffer hook had no pixels to draw into. The 0.1.19–0.1.20 encoder probe crashed in LiveContainer. The 0.1.14–0.1.15 and 0.1.21 content-source replacements crashed at PiP start. The 0.1.23 release drew a diagnostic overlay on YouTube's layer to test visibility.

The 0.2.0 build confirmed that decoded frames and captions could reach a separate PiP session on device. That build used AVKit's video-call window, which uses a tap to return to the app. The current build draws captions into a copy of the decoded frame and feeds an independent `AVSampleBufferDisplayLayer` without encoding. Unavailable inputs and start failures fall back to YouPiP's normal controller.

The [livecontainer-build prerelease](https://github.com/alexanderclin/PiPSubtitles/releases/tag/livecontainer-build) uses a rolling asset. Check that the build you install corresponds to the version you want to test.

## Build and verify

The GitHub Actions workflow builds the jailed dylib using Theos and runs the caption timeline tests. Install a build from the matching commit or build it locally with `make clean package DEBUG=0 FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless` using the dependencies in the workflow.

Device verification requires LiveContainer and the target version of YouTube. Try the YouPiP button and a swipe Home. Tap the floating window and check that the media controls appear and play, pause, and skip work where available. Check that video and audio continue, captions clear during gaps, and the close and return buttons work. After showing captions in PiP, return to YouTube, turn CC off, and reenter PiP. Verify that the cached captions stay hidden and that turning CC back on restores them.

Open `Documents/PiPSubtitles-log.txt` in YouTube's LiveContainer data folder. The native path records `Attached captions to native PiP surface` followed by `First caption drawn in native PiP window`. A 10-second skip during playback normally produces a `Native PiP playhead jumped` line followed by `Native PiP playhead after jump`. The separate player records `Captioned PiP started`.
