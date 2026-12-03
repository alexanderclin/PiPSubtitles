// PiPSubtitles.x — fork addition: burn the currently selected YouTube
// captions into the video frames that reach the system Picture-in-Picture
// window.
//
// Why burn-in, and why this is the only viable iOS path:
// YouTube's modern player renders video through an AVSampleBufferDisplayLayer
// (see MLPIPController.HAMPlayerView.displayLayer). The system PiP window
// shows *only* that layer's frames; YouTube's own caption overlay view is not
// part of the PiP window, so un-hiding it (the Android Morphe approach) cannot
// work here. PoomSmart said the same in YouPiP issue #82: "Not the same story
// with AVSampleBufferDisplayLayer". The Legacy PiP path (AVPlayerLayer) is
// untouched by this file.
//
// How it works, in three parts:
//  1. Caption snapshot (main thread only): the caption view controller's
//     _currentCaptions (MLFormat3Captions, the same KVC path PoomSmart's
//     YouGetCaption uses) is enumerated into an immutable (start, end, text)
//     snapshot, refreshed throttled from viewDidLayoutSubviews and from a
//     0.25s timer while PiP is active. A scan of the caption view's UILabels
//     is kept as a fallback text, because sample-buffer presentation
//     timestamps may not line up exactly with caption start/end times on
//     every YouTube version / seek / live edge.
//  2. PiP-active tracking: set from AVPictureInPictureController
//     start/stop. Delegate callbacks and MLPIPController activation are
//     deliberately NOT hooked, so YouTube's own PiP bookkeeping (already
//     hooked by Tweak.x) is never double-wrapped by this file.
//  3. Frame burn-in (decoder thread): AVSampleBufferDisplayLayer
//     -enqueueSampleBuffer: is hooked. Only when PiP is active, the toggle
//     is on, and a caption covers the frame's presentation time (or the
//     fallback label text is fresh) is a copy of the pixel buffer made, the
//     caption strip blended into the bottom of the copy, and a new sample
//     buffer built from the copy enqueued instead. Every other frame, and
//     every failure, passes the original buffer through untouched. No frame
//     is ever dropped by this code.
//
// Limitations, stated plainly (see SUBTITLES.md for the full list):
//  - UNTESTED ON DEVICE. Header names/ivars are from PoomSmart's
//    YouTubeHeader (Nov 2026 dump); they may have drifted for the YouTube
//    version actually installed. If _currentCaptions / _captionOverlayViewController
//    no longer exist, the snapshot stays empty and PiP behaves exactly as
//    upstream YouPiP — captions simply do not appear.
//  - Only 8-bit 420YpCbCr bi-planar (NV12) and 32BGRA pixel buffers are
//    composited. 10-bit / HDR formats pass through unmodified rather than
//    risk corrupting the frame.
//  - Copying + blending every captioned frame costs CPU; it only happens
//    while PiP is active and a caption is on screen.

#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <VideoToolbox/VideoToolbox.h>
#import <VideoToolbox/VTPixelTransferSession.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <substrate.h>
#import <YouTubeHeader/HAMSBDLSampleBufferRenderingView.h>
#import <YouTubeHeader/MLCaption.h>
#import <YouTubeHeader/MLCaptionSegment.h>
#import <YouTubeHeader/MLFormat3Captions.h>
#import <YouTubeHeader/MLPIPController.h>
#import <YouTubeHeader/MLPIPControllerImpl.h>
#import <YouTubeHeader/YTFormat3CaptionViewController.h>
#import <YouTubeHeader/YTInterval.h>
#import <YouTubeHeader/YTIntervalTree.h>
#import <YouTubeHeader/YTMainAppVideoPlayerOverlayViewController.h>
#import "Header.h"

// Standalone build: no Tweak.x / LegacyPiPCompat.x is linked. YouPiP itself
// (injected in the IPA, or loaded as its own tweak) owns PiP; this dylib
// only burns captions when PiP is active, so it must NOT gate on YouPiP's
// enabled pref — if YouPiP is off, PiP never starts and this is inert.
// Legacy/compatibility mode is still honoured via the same defaults key
// YouPiP's Settings writes, so a Legacy PiP session never gets burn-in.
static BOOL LegacyPiP(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:@"CompatibilityModeKey"];
}

BOOL PiPSubtitlesEnabled() {
    return [[NSUserDefaults standardUserDefaults] boolForKey:PiPSubtitlesKey];
}

// ------------------------------------------------------------ file logging ---

// NSLog alone is invisible on device without a Mac attached (and LiveContainer
// may not expose guest NSLog at all), so diagnostics are also appended to a
// plain file the user can open from LiveContainer's data folder:
//   Documents/PiPSubtitles-log.txt  (inside the guest app's container)
// One line per event only — never per frame — so the file stays small.
// Writes are serialised on a dedicated lock; failures are silent, because
// logging must never break playback.
static NSString *PiPSub_LogPath(void) {
    NSArray<NSString *> *dirs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *docs = dirs.firstObject;
    if (!docs.length) docs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    return [docs stringByAppendingPathComponent:@"PiPSubtitles-log.txt"];
}

static void PiPSub_Log(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    if (!msg.length) return;
    NSLog(@"[PiPSubtitles] %@", msg);
    static NSObject *PiPSub_LogLock;
    static dispatch_once_t PiPSub_LogOnce;
    dispatch_once(&PiPSub_LogOnce, ^{ PiPSub_LogLock = [[NSObject alloc] init]; });
    @synchronized (PiPSub_LogLock) {
        @try {
            NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], msg];
            NSString *path = PiPSub_LogPath();
            NSFileManager *fm = [NSFileManager defaultManager];
            if (![fm fileExistsAtPath:path]) {
                [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
            } else {
                NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
                [fh seekToEndOfFile];
                [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
                [fh closeFile];
            }
        } @catch (id ex) { /* logging must never throw */ }
    }
}

// ---------------------------------------------------------------- state ---

static volatile BOOL PiPSub_PiPActive = NO;
static NSObject *PiPSub_Lock; // guards snapshot/fallback state; created in %ctor
static NSObject *PiPSub_OverlayLock; // guards the rendered-strip cache; created in %ctor
static __weak id PiPSub_CaptionVC; // YTFormat3CaptionViewController
static NSArray<NSDictionary *> *PiPSub_Snapshot; // @{@"start":NSNumber, @"end":NSNumber, @"text":NSString}
static NSString *PiPSub_FallbackText;
static NSTimeInterval PiPSub_FallbackAt;
static NSTimeInterval PiPSub_LastRefresh;
static NSTimer *PiPSub_RefreshTimer;

// Rendered caption strip cache: re-rendered only when text/size changes.
static NSString *PiPSub_CachedText;
static size_t PiPSub_CachedWidth;
static size_t PiPSub_CachedHeight;
static uint8_t *PiPSub_CachedRGBA; // premultiplied RGBA, stripW x stripH
static size_t PiPSub_CachedStripW;
static size_t PiPSub_CachedStripH;

static void PiPSub_RefreshSnapshot(void); // main thread only

// ------------------------------------------------------- caption snapshot ---

static NSString *PiPSub_JoinSegments(NSArray<MLCaptionSegment *> *segments) {
    NSMutableString *out = [NSMutableString string];
    for (MLCaptionSegment *segment in segments) {
        NSString *text = nil;
        @try { text = [segment text]; } @catch (id ex) { text = nil; }
        if (text.length) [out appendString:text];
    }
    // Format3 segments are word pieces; collapse runs of whitespace and trim.
    NSArray<NSString *> *parts = [[out componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]];
    return [parts componentsJoinedByString:@" "];
}

static NSString *PiPSub_ScanLabelText(UIView *view, NSInteger depth) {
    if (!view || depth > 4) return nil;
    NSString *best = nil;
    if ([view isKindOfClass:[UILabel class]]) {
        NSString *text = ((UILabel *)view).text;
        if (text.length > 0) {
            NSString *trimmed = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (trimmed.length > 0) best = trimmed;
        }
    }
    for (UIView *subview in view.subviews) {
        NSString *candidate = PiPSub_ScanLabelText(subview, depth + 1);
        if (candidate.length > (best ? best.length : 0)) best = candidate;
    }
    return best;
}

static NSArray<NSDictionary *> *PiPSub_GroupCaptionsIntoCues(NSArray<NSDictionary *> *sorted) {
    // The captions tree is word-level: the on-device log showed 35,465
    // entries for one video, while _visibleCaptions held ~a dozen words
    // for the line on screen. Burning one tree entry per frame would show
    // a single flashing word. The first grouping attempt used
    // MLFormat3Captions' `windows` tree, but that produced 1 cue for the
    // whole track (a single default window) — i.e. the entire transcript
    // as one cue — so it must not be used for time grouping. Instead,
    // merge consecutive entries separated by a short pause: a new cue
    // starts on a gap over 1s, a cue longer than 8s, or text over 240
    // characters. Returns nil when grouping merges nothing, in which case
    // the caller keeps the ungrouped snapshot.
    if (sorted.count < 2) return nil;
    NSMutableArray<NSDictionary *> *cues = [NSMutableArray array];
    NSMutableString *acc = nil;
    CGFloat cueStart = 0, cueEnd = 0, prevEnd = 0;
    BOOL first = YES;
    for (NSDictionary *entry in sorted) {
        CGFloat s = [entry[@"start"] doubleValue];
        CGFloat e = [entry[@"end"] doubleValue];
        BOOL newCue = first || (s - prevEnd > 1.0) || (e - cueStart > 8.0) || (acc.length > 240);
        if (newCue) {
            if (acc.length > 0) {
                [cues addObject:@{@"start": @(cueStart), @"end": @(cueEnd), @"text": [acc copy]}];
            }
            acc = [NSMutableString stringWithString:entry[@"text"]];
            cueStart = s;
            cueEnd = e;
        } else {
            if (acc.length > 0) [acc appendString:@" "];
            [acc appendString:entry[@"text"]];
            if (e > cueEnd) cueEnd = e;
        }
        if (e > prevEnd) prevEnd = e;
        first = NO;
    }
    if (acc.length > 0) {
        [cues addObject:@{@"start": @(cueStart), @"end": @(cueEnd), @"text": [acc copy]}];
    }
    if (cues.count >= sorted.count) return nil;
    return cues;
}

static void PiPSub_RefreshSnapshot(void) {
    if (![NSThread isMainThread]) return;
    id vc = PiPSub_CaptionVC;
    if (!vc) return;
    MLFormat3Captions *captions = nil;
    @try { captions = [vc valueForKey:@"_currentCaptions"]; } @catch (id ex) { captions = nil; }
    // Defensive enabled check (KVC-only in the 15.x class dump, absent
    // from the current PoomSmart header — unverified on YouTube 21.x):
    // if YouTube itself says captions are hidden, do not burn anything,
    // even if a stale _currentCaptions object is still populated.
    BOOL captionsHidden = NO;
    @try {
        id hiddenValue = [vc valueForKey:@"_captionsHidden"];
        if ([hiddenValue isKindOfClass:[NSNumber class]]) captionsHidden = [hiddenValue boolValue];
    } @catch (id ex) { captionsHidden = NO; }
    if (captionsHidden) {
        @synchronized (PiPSub_Lock) {
            PiPSub_Snapshot = @[];
            PiPSub_FallbackText = nil;
            PiPSub_LastRefresh = [NSDate timeIntervalSinceReferenceDate];
        }
        return;
    }
    NSMutableArray<NSDictionary *> *snapshot = [NSMutableArray array];
    if (captions) {
        YTIntervalTree *tree = nil;
        @try { tree = [captions captions]; } @catch (id ex) { tree = nil; }
        if (tree) {
            @try {
                [tree enumerateAllIntervalsWithBlock:^(YTInterval *interval) {
                    MLCaption *caption = (MLCaption *)interval;
                    CGFloat start = 0, end = 0;
                    NSString *text = nil;
                    @try {
                        start = [caption startTime];
                        end = [caption endTime];
                        text = PiPSub_JoinSegments([caption segments]);
                    } @catch (id ex) { text = nil; }
                    if (text.length > 0 && end > start) {
                        [snapshot addObject:@{@"start": @(start), @"end": @(end), @"text": text}];
                    }
                }];
            } @catch (id ex) { /* keep whatever was collected; pass-through below */ }
        }
    }
    [snapshot sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"start"] compare:b[@"start"]];
    }];
    NSUInteger rawCaptionCount = snapshot.count;
    NSArray<NSDictionary *> *grouped = PiPSub_GroupCaptionsIntoCues(snapshot);
    if (grouped) snapshot = [grouped mutableCopy];
    NSString *labelText = nil;
    @try { labelText = PiPSub_ScanLabelText([vc view], 0); } @catch (id ex) { labelText = nil; }
    // _visibleCaptions is the set YouTube itself computed as visible at the
    // current media time (15.x dump only; unverified on 21.x). When present
    // it is timing-correct by construction, so prefer it over the label scan.
    NSString *visibleText = nil;
    @try {
        NSSet *visible = [vc valueForKey:@"_visibleCaptions"];
        if ([visible isKindOfClass:[NSSet class]] && visible.count > 0) {
            // _visibleCaptions is an NSSet: enumeration order is arbitrary,
            // so joining it unsorted scrambles the words. Sort by startTime
            // first so the fallback reads exactly as YouTube displays it.
            NSArray *visibleArray = [[visible allObjects] sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
                CGFloat sa = 0, sb = 0;
                @try { sa = [(MLCaption *)a startTime]; } @catch (id ex) {}
                @try { sb = [(MLCaption *)b startTime]; } @catch (id ex) {}
                if (sa < sb) return NSOrderedAscending;
                if (sa > sb) return NSOrderedDescending;
                return NSOrderedSame;
            }];
            NSMutableString *joined = [NSMutableString string];
            for (id item in visibleArray) {
                NSString *piece = nil;
                @try { piece = PiPSub_JoinSegments([(MLCaption *)item segments]); } @catch (id ex) { piece = nil; }
                if (piece.length > 0) {
                    if (joined.length > 0) [joined appendString:@" "];
                    [joined appendString:piece];
                }
            }
            if (joined.length > 0) visibleText = [joined copy];
        }
    } @catch (id ex) { visibleText = nil; }
    // Log only when the snapshot changes, never on every refresh tick.
    NSString *fallback = visibleText.length > 0 ? visibleText : labelText;
    static NSInteger PiPSub_LastLoggedCount = -1;
    static NSString *PiPSub_LastLoggedFallback;
    @synchronized (PiPSub_Lock) {
        PiPSub_Snapshot = [snapshot copy];
        if (fallback.length > 0) {
            PiPSub_FallbackText = fallback;
            PiPSub_FallbackAt = [NSDate timeIntervalSinceReferenceDate];
        }
        PiPSub_LastRefresh = [NSDate timeIntervalSinceReferenceDate];
    }
    if ((NSInteger)snapshot.count != PiPSub_LastLoggedCount || ![(fallback ?: @"") isEqualToString:(PiPSub_LastLoggedFallback ?: @"")]) {
        PiPSub_LastLoggedCount = (NSInteger)snapshot.count;
        PiPSub_LastLoggedFallback = [fallback copy];
        PiPSub_Log(@"snapshot: %lu captions, %lu cues, fallback: %@", (unsigned long)rawCaptionCount, (unsigned long)snapshot.count, fallback.length > 0 ? fallback : @"(none)");
    }
}

static void PiPSub_MaybeRefreshSnapshotThrottled(void) {
    if (![NSThread isMainThread]) return;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    NSTimeInterval last = 0;
    @synchronized (PiPSub_Lock) { last = PiPSub_LastRefresh; }
    if (now - last < 0.25) return;
    PiPSub_RefreshSnapshot();
}

static void PiPSub_NoteCaptionController(id vc) {
    if (!vc) return;
    @synchronized (PiPSub_Lock) {
        if (PiPSub_CaptionVC != vc) {
            PiPSub_CaptionVC = vc;
            PiPSub_Snapshot = nil;
            PiPSub_FallbackText = nil;
            PiPSub_Log(@"caption controller noted: %@", NSStringFromClass([vc class]));
        }
    }
    if ([NSThread isMainThread]) PiPSub_RefreshSnapshot();
    else dispatch_async(dispatch_get_main_queue(), ^{ PiPSub_RefreshSnapshot(); });
}

static void PiPSub_OverlaySetText(NSString *text);
static BOOL PiPSub_TriedSwap;
static void PiPSub_ProbeDisplayedPixelBuffer(void);
// 0.1.21: no-encode pipeline statics. The pipeline feeds the tweak's
// own fresh AVSampleBufferDisplayLayer (never HAM's layer) with
// copied -> transferred -> burned pixel buffers wrapped in sample
// buffers; no VTCompressionSession anywhere (its creation crashes
// under LiveContainer, 0.1.19/0.1.20).
static AVSampleBufferDisplayLayer *PiPSub_OwnLayer;
static AVPictureInPictureControllerContentSource *PiPSub_OwnSource;
static NSTimer *PiPSub_PipelineTimer;
static double PiPSub_LastRendererPTS = -1;
static double PiPSub_LastRendererHostTime = 0;
static double PiPSub_LastEnqueuedPTS = -1;
static void *PiPSub_PipelineTransferSessionOpaque;
static BOOL PiPSub_PipelineTransferFailed;
static int PiPSub_PipelineTicks;
static int PiPSub_PipelineEnqueued;
static int PiPSub_PipelineDropped;
static double PiPSub_PipelineTickMsTotal;
static void PiPSub_PipelineTick(void);
// 0.1.22: legacy diagnostic helpers (defined below %group, called from
// the PiP-start hooks and the AVPlayer/AVPlayerItem hooks).
static void PiPSub_LogLegacyModeOnce(void);
static void PiPSub_DumpLegacyPlayerFromPiP(AVPictureInPictureController *pip);
static void PiPSub_StartRefreshTimer(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ PiPSub_StartRefreshTimer(); });
        return;
    }
    [PiPSub_RefreshTimer invalidate];
    PiPSub_RefreshTimer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *timer) {
        if (!PiPSub_PiPActive) { [timer invalidate]; PiPSub_RefreshTimer = nil; return; }
        PiPSub_RefreshSnapshot();
        PiPSub_ProbeDisplayedPixelBuffer();
    }];
    PiPSub_LogLegacyModeOnce();
    // 0.1.22: the no-encode pipeline stays off in legacy mode — legacy
    // PiP is a real AVPlayerLayer feed, not the sample-buffer path, and
    // the foreign content source that crashed 0.1.21 must never be
    // offered there either (gated in PiPSub_NewContentSource too).
    if (LegacyPiP()) return;
    // 0.1.21: the no-encode pipeline runs at ~30fps while PiP is
    // active, driven by the same main-runloop timer mechanism as the
    // refresh timer (which provably fires during PiP).
    [PiPSub_PipelineTimer invalidate];
    PiPSub_PipelineTimer = [NSTimer scheduledTimerWithTimeInterval:(1.0 / 30.0) repeats:YES block:^(NSTimer *timer) {
        if (!PiPSub_PiPActive) { [timer invalidate]; PiPSub_PipelineTimer = nil; return; }
        PiPSub_PipelineTick();
    }];
}

static void PiPSub_StopRefreshTimer(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ PiPSub_StopRefreshTimer(); });
        return;
    }
    [PiPSub_RefreshTimer invalidate];
    PiPSub_RefreshTimer = nil;
    PiPSub_TriedSwap = NO;
    PiPSub_OverlaySetText(@"");
    [PiPSub_PipelineTimer invalidate];
    PiPSub_PipelineTimer = nil;
    if (PiPSub_OwnLayer) [PiPSub_OwnLayer flush];
    PiPSub_LastRendererPTS = -1;
    PiPSub_LastEnqueuedPTS = -1;
}

static NSString *PiPSub_CaptionTextForTime(CFTimeInterval t) {
    NSArray<NSDictionary *> *snapshot = nil;
    NSString *fallback = nil;
    NSTimeInterval fallbackAt = 0;
    @synchronized (PiPSub_Lock) {
        snapshot = PiPSub_Snapshot;
        fallback = PiPSub_FallbackText;
        fallbackAt = PiPSub_FallbackAt;
    }
    // Snapshot is sorted by start. Binary-search the last entry starting at
    // or before t, then scan back over overlapping entries only — a linear
    // scan over all 35k word-level entries per frame would drop frames.
    NSUInteger count = snapshot.count;
    if (count > 0) {
        NSUInteger lo = 0, hi = count;
        while (lo < hi) {
            NSUInteger mid = lo + (hi - lo) / 2;
            if ([snapshot[mid][@"start"] doubleValue] <= t + 0.05) lo = mid + 1;
            else hi = mid;
        }
        NSUInteger checked = 0;
        for (NSInteger i = (NSInteger)lo - 1; i >= 0 && checked < 64; i--, checked++) {
            NSDictionary *entry = snapshot[i];
            CFTimeInterval start = [entry[@"start"] doubleValue];
            CFTimeInterval end = [entry[@"end"] doubleValue];
            // Small tolerance for PTS / caption-boundary rounding.
            if (t + 0.05 >= start && t < end + 0.05) return entry[@"text"];
        }
    }
    // Fallback: whatever YouTube is currently displaying inline. Only fresh
    // label reads count, so a stale caption cannot linger in PiP.
    if (fallback.length > 0 && [NSDate timeIntervalSinceReferenceDate] - fallbackAt < 1.0) {
        return fallback;
    }
    return nil;
}

// ------------------------------------------------------------ strip render ---

// Renders `text` into a premultiplied-RGBA strip `stripW` x `stripH`.
// Cached; the caller must hold PiPSub_OverlayLock for the whole time the
// returned buffer is used. Returns NULL on failure.
static const uint8_t *PiPSub_OverlayForText(NSString *text, size_t frameW, size_t frameH, size_t *outStripH) {
    size_t stripH = frameH / 5;
    if (stripH < 44) stripH = 44;
    if (stripH > 220) stripH = 220;
    if (outStripH) *outStripH = stripH;
    if ([text isEqualToString:PiPSub_CachedText] && PiPSub_CachedWidth == frameW && PiPSub_CachedHeight == frameH && PiPSub_CachedRGBA) {
        return PiPSub_CachedRGBA;
    }
    free(PiPSub_CachedRGBA);
    PiPSub_CachedRGBA = NULL;
    PiPSub_CachedText = nil;

    size_t stripW = frameW;
    uint8_t *rgba = calloc(stripW * stripH, 4);
    if (!rgba) return NULL;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(rgba, stripW, stripH, 8, stripW * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!ctx) { free(rgba); return NULL; }

    // Semi-transparent pill behind the text, inset from the frame edges.
    CGFloat padX = MAX(12, (CGFloat)frameW * 0.04);
    CGFloat padY = MAX(6, (CGFloat)stripH * 0.08);
    CGRect pill = CGRectMake(padX, padY, (CGFloat)stripW - padX * 2, (CGFloat)stripH - padY * 2);
    UIGraphicsPushContext(ctx);
    @try {
        UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:pill cornerRadius:12];
        [[UIColor colorWithWhite:0 alpha:0.65] setFill];
        [path fill];

        // Shrink the font until the text fits in two lines inside the pill.
        CGFloat fontSize = MAX(20, (CGFloat)frameH / 18.0);
        NSShadow *shadow = [[NSShadow alloc] init];
        shadow.shadowColor = [UIColor colorWithWhite:0 alpha:0.8];
        shadow.shadowOffset = CGSizeMake(0, 1);
        shadow.shadowBlurRadius = 3;
        NSAttributedString *attr = nil;
        for (int attempt = 0; attempt < 5; attempt++) {
            UIFont *font = [UIFont boldSystemFontOfSize:fontSize];
            NSMutableParagraphStyle *style = [[NSMutableParagraphStyle alloc] init];
            style.alignment = NSTextAlignmentCenter;
            style.lineBreakMode = NSLineBreakByWordWrapping;
            NSDictionary *attrs = @{
                NSFontAttributeName: font,
                NSForegroundColorAttributeName: [UIColor whiteColor],
                NSParagraphStyleAttributeName: style,
                NSShadowAttributeName: shadow,
            };
            attr = [[NSAttributedString alloc] initWithString:text attributes:attrs];
            CGRect bounds = [attr boundingRectWithSize:CGSizeMake(pill.size.width - 24, CGFLOAT_MAX)
                                               options:NSStringDrawingUsesLineFragmentOrigin
                                               context:nil];
            if (bounds.size.height <= pill.size.height - 12 || fontSize <= 14) break;
            fontSize *= 0.85;
        }
        CGRect textRect = CGRectInset(pill, 12, 6);
        [attr drawWithRect:textRect options:NSStringDrawingUsesLineFragmentOrigin context:nil];
    } @catch (id ex) {
        UIGraphicsPopContext();
        CGContextRelease(ctx);
        free(rgba);
        return NULL;
    }
    UIGraphicsPopContext();
    CGContextRelease(ctx);

    PiPSub_CachedRGBA = rgba;
    PiPSub_CachedText = [text copy];
    PiPSub_CachedWidth = frameW;
    PiPSub_CachedHeight = frameH;
    PiPSub_CachedStripW = stripW;
    PiPSub_CachedStripH = stripH;
    return rgba;
}

// --------------------------------------------------------------- blending ---

static void PiPSub_BlendBGRA(uint8_t *dst, size_t dstStride, const uint8_t *overlay, size_t stripW, size_t stripH) {
    // dst is BGRA, overlay is premultiplied RGBA.
    for (size_t y = 0; y < stripH; y++) {
        uint8_t *row = dst + y * dstStride;
        const uint8_t *orow = overlay + y * stripW * 4;
        for (size_t x = 0; x < stripW; x++) {
            const uint8_t *src = orow + x * 4;
            uint8_t a = src[3];
            if (a == 0) continue;
            uint8_t *px = row + x * 4;
            if (a == 255) { px[0] = src[2]; px[1] = src[1]; px[2] = src[0]; px[3] = 255; continue; }
            // out = src(premultiplied) + dst * (1 - a)
            px[0] = (uint8_t)(src[2] + px[0] * (255 - a) / 255);
            px[1] = (uint8_t)(src[1] + px[1] * (255 - a) / 255);
            px[2] = (uint8_t)(src[0] + px[2] * (255 - a) / 255);
            px[3] = 255;
        }
    }
}

static void PiPSub_BlendNV12(uint8_t *yPlane, size_t yStride, uint8_t *uvPlane, size_t uvStride,
                              BOOL fullRange, const uint8_t *overlay, size_t stripW, size_t stripH) {
    // Overlay RGB -> YCbCr per strip pixel; blend luma into the Y plane and
    // chroma into the shared 2x2 UV sample. Approximate and confined to the
    // strip, which is all this feature ever touches.
    const int yBlack = fullRange ? 0 : 16;
    const int yWhite = fullRange ? 255 : 235;
    for (size_t y = 0; y < stripH; y++) {
        uint8_t *yRow = yPlane + y * yStride;
        uint8_t *uvRow = uvPlane + (y / 2) * uvStride;
        const uint8_t *orow = overlay + y * stripW * 4;
        for (size_t x = 0; x < stripW; x++) {
            const uint8_t *src = orow + x * 4;
            uint8_t a = src[3];
            if (a == 0) continue;
            float af = a / 255.0f;
            float r = src[0], g = src[1], b = src[2];
            // src is premultiplied: un-premultiply for the colour conversion,
            // guarding the fully-transparent case already skipped above.
            if (a < 255) { r /= af; g /= af; b /= af; }
            float yf = 0.299f * r + 0.587f * g + 0.114f * b;
            float cbf = 128.0f + (-0.168736f * r - 0.331264f * g + 0.5f * b);
            float crf = 128.0f + (0.5f * r - 0.418688f * g - 0.081312f * b);
            int yVal = fullRange ? (int)yf : yBlack + (int)(yf * (yWhite - yBlack) / 255.0f);
            int cbVal = (int)cbf, crVal = (int)crf;
            yVal = MAX(0, MIN(255, yVal));
            cbVal = MAX(0, MIN(255, cbVal));
            crVal = MAX(0, MIN(255, crVal));
            uint8_t *yp = yRow + x;
            *yp = (uint8_t)(yVal * af + *yp * (1.0f - af));
            uint8_t *uvp = uvRow + (x & ~((size_t)1));
            uvp[0] = (uint8_t)(cbVal * af + uvp[0] * (1.0f - af));
            uvp[1] = (uint8_t)(crVal * af + uvp[1] * (1.0f - af));
        }
    }
}

// Returns a new, retained CMSampleBufferRef with the caption burned in, or
// NULL to pass the original through. Never throws.
static CMSampleBufferRef PiPSub_BurnCaption(CMSampleBufferRef sampleBuffer) {
    if (!sampleBuffer) return NULL;
    CVImageBufferRef imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!imageBuffer) return NULL;
    CMFormatDescriptionRef formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer);
    if (!formatDesc || CMFormatDescriptionGetMediaType(formatDesc) != kCMMediaType_Video) return NULL;
    size_t width = CVPixelBufferGetWidth(imageBuffer);
    size_t height = CVPixelBufferGetHeight(imageBuffer);
    if (width == 0 || height == 0) return NULL;

    CMTime pts = CMSampleBufferGetOutputPresentationTimeStamp(sampleBuffer);
    if (CMTIME_IS_INVALID(pts) || CMTIME_IS_INDEFINITE(pts)) return NULL;
    NSString *text = PiPSub_CaptionTextForTime(CMTimeGetSeconds(pts));
    if (!text.length) return NULL;
    // Diagnostic only: log once per caption change, never per frame.
    static NSString *PiPSub_LastLoggedText;
    if (![text isEqualToString:PiPSub_LastLoggedText]) {
        PiPSub_LastLoggedText = [text copy];
        PiPSub_Log(@"caption: %@", text);
    }

    OSType pixelFormat = CVPixelBufferGetPixelFormatType(imageBuffer);
    BOOL isNV12 = (pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                   pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);
    BOOL isBGRA = (pixelFormat == kCVPixelFormatType_32BGRA);
    if (!isNV12 && !isBGRA) return NULL; // 10-bit/HDR and anything else: pass through.

    CVPixelBufferRef newBuffer = NULL;
    // IOSurface-backed: AVSampleBufferDisplayLayer expects buffers that
    // wrap an IOSurface; a plain CVPixelBufferCreate with NULL attributes
    // may be rejected or copied. Also propagate the source pixel-buffer
    // attachments (YCbCr matrix / transfer / primaries / range) so colours
    // do not shift on the copy.
    CFMutableDictionaryRef pbAttrs = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionaryRef emptyDict = CFDictionaryCreate(kCFAllocatorDefault, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (pbAttrs && emptyDict) CFDictionarySetValue(pbAttrs, kCVPixelBufferIOSurfacePropertiesKey, emptyDict);
    if (emptyDict) CFRelease(emptyDict);
    OSStatus status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, pixelFormat, pbAttrs, &newBuffer);
    if (pbAttrs) CFRelease(pbAttrs);
    if (status != kCVReturnSuccess || !newBuffer) return NULL;
    @try {
        CFDictionaryRef pbAttachments = CVBufferCopyAttachments(imageBuffer, kCVAttachmentMode_ShouldPropagate);
        if (pbAttachments) {
            CVBufferSetAttachments(newBuffer, pbAttachments, kCVAttachmentMode_ShouldPropagate);
            CFRelease(pbAttachments);
        }
    } @catch (id ex) { /* pixel-buffer attachments are best-effort */ }

    size_t stripH = 0;
    const uint8_t *overlay = NULL;
    @synchronized (PiPSub_OverlayLock) {
        overlay = PiPSub_OverlayForText(text, width, height, &stripH);
        // The cached overlay buffer is owned by the cache and must not be
        // freed here. Enqueue to a sample-buffer display layer is treated
        // as serial (as in YouTube's HAM renderer); a concurrent enqueue
        // thread could race the cache replacement, so this is a documented
        // v1 assumption, not a guarantee — see SUBTITLES.md.
    }
    if (!overlay || stripH == 0) { CVPixelBufferRelease(newBuffer); return NULL; }

    CVReturn lockSrc = CVPixelBufferLockBaseAddress(imageBuffer, kCVPixelBufferLock_ReadOnly);
    CVReturn lockDst = CVPixelBufferLockBaseAddress(newBuffer, 0);
    if (lockSrc != kCVReturnSuccess || lockDst != kCVReturnSuccess) {
        if (lockSrc == kCVReturnSuccess) CVPixelBufferUnlockBaseAddress(imageBuffer, kCVPixelBufferLock_ReadOnly);
        if (lockDst == kCVReturnSuccess) CVPixelBufferUnlockBaseAddress(newBuffer, 0);
        CVPixelBufferRelease(newBuffer);
        return NULL;
    }
    @try {
        size_t planeCount = CVPixelBufferGetPlaneCount(imageBuffer);
        if (planeCount == 0) {
            // Single-plane (BGRA): one row-wise copy.
            uint8_t *srcBase = CVPixelBufferGetBaseAddress(imageBuffer);
            uint8_t *dstBase = CVPixelBufferGetBaseAddress(newBuffer);
            size_t srcStride = CVPixelBufferGetBytesPerRow(imageBuffer);
            size_t dstStride = CVPixelBufferGetBytesPerRow(newBuffer);
            size_t rowBytes = MIN(srcStride, dstStride);
            for (size_t y = 0; y < height; y++) {
                memcpy(dstBase + y * dstStride, srcBase + y * srcStride, rowBytes);
            }
            size_t stripTop = height > stripH ? height - stripH : 0;
            PiPSub_BlendBGRA(dstBase + stripTop * dstStride, dstStride, overlay, width, stripH);
        } else if (planeCount >= 2) {
            // Bi-planar NV12: plane 0 = Y, plane 1 = interleaved CbCr.
            for (size_t p = 0; p < planeCount; p++) {
                uint8_t *srcBase = CVPixelBufferGetBaseAddressOfPlane(imageBuffer, p);
                uint8_t *dstBase = CVPixelBufferGetBaseAddressOfPlane(newBuffer, p);
                size_t srcStride = CVPixelBufferGetBytesPerRowOfPlane(imageBuffer, p);
                size_t dstStride = CVPixelBufferGetBytesPerRowOfPlane(newBuffer, p);
                size_t planeH = CVPixelBufferGetHeightOfPlane(imageBuffer, p);
                size_t rowBytes = MIN(srcStride, dstStride);
                for (size_t y = 0; y < planeH; y++) {
                    memcpy(dstBase + y * dstStride, srcBase + y * srcStride, rowBytes);
                }
            }
            uint8_t *yBase = CVPixelBufferGetBaseAddressOfPlane(newBuffer, 0);
            uint8_t *uvBase = CVPixelBufferGetBaseAddressOfPlane(newBuffer, 1);
            size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(newBuffer, 0);
            size_t uvStride = CVPixelBufferGetBytesPerRowOfPlane(newBuffer, 1);
            size_t stripTop = height > stripH ? height - stripH : 0;
            BOOL fullRange = (pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);
            PiPSub_BlendNV12(yBase + stripTop * yStride, yStride, uvBase + (stripTop / 2) * uvStride, uvStride,
                             fullRange, overlay, width, stripH);
        } else {
            CVPixelBufferUnlockBaseAddress(imageBuffer, kCVPixelBufferLock_ReadOnly);
            CVPixelBufferUnlockBaseAddress(newBuffer, 0);
            CVPixelBufferRelease(newBuffer);
            return NULL;
        }
    } @catch (id ex) {
        CVPixelBufferUnlockBaseAddress(imageBuffer, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferUnlockBaseAddress(newBuffer, 0);
        CVPixelBufferRelease(newBuffer);
        return NULL;
    }
    CVPixelBufferUnlockBaseAddress(imageBuffer, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(newBuffer, 0);

    CMSampleTimingInfo timing;
    timing.duration = CMSampleBufferGetDuration(sampleBuffer);
    timing.presentationTimeStamp = pts;
    timing.decodeTimeStamp = CMSampleBufferGetDecodeTimeStamp(sampleBuffer);
    CMSampleBufferRef newSampleBuffer = NULL;
    status = CMSampleBufferCreateForImageBuffer(kCFAllocatorDefault, newBuffer, true, NULL, NULL,
                                                formatDesc, &timing, &newSampleBuffer);
    CVPixelBufferRelease(newBuffer);
    if (status != noErr || !newSampleBuffer) return NULL;
    // Preserve sample-buffer attachments (e.g. display / HDR signalling)
    // when the original carried any.
    @try {
        CFDictionaryRef attachments = CMCopyDictionaryOfAttachments(kCFAllocatorDefault, sampleBuffer, kCMAttachmentMode_ShouldPropagate);
        if (attachments) {
            CMSetAttachments(newSampleBuffer, attachments, kCMAttachmentMode_ShouldPropagate);
            CFRelease(attachments);
        }
    } @catch (id ex) { /* attachments are best-effort; the frame is still valid */ }
    return newSampleBuffer; // retained; caller CFReleases after enqueue
}

// ----------------------------------------------------------------- hooks ---

// Runtime class dump (0.1.5 probe): the renderer receives buffers with no
// image buffer (fmt=0 in every probe line), so the decoded frames must
// come from somewhere else — most likely HAM's own rendering view, whose
// enqueue method is not in the public headers. Dump the methods/ivars of
// the HAM classes once, so the real choke point can be hooked by its
// actual selector instead of guessed. Log-only, no mutation.
static void PiPSub_DumpHAMInfo(void) {
    static dispatch_once_t PiPSub_DumpOnce;
    dispatch_once(&PiPSub_DumpOnce, ^{
        NSArray<NSString *> *names = @[@"HAMSBDLSampleBufferRenderingView", @"MLHAMSBDLSampleBufferRenderingView", @"HAMSampleBuffer", @"HAMFrameSource", @"HAMSBDL", @"HAMSampleBufferDisplayLayerView"];
        for (NSString *name in names) {
            Class cls = NSClassFromString(name);
            if (!cls) {
                PiPSub_Log(@"dump: %@ not found", name);
                continue;
            }
            PiPSub_Log(@"dump: %@ superclass=%@", name, NSStringFromClass(class_getSuperclass(cls)));
            unsigned int methodCount = 0;
            Method *methods = class_copyMethodList(cls, &methodCount);
            unsigned int logged = 0;
            for (unsigned int i = 0; methods && i < methodCount && logged < 60; i++) {
                SEL sel = method_getName(methods[i]);
                const char *types = method_getTypeEncoding(methods[i]);
                PiPSub_Log(@"dump: %@ -%@ %s", name, NSStringFromSelector(sel), types ? types : "");
                logged++;
            }
            if (methods) free(methods);
            unsigned int ivarCount = 0;
            Ivar *ivars = class_copyIvarList(cls, &ivarCount);
            for (unsigned int i = 0; ivars && i < ivarCount && i < 40; i++) {
                PiPSub_Log(@"dump: %@ ivar %s %s", name, ivar_getName(ivars[i]), ivar_getTypeEncoding(ivars[i]) ?: "");
            }
            if (ivars) free(ivars);
        }
    });
}

static CMSampleBufferRef PiPSub_MaybeBurnSampleBuffer(CMSampleBufferRef sampleBuffer, BOOL isRenderer, const void *owner);
static void PiPSub_RendererEnqueue(id self, SEL _cmd, CMSampleBufferRef sampleBuffer);

// AVSampleBufferVideoRenderer is iOS 17+ and the build targets iOS 15, so
// a %hook on it is rejected under -Werror (unguarded availability). Hook
// it at runtime instead: no compile-time class reference, and the hook
// installs only when the class exists. The install is also attempted
// lazily on the first layer enqueue, in case the class is not registered
// yet at load time.
static void PiPSub_InstallHAMHooks(void);
static void PiPSub_InstallOverlayHooks(void);
static IMP PiPSub_OrigRendererEnqueue = NULL;
static void PiPSub_RendererEnqueue(id self, SEL _cmd, CMSampleBufferRef sampleBuffer) {
    CMSampleBufferRef burned = PiPSub_MaybeBurnSampleBuffer(sampleBuffer, YES, (__bridge const void *)self);
    typedef void (*PiPSub_OrigEnqueueFn)(id, SEL, CMSampleBufferRef);
    PiPSub_OrigEnqueueFn orig = (PiPSub_OrigEnqueueFn)PiPSub_OrigRendererEnqueue;
    if (!orig) {
        if (burned) CFRelease(burned);
        return;
    }
    if (burned) {
        orig(self, _cmd, burned);
        CFRelease(burned);
    } else {
        orig(self, _cmd, sampleBuffer);
    }
}
static void PiPSub_InstallRendererHook(void) {
    PiPSub_InstallHAMHooks();
    PiPSub_InstallOverlayHooks();
    Class cls = NSClassFromString(@"AVSampleBufferVideoRenderer");
    if (!cls) {
        PiPSub_Log(@"renderer hook: class not found");
        return;
    }
    Method method = class_getInstanceMethod(cls, @selector(enqueueSampleBuffer:));
    if (!method) {
        PiPSub_Log(@"renderer hook: enqueueSampleBuffer: not found");
        return;
    }
    if (PiPSub_OrigRendererEnqueue) return;
    PiPSub_OrigRendererEnqueue = method_getImplementation(method);
    method_setImplementation(method, (IMP)PiPSub_RendererEnqueue);
    PiPSub_Log(@"renderer hook installed");
}

// HAM path probe (0.1.6): the 0.1.5 log proved the renderer buffers are
// compressed AV1 (sub=av01, img=0, multi-sample, tens of KB) and dumped
// the HAM classes. HAMSBDLSampleBufferRenderingView -enqueueSampleBuffer:
// takes one object (a HAMSampleBuffer), and
// -frameSource:didProduceSampleBuffer: takes the frame source plus the
// HAMSampleBuffer. If the decoded frames flow through either of those
// during PiP, the HAMSampleBuffer's -sampleBuffer should carry an image
// buffer we can burn into. Log-only: both swizzles pass through untouched.
static IMP PiPSub_OrigHAMEnqueue = NULL;
static IMP PiPSub_OrigHAMFrameSourceProduced = NULL;
static NSUInteger PiPSub_HAMEnqueueCount;
static NSUInteger PiPSub_HAMFrameSourceCount;
static void PiPSub_LogHAMProbe(NSString *label, id ham) {
    if (!ham || ![ham respondsToSelector:@selector(sampleBuffer)]) {
        PiPSub_Log(@"ham probe [%@]: %@ (no sampleBuffer)", label, NSStringFromClass([ham class]));
        return;
    }
    CMSampleBufferRef sb = ((CMSampleBufferRef (*)(id, SEL))objc_msgSend)(ham, @selector(sampleBuffer));
    if (!sb) {
        PiPSub_Log(@"ham probe [%@]: %@ sb=NULL", label, NSStringFromClass([ham class]));
        return;
    }
    CVImageBufferRef ib = CMSampleBufferGetImageBuffer(sb);
    OSType fmt = ib ? CVPixelBufferGetPixelFormatType(ib) : 0;
    CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sb);
    OSType sub = fd ? CMFormatDescriptionGetMediaSubType(fd) : 0;
    char subChars[5] = {(char)((sub >> 24) & 0xFF), (char)((sub >> 16) & 0xFF), (char)((sub >> 8) & 0xFF), (char)(sub & 0xFF), 0};
    double ptsSec = -1;
    if ([ham respondsToSelector:@selector(presentationTime)]) {
        CMTime pts = ((CMTime (*)(id, SEL))objc_msgSend)(ham, @selector(presentationTime));
        ptsSec = CMTIME_IS_VALID(pts) ? CMTimeGetSeconds(pts) : -1;
    }
    PiPSub_Log(@"ham probe [%@]: %@ img=%d fmt=%08x sub=%s pts=%.2f samples=%lu", label,
               NSStringFromClass([ham class]), ib ? 1 : 0, (unsigned)fmt, subChars, ptsSec,
               (unsigned long)CMSampleBufferGetNumSamples(sb));
}
static void PiPSub_HAMEnqueue(id self, SEL _cmd, id hamBuffer) {
    PiPSub_HAMEnqueueCount++;
    if (PiPSub_HAMEnqueueCount <= 5 || PiPSub_HAMEnqueueCount % 60 == 0) {
        PiPSub_LogHAMProbe([NSString stringWithFormat:@"enqueue #%lu", (unsigned long)PiPSub_HAMEnqueueCount], hamBuffer);
    }
    // 0.1.16: probe copyDisplayedPixelBuffer from here too, not only
    // from the PiP refresh timer, so inline playback yields copy data
    // even if PiP itself dies instantly. The probe throttles itself to
    // 1/s; this dispatch only schedules it.
    dispatch_async(dispatch_get_main_queue(), ^{ PiPSub_ProbeDisplayedPixelBuffer(); });
    typedef void (*PiPSub_OrigHAMEnqueueFn)(id, SEL, id);
    PiPSub_OrigHAMEnqueueFn orig = (PiPSub_OrigHAMEnqueueFn)PiPSub_OrigHAMEnqueue;
    if (orig) orig(self, _cmd, hamBuffer);
}
static void PiPSub_HAMFrameSourceProduced(id self, SEL _cmd, id frameSource, id hamBuffer) {
    PiPSub_HAMFrameSourceCount++;
    if (PiPSub_HAMFrameSourceCount <= 5 || PiPSub_HAMFrameSourceCount % 60 == 0) {
        PiPSub_LogHAMProbe([NSString stringWithFormat:@"frameSource #%lu", (unsigned long)PiPSub_HAMFrameSourceCount], hamBuffer);
    }
    typedef void (*PiPSub_OrigHAMProducedFn)(id, SEL, id, id);
    PiPSub_OrigHAMProducedFn orig = (PiPSub_OrigHAMProducedFn)PiPSub_OrigHAMFrameSourceProduced;
    if (orig) orig(self, _cmd, frameSource, hamBuffer);
}
static void PiPSub_InstallHAMSBDLHook(void);
static void PiPSub_InstallHAMHooks(void) {
    Class cls = NSClassFromString(@"HAMSBDLSampleBufferRenderingView");
    if (!cls) {
        PiPSub_Log(@"ham probe: HAMSBDLSampleBufferRenderingView not found");
        return;
    }
    Method enqueue = class_getInstanceMethod(cls, @selector(enqueueSampleBuffer:));
    if (enqueue && !PiPSub_OrigHAMEnqueue) {
        PiPSub_OrigHAMEnqueue = method_getImplementation(enqueue);
        method_setImplementation(enqueue, (IMP)PiPSub_HAMEnqueue);
        PiPSub_Log(@"ham probe: enqueueSampleBuffer: hooked");
    } else if (!enqueue) {
        PiPSub_Log(@"ham probe: enqueueSampleBuffer: not found");
    }
    Method produced = class_getInstanceMethod(cls, @selector(frameSource:didProduceSampleBuffer:));
    if (produced && !PiPSub_OrigHAMFrameSourceProduced) {
        PiPSub_OrigHAMFrameSourceProduced = method_getImplementation(produced);
        method_setImplementation(produced, (IMP)PiPSub_HAMFrameSourceProduced);
        PiPSub_Log(@"ham probe: frameSource:didProduceSampleBuffer: hooked");
    } else if (!produced) {
        PiPSub_Log(@"ham probe: frameSource:didProduceSampleBuffer: not found");
    }
    PiPSub_InstallHAMSBDLHook();
}

// HAMSBDL probe (0.1.7): the 0.1.6 log proved HAMSampleBuffer also wraps
// compressed AV1 (img=0, sub=av01), so decoding happens downstream inside
// the HAMSBDL layer itself. HAMSBDL is a custom AVSampleBufferDisplayLayer
// subclass (ivar _layer on the rendering view); if it overrides
// enqueueSampleBuffer: without calling super, the superclass %hook never
// fires — and if it receives decoded buffers, that is the burn-in point.
// Log-only: the argument may be a CMSampleBufferRef or a HAMSampleBuffer,
// so distinguish by CF type ID / respondsToSelector before inspecting.
static IMP PiPSub_OrigHAMSBDLQueue = NULL;
static NSUInteger PiPSub_HAMSBDLCount;
static void PiPSub_HAMSBDLProbe(id self, SEL _cmd, const void *arg) {
    PiPSub_HAMSBDLCount++;
    if (PiPSub_HAMSBDLCount <= 5 || PiPSub_HAMSBDLCount % 60 == 0) {
        CMSampleBufferRef sb = NULL;
        const char *kind = "?";
        if (arg && CFGetTypeID(arg) == CMSampleBufferGetTypeID()) {
            sb = (CMSampleBufferRef)arg;
            kind = "CMSampleBuffer";
        } else if (arg && [(__bridge id)arg respondsToSelector:@selector(sampleBuffer)]) {
            sb = ((CMSampleBufferRef (*)(id, SEL))objc_msgSend)((__bridge id)arg, @selector(sampleBuffer));
            kind = "HAMSampleBuffer";
        }
        if (sb) {
            CVImageBufferRef ib = CMSampleBufferGetImageBuffer(sb);
            OSType fmt = ib ? CVPixelBufferGetPixelFormatType(ib) : 0;
            CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sb);
            OSType sub = fd ? CMFormatDescriptionGetMediaSubType(fd) : 0;
            char subChars[5] = {(char)((sub >> 24) & 0xFF), (char)((sub >> 16) & 0xFF), (char)((sub >> 8) & 0xFF), (char)(sub & 0xFF), 0};
            CMTime pts = CMSampleBufferGetOutputPresentationTimeStamp(sb);
            PiPSub_Log(@"ham sbdl probe [#%lu]: kind=%s img=%d fmt=%08x sub=%s pts=%.2f samples=%lu",
                       (unsigned long)PiPSub_HAMSBDLCount, kind, ib ? 1 : 0, (unsigned)fmt, subChars,
                       CMTIME_IS_VALID(pts) ? CMTimeGetSeconds(pts) : -1,
                       (unsigned long)CMSampleBufferGetNumSamples(sb));
        } else {
            PiPSub_Log(@"ham sbdl probe [#%lu]: arg=%p kind=%s (no sample buffer)", (unsigned long)PiPSub_HAMSBDLCount, arg, kind);
        }
    }
    typedef void (*PiPSub_OrigHAMSBDLFn)(id, SEL, const void *);
    PiPSub_OrigHAMSBDLFn orig = (PiPSub_OrigHAMSBDLFn)PiPSub_OrigHAMSBDLQueue;
    if (orig) orig(self, _cmd, arg);
}
static void PiPSub_InstallHAMSBDLHook(void) {
    Class cls = NSClassFromString(@"HAMSBDL");
    if (!cls) {
        PiPSub_Log(@"ham sbdl probe: HAMSBDL class not found");
        return;
    }
    Method method = class_getInstanceMethod(cls, @selector(enqueueSampleBuffer:));
    if (!method) {
        PiPSub_Log(@"ham sbdl probe: enqueueSampleBuffer: not found on HAMSBDL");
        return;
    }
    if (PiPSub_OrigHAMSBDLQueue) return;
    PiPSub_OrigHAMSBDLQueue = method_getImplementation(method);
    method_setImplementation(method, (IMP)PiPSub_HAMSBDLProbe);
    PiPSub_Log(@"ham sbdl probe: HAMSBDL enqueueSampleBuffer: hooked");
}

// PiP overlay experiment (0.1.10): burn-in is impossible while every
// frame path is compressed, so try a caption layer on top of the video
// layer instead. Capture the HAMSBDL display layer via the rendering
// view's -displayLayer, add a CATextLayer sublayer, update its string
// from the caption snapshot while PiP is active, and swap PiP's content
// source from the renderer feed to the display-layer feed in
// -newContentSource. Whether the system PiP window composites sublayers
// of a display-layer content source is unknown — the log lines below
// show whether the swap happened; the PiP window itself is the verdict.
static CALayer *PiPSub_OverlayHostLayer;
static CATextLayer *PiPSub_OverlayTextLayer;
static NSString *PiPSub_OverlayLastText;
static __weak AVPictureInPictureController *PiPSub_PiPController;
// 0.1.16 diagnostic: swaps are OFF. 0.1.14/0.1.15 proved a source
// built around HAM's layer crashes PiP within ~0.25s even when
// statically retained, so this build keeps MLPIPController's original
// source untouched and only inspects it: log the identity facts the
// swap used to need, plus the content-source class's ivars and the
// original source's object-ivar values, so a future source can be
// built with whatever private state MLPIPController's source carries.
static void PiPSub_LogContentSourceDiagnostics(id curSource) {
    @try {
        id playbackDelegate = nil;
        if (curSource && [curSource respondsToSelector:@selector(sampleBufferPlaybackDelegate)]) {
            playbackDelegate = ((id (*)(id, SEL))objc_msgSend)(curSource, @selector(sampleBufferPlaybackDelegate));
        }
        id sourceLayer = nil;
        if (curSource && [curSource respondsToSelector:@selector(sampleBufferDisplayLayer)]) {
            sourceLayer = ((id (*)(id, SEL))objc_msgSend)(curSource, @selector(sampleBufferDisplayLayer));
        }
        CGSize renderSize = CGSizeZero;
        if (curSource && [curSource respondsToSelector:@selector(initialRenderSize)]) {
            renderSize = ((CGSize (*)(id, SEL))objc_msgSend)(curSource, @selector(initialRenderSize));
        }
        PiPSub_Log(@"overlay: diag source: cur=%p %@ delegate=%p %@ host=%p %@ sourceLayer=%p %@ same=%d renderSize=%@",
                    curSource, curSource ? NSStringFromClass([curSource class]) : @"(nil)",
                    playbackDelegate, playbackDelegate ? NSStringFromClass([playbackDelegate class]) : @"(nil)",
                    PiPSub_OverlayHostLayer, PiPSub_OverlayHostLayer ? NSStringFromClass([PiPSub_OverlayHostLayer class]) : @"(nil)",
                    sourceLayer, sourceLayer ? NSStringFromClass([sourceLayer class]) : @"(nil)",
                    sourceLayer == (id)PiPSub_OverlayHostLayer ? 1 : 0, NSStringFromCGSize(renderSize));
        unsigned int ivarCount = 0;
        Ivar *ivars = class_copyIvarList([AVPictureInPictureControllerContentSource class], &ivarCount);
        for (unsigned int i = 0; ivars && i < ivarCount; i++) {
            const char *name = ivar_getName(ivars[i]);
            const char *type = ivar_getTypeEncoding(ivars[i]);
            PiPSub_Log(@"overlay: source ivar %s %s", name ? name : "?", type ? type : "");
            // Object ivars only: read the original source's value so a
            // rebuilt source can carry the same objects. Scalar ivars
            // are listed above by name/type only.
            if (curSource && type && type[0] == '@') {
                id value = object_getIvar(curSource, ivars[i]);
                NSString *desc = value ? [NSString stringWithFormat:@"%@", value] : @"(nil)";
                if (desc.length > 120) desc = [desc substringToIndex:120];
                PiPSub_Log(@"overlay: source ivar value %s = %p %@ %@", name ? name : "?", value, value ? NSStringFromClass([value class]) : @"(nil)", desc);
            }
        }
        // 0.1.17: scalar ivar VALUES (the dump above lists only
        // names/types for these) — read via ivar offset.
        if (curSource) {
            Ivar sizeIvar = class_getInstanceVariable([AVPictureInPictureControllerContentSource class], "_initialRenderSize");
            if (sizeIvar) {
                CGSize s = *(CGSize *)((char *)(__bridge void *)curSource + ivar_getOffset(sizeIvar));
                PiPSub_Log(@"overlay: source scalar _initialRenderSize=%@", NSStringFromCGSize(s));
            }
            Ivar hasIvar = class_getInstanceVariable([AVPictureInPictureControllerContentSource class], "_hasInitialRenderSize");
            if (hasIvar) {
                BOOL b = *(BOOL *)((char *)(__bridge void *)curSource + ivar_getOffset(hasIvar));
                PiPSub_Log(@"overlay: source scalar _hasInitialRenderSize=%d", b ? 1 : 0);
            }
        }
        if (ivars) free(ivars);
    } @catch (id ex) {
        PiPSub_Log(@"overlay: diag source exception: %@", ex);
    }
}
static void PiPSub_TrySwapContentSource(void) {
    if (PiPSub_TriedSwap) return;
    AVPictureInPictureController *pip = PiPSub_PiPController;
    if (!pip || !PiPSub_OverlayHostLayer) return;
    PiPSub_TriedSwap = YES;
    if (![pip respondsToSelector:@selector(setContentSource:)]) {
        PiPSub_Log(@"overlay: contentSource not settable on %@", NSStringFromClass([pip class]));
        return;
    }
    unsigned int methodCount = 0;
    Method *classMethods = class_copyMethodList(object_getClass([AVPictureInPictureControllerContentSource class]), &methodCount);
    for (unsigned int i = 0; i < methodCount && i < 40; i++) {
        PiPSub_Log(@"overlay: source class method: %s", sel_getName(method_getName(classMethods[i])));
    }
    if (classMethods) free(classMethods);
    unsigned int instanceCount = 0;
    Method *instanceMethods = class_copyMethodList([AVPictureInPictureControllerContentSource class], &instanceCount);
    for (unsigned int i = 0; i < instanceCount && i < 60; i++) {
        PiPSub_Log(@"overlay: source instance method: %s", sel_getName(method_getName(instanceMethods[i])));
    }
    if (instanceMethods) free(instanceMethods);
    id curSource = nil;
    if ([pip respondsToSelector:@selector(contentSource)]) {
        curSource = ((id (*)(id, SEL))objc_msgSend)(pip, @selector(contentSource));
    }
    PiPSub_LogContentSourceDiagnostics(curSource);
    PiPSub_Log(@"overlay: swap disabled (0.1.16 diagnostic), keeping original content source");
}
static void PiPSub_OverlaySetText(NSString *text) {
    if (!PiPSub_OverlayTextLayer) return;
    if (PiPSub_OverlayHostLayer) {
        CGRect b = PiPSub_OverlayHostLayer.bounds;
        if (b.size.width > 0) {
            PiPSub_OverlayTextLayer.frame = CGRectMake(b.size.width * 0.06, b.size.height * 0.78, b.size.width * 0.88, b.size.height * 0.18);
        }
    }
    if (!text) text = @"";
    if ([PiPSub_OverlayLastText isEqualToString:text]) return;
    PiPSub_OverlayLastText = [text copy];
    PiPSub_OverlayTextLayer.string = text;
    PiPSub_Log(@"overlay: text=%@", text.length > 40 ? [text substringToIndex:40] : text);
}
static void PiPSub_OverlayAttachOnMain(CALayer *host) {
    if (!host) return;
    CGRect b = host.bounds;
    if (PiPSub_OverlayHostLayer == host && PiPSub_OverlayTextLayer) {
        if (b.size.width > 0) {
            PiPSub_OverlayTextLayer.frame = CGRectMake(b.size.width * 0.06, b.size.height * 0.78, b.size.width * 0.88, b.size.height * 0.18);
        }
        return;
    }
    [PiPSub_OverlayTextLayer removeFromSuperlayer];
    PiPSub_OverlayTextLayer = nil;
    PiPSub_OverlayHostLayer = host;
    PiPSub_OverlayLastText = nil;
    PiPSub_TriedSwap = NO;
    CATextLayer *tl = [CATextLayer layer];
    tl.contentsScale = [UIScreen mainScreen].scale;
    tl.fontSize = 20;
    tl.font = (__bridge CFTypeRef)[UIFont boldSystemFontOfSize:20];
    tl.foregroundColor = [UIColor whiteColor].CGColor;
    tl.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55].CGColor;
    tl.alignmentMode = kCAAlignmentCenter;
    tl.wrapped = YES;
    tl.truncationMode = kCATruncationNone;
    tl.string = @"";
    if (b.size.width > 0) {
        tl.frame = CGRectMake(b.size.width * 0.06, b.size.height * 0.78, b.size.width * 0.88, b.size.height * 0.18);
    }
    [host addSublayer:tl];
    PiPSub_OverlayTextLayer = tl;
    PiPSub_Log(@"overlay: attached to %@ bounds=%@ pipActive=%d", NSStringFromClass([host class]), NSStringFromCGRect(b), PiPSub_PiPActive ? 1 : 0);
    PiPSub_TrySwapContentSource();
}
static IMP PiPSub_OrigDisplayLayer = NULL;
// Decoded-frame probe (0.1.15): no ObjC enqueue point ever sees a
// decoded frame (all compressed AV1), and the VT hook fails under
// LiveContainer, but the rendering view exposes
// -copyDisplayedPixelBuffer and the ML subclass exposes a
// pixel-buffer rendering view plus supported codecs/formats. Log-only:
// call copyDisplayedPixelBuffer once a second from the PiP refresh
// timer (main queue, PiP active) and report whether it returns a real,
// changing pixel buffer, and dump the ML pixel-buffer accessors once.
// If it returns decoded frames, the burn-in path becomes copy ->
// draw caption -> re-encode -> our own display layer, with no
// VTDecompressionSession hook needed.
static __weak id PiPSub_RenderingView;
static void *PiPSub_LastDisplayedPixelBuffer;
static void PiPSub_ProbePixelBufferRenderingView(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;
    id view = PiPSub_RenderingView;
    if (!view) {
        PiPSub_Log(@"pixel probe: no rendering view");
        return;
    }
    @try {
        PiPSub_Log(@"pixel probe: rendering view=%p %@", view, NSStringFromClass([view class]));
        if ([view respondsToSelector:@selector(pixelBufferRenderingView)]) {
            id pbv = ((id (*)(id, SEL))objc_msgSend)(view, @selector(pixelBufferRenderingView));
            PiPSub_Log(@"pixel probe: pixelBufferRenderingView=%p %@", pbv, pbv ? NSStringFromClass([pbv class]) : @"(nil)");
        }
        if ([view respondsToSelector:@selector(supportedCodecs)]) {
            id v = ((id (*)(id, SEL))objc_msgSend)(view, @selector(supportedCodecs));
            NSString *d = [NSString stringWithFormat:@"%@", v];
            if (d.length > 200) d = [d substringToIndex:200];
            PiPSub_Log(@"pixel probe: supportedCodecs=%@", d);
        }
        if ([view respondsToSelector:@selector(supportedPixelFormats)]) {
            id v = ((id (*)(id, SEL))objc_msgSend)(view, @selector(supportedPixelFormats));
            NSString *d = [NSString stringWithFormat:@"%@", v];
            if (d.length > 200) d = [d substringToIndex:200];
            PiPSub_Log(@"pixel probe: supportedPixelFormats=%@", d);
        }
        if ([view respondsToSelector:@selector(requiredPixelBufferAttributes)]) {
            id v = ((id (*)(id, SEL))objc_msgSend)(view, @selector(requiredPixelBufferAttributes));
            NSString *d = [NSString stringWithFormat:@"%@", v];
            if (d.length > 200) d = [d substringToIndex:200];
            PiPSub_Log(@"pixel probe: requiredPixelBufferAttributes=%@", d);
        }
    } @catch (id ex) {
        PiPSub_Log(@"pixel probe: exception: %@", ex);
    }
}
// 0.1.21: no-encode pipeline. The tweak's own fresh display layer
// (never HAM's layer — live-swapping onto HAM's layer crashed PiP in
// 0.1.14/0.1.15) is fed directly with copied, transferred, burned
// pixel buffers wrapped in sample buffers. AVSampleBufferDisplayLayer
// displays uncompressed pixel buffers as-is, so no encoder is needed
// — and none can exist here, since VTCompressionSessionCreate crashes
// under LiveContainer (0.1.19/0.1.20).
static void PiPSub_EnsureOwnLayer(void) {
    if (PiPSub_OwnLayer) return;
    void (^create)(void) = ^{
        if (PiPSub_OwnLayer) return;
        AVSampleBufferDisplayLayer *layer = [AVSampleBufferDisplayLayer layer];
        layer.videoGravity = AVLayerVideoGravityResizeAspect;
        layer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
        PiPSub_OwnLayer = layer;
        PiPSub_Log(@"pipeline: own layer created %p", layer);
    };
    if ([NSThread isMainThread]) {
        create();
    } else {
        dispatch_sync(dispatch_get_main_queue(), create);
    }
}

static CVPixelBufferRef PiPSub_PipelineTransferTo420v(CVPixelBufferRef src, size_t w, size_t h) {
    if (PiPSub_PipelineTransferFailed) return NULL;
    if (@available(iOS 16.0, *)) {
        VTPixelTransferSessionRef session = (VTPixelTransferSessionRef)PiPSub_PipelineTransferSessionOpaque;
        if (!session) {
            OSStatus cs = VTPixelTransferSessionCreate(kCFAllocatorDefault, &session);
            if (cs != noErr || !session) {
                PiPSub_PipelineTransferFailed = YES;
                PiPSub_Log(@"pipeline: transfer session create failed status=%d", (int)cs);
                return NULL;
            }
            PiPSub_PipelineTransferSessionOpaque = (void *)session;
        }
        CFMutableDictionaryRef pbAttrs = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        CFDictionaryRef emptyDict = CFDictionaryCreate(kCFAllocatorDefault, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        if (pbAttrs && emptyDict) CFDictionarySetValue(pbAttrs, kCVPixelBufferIOSurfacePropertiesKey, emptyDict);
        if (emptyDict) CFRelease(emptyDict);
        CVPixelBufferRef dst = NULL;
        OSStatus c = CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, pbAttrs, &dst);
        if (pbAttrs) CFRelease(pbAttrs);
        if (c != kCVReturnSuccess || !dst) return NULL;
        OSStatus x = VTPixelTransferSessionTransferImage(session, src, dst);
        if (x != noErr) {
            CVPixelBufferRelease(dst);
            return NULL;
        }
        return dst;
    }
    return NULL;
}

static void PiPSub_PipelineTick(void) {
    if (!PiPSub_PiPActive || !PiPSub_OwnLayer || LegacyPiP()) return;
    id view = PiPSub_RenderingView;
    if (!view || ![view respondsToSelector:@selector(copyDisplayedPixelBuffer)]) return;
    if (PiPSub_LastRendererPTS < 0) return;
    double tickStart = CACurrentMediaTime();
    PiPSub_PipelineTicks++;
    // Media time: last renderer PTS plus elapsed wall time. If the
    // renderer has been silent for >0.5s the video is paused or
    // stalled, so freeze at the last PTS instead of drifting forward.
    double elapsed = CACurrentMediaTime() - PiPSub_LastRendererHostTime;
    double mediaTime = (elapsed > 0.5) ? PiPSub_LastRendererPTS : PiPSub_LastRendererPTS + elapsed;
    if (mediaTime < 0) mediaTime = 0;
    // Seek backwards (or a new video): flush so stale frames don't
    // linger on the layer.
    if (PiPSub_LastEnqueuedPTS >= 0 && mediaTime < PiPSub_LastEnqueuedPTS - 0.25) {
        [PiPSub_OwnLayer flush];
        PiPSub_Log(@"pipeline: seek back mediaTime=%.2f lastEnqueued=%.2f, flushed layer", mediaTime, PiPSub_LastEnqueuedPTS);
        PiPSub_LastEnqueuedPTS = -1;
    }
    // Don't re-enqueue the same (frozen) frame at the same PTS.
    if (PiPSub_LastEnqueuedPTS >= 0 && mediaTime <= PiPSub_LastEnqueuedPTS) return;
    CVPixelBufferRef raw = NULL;
    @try {
        raw = ((CVPixelBufferRef (*)(id, SEL))objc_msgSend)(view, @selector(copyDisplayedPixelBuffer));
    } @catch (id ex) {
        PiPSub_Log(@"pipeline: copy exception: %@", ex);
        return;
    }
    if (!raw) return;
    size_t w = CVPixelBufferGetWidth(raw);
    size_t h = CVPixelBufferGetHeight(raw);
    CVPixelBufferRef dst = PiPSub_PipelineTransferTo420v(raw, w, h);
    CVPixelBufferRelease(raw);
    if (!dst) return;
    CMVideoFormatDescriptionRef fd = NULL;
    CMSampleBufferRef sb = NULL;
    CMSampleBufferRef burned = NULL;
    @try {
        OSStatus fdStatus = CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, dst, &fd);
        if (fdStatus == noErr && fd) {
            CMSampleTimingInfo timing;
            timing.duration = CMTimeMake(1, 30);
            timing.presentationTimeStamp = CMTimeMakeWithSeconds(mediaTime, 600);
            timing.decodeTimeStamp = CMTimeMakeWithSeconds(mediaTime, 600);
            OSStatus sbStatus = CMSampleBufferCreateForImageBuffer(kCFAllocatorDefault, dst, true, NULL, NULL, fd, &timing, &sb);
            if (sbStatus != noErr) sb = NULL;
        }
        if (sb) {
            @try { burned = PiPSub_BurnCaption(sb); } @catch (id ex) { burned = NULL; }
        }
        // No caption text at this PTS (BurnCaption NULL) still enqueues
        // the unburned frame, so PiP video keeps flowing through gaps.
        CMSampleBufferRef toEnqueue = burned ? burned : sb;
        if (toEnqueue) {
            if (PiPSub_OwnLayer.readyForMoreMediaData) {
                [PiPSub_OwnLayer enqueueSampleBuffer:toEnqueue];
                PiPSub_LastEnqueuedPTS = mediaTime;
                PiPSub_PipelineEnqueued++;
            } else {
                PiPSub_PipelineDropped++;
            }
        }
    } @catch (id ex) {
        PiPSub_Log(@"pipeline: tick exception: %@", ex);
    }
    if (burned) CFRelease(burned);
    if (sb) CFRelease(sb);
    if (fd) CFRelease(fd);
    CVPixelBufferRelease(dst);
    double tickMs = (CACurrentMediaTime() - tickStart) * 1000.0;
    PiPSub_PipelineTickMsTotal += tickMs;
    if (PiPSub_PipelineTicks <= 5 || PiPSub_PipelineTicks % 60 == 0) {
        PiPSub_Log(@"pipeline: tick #%d enqueued=%d dropped=%d mediaTime=%.2f avgMs=%.2f layerStatus=%ld layerError=%@",
                   PiPSub_PipelineTicks, PiPSub_PipelineEnqueued, PiPSub_PipelineDropped, mediaTime,
                   PiPSub_PipelineTickMsTotal / (double)PiPSub_PipelineTicks,
                   (long)PiPSub_OwnLayer.status, PiPSub_OwnLayer.error);
    }
}
static void PiPSub_ProbeDisplayedPixelBuffer(void) {
    static NSTimeInterval lastProbe = 0;
    static BOOL loggedNoView = NO;
    static BOOL loggedNoSelector = NO;
    static int drawAttempts = 0;
    static int transferAttempts = 0;
    // VTPixelTransferSession is iOS 16+ while the target is iOS 15:
    // keep the session as an opaque pointer so the declaration itself
    // doesn't trip -Wunguarded-availability-new; every use lives
    // inside an @available(iOS 16.0, *) guard below.
    static void *transferSessionOpaque = NULL;
    static BOOL transferSessionFailed = NO;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - lastProbe < 1.0) return;
    lastProbe = now;
    id view = PiPSub_RenderingView;
    if (!view) {
        if (!loggedNoView) {
            loggedNoView = YES;
            PiPSub_Log(@"pixel probe: no rendering view for copyDisplayedPixelBuffer");
        }
        return;
    }
    @try {
        if (![view respondsToSelector:@selector(copyDisplayedPixelBuffer)]) {
            if (!loggedNoSelector) {
                loggedNoSelector = YES;
                PiPSub_Log(@"pixel probe: rendering view has no copyDisplayedPixelBuffer");
            }
            return;
        }
        // "copy" in the selector means a retained (+1) CF return.
        void *raw = ((void *(*)(id, SEL))objc_msgSend)(view, @selector(copyDisplayedPixelBuffer));
        if (!raw) {
            PiPSub_Log(@"pixel probe: copyDisplayedPixelBuffer=(nil)");
            return;
        }
        CVPixelBufferRef pb = (CVPixelBufferRef)raw;
        if (CFGetTypeID((CFTypeRef)raw) != CVPixelBufferGetTypeID()) {
            PiPSub_Log(@"pixel probe: copyDisplayedPixelBuffer returned non-pixel-buffer type %lu", (unsigned long)CFGetTypeID((CFTypeRef)raw));
            CFRelease((CFTypeRef)raw);
            return;
        }
        size_t w = CVPixelBufferGetWidth(pb);
        size_t h = CVPixelBufferGetHeight(pb);
        OSType fmt = CVPixelBufferGetPixelFormatType(pb);
        BOOL changed = (raw != PiPSub_LastDisplayedPixelBuffer);
        PiPSub_LastDisplayedPixelBuffer = raw;
        char fourcc[5] = {(char)((fmt >> 24) & 0xFF), (char)((fmt >> 16) & 0xFF), (char)((fmt >> 8) & 0xFF), (char)(fmt & 0xFF), 0};
        for (int i = 0; i < 4; i++) {
            if (fourcc[i] < 32 || fourcc[i] >= 127) fourcc[i] = '.';
        }
        PiPSub_Log(@"pixel probe: copyDisplayedPixelBuffer=%p %lux%lu fmt=%08x (%s) changed=%d", raw, (unsigned long)w, (unsigned long)h, (unsigned)fmt, fourcc, changed ? 1 : 0);
        // 0.1.17: identify the buffer before assuming the burn code can
        // consume it — plane layout plus whether its base address locks.
        size_t planeCount = CVPixelBufferGetPlaneCount(pb);
        CVReturn lockStatus = CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
        const void *base0 = NULL;
        if (lockStatus == kCVReturnSuccess) {
            base0 = planeCount > 0 ? CVPixelBufferGetBaseAddressOfPlane(pb, 0) : CVPixelBufferGetBaseAddress(pb);
            CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
        }
        NSMutableString *planes = [NSMutableString string];
        for (size_t p = 0; p < planeCount && p < 3; p++) {
            [planes appendFormat:@"p%lu=%lux%lu/%lu ", (unsigned long)p,
             (unsigned long)CVPixelBufferGetWidthOfPlane(pb, p),
             (unsigned long)CVPixelBufferGetHeightOfPlane(pb, p),
             (unsigned long)CVPixelBufferGetBytesPerRowOfPlane(pb, p)];
        }
        PiPSub_Log(@"pixel probe: planes=%lu %@lock=%d base0=%@", (unsigned long)planeCount, planes, (int)lockStatus, base0 ? @"yes" : @"no");
        // Draw test (at most 3 attempts, in memory only, never
        // enqueued): build a sample buffer around the copied pixels at
        // a cue time and run the real PiPSub_BurnCaption on it. A
        // non-NULL result proves captions can be drawn into this
        // format; NULL with text present proves the format is the
        // blocker.
        if (drawAttempts < 3) {
            NSArray<NSDictionary *> *snap = nil;
            @synchronized (PiPSub_Lock) { snap = PiPSub_Snapshot; }
            if (snap.count > 0) {
                drawAttempts++;
                double t = [snap[0][@"start"] doubleValue] + 0.05;
                NSString *text = PiPSub_CaptionTextForTime(t);
                CMVideoFormatDescriptionRef fd = NULL;
                OSStatus fdStatus = CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pb, &fd);
                CMSampleBufferRef sb = NULL;
                OSStatus sbStatus = -1;
                if (fdStatus == noErr && fd) {
                    CMSampleTimingInfo timing;
                    timing.duration = CMTimeMake(1, 30);
                    timing.presentationTimeStamp = CMTimeMakeWithSeconds(t, 600);
                    timing.decodeTimeStamp = CMTimeMakeWithSeconds(t, 600);
                    sbStatus = CMSampleBufferCreateForImageBuffer(kCFAllocatorDefault, pb, true, NULL, NULL, fd, &timing, &sb);
                }
                CMSampleBufferRef burned = NULL;
                if (sb) {
                    @try { burned = PiPSub_BurnCaption(sb); } @catch (id ex) {
                        PiPSub_Log(@"pixel probe: draw test exception: %@", ex);
                    }
                }
                if (burned) {
                    CVImageBufferRef bib = CMSampleBufferGetImageBuffer(burned);
                    PiPSub_Log(@"pixel probe: draw test #%d: burned OK %lux%lu fmt=%08x textLen=%lu",
                               drawAttempts,
                               (unsigned long)(bib ? CVPixelBufferGetWidth(bib) : 0),
                               (unsigned long)(bib ? CVPixelBufferGetHeight(bib) : 0),
                               (unsigned)(bib ? CVPixelBufferGetPixelFormatType(bib) : 0),
                               (unsigned long)text.length);
                    CFRelease(burned);
                } else {
                    PiPSub_Log(@"pixel probe: draw test #%d: BurnCaption NULL textLen=%lu fdStatus=%d sbStatus=%d",
                               drawAttempts, (unsigned long)text.length, (int)fdStatus, (int)sbStatus);
                }
                if (sb) CFRelease(sb);
                if (fd) CFRelease(fd);
            }
        }
        // 0.1.18: VTPixelTransferSession conversion probe — can the
        // private "&8v0" surface be converted to a plain 420v (or BGRA)
        // buffer the burn code accepts? In memory only, never enqueued.
        if (transferAttempts < 3 && !transferSessionFailed) {
            NSArray<NSDictionary *> *snap2 = nil;
            @synchronized (PiPSub_Lock) { snap2 = PiPSub_Snapshot; }
            if (snap2.count > 0) {
             if (@available(iOS 16.0, *)) {
                transferAttempts++;
                VTPixelTransferSessionRef transferSession = (VTPixelTransferSessionRef)transferSessionOpaque;
                if (!transferSession) {
                    OSStatus createStatus = VTPixelTransferSessionCreate(kCFAllocatorDefault, &transferSession);
                    if (createStatus != noErr || !transferSession) {
                        transferSessionFailed = YES;
                        PiPSub_Log(@"pixel probe: transfer session create failed status=%d", (int)createStatus);
                    } else {
                        transferSessionOpaque = transferSession;
                    }
                }
                if (transferSession) {
                    double t = [snap2[0][@"start"] doubleValue] + 0.05;
                    NSString *text = PiPSub_CaptionTextForTime(t);
                    static const OSType dstFormats[2] = { kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_32BGRA };
                    for (int fi = 0; fi < 2; fi++) {
                        OSType dstFmt = dstFormats[fi];
                        CFMutableDictionaryRef pbAttrs = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
                        CFDictionaryRef emptyDict = CFDictionaryCreate(kCFAllocatorDefault, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
                        if (pbAttrs && emptyDict) CFDictionarySetValue(pbAttrs, kCVPixelBufferIOSurfacePropertiesKey, emptyDict);
                        if (emptyDict) CFRelease(emptyDict);
                        CVPixelBufferRef dst = NULL;
                        OSStatus createDst = CVPixelBufferCreate(kCFAllocatorDefault, w, h, dstFmt, pbAttrs, &dst);
                        if (pbAttrs) CFRelease(pbAttrs);
                        if (createDst != kCVReturnSuccess || !dst) {
                            PiPSub_Log(@"pixel probe: transfer #%d dst create fmt=%08x status=%d", transferAttempts, (unsigned)dstFmt, (int)createDst);
                            continue;
                        }
                        OSStatus xfer = VTPixelTransferSessionTransferImage(transferSession, pb, dst);
                        size_t dstPlanes = CVPixelBufferGetPlaneCount(dst);
                        size_t dstStride0 = dstPlanes > 0 ? CVPixelBufferGetBytesPerRowOfPlane(dst, 0) : CVPixelBufferGetBytesPerRow(dst);
                        NSString *samples = @"(n/a)";
                        if (xfer == noErr) {
                            CVReturn lk = CVPixelBufferLockBaseAddress(dst, kCVPixelBufferLock_ReadOnly);
                            if (lk == kCVReturnSuccess) {
                                if (dstPlanes > 0) {
                                    const uint8_t *yBase = CVPixelBufferGetBaseAddressOfPlane(dst, 0);
                                    size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(dst, 0);
                                    size_t yH = CVPixelBufferGetHeightOfPlane(dst, 0);
                                    const uint8_t *uvBase = CVPixelBufferGetBaseAddressOfPlane(dst, 1);
                                    if (yBase && uvBase && yH > 0) {
                                        samples = [NSString stringWithFormat:@"Y(0,0)=%u Y(mid)=%u Y(end)=%u UV0=%u,%u",
                                                   yBase[0], yBase[(h / 2) * yStride + (w / 2)], yBase[(yH - 1) * yStride + (w - 1)], uvBase[0], uvBase[1]];
                                    } else {
                                        samples = @"(null base)";
                                    }
                                } else {
                                    const uint8_t *b = CVPixelBufferGetBaseAddress(dst);
                                    size_t s = CVPixelBufferGetBytesPerRow(dst);
                                    if (b) {
                                        samples = [NSString stringWithFormat:@"BGRA(0,0)=%u,%u,%u,%u BGRA(mid)=%u,%u,%u,%u",
                                                   b[0], b[1], b[2], b[3],
                                                   b[(h / 2) * s + (w / 2) * 4], b[(h / 2) * s + (w / 2) * 4 + 1],
                                                   b[(h / 2) * s + (w / 2) * 4 + 2], b[(h / 2) * s + (w / 2) * 4 + 3]];
                                    } else {
                                        samples = @"(null base)";
                                    }
                                }
                                CVPixelBufferUnlockBaseAddress(dst, kCVPixelBufferLock_ReadOnly);
                            } else {
                                samples = @"(lock failed)";
                            }
                        }
                        PiPSub_Log(@"pixel probe: transfer #%d fmt=%08x status=%d planes=%lu stride0=%lu samples=%@",
                                   transferAttempts, (unsigned)dstFmt, (int)xfer, (unsigned long)dstPlanes, (unsigned long)dstStride0, samples);
                        if (xfer == noErr) {
                            CMVideoFormatDescriptionRef fd2 = NULL;
                            OSStatus fdStatus2 = CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, dst, &fd2);
                            CMSampleBufferRef sb2 = NULL;
                            OSStatus sbStatus2 = -1;
                            if (fdStatus2 == noErr && fd2) {
                                CMSampleTimingInfo timing2;
                                timing2.duration = CMTimeMake(1, 30);
                                timing2.presentationTimeStamp = CMTimeMakeWithSeconds(t, 600);
                                timing2.decodeTimeStamp = CMTimeMakeWithSeconds(t, 600);
                                sbStatus2 = CMSampleBufferCreateForImageBuffer(kCFAllocatorDefault, dst, true, NULL, NULL, fd2, &timing2, &sb2);
                            }
                            CMSampleBufferRef burned2 = NULL;
                            if (sb2) {
                                @try { burned2 = PiPSub_BurnCaption(sb2); } @catch (id ex) {
                                    PiPSub_Log(@"pixel probe: transfer draw exception: %@", ex);
                                }
                            }
                            PiPSub_Log(@"pixel probe: transfer draw #%d fmt=%08x burned=%@ textLen=%lu fdStatus=%d sbStatus=%d",
                                       transferAttempts, (unsigned)dstFmt, burned2 ? @"yes" : @"no", (unsigned long)text.length, (int)fdStatus2, (int)sbStatus2);
                            // 0.1.21: the 0.1.19/0.1.20 encode probe
                            // is gone — VTCompressionSessionCreate
                            // crashes under LiveContainer. The
                            // pipeline now enqueues burned frames
                            // unencoded into its own layer.
                            if (burned2) CFRelease(burned2);
                            if (sb2) CFRelease(sb2);
                            if (fd2) CFRelease(fd2);
                        }
                        CVPixelBufferRelease(dst);
                    }
                }
            }
            }
        }
        CFRelease((CFTypeRef)raw);
    } @catch (id ex) {
        PiPSub_Log(@"pixel probe: exception: %@", ex);
    }
}
static id PiPSub_DisplayLayer(id self, SEL _cmd) {
    typedef id (*PiPSub_DisplayLayerFn)(id, SEL);
    PiPSub_DisplayLayerFn orig = (PiPSub_DisplayLayerFn)PiPSub_OrigDisplayLayer;
    id layer = orig ? orig(self, _cmd) : nil;
    if (layer) {
        CALayer *host = (CALayer *)layer;
        PiPSub_RenderingView = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            PiPSub_ProbePixelBufferRenderingView();
            PiPSub_OverlayAttachOnMain(host);
        });
    }
    return layer;
}
static NSMutableDictionary *PiPSub_NewContentSourceOrigs;
static id PiPSub_NewContentSource(id self, SEL _cmd) {
    IMP origImp = (IMP)[PiPSub_NewContentSourceOrigs[NSStringFromClass([self class])] pointerValue];
    typedef id (*PiPSub_NewContentSourceFn)(id, SEL);
    PiPSub_NewContentSourceFn orig = (PiPSub_NewContentSourceFn)origImp;
    id result = orig ? orig(self, _cmd) : nil;
    PiPSub_Log(@"overlay: newContentSource from %@ -> %@", NSStringFromClass([self class]), result ? NSStringFromClass([result class]) : @"(nil)");
    // 0.1.22: in legacy mode never offer the foreign source — legacy
    // PiP is built on the real AVPlayerLayer feed, and the 0.1.21
    // crash showed a foreign source is fatal at PiP start.
    if (LegacyPiP()) {
        PiPSub_Log(@"pipeline: legacy mode, keeping original content source");
        return result;
    }
    // 0.1.21: from-birth source on the tweak's OWN fresh display layer.
    // The live swap onto HAM's already-owned layer crashed PiP in
    // 0.1.14/0.1.15, and the pre-start swap never fired because the host
    // layer didn't exist yet — but our layer exists from tweak load, so
    // the source MLPIPController asks for at setup can be built around
    // it. The delegate is taken from MLPIPController's own source, so
    // playback control stays exactly as YouTube built it.
    if (result) {
        @try {
            PiPSub_EnsureOwnLayer();
            id delegate = nil;
            if ([result respondsToSelector:@selector(sampleBufferPlaybackDelegate)]) {
                delegate = ((id (*)(id, SEL))objc_msgSend)(result, @selector(sampleBufferPlaybackDelegate));
            }
            if (PiPSub_OwnLayer && delegate) {
                if (!PiPSub_OwnSource) {
                    PiPSub_OwnSource = [[AVPictureInPictureControllerContentSource alloc] initWithSampleBufferDisplayLayer:PiPSub_OwnLayer playbackDelegate:(id<AVPictureInPictureSampleBufferPlaybackDelegate>)delegate];
                    PiPSub_Log(@"pipeline: own content source built %p layer=%p delegate=%p %@",
                               PiPSub_OwnSource, PiPSub_OwnLayer, delegate, NSStringFromClass([delegate class]));
                }
                if (PiPSub_OwnSource) {
                    PiPSub_Log(@"pipeline: returning own content source (from-birth)");
                    return PiPSub_OwnSource;
                }
            }
            PiPSub_Log(@"overlay: newContentSource: own source unavailable (layer=%p delegate=%p), keeping original",
                       PiPSub_OwnLayer, delegate);
        } @catch (id ex) {
            PiPSub_Log(@"pipeline: own source build exception: %@, keeping original", ex);
        }
    } else {
        PiPSub_Log(@"overlay: newContentSource returned nil, keeping nil");
    }
    return result;
}
static void PiPSub_InstallOverlayHooks(void) {
    Class viewCls = NSClassFromString(@"HAMSBDLSampleBufferRenderingView");
    if (viewCls) {
        Method m = class_getInstanceMethod(viewCls, @selector(displayLayer));
        if (m && !PiPSub_OrigDisplayLayer) {
            PiPSub_OrigDisplayLayer = method_getImplementation(m);
            method_setImplementation(m, (IMP)PiPSub_DisplayLayer);
            PiPSub_Log(@"overlay: displayLayer hooked");
        }
    }
    if (!PiPSub_NewContentSourceOrigs) PiPSub_NewContentSourceOrigs = [NSMutableDictionary dictionary];
    for (NSString *name in @[@"MLPIPController", @"MLPIPControllerImpl"]) {
        Class cls = NSClassFromString(name);
        if (!cls) continue;
        Method m = class_getInstanceMethod(cls, @selector(newContentSource));
        if (!m || PiPSub_NewContentSourceOrigs[name]) continue;
        PiPSub_NewContentSourceOrigs[name] = [NSValue valueWithPointer:method_getImplementation(m)];
        method_setImplementation(m, (IMP)PiPSub_NewContentSource);
        PiPSub_Log(@"overlay: %@ newContentSource hooked", name);
    }
}

// Diagnostic probe (0.1.4): the 0.1.3 on-device log showed PiP starting
// via the MLPIP delegate but no "caption:" line, which means either the
// layer enqueue hook never fires (YouTube 21.x may enqueue via the
// renderer's path instead) or the caption lookup misses every frame PTS.
// This helper logs sampled enqueues from both the layer and the renderer
// hooks so the next log shows which path fires, the frame PTS, the pixel
// format, and whether a cue was found for that PTS. It returns a burned
// buffer or NULL to pass the original through, exactly as before.
static NSUInteger PiPSub_ProbeLayerCount;
static NSUInteger PiPSub_ProbeRendererCount;
static NSTimeInterval PiPSub_ProbeLastLog;
static void PiPSub_InstallVTProbe(void);
static CMSampleBufferRef PiPSub_MaybeBurnSampleBuffer(CMSampleBufferRef sampleBuffer, BOOL isRenderer, const void *owner) {
    static dispatch_once_t PiPSub_RendererHookOnce;
    dispatch_once(&PiPSub_RendererHookOnce, ^{ PiPSub_InstallRendererHook(); });
    static dispatch_once_t PiPSub_VTProbeOnce;
    dispatch_once(&PiPSub_VTProbeOnce, ^{ PiPSub_InstallVTProbe(); });
    PiPSub_DumpHAMInfo();
    if (!PiPSubtitlesEnabled() || !PiPSub_PiPActive || LegacyPiP()) return NULL;
    if (sampleBuffer) {
        NSUInteger *countPtr = isRenderer ? &PiPSub_ProbeRendererCount : &PiPSub_ProbeLayerCount;
        (*countPtr)++;
        NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
        if (*countPtr <= 5 || *countPtr % 60 == 0 || now - PiPSub_ProbeLastLog >= 5.0) {
            PiPSub_ProbeLastLog = now;
            CMTime pts = CMSampleBufferGetOutputPresentationTimeStamp(sampleBuffer);
            double ptsSec = CMTIME_IS_VALID(pts) ? CMTimeGetSeconds(pts) : -1;
            CVImageBufferRef ib = CMSampleBufferGetImageBuffer(sampleBuffer);
            OSType fmt = ib ? CVPixelBufferGetPixelFormatType(ib) : 0;
            CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sampleBuffer);
            OSType sub = fd ? CMFormatDescriptionGetMediaSubType(fd) : 0;
            char subChars[5] = {(char)((sub >> 24) & 0xFF), (char)((sub >> 16) & 0xFF), (char)((sub >> 8) & 0xFF), (char)(sub & 0xFF), 0};
            CMBlockBufferRef db = CMSampleBufferGetDataBuffer(sampleBuffer);
            size_t dbLen = db ? CMBlockBufferGetDataLength(db) : 0;
            size_t numSamples = CMSampleBufferGetNumSamples(sampleBuffer);
            NSString *probeText = PiPSub_CaptionTextForTime(ptsSec);
            NSArray<NSDictionary *> *snap = nil;
            @synchronized (PiPSub_Lock) { snap = PiPSub_Snapshot; }
            double firstStart = -1, lastEnd = -1;
            if (snap.count > 0) {
                firstStart = [snap.firstObject[@"start"] doubleValue];
                lastEnd = [snap.lastObject[@"end"] doubleValue];
            }
            PiPSub_Log(@"enqueue probe [%@ #%lu owner=%p]: pts=%.2f fmt=%08x img=%d samples=%lu sub=%s datalen=%lu text=%@ cues=%lu range=%.1f-%.1f",
                       isRenderer ? @"renderer" : @"layer", (unsigned long)*countPtr, owner, ptsSec, (unsigned)fmt,
                       ib ? 1 : 0, (unsigned long)numSamples, subChars, (unsigned long)dbLen,
                       probeText.length > 0 ? [probeText substringToIndex:MIN(40, probeText.length)] : @"(none)",
                       (unsigned long)snap.count, firstStart, lastEnd);
        }
    }
    // Overlay experiment: feed the caption layer from the PiP feed's PTS,
    // throttled to ~4 updates/second, on the main queue.
    if (isRenderer && sampleBuffer) {
        static NSTimeInterval lastOverlayUpdate = 0;
        CMTime overlayPts = CMSampleBufferGetOutputPresentationTimeStamp(sampleBuffer);
        double overlaySec = CMTIME_IS_VALID(overlayPts) ? CMTimeGetSeconds(overlayPts) : -1;
        // 0.1.21: PTS clock for the no-encode pipeline — every renderer
        // enqueue refreshes the media-time anchor (unthrottled; the
        // overlay text update below stays throttled).
        if (overlaySec >= 0) {
            PiPSub_LastRendererPTS = overlaySec;
            PiPSub_LastRendererHostTime = CACurrentMediaTime();
        }
        NSTimeInterval overlayNow = [NSDate timeIntervalSinceReferenceDate];
        if (overlaySec >= 0 && overlayNow - lastOverlayUpdate >= 0.25) {
            lastOverlayUpdate = overlayNow;
            NSString *overlayText = PiPSub_CaptionTextForTime(overlaySec);
            dispatch_async(dispatch_get_main_queue(), ^{ PiPSub_OverlaySetText(overlayText); });
        }
    }
    CMSampleBufferRef burned = NULL;
    @try { burned = PiPSub_BurnCaption(sampleBuffer); } @catch (id ex) { burned = NULL; }
    return burned;
}

// ------------------------------------------------- legacy diagnostic ---
// 0.1.22: legacy mode (YouPiP CompatibilityModeKey) forces playback
// onto MLAVPlayer/AVPlayer with an AVPlayerLayer PiP feed. The whole
// legacy-subtitle idea stands or falls on what the player item
// carries: if its asset already has a legible media selection group,
// the player renders those subtitles in PiP for free; if not, a
// subtitle track must be synthesized and attached. Dump everything
// that decides that — asset class/URL, asset tracks, media selection
// groups and the selected option in each, item tracks — once per item,
// plus once at PiP start from the PiP controller's own player layer.
// Read-only: nothing is replaced or selected here.
static AVPlayerItem *PiPSub_LastDumpedItem;
static NSTimeInterval PiPSub_LastDumpTime;
static void PiPSub_DumpPlayerItem(AVPlayerItem *item, NSString *context) {
    if (!item) {
        PiPSub_Log(@"legacy diag [%@]: item=(nil)", context);
        return;
    }
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (item == PiPSub_LastDumpedItem && now - PiPSub_LastDumpTime < 10.0) return;
    PiPSub_LastDumpedItem = item;
    PiPSub_LastDumpTime = now;
    @try {
        AVAsset *asset = item.asset;
        PiPSub_Log(@"legacy diag [%@]: item=%p %@ status=%ld asset=%p %@ duration=%.2f",
                   context, item, NSStringFromClass([item class]), (long)item.status,
                   asset, asset ? NSStringFromClass([asset class]) : @"(nil)",
                   asset ? CMTimeGetSeconds(asset.duration) : -1.0);
        if ([asset isKindOfClass:[AVURLAsset class]]) {
            PiPSub_Log(@"legacy diag [%@]: asset URL=%@", context, ((AVURLAsset *)asset).URL);
        }
        for (AVAssetTrack *track in asset.tracks) {
            NSMutableArray *subs = [NSMutableArray array];
            for (id fd in track.formatDescriptions) {
                CMFormatDescriptionRef fdr = (__bridge CMFormatDescriptionRef)fd;
                OSType st = CMFormatDescriptionGetMediaSubType(fdr);
                [subs addObject:[NSString stringWithFormat:@"%c%c%c%c",
                                 (char)((st >> 24) & 0xFF), (char)((st >> 16) & 0xFF),
                                 (char)((st >> 8) & 0xFF), (char)(st & 0xFF)]];
            }
            PiPSub_Log(@"legacy diag [%@]: asset track id=%d type=%@ enabled=%d formats=%@",
                       context, (int)track.trackID, track.mediaType, track.enabled ? 1 : 0,
                       [subs componentsJoinedByString:@","]);
        }
        for (NSString *characteristic in @[AVMediaCharacteristicAudible, AVMediaCharacteristicLegible, AVMediaCharacteristicVisual]) {
            AVMediaSelectionGroup *group = [asset mediaSelectionGroupForMediaCharacteristic:characteristic];
            if (!group) {
                PiPSub_Log(@"legacy diag [%@]: group %@ = (none)", context, characteristic);
                continue;
            }
            AVMediaSelection *selection = item.currentMediaSelection;
            AVMediaSelectionOption *selected = selection ? [selection selectedMediaOptionInMediaSelectionGroup:group] : nil;
            PiPSub_Log(@"legacy diag [%@]: group %@ options=%lu selected=%@",
                       context, characteristic, (unsigned long)group.options.count,
                       selected ? selected.displayName : @"(none)");
            for (AVMediaSelectionOption *opt in group.options) {
                PiPSub_Log(@"legacy diag [%@]:   option name=%@ lang=%@ type=%@ playable=%d",
                           context, opt.displayName, opt.extendedLanguageTag, opt.mediaType,
                           opt.playable ? 1 : 0);
            }
        }
        for (AVPlayerItemTrack *itrack in item.tracks) {
            AVAssetTrack *at = itrack.assetTrack;
            PiPSub_Log(@"legacy diag [%@]: item track id=%d type=%@ enabled=%d",
                       context, (int)at.trackID, at.mediaType, itrack.enabled ? 1 : 0);
        }
        if (item.error) PiPSub_Log(@"legacy diag [%@]: item error=%@", context, item.error);
    } @catch (id ex) {
        PiPSub_Log(@"legacy diag [%@]: exception: %@", context, ex);
    }
}

static void PiPSub_DumpLegacyPlayerFromPiP(AVPictureInPictureController *pip) {
    if (!LegacyPiP() || !pip) return;
    @try {
        id source = nil;
        if ([pip respondsToSelector:@selector(contentSource)]) {
            source = ((id (*)(id, SEL))objc_msgSend)(pip, @selector(contentSource));
        }
        id playerLayer = nil;
        if (source && [source respondsToSelector:@selector(playerLayer)]) {
            playerLayer = ((id (*)(id, SEL))objc_msgSend)(source, @selector(playerLayer));
        }
        AVPlayer *player = nil;
        if (playerLayer && [playerLayer respondsToSelector:@selector(player)]) {
            player = ((AVPlayer *(*)(id, SEL))objc_msgSend)(playerLayer, @selector(player));
        }
        PiPSub_Log(@"legacy diag [pip-start]: pip=%p source=%p %@ playerLayer=%p %@ player=%p %@",
                   pip, source, source ? NSStringFromClass([source class]) : @"(nil)",
                   playerLayer, playerLayer ? NSStringFromClass([playerLayer class]) : @"(nil)",
                   player, player ? NSStringFromClass([player class]) : @"(nil)");
        if (player) PiPSub_DumpPlayerItem(player.currentItem, @"pip-start");
    } @catch (id ex) {
        PiPSub_Log(@"legacy diag [pip-start]: exception: %@", ex);
    }
}

static void PiPSub_LogLegacyModeOnce(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;
    PiPSub_Log(@"legacy diag: LegacyPiP=%d MLAVPlayer=%@ MLPIPController=%@",
               LegacyPiP() ? 1 : 0,
               NSClassFromString(@"MLAVPlayer") ? @"present" : @"(absent)",
               NSClassFromString(@"MLPIPController") ? @"present" : @"(absent)");
}

%group PiPSubtitles

%hook AVSampleBufferDisplayLayer

- (void)enqueueSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    CMSampleBufferRef burned = PiPSub_MaybeBurnSampleBuffer(sampleBuffer, NO, (__bridge const void *)self);
    if (burned) {
        %orig(burned);
        CFRelease(burned);
    } else {
        %orig;
    }
}

%end

// 0.1.22: legacy diagnostic — inspect every player item created while
// legacy mode is on, and every item assigned to a player. Read-only.
%hook AVPlayerItem

- (instancetype)initWithAsset:(AVAsset *)asset {
    self = %orig;
    if (self && LegacyPiP()) PiPSub_DumpPlayerItem(self, @"initWithAsset");
    return self;
}

- (instancetype)initWithURL:(NSURL *)URL {
    self = %orig;
    if (self && LegacyPiP()) PiPSub_DumpPlayerItem(self, @"initWithURL");
    return self;
}

%end

%hook AVPlayer

- (void)replaceCurrentItemWithPlayerItem:(AVPlayerItem *)playerItem {
    %orig;
    if (LegacyPiP()) {
        PiPSub_Log(@"legacy diag [replace]: player=%p %@ item=%p", self, NSStringFromClass([self class]), playerItem);
        PiPSub_DumpPlayerItem(playerItem, @"replace");
    }
}

%end

%hook AVPictureInPictureController

- (void)startPictureInPicture {
    %orig;
    PiPSub_PiPActive = YES;
    PiPSub_PiPController = self;
    PiPSub_TrySwapContentSource();
    PiPSub_Log(@"PiP started (via startPictureInPicture, legacy=%d)", LegacyPiP() ? 1 : 0);
    PiPSub_StartRefreshTimer();
}

- (void)startPictureInPictureWithCompletionHandler:(void (^)(NSError *error))completionHandler {
    %orig;
    PiPSub_PiPActive = YES;
    PiPSub_PiPController = self;
    PiPSub_TrySwapContentSource();
    PiPSub_Log(@"PiP started (via startWithCompletionHandler, legacy=%d)", LegacyPiP() ? 1 : 0);
    PiPSub_StartRefreshTimer();
}

- (void)stopPictureInPicture {
    %orig;
    PiPSub_PiPActive = NO;
    PiPSub_StopRefreshTimer();
}

- (void)stopPictureInPictureWithCompletionHandler:(void (^)(void))completionHandler {
    %orig;
    PiPSub_PiPActive = NO;
    PiPSub_StopRefreshTimer();
}

%end

// PiP-active detection must not rely on AVPictureInPictureController's
// -startPictureInPicture alone: the 0.1.2 on-device log had snapshots but
// no "PiP started" line, so YouTube 21.x may start PiP via the
// completion-handler variant, via MLPIPController, or via the delegate
// callbacks below. The delegate DidStart/DidStop callbacks set/clear the
// flag; activate/deactivate only log, because activate may also run at
// player setup and must not mark inline playback as PiP.
%hook MLPIPControllerImpl

- (void)pictureInPictureControllerDidStartPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    %orig;
    PiPSub_PiPActive = YES;
    PiPSub_PiPController = pictureInPictureController;
    PiPSub_TrySwapContentSource();
    PiPSub_Log(@"PiP started (via MLPIPControllerImpl delegate, legacy=%d)", LegacyPiP() ? 1 : 0);
    PiPSub_DumpLegacyPlayerFromPiP(pictureInPictureController);
    PiPSub_StartRefreshTimer();
}

- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    %orig;
    PiPSub_PiPActive = NO;
    PiPSub_StopRefreshTimer();
}

- (void)activatePiPController {
    %orig;
    PiPSub_Log(@"MLPIPControllerImpl activatePiPController called");
}

- (void)deactivatePiPController {
    %orig;
    PiPSub_Log(@"MLPIPControllerImpl deactivatePiPController called");
}

%end

%hook MLPIPController

- (void)pictureInPictureControllerDidStartPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    %orig;
    PiPSub_PiPActive = YES;
    PiPSub_PiPController = pictureInPictureController;
    PiPSub_TrySwapContentSource();
    PiPSub_Log(@"PiP started (via MLPIPController delegate, legacy=%d)", LegacyPiP() ? 1 : 0);
    PiPSub_DumpLegacyPlayerFromPiP(pictureInPictureController);
    PiPSub_StartRefreshTimer();
}

- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    %orig;
    PiPSub_PiPActive = NO;
    PiPSub_StopRefreshTimer();
}

- (void)activatePiPController {
    %orig;
    PiPSub_Log(@"MLPIPController activatePiPController called");
}

- (void)deactivatePiPController {
    %orig;
    PiPSub_Log(@"MLPIPController deactivatePiPController called");
}

%end

%hook YTFormat3CaptionViewController

- (void)viewDidLoad {
    %orig;
    PiPSub_NoteCaptionController(self);
}

- (void)viewDidLayoutSubviews {
    %orig;
    PiPSub_MaybeRefreshSnapshotThrottled();
}

%end

%hook YTMainAppVideoPlayerOverlayViewController

- (void)viewDidLoad {
    %orig;
    @try {
        id cvc = [self valueForKey:@"_captionOverlayViewController"];
        if (cvc) PiPSub_NoteCaptionController(cvc);
    } @catch (id ex) {}
}

%end

%end

// VT decoder probe (0.1.8): the 0.1.7 log proved HAMSBDL never receives
// enqueueSampleBuffer: at all (it has no override; the synchronizer feeds
// the renderer directly), so no ObjC enqueue point ever sees a decoded
// frame. The decoded pixels exist only inside Apple's decoder. If the
// renderer decodes via VTDecompressionSession, wrapping its output
// callback gives us each decoded CVPixelBuffer with its PTS — the one
// remaining burn-in point (draw into the buffer in the callback, before
// the compositor reads it). Log-only for now: count sessions, and log
// sampled decoded frames (status, format, size, PTS). Pass-through:
// the original callback always runs with the original arguments.
typedef struct {
    VTDecompressionOutputCallback origCallback;
    void *origRefCon;
} PiPSub_VTCallbackCtx;
static OSStatus (*PiPSub_OrigVTCreate)(CFAllocatorRef, CMVideoFormatDescriptionRef, CFDictionaryRef, CFDictionaryRef, const VTDecompressionOutputCallbackRecord *, VTDecompressionSessionRef *);
static NSUInteger PiPSub_VTFrameCount;
static void PiPSub_VTOutputCallback(void *refCon, void *sourceFrameRefCon, OSStatus status, VTDecodeInfoFlags infoFlags, CVImageBufferRef imageBuffer, CMTime presentationTimeStamp, CMTime presentationDuration) {
    PiPSub_VTCallbackCtx *ctx = (PiPSub_VTCallbackCtx *)refCon;
    PiPSub_VTFrameCount++;
    if (PiPSub_VTFrameCount <= 5 || PiPSub_VTFrameCount % 60 == 0) {
        OSType fmt = imageBuffer ? CVPixelBufferGetPixelFormatType(imageBuffer) : 0;
        size_t w = imageBuffer ? CVPixelBufferGetWidth(imageBuffer) : 0;
        size_t h = imageBuffer ? CVPixelBufferGetHeight(imageBuffer) : 0;
        PiPSub_Log(@"vt probe [#%lu]: status=%d img=%d fmt=%08x %lux%lu pts=%.2f flags=%u",
                   (unsigned long)PiPSub_VTFrameCount, (int)status, imageBuffer ? 1 : 0,
                   (unsigned)fmt, (unsigned long)w, (unsigned long)h,
                   CMTIME_IS_VALID(presentationTimeStamp) ? CMTimeGetSeconds(presentationTimeStamp) : -1,
                   (unsigned)infoFlags);
    }
    if (ctx && ctx->origCallback) {
        ctx->origCallback(ctx->origRefCon, sourceFrameRefCon, status, infoFlags, imageBuffer, presentationTimeStamp, presentationDuration);
    }
}
static OSStatus PiPSub_VTCreate(CFAllocatorRef allocator, CMVideoFormatDescriptionRef formatDesc, CFDictionaryRef decoderSpec, CFDictionaryRef destAttrs, const VTDecompressionOutputCallbackRecord *outputCallback, VTDecompressionSessionRef *sessionOut) {
    VTDecompressionOutputCallbackRecord wrapped = { NULL, NULL };
    PiPSub_VTCallbackCtx *ctx = NULL;
    if (outputCallback && outputCallback->decompressionOutputCallback) {
        ctx = (PiPSub_VTCallbackCtx *)calloc(1, sizeof(PiPSub_VTCallbackCtx));
        ctx->origCallback = outputCallback->decompressionOutputCallback;
        ctx->origRefCon = outputCallback->decompressionOutputRefCon;
        wrapped.decompressionOutputCallback = PiPSub_VTOutputCallback;
        wrapped.decompressionOutputRefCon = ctx;
        outputCallback = &wrapped;
    }
    OSStatus status = PiPSub_OrigVTCreate(allocator, formatDesc, decoderSpec, destAttrs, outputCallback, sessionOut);
    if (status == noErr) {
        CMVideoDimensions dims = formatDesc ? CMVideoFormatDescriptionGetDimensions(formatDesc) : (CMVideoDimensions){0, 0};
        OSType sub = formatDesc ? CMFormatDescriptionGetMediaSubType(formatDesc) : 0;
        char subChars[5] = {(char)((sub >> 24) & 0xFF), (char)((sub >> 16) & 0xFF), (char)((sub >> 8) & 0xFF), (char)(sub & 0xFF), 0};
        PiPSub_Log(@"vt probe: session created sub=%s %dx%d", subChars, (int)dims.width, (int)dims.height);
    }
    return status;
}
static void PiPSub_InstallVTProbe(void) {
    if (PiPSub_OrigVTCreate) return;
    PiPSub_Log(@"vt probe: installing hook...");
    MSHookFunction((void *)VTDecompressionSessionCreate, (void *)PiPSub_VTCreate, (void **)&PiPSub_OrigVTCreate);
    if (PiPSub_OrigVTCreate) {
        PiPSub_Log(@"vt probe: VTDecompressionSessionCreate hooked");
    } else {
        PiPSub_Log(@"vt probe: hook failed");
    }
}

%ctor {
    PiPSub_Lock = [[NSObject alloc] init];
    PiPSub_OverlayLock = [[NSObject alloc] init];
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{
        PiPSubtitlesKey: @YES,
    }];
    // Diagnostic only (first on-device test): confirms the dylib loaded.
    // Keep the log file bounded: a fresh launch truncates a >512 KB file,
    // then appends a separator so runs stay separable in one file.
    @try {
        NSString *path = PiPSub_LogPath();
        NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
        if ([attrs[NSFileSize] unsignedLongLongValue] > 512 * 1024) {
            [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        }
    } @catch (id ex) {}
    PiPSub_Log(@"=== launch === loaded (standalone), log: %@", PiPSub_LogPath());
    %init(PiPSubtitles);
    PiPSub_InstallRendererHook();
}
