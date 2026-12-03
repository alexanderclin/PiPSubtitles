# PiPSubtitles

PiPSubtitles is a standalone dylib for YouTube with YouPiP, including apps run through LiveContainer. It uses the caption track selected in YouTube.

## Try captioned PiP

1. Enable YouPiP. Keep **Legacy PiP** or **Compatibility Mode** off.
2. In LiveContainer, import the matching `PiPSubtitles.dylib` into YouTube's app-specific tweak folder. Replace any earlier copy of PiPSubtitles in that folder and use a single copy of YouPiP.
3. Open a captioned video, turn on **CC**, and wait for a caption to appear. Tap YouPiP's in-player button. To test swiping Home with the button enabled, also turn on **Unrestricted PiP Activation** in YouPiP.

This implementation uses AVKit's standard media PiP, with system playback, close, and return controls. Captions are drawn near the bottom of the video in up to two lines. Legacy PiP and videos with CC off use YouPiP's ordinary window. iOS 15 supports standard 8-bit pixel formats. Other decoded pixel formats require iOS 16 or later for conversion.

## Automatic PiP and playback controls

While YouTube is playing with CC enabled, the tweak prepares the media PiP layer for the Home gesture. It takes over automatic PiP only after the first video frame is ready and AVKit reports the window can start. It restores YouTube's automatic PiP settings when that session ends. The manual button uses the same session. Playback commands from AVKit are forwarded to the original YouTube player.

Version 0.2.3 waits for the first captioned video surface to display, gives AVKit the frame's presentation size, and makes the surface visible for the transition into the floating window. The startup log records the request state and AVKit's result when available.

Version 0.2.4 mirrors YouTube's incoming video packets into an independent decoder while PiP is running. This lets new frames reach PiP when YouTube's inline surface is hidden. Captions advance with the video frames sent to PiP. The log records the first independently decoded frame and reports packet and decoder counts if the picture stalls.

Version 0.2.5 uses a compact caption block with regular-weight, left-aligned text. It keeps overlapping words together and gives caption lookup a 120 ms lead against the video's presentation time. PiP skip commands seek in YouTube's player and reset the PiP decoder queue around the jump.

Version 0.2.6 uses a caption block about half the picture width and shorter rolling phrases. On skip, it primes the decoder at the destination, retains the new keyframe through repeated flush notifications, and follows YouTube if it replaces its renderer. The seek log records whether video arrived at the destination, plus packet and decoder counts.

Version 0.2.7 acknowledges ±10 to AVKit when YouTube's playhead settles, then recovers the video feed separately. If a seek began during playback and YouTube pauses or stops sending video, the tweak requests playback through YouTube's own PiP player. The log records the acknowledgment, playback request, and first video at the new position.

PiP mirrors the selected YouTube stream at its decoded frame dimensions and keeps YouTube's audio. The captioned feed outputs up to 30 frames per second. Some pixel formats are converted to draw captions, so the output can differ from the source's color format.

## What changed in 0.2.0

The 0.1.x releases established that YouTube's Format3 caption track was readable on device. The active video enqueue path carried compressed samples, so the original image-buffer hook had no pixels to draw into. The 0.1.19–0.1.20 encoder probe crashed in LiveContainer. The 0.1.14–0.1.15 and 0.1.21 content-source replacements crashed at PiP start. The 0.1.23 release drew a diagnostic overlay on YouTube's layer to test visibility.

The 0.2.0 build confirmed that decoded frames and captions could reach a separate PiP session on device. That build used AVKit's video-call window, which uses a tap to return to the app. The current build draws captions into a copy of the decoded frame and feeds an independent `AVSampleBufferDisplayLayer` without encoding. Unavailable inputs and start failures fall back to YouPiP's normal controller.

The [livecontainer-build prerelease](https://github.com/alexanderclin/PiPSubtitles/releases/tag/livecontainer-build) uses a rolling asset. Check that the build you install corresponds to the version you want to test.

## Build and verify

The GitHub Actions workflow builds the jailed dylib using Theos and runs the caption timeline tests. Install a build from the matching commit or build it locally with `make clean package DEBUG=0 FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless` using the dependencies in the workflow.

Device verification requires LiveContainer and the target version of YouTube. Try the YouPiP button and a swipe Home. Tap the floating window and check that the media controls appear and play, pause, and skip work where available. Check that video and audio continue, captions clear during gaps, and the close and return buttons work. Repeat with CC disabled and verify that the ordinary YouPiP window opens.

Open `Documents/PiPSubtitles-log.txt` in YouTube's LiveContainer data folder. Before a Home gesture, look for `Captioned PiP armed for the Home gesture`. A captioned start records `Captioned PiP started` and the first cue records `First caption drawn into the video`. The log also reports when the standard YouTube window starts or the captioned window falls back.
