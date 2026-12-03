# PiPSubtitles

PiPSubtitles is a standalone dylib for YouTube with YouPiP, including apps run through LiveContainer. It uses the caption track selected in YouTube.

## Try captioned PiP

1. Enable YouPiP and its in-player PiP button. Keep **Legacy PiP** or **Compatibility Mode** off.
2. In LiveContainer, import the matching `PiPSubtitles.dylib` into YouTube's app-specific tweak folder. Replace any earlier copy of PiPSubtitles in that folder and use a single copy of YouPiP.
3. Open a captioned video, turn on **CC**, wait for a caption to appear, and tap the PiP button while YouTube is in the foreground. Then switch to another app.

This implementation uses the AVKit video-call window, with system close and return controls. For playback controls, return to YouTube. Automatic PiP, Legacy PiP, and videos with CC off use stock PiP. iOS 15 can use standard pixel formats. Some YouTube versions or streams require iOS 16 or later to convert the decoded frame format.

## What changed in 0.2.0

The 0.1.x releases established that YouTube's Format3 caption track was readable on device. The active video enqueue path carried compressed samples, so the original image-buffer hook had no pixels to draw into. The 0.1.19–0.1.20 encoder probe crashed in LiveContainer. The 0.1.14–0.1.15 and 0.1.21 content-source replacements crashed at PiP start. The 0.1.23 release drew a diagnostic overlay on YouTube's layer to test visibility.

The new session uses UIKit to compose a video view and a caption label inside a separate `AVPictureInPictureVideoCallViewController`. It reads the decoded frame through YouTube's rendering view, presents it unencoded, and looks up captions against YouTube's media playhead. The session starts after the first frame is enqueued and AVKit reports that PiP can start. Unavailable inputs and start failures fall back to YouPiP's normal controller.

The [livecontainer-build prerelease](https://github.com/alexanderclin/PiPSubtitles/releases/tag/livecontainer-build) uses a rolling asset. Check that the build you install corresponds to the version you want to test.

## Build and verify

The GitHub Actions workflow builds the jailed dylib using Theos and runs the caption timeline tests. Install a build from the matching commit or build it locally with `make clean package DEBUG=0 FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless` using the dependencies in the workflow.

Device verification requires LiveContainer and the target version of YouTube. Check that video and audio continue after leaving the app, captions update and clear during gaps, and the close and return buttons work. Repeat with CC disabled and verify that the ordinary YouPiP window opens. Test repeated starts and stops and a second video with a different caption track.

Open `Documents/PiPSubtitles-log.txt` in YouTube's LiveContainer data folder. A captioned start records `First VIDEO frame enqueued` and `Captioned PiP started`. A cue records `First caption laid out`. If startup fails, `Using stock PiP` records the reason. These events verify the local steps. The rendered window must be checked on the device.
