# PiPSubtitles (standalone)

Standalone build of the caption burn-in from
[alexanderclin/YouPiP](https://github.com/alexanderclin/YouPiP)
(`feature/pip-subtitles`, `PiPSubtitles.x`), for loading on top of an
already-tweaked YouTube app — e.g. via LiveContainer's TweakLoader — without
replacing that app's own `YouPiP.dylib`.

Do **not** load this alongside the fork's full `YouPiP.dylib`: this file
contains only the caption code, deliberately. Loading the full fork dylib
on top of a stock YouPiP would run YouPiP's hooks twice.

## Requirements

- YouTube with PiP enabled by YouPiP — either injected in the IPA, or
  loaded as its own tweak. This dylib does not enable PiP; it only burns
  captions into frames while PiP is active.
- A jailed/rootless build (`THEOS_PACKAGE_SCHEME=rootless` + theos-jailed,
  as in `.github/workflows/build.yml`), so CydiaSubstrate resolves via
  `@rpath` under LiveContainer/TweakLoader instead of the jailbreak path.

## LiveContainer

1. Import `PiPSubtitles.dylib` (from the `livecontainer-build` release)
   into a new app-specific tweak folder for YouTube: Tweaks tab → `+` →
   New Folder → Import Tweak. Keep it app-specific, not global.
2. Long-press YouTube → Settings → Tweak Folder → select that folder.
3. Launch YouTube from LiveContainer, play a captioned video, enter PiP.

The toggle defaults to on; there is no Settings UI in this standalone
build. Remove the dylib from the folder (or clear the Tweak Folder) to
disable it. Diagnostic lines (`[PiPSubtitles] loaded / PiP started /
caption: ...`) are logged once per event for the first on-device test.

## Status

Untested on device. Caption ivars (`_currentCaptions`, `_visibleCaptions`,
`_captionsHidden`) come from a 15.x class dump plus YouGetCaption's KVC
use, not a re-dump of the installed YouTube version; if they drifted, PiP
behaves exactly as stock YouPiP and captions simply do not appear. Only
8-bit NV12 and 32BGRA frames are composited; 10-bit/HDR passes through.
See `SUBTITLES.md` in the YouPiP fork for the full design and limits.
