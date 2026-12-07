#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <YouTubeHeader/HAMSBDLSampleBufferRenderingView.h>
#import <YouTubeHeader/MLCaption.h>
#import <YouTubeHeader/MLFormat3Captions.h>
#import <YouTubeHeader/MLInnerTubeCaptionController.h>
#import <YouTubeHeader/MLPIPController.h>
#import <YouTubeHeader/MLPIPControllerImpl.h>
#import <YouTubeHeader/YTFormat3CaptionViewController.h>
#import <YouTubeHeader/YTIntervalTree.h>
#import <YouTubeHeader/YTMainAppVideoPlayerOverlayViewController.h>
#import <YouTubeHeader/YTPlayerPIPController.h>
#import <YouTubeHeader/YTPlayerViewController.h>
#import "Header.h"
#import "PiPCaptionPainter.h"
#import "PiPCaptionTimeline.h"
#import "PiPCaptionSelection.h"
#import "PiPCaptionClock.h"
#import "PiPVideoFeed.h"
#include <math.h>

@interface HAMSBDLSampleBufferRenderingView (PiPSubtitles)
- (CVPixelBufferRef)copyDisplayedPixelBuffer CF_RETURNS_RETAINED;
@end

@interface AVPictureInPictureController (PiPSubtitles)
@property (nonatomic) BOOL canStartAutomaticallyWhenEnteringBackground;
- (UIViewController *)pictureInPictureViewController;
- (void)startPictureInPictureWithCompletionHandler:(void (^)(NSError *))completion;
- (void)stopPictureInPictureWithCompletionHandler:(void (^)(void))completion;
- (void)sampleBufferDisplayLayerRenderSizeDidChangeToSize:(CGSize)size;
- (void)sampleBufferDisplayLayerDidAppear;
@end

@interface AVPictureInPictureSampleBufferDisplayLayerView : UIView
- (AVSampleBufferDisplayLayer *)sourceLayer;
- (BOOL)isPIPModeEnabled;
@end

@interface AVPictureInPictureControllerContentSource (PiPSubtitles)
- (instancetype)initWithSampleBufferDisplayLayer:(AVSampleBufferDisplayLayer *)layer
                               initialRenderSize:(CGSize)size
                                playbackDelegate:(id<AVPictureInPictureSampleBufferPlaybackDelegate>)delegate;
@end

static void PiPSubLog(NSString *message) {
    if (![NSUserDefaults.standardUserDefaults boolForKey:PiPSubLoggingKey]) return;
    NSLog(@"[PiPSubtitles] %@", message);
    NSURL *folder = [[[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory
                                                           inDomains:NSUserDomainMask] firstObject];
    NSURL *path = [folder URLByAppendingPathComponent:@"PiPSubtitles-log.txt"];
    if (!path) return;
    NSData *line = [[NSString stringWithFormat:@"%@ %@\n", [NSDate date], message]
        dataUsingEncoding:NSUTF8StringEncoding];
    @try {
        NSFileHandle *file = [NSFileHandle fileHandleForWritingAtPath:path.path];
        if (!file) {
            [line writeToURL:path atomically:YES];
            return;
        }
        if ([file seekToEndOfFile] > 512 * 1024) [file truncateFileAtOffset:0];
        [file writeData:line];
        [file closeFile];
    } @catch (NSException *exception) {
        NSLog(@"[PiPSubtitles] File log failed: %@", exception.name);
    }
}

// Updated on the main queue, where both PiP presentation paths select their captions.
static BOOL PiPSubCaptionsEnabled;
static CGFloat PiPSubTextScale;
static CGFloat PiPSubBackgroundOpacity;
static PiPCaptionAlignment PiPSubCaptionAlignment;

static id PiPSubValue(id object, NSString *key) {
    @try {
        return [object valueForKey:key];
    } @catch (NSException *exception) {
        return nil;
    }
}

static PiPCaptionSelection PiPSubPlayerCaptionSelection(YTPlayerViewController *player) {
    YTSingleVideoController *video = [player respondsToSelector:@selector(activeVideo)] ? player.activeVideo : nil;
    id trackOwner = video;
    if (![trackOwner respondsToSelector:@selector(activeCaptionTrack)]) {
        trackOwner = PiPSubValue(video, @"playerItem");
    }
    // A nil track on an object with this selector is an explicit no-track state.
    if (![trackOwner respondsToSelector:@selector(activeCaptionTrack)]) return PiPCaptionSelectionUnknown;
    return [trackOwner activeCaptionTrack] ? PiPCaptionSelectionOn : PiPCaptionSelectionOff;
}

static NSString *PiPSubCaptionText(MLCaption *caption) {
    if (![caption respondsToSelector:@selector(segments)]) return nil;
    NSMutableString *text = [NSMutableString string];
    for (MLCaptionSegment *segment in caption.segments) {
        if ([segment respondsToSelector:@selector(text)] && segment.text.length) [text appendString:segment.text];
    }
    return [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static PiPCaptionCue *PiPSubTimedCue(MLCaption *caption, NSString *text) {
    if (![caption respondsToSelector:@selector(startTime)] || ![caption respondsToSelector:@selector(endTime)]) return nil;
    return [[PiPCaptionCue alloc] initWithStart:caption.startTime end:caption.endTime text:text];
}

static YTPlayerViewController *PiPSubPlayerForResponder(UIResponder *responder) {
    Class playerClass = NSClassFromString(@"YTPlayerViewController");
    for (UIResponder *current = responder; current; current = current.nextResponder) {
        if ([current isKindOfClass:playerClass]) return (YTPlayerViewController *)current;
    }
    return nil;
}

// Used when the rendering view is hosted in a different controller hierarchy.
static NSMapTable<UIWindow *, YTPlayerViewController *> *PiPSubPlayersByWindow;
static NSMapTable<YTPlayerViewController *, YTFormat3CaptionViewController *> *PiPSubCaptionControllers;
static NSMapTable<AVSampleBufferDisplayLayer *, HAMSBDLSampleBufferRenderingView *> *PiPSubRenderingViews;
static NSMapTable<AVSampleBufferDisplayLayer *, UIView *> *PiPSubHostedVideoViews;
static NSMapTable<AVPictureInPictureController *, id> *PiPSubControllerOwners;
static __weak YTPlayerViewController *PiPSubLastVisiblePlayer;
static __weak YTFormat3CaptionViewController *PiPSubLastVisibleCaptionController;
static __weak AVPictureInPictureController *PiPSubLastStockStart;
static __weak AVPictureInPictureController *PiPSubLatestStockController;
static __weak AVPictureInPictureController *PiPSubReportedAutoFailure;
static NSTimeInterval PiPSubRetryAutomaticAfter;
static char PiPVideoFeedKey;
static char PiPForwardedActiveKey;

static void (*PiPOriginalRendererEnqueue)(id, SEL, CMSampleBufferRef);
static void (*PiPOriginalRendererFlush)(id, SEL);
static void (*PiPOriginalRendererFlushWithCompletion)(id, SEL, BOOL, void (^)(void));

static void PiPReceiveRendererSample(id renderer, SEL command, CMSampleBufferRef sample) {
    PiPVideoFeed *feed = objc_getAssociatedObject(renderer, &PiPVideoFeedKey);
    [feed receiveSampleBuffer:sample];
    PiPOriginalRendererEnqueue(renderer, command, sample);
}

static void PiPResetRendererFeed(id renderer, SEL command) {
    PiPVideoFeed *feed = objc_getAssociatedObject(renderer, &PiPVideoFeedKey);
    [feed sourceFlushed];
    PiPOriginalRendererFlush(renderer, command);
}

static void PiPResetRendererFeedWithCompletion(id renderer, SEL command, BOOL remove, void (^completion)(void)) {
    PiPVideoFeed *feed = objc_getAssociatedObject(renderer, &PiPVideoFeedKey);
    [feed sourceFlushed];
    PiPOriginalRendererFlushWithCompletion(renderer, command, remove, completion);
}

static void PiPInstallRendererFeed(void) {
    Class rendererClass = NSClassFromString(@"AVSampleBufferVideoRenderer");
    Method enqueue = class_getInstanceMethod(rendererClass, @selector(enqueueSampleBuffer:));
    if (enqueue) {
        PiPOriginalRendererEnqueue = (void (*)(id, SEL, CMSampleBufferRef))method_setImplementation(
            enqueue, (IMP)PiPReceiveRendererSample);
    }
    Method flush = class_getInstanceMethod(rendererClass, @selector(flush));
    if (flush) {
        PiPOriginalRendererFlush = (void (*)(id, SEL))method_setImplementation(flush, (IMP)PiPResetRendererFeed);
    }
    Method flushWithCompletion = class_getInstanceMethod(rendererClass,
        @selector(flushWithRemovalOfDisplayedImage:completionHandler:));
    if (flushWithCompletion) {
        PiPOriginalRendererFlushWithCompletion = (void (*)(id, SEL, BOOL, void (^)(void)))method_setImplementation(
            flushWithCompletion, (IMP)PiPResetRendererFeedWithCompletion);
    }
}

static UIWindow *PiPSubVisibleWindow(UIView *view) {
    UIWindow *window = view.window;
    if (window.hidden || view.hidden || CGRectIsEmpty(view.bounds)) return nil;
    return window;
}

static void PiPSubNotePlayer(YTPlayerViewController *player) {
    UIWindow *window = PiPSubVisibleWindow(player.viewIfLoaded);
    if (!window) return;
    PiPSubLastVisiblePlayer = player;
    [PiPSubPlayersByWindow setObject:player forKey:window];
}

static void PiPSubNoteCaptionController(YTFormat3CaptionViewController *caption, YTPlayerViewController *player) {
    if (![caption isKindOfClass:NSClassFromString(@"YTFormat3CaptionViewController")]) return;
    if (player) [PiPSubCaptionControllers setObject:caption forKey:player];
    if (PiPSubVisibleWindow(caption.viewIfLoaded)) {
        if (PiPSubLastVisibleCaptionController != caption) {
            PiPSubLog(@"YouTube caption view found");
        }
        PiPSubLastVisibleCaptionController = caption;
    }
}

static AVPictureInPictureController *PiPSubStockForOwner(id owner) {
    id controller = PiPSubValue(owner, @"_pictureInPictureController");
    return [controller isKindOfClass:AVPictureInPictureController.class] ? controller : nil;
}

static void PiPSubNoteControllerOwner(id owner) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ PiPSubNoteControllerOwner(owner); });
        return;
    }
    AVPictureInPictureController *controller = PiPSubStockForOwner(owner);
    if (!controller) return;
    PiPSubLatestStockController = controller;
    if ([PiPSubControllerOwners objectForKey:controller] == owner) return;
    [PiPSubControllerOwners setObject:owner forKey:controller];
    PiPSubLog([NSString stringWithFormat:@"YouTube PiP controller prepared by %@", NSStringFromClass([owner class])]);
}

@interface PiPSubVideoView : UIView
@property (nonatomic, readonly) AVSampleBufferDisplayLayer *displayLayer;
@end

@implementation PiPSubVideoView
+ (Class)layerClass {
    return [AVSampleBufferDisplayLayer class];
}
- (AVSampleBufferDisplayLayer *)displayLayer {
    return (AVSampleBufferDisplayLayer *)self.layer;
}
@end

typedef void (^PiPSubStartCompletion)(NSError *);
typedef void (^PiPSubStopCompletion)(void);
typedef void (^PiPSubFallback)(PiPSubStartCompletion);

static BOOL PiPSubHasBackgroundAutoStart(AVPictureInPictureController *controller) {
    return [controller respondsToSelector:@selector(canStartAutomaticallyWhenEnteringBackground)] &&
           [controller respondsToSelector:@selector(setCanStartAutomaticallyWhenEnteringBackground:)];
}

static BOOL PiPSubAllowsAutomaticStart(AVPictureInPictureController *controller) {
    return controller.canStartPictureInPictureAutomaticallyFromInline ||
        (PiPSubHasBackgroundAutoStart(controller) && controller.canStartAutomaticallyWhenEnteringBackground);
}

@interface PiPSubSession : NSObject <AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate>
@property (nonatomic, weak) AVPictureInPictureController *stockController;
@property (nonatomic, weak) id youtubeOwner;
@property (nonatomic, weak) id<AVPictureInPictureControllerDelegate> stockDelegate;
@property (nonatomic, weak) id<AVPictureInPictureSampleBufferPlaybackDelegate> playbackDelegate;
@property (nonatomic, weak) HAMSBDLSampleBufferRenderingView *sourceView;
@property (nonatomic, weak) UIView *anchorView;
@property (nonatomic, weak) AVSampleBufferDisplayLayer *sourceLayer;
@property (nonatomic, weak) YTPlayerViewController *player;
@property (nonatomic, weak) YTFormat3CaptionViewController *captionController;
@property (nonatomic, strong) PiPSubVideoView *videoView;
@property (nonatomic, strong) AVPictureInPictureController *controller;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, copy) PiPSubFallback fallback;
@property (nonatomic, strong) NSMutableArray<PiPSubStartCompletion> *startCompletions;
@property (nonatomic, strong) NSMutableArray<PiPSubStopCompletion> *stopCompletions;
@property (nonatomic, assign) BOOL requestedStart;
@property (nonatomic, assign) BOOL active;
@property (nonatomic, assign) BOOL stopping;
@property (nonatomic, assign) BOOL automatic;
@property (nonatomic, assign) BOOL automaticArmed;
- (void)refreshCaptions;
- (void)invalidateCaptionFrame;
- (BOOL)hasCaptionTrack;
- (BOOL)captionsDisabledInPlayer;
- (double)playerTime;
- (double)mediaTime;
- (NSArray<NSString *> *)captionsAtMediaTime:(double)mediaTime;
- (NSArray<NSString *> *)captionsAtPresentationTime:(double)time;
- (NSString *)prepare;
- (void)tick;
- (void)stop;
- (void)beginFallback:(NSString *)reason;
- (void)finish;
- (void)startAfterEnteringBackground;
- (void)makePresentationViewVisible;
- (void)resumeStandbyPresentation;
- (void)refreshPlaybackSource;
@end

static PiPSubSession *PiPSubCurrentSession;
static __weak AVPictureInPictureController *PiPSubBypassController;

@implementation PiPSubSession {
    MLFormat3Captions *_captionTrack;
    YTIntervalTree *_captionTree;
    NSUInteger _captionCount;
    NSString *_captionVideoID;
    PiPCaptionSelection _captionSelection;
    PiPCaptionTimeline *_timeline;
    BOOL _redrawCaption;
    NSTimeInterval _nextCaptionRefresh;
    NSTimeInterval _deadline;
    CFTimeInterval _lastFrameAt;
    double _lastFrameMediaTime;
    CVPixelBufferRef _lastFrame;
    CVPixelBufferRef _lastReadbackFrame;
    PiPVideoFeed *_feed;
    __weak AVSampleBufferDisplayLayer *_tappedLayer;
    __weak id _tappedRenderer;
    CFTimeInterval _nextSourceRefresh;
    BOOL _loggedIndependentFrame;
    BOOL _loggedVideoStall;
    CGSize _presentationSize;
    PiPCaptionPainter *_painter;
    CMTimebaseRef _clock;
    BOOL _paused;
    BOOL _hasPlaybackState;
    BOOL _loggedCaption;
    BOOL _restoreStockInlineAuto;
    BOOL _restoreStockBackgroundAuto;
    NSTimeInterval _nextStandbyFrame;
    BOOL _announcedVisibleSource;
    NSMutableArray<PiPSubStopCompletion> *_seekCompletions;
    double _seekOrigin;
    double _seekTarget;
    CFTimeInterval _seekDeadline;
    CFTimeInterval _seekAcknowledgmentDeadline;
    CFTimeInterval _seekResumeAt;
    NSUInteger _seekPacketsBefore;
    NSUInteger _seekFramesBefore;
    BOOL _resumeAfterSeek;
    BOOL _retriedSeekPlayback;
    BOOL _seeking;
    BOOL _seekIssued;
    NSUInteger _seekRevision;
    __weak YTPlayerPIPController *_youtubePiP;
    double _seekClockTime;
    CFTimeInterval _seekClockAt;
    BOOL _usingSeekClock;
}

- (void)dealloc {
    if (_lastFrame) CVPixelBufferRelease(_lastFrame);
    if (_lastReadbackFrame) CVPixelBufferRelease(_lastReadbackFrame);
    if (_clock) CFRelease(_clock);
}

- (void)refreshCaptions {
    YTFormat3CaptionViewController *vc = self.player ? [PiPSubCaptionControllers objectForKey:self.player] : nil;
    id overlay = [self.player respondsToSelector:@selector(activeVideoPlayerOverlay)]
        ? [self.player activeVideoPlayerOverlay] : nil;
    id currentVC = PiPSubValue(overlay, @"_captionOverlayViewController");
    if ([currentVC isKindOfClass:NSClassFromString(@"YTFormat3CaptionViewController")]) vc = currentVC;
    if (!vc) vc = self.captionController;
    NSString *videoID = [self.player respondsToSelector:@selector(currentVideoID)] ? self.player.currentVideoID : nil;
    BOOL sameVideo = _captionVideoID == videoID || [_captionVideoID isEqualToString:videoID];
    BOOL foreground = UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    PiPCaptionSelection reported = PiPSubPlayerCaptionSelection(self.player);
    // Hiding the inline view during PiP is not a change to the player's CC selection.
    if (!self.requestedStart && !self.stockController.pictureInPictureActive) {
        NSNumber *hidden = PiPSubValue(vc, @"_captionsHidden");
        if (hidden.boolValue) reported = PiPCaptionSelectionOff;
        else if (hidden && reported == PiPCaptionSelectionUnknown) reported = PiPCaptionSelectionOn;
    }

    BOOL wasOff = self.captionsDisabledInPlayer;
    _captionSelection = PiPCaptionSelectionAfterUpdate(_captionSelection, reported, sameVideo, foreground);
    BOOL off = self.captionsDisabledInPlayer;
    if (off != wasOff) {
        [self invalidateCaptionFrame];
        PiPSubLog(off ? @"YouTube CC off: cleared PiP captions" : @"YouTube CC on: resumed PiP caption lookup");
    }

    MLFormat3Captions *track = off ? nil : PiPSubValue(vc, @"_currentCaptions");
    // The inline view can release its track when the video moves to the PiP window.
    if (!off && !track && self.requestedStart && !foreground && _captionTrack && videoID && sameVideo) return;
    YTIntervalTree *tree = [track respondsToSelector:@selector(captions)] ? track.captions : nil;
    if (![tree respondsToSelector:@selector(enumerateAllIntervalsWithBlock:)] ||
        ![tree respondsToSelector:@selector(count)]) tree = nil;
    NSUInteger count = tree.count;
    if (sameVideo && track == _captionTrack && tree == _captionTree && count == _captionCount) return;
    _captionVideoID = [videoID copy];
    _captionTrack = track;
    _captionTree = tree;
    _captionCount = count;
    NSMutableArray<PiPCaptionCue *> *cues = [NSMutableArray array];
    [tree enumerateAllIntervalsWithBlock:^(YTInterval *interval) {
        MLCaption *caption = (MLCaption *)interval;
        PiPCaptionCue *cue = PiPSubTimedCue(caption, PiPSubCaptionText(caption));
        if (cue) [cues addObject:cue];
    }];
    _timeline = [[PiPCaptionTimeline alloc] initWithCues:cues];
    PiPSubLog([NSString stringWithFormat:@"Caption track updated (%lu cues)", (unsigned long)cues.count]);
}

- (BOOL)hasCaptionTrack {
    return !self.captionsDisabledInPlayer && _timeline.hasCues;
}

- (BOOL)captionsDisabledInPlayer {
    return _captionSelection == PiPCaptionSelectionOff;
}

- (CVPixelBufferRef)copyVideoFrame CF_RETURNS_RETAINED {
    HAMSBDLSampleBufferRenderingView *view = self.sourceView;
    if ([view respondsToSelector:@selector(copyDisplayedPixelBuffer)]) {
        CVPixelBufferRef frame = [view copyDisplayedPixelBuffer];
        if (frame) return frame;
    }
    if (@available(iOS 17.4, *)) {
        return [self.sourceLayer.sampleBufferRenderer copyDisplayedPixelBuffer];
    }
    return NULL;
}

- (BOOL)renderFrameAtTime:(double)mediaTime captions:(NSArray<NSString *> *)captions {
    double frameTime = NAN;
    CVPixelBufferRef frame = [_feed copyFrameAtTime:mediaTime presentationTime:&frameTime];
    BOOL independent = frame != NULL;
    BOOL reused = !frame && _redrawCaption && _lastFrame && fabs(mediaTime - _lastFrameMediaTime) < 0.4;
    if (reused) {
        frame = CVPixelBufferRetain(_lastFrame);
        captions = [self captionsAtMediaTime:_lastFrameMediaTime];
    }
    if (!frame) {
        if (_loggedIndependentFrame && UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) return NO;
        frame = [self copyVideoFrame];
        if (!frame) return NO;
        if (frame == _lastReadbackFrame && !_redrawCaption) {
            CVPixelBufferRelease(frame);
            return NO;
        }
    }
    if (frame == _lastFrame && !_redrawCaption) {
        CVPixelBufferRelease(frame);
        return NO;
    }
    if (independent) captions = [self captionsAtMediaTime:frameTime];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    id<AVQueuedSampleBufferRendering> renderer = self.videoView.displayLayer;
    if (@available(iOS 17.0, *)) renderer = self.videoView.displayLayer.sampleBufferRenderer;
    if (!renderer.readyForMoreMediaData) {
        CVPixelBufferRelease(frame);
        return NO;
    }
    CVPixelBufferRef displayBuffer = [_painter copyFrame:frame captions:captions];
    if (!displayBuffer) {
        CVPixelBufferRelease(frame);
        return NO;
    }
    CMVideoFormatDescriptionRef format = NULL;
    CMSampleBufferRef sample = NULL;
    CGSize size = CGSizeZero;
    if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, displayBuffer, &format) == noErr) {
        size = CMVideoFormatDescriptionGetPresentationDimensions(format, true, true);
        CMSampleTimingInfo timing = { CMTimeMake(1, 30), CMTimebaseGetTime(_clock), kCMTimeInvalid };
        CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, displayBuffer, format, &timing, &sample);
    }
    if (format) CFRelease(format);
    CFArrayRef attachments = sample ? CMSampleBufferGetSampleAttachmentsArray(sample, true) : NULL;
    BOOL enqueued = attachments && CFArrayGetCount(attachments) > 0;
    if (enqueued) {
        _redrawCaption = NO;
        CFMutableDictionaryRef attachment = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
        CFDictionarySetValue(attachment, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
        [renderer enqueueSampleBuffer:sample];
        if (_lastFrame) CVPixelBufferRelease(_lastFrame);
        else PiPSubLog(@"First VIDEO frame enqueued");
        _lastFrame = frame;
        if (!independent && !reused) {
            if (_lastReadbackFrame) CVPixelBufferRelease(_lastReadbackFrame);
            _lastReadbackFrame = CVPixelBufferRetain(frame);
        } else if (independent && !_loggedIndependentFrame) {
            _loggedIndependentFrame = YES;
            PiPSubLog([NSString stringWithFormat:@"First frame from independent video decoder (frame/playhead %.0f ms)",
                (frameTime - mediaTime) * 1000]);
        }
        if (_loggedVideoStall) {
            _loggedVideoStall = NO;
            PiPSubLog(@"Fresh video frames resumed");
        }
        if (!CGSizeEqualToSize(size, _presentationSize)) {
            _presentationSize = size;
            if ([self.controller respondsToSelector:@selector(sampleBufferDisplayLayerRenderSizeDidChangeToSize:)]) {
                [self.controller sampleBufferDisplayLayerRenderSizeDidChangeToSize:size];
            }
        }
        _lastFrameAt = CACurrentMediaTime();
        _lastFrameMediaTime = mediaTime;
        if (captions.count && !_loggedCaption) {
            _loggedCaption = YES;
            PiPSubLog(@"First caption drawn into the video");
        }
    } else {
        CVPixelBufferRelease(frame);
    }
#pragma clang diagnostic pop
    if (sample) CFRelease(sample);
    CVPixelBufferRelease(displayBuffer);
    return enqueued;
}

- (void)detachVideoFeed {
    for (id owner in @[_tappedLayer ?: NSNull.null, _tappedRenderer ?: NSNull.null]) {
        if (objc_getAssociatedObject(owner, &PiPVideoFeedKey) == _feed) {
            objc_setAssociatedObject(owner, &PiPVideoFeedKey, nil, OBJC_ASSOCIATION_RETAIN);
        }
    }
    _tappedLayer = nil;
    _tappedRenderer = nil;
}

- (void)updateYouTubePiPOwnership {
    id playback = PiPSubValue(self.player, @"_playbackController");
    id controller = PiPSubValue(playback, @"_playerPIPController");
    if (![controller isKindOfClass:NSClassFromString(@"YTPlayerPIPController")]) controller = nil;
    YTPlayerPIPController *oldController = _youtubePiP;
    if (oldController && oldController != controller) {
        objc_setAssociatedObject(oldController, &PiPForwardedActiveKey, nil, OBJC_ASSOCIATION_RETAIN);
    }
    _youtubePiP = controller;
    if (controller && self.active) {
        objc_setAssociatedObject(controller, &PiPForwardedActiveKey, @YES, OBJC_ASSOCIATION_RETAIN);
    }
}

- (void)clearYouTubePiPOwnership {
    YTPlayerPIPController *controller = _youtubePiP;
    if (controller) objc_setAssociatedObject(controller, &PiPForwardedActiveKey, nil, OBJC_ASSOCIATION_RETAIN);
    _youtubePiP = nil;
}

- (void)refreshPlaybackSource {
    if (self.active) [self updateYouTubePiPOwnership];
    id owner = self.youtubeOwner;
    AVPictureInPictureController *stock = self.stockController;
    AVPictureInPictureController *replacement = PiPSubStockForOwner(owner);
    if (replacement != stock && replacement.contentSource.sampleBufferDisplayLayer) {
        [self restoreAutomaticStart];
        if (stock) objc_setAssociatedObject(stock, &PiPForwardedActiveKey, nil, OBJC_ASSOCIATION_RETAIN);
        if (self.active) objc_setAssociatedObject(replacement, &PiPForwardedActiveKey, @YES, OBJC_ASSOCIATION_RETAIN);
        self.stockController = stock = replacement;
        self.stockDelegate = stock.delegate ?: owner;
        self.playbackDelegate = stock.contentSource.sampleBufferPlaybackDelegate ?: owner;
        PiPSubLog(@"YouTube replaced its playback controller");
    }
    AVSampleBufferDisplayLayer *layer = stock.contentSource.sampleBufferDisplayLayer ?: self.sourceLayer;
    if (!layer) return;
    id renderer = nil;
    if (@available(iOS 17.0, *)) renderer = layer.sampleBufferRenderer;
    if (_tappedLayer == layer && _tappedRenderer == renderer) return;
    BOOL changed = _tappedLayer || _tappedRenderer;
    [self detachVideoFeed];
    if (changed) [_feed sourceChanged];
    if (self.sourceLayer != layer) {
        self.sourceLayer = layer;
        self.sourceView = [PiPSubRenderingViews objectForKey:layer];
    }
    _tappedLayer = layer;
    _tappedRenderer = renderer;
    objc_setAssociatedObject(layer, &PiPVideoFeedKey, _feed, OBJC_ASSOCIATION_RETAIN);
    if (renderer) objc_setAssociatedObject(renderer, &PiPVideoFeedKey, _feed, OBJC_ASSOCIATION_RETAIN);
    if (changed) PiPSubLog(@"Reattached PiP decoder to YouTube's replacement video renderer");
}

- (NSString *)prepare {
    if (![AVPictureInPictureController isPictureInPictureSupported]) return @"AVKit reports PiP is unsupported";
    if (![self.sourceView respondsToSelector:@selector(copyDisplayedPixelBuffer)]) {
        if (@available(iOS 17.4, *)) {
            if (!self.sourceLayer.sampleBufferRenderer) return @"Decoded video view unavailable";
        } else {
            return @"Decoded video view unavailable";
        }
    }
    UIView *anchor = self.anchorView;
    if (!PiPSubVisibleWindow(anchor) || !anchor.superview) return @"YouTube has no visible source view for AVKit";
    [self refreshCaptions];
    if (![self hasCaptionTrack]) {
        return self.captionController ? @"Caption view has no selected, readable track" : @"YouTube caption view unavailable";
    }

    if (CMTimebaseCreateWithSourceClock(kCFAllocatorDefault, CMClockGetHostTimeClock(), &_clock) != noErr) {
        return @"Could not create the PiP playback clock";
    }
    _painter = [PiPCaptionPainter new];
    _painter.textScale = PiPSubTextScale;
    _painter.backgroundOpacity = PiPSubBackgroundOpacity;
    _painter.alignment = PiPSubCaptionAlignment;
    self.videoView = [[PiPSubVideoView alloc] initWithFrame:anchor.frame];
    self.videoView.userInteractionEnabled = NO;
    self.videoView.accessibilityElementsHidden = YES;
    self.videoView.opaque = YES;
    self.videoView.translatesAutoresizingMaskIntoConstraints = NO;
    self.videoView.displayLayer.videoGravity = AVLayerVideoGravityResizeAspect;
    self.videoView.displayLayer.controlTimebase = _clock;
    // Keep speculative preroll behind YouTube's video until it is selected as the source.
    [anchor.superview insertSubview:self.videoView belowSubview:anchor];
    [NSLayoutConstraint activateConstraints:@[
        [self.videoView.leadingAnchor constraintEqualToAnchor:anchor.leadingAnchor],
        [self.videoView.trailingAnchor constraintEqualToAnchor:anchor.trailingAnchor],
        [self.videoView.topAnchor constraintEqualToAnchor:anchor.topAnchor],
        [self.videoView.bottomAnchor constraintEqualToAnchor:anchor.bottomAnchor],
    ]];
    _feed = [PiPVideoFeed new];
    [self refreshPlaybackSource];
    self.stopCompletions = [NSMutableArray array];
    _deadline = CACurrentMediaTime() + (self.automatic ? 3 : 2);
    __weak PiPSubSession *weakSelf = self;
    self.timer = [NSTimer timerWithTimeInterval:1.0 / 30.0 repeats:YES block:^(NSTimer *timer) {
        [weakSelf tick];
    }];
    [[NSRunLoop mainRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];
    return nil;
}

- (BOOL)hasDisplayableFrame {
    if (@available(iOS 17.4, *)) return self.videoView.displayLayer.readyForDisplay;
    return _lastFrame != NULL;
}

- (void)createControllerAfterPreroll {
    if (self.controller || !_lastFrame || CGSizeEqualToSize(_presentationSize, CGSizeZero)) return;
    AVPictureInPictureControllerContentSource *source = nil;
    AVSampleBufferDisplayLayer *layer = self.videoView.displayLayer;
    if ([AVPictureInPictureControllerContentSource instancesRespondToSelector:
         @selector(initWithSampleBufferDisplayLayer:initialRenderSize:playbackDelegate:)]) {
        source = [[AVPictureInPictureControllerContentSource alloc]
            initWithSampleBufferDisplayLayer:layer initialRenderSize:_presentationSize playbackDelegate:self];
    }
    if (!source) {
        source = [[AVPictureInPictureControllerContentSource alloc]
            initWithSampleBufferDisplayLayer:layer playbackDelegate:self];
    }
    self.controller = [[AVPictureInPictureController alloc] initWithContentSource:source];
    self.controller.delegate = self;
    self.controller.canStartPictureInPictureAutomaticallyFromInline = NO;
    self.controller.requiresLinearPlayback = self.stockController.requiresLinearPlayback;
    [self.controller invalidatePlaybackState];
    PiPSubLog([NSString stringWithFormat:@"Media PiP controller created (size %.0fx%.0f, ready %@)",
               _presentationSize.width, _presentationSize.height, [self hasDisplayableFrame] ? @"yes" : @"no"]);
}

- (void)makePresentationViewVisible {
    if (_announcedVisibleSource || !self.controller || !_lastFrame) return;
    UIView *anchor = self.anchorView;
    UIView *parent = anchor.superview;
    if (!parent || parent != self.videoView.superview) return;
    [parent insertSubview:self.videoView aboveSubview:anchor];
    [parent layoutIfNeeded];
    AVPictureInPictureController *controller = self.controller;
    if ([controller respondsToSelector:@selector(sampleBufferDisplayLayerRenderSizeDidChangeToSize:)]) {
        [controller sampleBufferDisplayLayerRenderSizeDidChangeToSize:_presentationSize];
    }
    if ([controller respondsToSelector:@selector(sampleBufferDisplayLayerDidAppear)]) {
        [controller sampleBufferDisplayLayerDidAppear];
    }
    [controller invalidatePlaybackState];
    _announcedVisibleSource = YES;
}

- (void)resumeStandbyPresentation {
    if (!self.automatic || self.requestedStart || self.active || !_announcedVisibleSource) return;
    UIView *anchor = self.anchorView;
    UIView *parent = anchor.superview;
    if (parent && parent == self.videoView.superview) {
        [parent insertSubview:self.videoView belowSubview:anchor];
    }
    _announcedVisibleSource = NO;
}

- (void)requestMediaPiP {
    self.requestedStart = YES;
    _deadline = CACurrentMediaTime() + 4;
    AVPictureInPictureController *controller = self.controller;
    PiPSubLog([NSString stringWithFormat:@"Requesting media PiP (visible %@, ready %@, possible %@, paused %@)",
        _announcedVisibleSource ? @"yes" : @"no", [self hasDisplayableFrame] ? @"yes" : @"no",
        controller.pictureInPicturePossible ? @"yes" : @"no", _paused ? @"yes" : @"no"]);
    if ([controller respondsToSelector:@selector(startPictureInPictureWithCompletionHandler:)]) {
        __weak PiPSubSession *weakSelf = self;
        [controller startPictureInPictureWithCompletionHandler:^(NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                PiPSubSession *session = weakSelf;
                if (!session || session.stopping || session.active) return;
                if (error) {
                    PiPSubLog([NSString stringWithFormat:@"Media PiP start result %@/%ld",
                        error.domain, (long)error.code]);
                    [session beginFallback:error.localizedDescription];
                } else {
                    PiPSubLog(@"AVKit completed the media PiP start request");
                }
            });
        }];
    } else {
        [controller startPictureInPicture];
    }
}

- (void)updatePlaybackClockAtTime:(double)seconds {
    BOOL paused = [self pictureInPictureControllerIsPlaybackPaused:self.controller];
    CMTimebaseRef source = self.sourceLayer.controlTimebase;
    double sourceRate = source ? CMTimebaseGetEffectiveRate(source) : 1;
    double rate = paused ? 0 : (sourceRate > 0 ? sourceRate : 1);
    double current = CMTimeGetSeconds(CMTimebaseGetTime(_clock));
    if (isfinite(seconds) && (!_hasPlaybackState || !isfinite(current) || fabs(current - seconds) > 0.2)) {
        CMTimebaseSetRateAndAnchorTime(_clock, rate, CMTimeMakeWithSeconds(MAX(0, seconds), 600),
                                        CMClockGetTime(CMClockGetHostTimeClock()));
    } else if (rate != CMTimebaseGetRate(_clock)) {
        CMTimebaseSetRate(_clock, rate);
    }
    if (!_hasPlaybackState || _paused != paused) {
        _hasPlaybackState = YES;
        _paused = paused;
        [self.controller invalidatePlaybackState];
    }
}

- (void)armAutomaticStart {
    AVPictureInPictureController *stock = self.stockController;
    _restoreStockInlineAuto = stock.canStartPictureInPictureAutomaticallyFromInline;
    _restoreStockBackgroundAuto = PiPSubHasBackgroundAutoStart(stock) && stock.canStartAutomaticallyWhenEnteringBackground;
    if (!_restoreStockInlineAuto && !_restoreStockBackgroundAuto) return;

    self.controller.canStartPictureInPictureAutomaticallyFromInline = YES;
    if (PiPSubHasBackgroundAutoStart(self.controller)) self.controller.canStartAutomaticallyWhenEnteringBackground = YES;
    if (_restoreStockInlineAuto) stock.canStartPictureInPictureAutomaticallyFromInline = NO;
    if (_restoreStockBackgroundAuto) stock.canStartAutomaticallyWhenEnteringBackground = NO;
    self.automaticArmed = YES;
    PiPSubLog(@"Captioned PiP armed for the Home gesture");
}

- (void)restoreAutomaticStart {
    if (!self.automaticArmed) return;
    self.automaticArmed = NO;
    self.controller.canStartPictureInPictureAutomaticallyFromInline = NO;
    if (PiPSubHasBackgroundAutoStart(self.controller)) self.controller.canStartAutomaticallyWhenEnteringBackground = NO;
    if (_restoreStockInlineAuto) self.stockController.canStartPictureInPictureAutomaticallyFromInline = YES;
    if (_restoreStockBackgroundAuto) self.stockController.canStartAutomaticallyWhenEnteringBackground = YES;
}

- (void)startAfterEnteringBackground {
    if (!self.automaticArmed || self.requestedStart || self.stopping || self.controller.pictureInPictureActive) return;
    [self makePresentationViewVisible];
    if (!self.controller.pictureInPicturePossible) {
        [self beginFallback:@"Captioned PiP lost readiness during the Home gesture"];
        return;
    }
    [self requestMediaPiP];
}

- (double)playerTime {
    YTPlayerViewController *player = self.player;
    if (![player respondsToSelector:@selector(currentVideoMediaTime)]) return NAN;
    double time = player.currentVideoMediaTime;
    return time >= 0 && isfinite(time) ? time : NAN;
}

- (double)mediaTime {
    double playerTime = [self playerTime];
    CMTimebaseRef timebase = self.sourceLayer.controlTimebase;
    double rendererTime = timebase ? CMTimeGetSeconds(CMTimebaseGetTime(timebase)) : NAN;
    // An aligned renderer timebase advances continuously even between player status updates.
    double mediaTime = playerTime;
    if (isfinite(rendererTime) && rendererTime >= 0 &&
        (!isfinite(playerTime) || (CMTimebaseGetEffectiveRate(timebase) > 0 &&
                                   fabs(rendererTime - playerTime) <= 0.12))) mediaTime = rendererTime;
    if (_usingSeekClock) {
        CFTimeInterval elapsed = CACurrentMediaTime() - _seekClockAt;
        double decodedClock = _seekClockTime + (_paused ? 0 : elapsed);
        if (elapsed < 3 && (!isfinite(mediaTime) || fabs(mediaTime - decodedClock) > 0.4)) return decodedClock;
        _usingSeekClock = NO;
    }
    return mediaTime;
}

- (NSArray<NSString *> *)visibleCaptions {
    id visible = PiPSubValue(self.captionController, @"_visibleCaptions");
    if (![visible isKindOfClass:NSSet.class]) return nil;
    NSArray<MLCaption *> *captions = [[visible allObjects] sortedArrayUsingComparator:^NSComparisonResult(MLCaption *a, MLCaption *b) {
        double first = [a respondsToSelector:@selector(startTime)] ? a.startTime : 0;
        double second = [b respondsToSelector:@selector(startTime)] ? b.startTime : 0;
        return [@(first) compare:@(second)];
    }];
    NSMutableArray<NSString *> *pieces = [NSMutableArray array];
    NSMutableArray<PiPCaptionCue *> *cues = [NSMutableArray array];
    double newestStart = -INFINITY;
    for (MLCaption *caption in captions) {
        NSString *text = PiPSubCaptionText(caption);
        if (!text.length) continue;
        [pieces addObject:text];
        PiPCaptionCue *cue = PiPSubTimedCue(caption, text);
        if (cue) {
            [cues addObject:cue];
            newestStart = MAX(newestStart, cue.start);
        }
    }
    // The visible set supplies the active intervals when the playhead is unavailable.
    // Apply the same word grouping as the timed track.
    if (cues.count && cues.count == pieces.count) {
        return [[[PiPCaptionTimeline alloc] initWithCues:cues] captionsAtTime:newestStart];
    }
    return pieces.count ? pieces : nil;
}

- (void)tick {
    if (self.stopping) return;
    CFTimeInterval now = CACurrentMediaTime();
    if (_seeking || now >= _nextSourceRefresh) {
        [self refreshPlaybackSource];
        _nextSourceRefresh = now + 0.25;
    }
    double mediaTime = [self mediaTime];
    if (_seeking && _seekIssued) {
        BOOL reached = isfinite(mediaTime) && mediaTime >= _seekTarget - 0.75 && mediaTime <= _seekTarget + 3 &&
            (fabs(mediaTime - _seekOrigin) > 1 || fabs(_seekTarget - _seekOrigin) <= 2);
        BOOL clockSettled = reached || now >= _seekAcknowledgmentDeadline;
        if (_seekCompletions.count && clockSettled) {
            NSUInteger revision = _seekRevision;
            [self updatePlaybackClockAtTime:mediaTime];
            [self acknowledgeSeek];
            PiPSubLog([NSString stringWithFormat:@"PiP seek acknowledged (%@, playhead %.2f)",
                reached ? @"YouTube landed" : @"YouTube seek timed out", mediaTime]);
            if (self.stopping || revision != _seekRevision) return;
        }
        double requested = reached ? mediaTime : _seekTarget;
        double decodedTime = NAN;
        CVPixelBufferRef frame = [_feed copyFrameAtTime:requested presentationTime:&decodedTime];
        BOOL hasVideo = frame != NULL;
        if (frame) CVPixelBufferRelease(frame);
        if (_resumeAfterSeek && !_retriedSeekPlayback && clockSettled && now >= _seekResumeAt &&
            ([self youtubePlaybackPaused] || _feed.packetCount == _seekPacketsBefore)) {
            _retriedSeekPlayback = YES;
            [self resumeYouTubeAfterSeek];
        }
        if (!hasVideo && now < _seekDeadline) return;
        PiPSubLog([NSString stringWithFormat:@"PiP seek %@ (target %.2f, playhead %.2f, decoded %.2f, packets %lu, frames %lu, decoder status %d)",
            hasVideo ? @"received video" : @"timed out", _seekTarget, mediaTime, decodedTime,
            (unsigned long)(_feed.packetCount - _seekPacketsBefore),
            (unsigned long)(_feed.decodedFrameCount - _seekFramesBefore), (int)_feed.lastDecodeError]);
        if (hasVideo) {
            mediaTime = requested;
            if (!reached) {
                _seekClockTime = requested;
                _seekClockAt = now;
                _usingSeekClock = YES;
            }
        }
        [self updatePlaybackClockAtTime:mediaTime];
        [self finishSeek];
    }
    if (now >= _nextCaptionRefresh) {
        [self refreshCaptions];
        _nextCaptionRefresh = now + 0.25;
    }
    NSArray<NSString *> *captions = [self captionsAtMediaTime:mediaTime];
    [self updatePlaybackClockAtTime:mediaTime];
    if (self.automatic && !self.requestedStart && !self.active) {
        AVPictureInPictureController *stock = self.stockController;
        if (!stock || stock.pictureInPictureActive || ![self hasCaptionTrack] ||
            (UIApplication.sharedApplication.applicationState == UIApplicationStateActive &&
             (!PiPSubVisibleWindow(self.anchorView) || PiPSubLatestStockController != stock))) {
            [self finish];
            return;
        }
        if (now >= _nextStandbyFrame) {
            [self renderFrameAtTime:mediaTime captions:captions];
            [self createControllerAfterPreroll];
            _nextStandbyFrame = now + 1.0 / 6.0;
        }
        if (!self.automaticArmed && [self hasDisplayableFrame] && self.controller.pictureInPicturePossible) {
            [self armAutomaticStart];
        }
        if (!self.automaticArmed && now > _deadline) {
            PiPSubLog(_lastFrame ? @"Automatic captioned PiP: AVKit did not become ready" :
                                    @"Automatic captioned PiP: no usable video frame");
            PiPSubRetryAutomaticAfter = now + 5;
            [self finish];
        }
        return;
    }
    [self renderFrameAtTime:mediaTime captions:captions];
    [self createControllerAfterPreroll];
    if (!self.requestedStart && !_announcedVisibleSource) {
        // Give Core Animation a run-loop turn after putting the source above the original.
        [self makePresentationViewVisible];
    } else if (!self.requestedStart && [self hasDisplayableFrame] &&
               self.controller.pictureInPicturePossible) {
        [self requestMediaPiP];
    }
    if (!self.active && now > _deadline) {
        NSString *reason = self.requestedStart ? @"AVKit gave no media PiP start callback" :
            (_lastFrame ? @"Captioned layer did not become ready for media PiP" : @"No usable video frame");
        [self beginFallback:reason];
    } else if (self.active && !self.sourceView && !self.sourceLayer) {
        [self stop];
    } else if (self.active && !_paused && !_loggedVideoStall &&
               now - _lastFrameAt > 2 && fabs(mediaTime - _lastFrameMediaTime) > 1) {
        _loggedVideoStall = YES;
        PiPSubLog([NSString stringWithFormat:@"Video frames stalled (packets %lu, decoded %lu, decode status %d)",
            (unsigned long)_feed.packetCount, (unsigned long)_feed.decodedFrameCount, (int)_feed.lastDecodeError]);
    }
}

- (void)finish {
    [self restoreAutomaticStart];
    [self finishSeek];
    NSArray<PiPSubStopCompletion> *completions = [self.stopCompletions copy];
    [self.stopCompletions removeAllObjects];
    [self.timer invalidate];
    self.timer = nil;
    self.controller.delegate = nil;
    [self clearYouTubePiPOwnership];
    if (self.stockController) objc_setAssociatedObject(self.stockController, &PiPForwardedActiveKey, nil, OBJC_ASSOCIATION_RETAIN);
    [self detachVideoFeed];
    [_feed reset];
    [self.videoView removeFromSuperview];
    if (PiPSubCurrentSession == self) PiPSubCurrentSession = nil;
    for (PiPSubStopCompletion completion in completions) completion();
}

- (NSArray<NSString *> *)captionsAtMediaTime:(double)mediaTime {
    // The separate player composites then enqueues this frame for display.
    return [self captionsAtPresentationTime:mediaTime + 0.12];
}

- (NSArray<NSString *> *)captionsAtPresentationTime:(double)time {
    if (!PiPSubCaptionsEnabled || self.captionsDisabledInPlayer || self.player.isPlayingAd) return nil;
    return isfinite(time) ? [_timeline captionsAtTime:time] : [self visibleCaptions];
}

- (void)invalidateCaptionFrame {
    _painter.textScale = PiPSubTextScale;
    _painter.backgroundOpacity = PiPSubBackgroundOpacity;
    _painter.alignment = PiPSubCaptionAlignment;
    _redrawCaption = YES;
}

- (void)beginFallback:(NSString *)reason {
    self.stopping = YES;
    PiPSubLog([@"Using stock PiP: " stringByAppendingString:reason]);
    PiPSubFallback fallback = self.fallback;
    self.fallback = nil;
    AVPictureInPictureController *stock = self.stockController;
    AVPictureInPictureController *replacement = self.requestedStart ? self.controller : nil;
    NSArray<PiPSubStartCompletion> *completions = [self.startCompletions copy];
    [self finish];
    [replacement stopPictureInPicture];
    if (!fallback || !stock) return;
    PiPSubStartCompletion combined = nil;
    if (completions.count) {
        combined = ^(NSError *error) {
            for (PiPSubStartCompletion completion in completions) completion(error);
        };
    }
    PiPSubBypassController = stock;
    fallback(combined);
    PiPSubBypassController = nil;
}

- (void)stop {
    if (self.stopping) return;
    self.stopping = YES;
    if (self.active) {
        [self.controller stopPictureInPicture];
    } else {
        NSArray<PiPSubStartCompletion> *completions = [self.startCompletions copy];
        AVPictureInPictureController *replacement = self.requestedStart ? self.controller : nil;
        [self finish];
        [replacement stopPictureInPicture];
        for (PiPSubStartCompletion completion in completions) {
            completion([NSError errorWithDomain:NSCocoaErrorDomain code:NSUserCancelledError userInfo:nil]);
        }
    }
}

- (void)pictureInPictureControllerDidStartPictureInPicture:(AVPictureInPictureController *)controller {
    self.requestedStart = YES;
    self.active = YES;
    if (self.stockController) {
        objc_setAssociatedObject(self.stockController, &PiPForwardedActiveKey, @YES, OBJC_ASSOCIATION_RETAIN);
    }
    NSArray<PiPSubStartCompletion> *completions = [self.startCompletions copy];
    [self.startCompletions removeAllObjects];
    self.fallback = nil;
    if ([self.stockDelegate respondsToSelector:_cmd]) {
        [self.stockDelegate pictureInPictureControllerDidStartPictureInPicture:self.stockController];
    }
    [self updateYouTubePiPOwnership];
    for (PiPSubStartCompletion completion in completions) completion(nil);
    PiPSubLog(@"Captioned PiP started");
}

- (void)pictureInPictureControllerWillStartPictureInPicture:(AVPictureInPictureController *)controller {
    self.requestedStart = YES;
    _deadline = CACurrentMediaTime() + 4;
    PiPSubLog(self.automatic ? @"AVKit accepted automatic captioned PiP" : @"AVKit accepted manual captioned PiP");
}

- (void)pictureInPictureController:(AVPictureInPictureController *)controller
    failedToStartPictureInPictureWithError:(NSError *)error {
    if (self.automatic) PiPSubRetryAutomaticAfter = CACurrentMediaTime() + 5;
    if (!self.stopping && !self.active) [self beginFallback:error.localizedDescription];
}

- (void)pictureInPictureControllerWillStopPictureInPicture:(AVPictureInPictureController *)controller {
    if (self.active && [self.stockDelegate respondsToSelector:_cmd]) {
        [self.stockDelegate pictureInPictureControllerWillStopPictureInPicture:self.stockController];
    }
}

- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController *)controller {
    BOOL wasActive = self.active;
    self.active = NO;
    [self clearYouTubePiPOwnership];
    if (self.stockController) objc_setAssociatedObject(self.stockController, &PiPForwardedActiveKey, nil, OBJC_ASSOCIATION_RETAIN);
    if (wasActive && [self.stockDelegate respondsToSelector:_cmd]) {
        [self.stockDelegate pictureInPictureControllerDidStopPictureInPicture:self.stockController];
    }
    [self finish];
    PiPSubLog(@"Captioned PiP stopped");
}

- (void)pictureInPictureController:(AVPictureInPictureController *)controller
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler:(void (^)(BOOL))completion {
    if ([self.stockDelegate respondsToSelector:_cmd]) {
        [self.stockDelegate pictureInPictureController:self.stockController
            restoreUserInterfaceForPictureInPictureStopWithCompletionHandler:completion];
    } else {
        completion(NO);
    }
}

- (void)pictureInPictureController:(AVPictureInPictureController *)controller setPlaying:(BOOL)playing {
    if (_seeking) {
        _resumeAfterSeek = playing;
        PiPSubLog(playing ? @"PiP play requested during seek" : @"PiP pause requested during seek");
    }
    id<AVPictureInPictureSampleBufferPlaybackDelegate> delegate = self.playbackDelegate;
    if ([delegate respondsToSelector:_cmd]) {
        [delegate pictureInPictureController:self.stockController setPlaying:playing];
    }
    [controller invalidatePlaybackState];
}

- (BOOL)pictureInPictureControllerIsPlaybackPaused:(AVPictureInPictureController *)controller {
    if (_seeking) return !_resumeAfterSeek;
    return [self youtubePlaybackPaused];
}

- (BOOL)youtubePlaybackPaused {
    id<AVPictureInPictureSampleBufferPlaybackDelegate> delegate = self.playbackDelegate;
    if ([delegate respondsToSelector:@selector(pictureInPictureControllerIsPlaybackPaused:)]) {
        return [delegate pictureInPictureControllerIsPlaybackPaused:self.stockController];
    }
    CMTimebaseRef source = self.sourceLayer.controlTimebase;
    return source && CMTimebaseGetEffectiveRate(source) == 0;
}

- (CMTimeRange)pictureInPictureControllerTimeRangeForPlayback:(AVPictureInPictureController *)controller {
    id<AVPictureInPictureSampleBufferPlaybackDelegate> delegate = self.playbackDelegate;
    if ([delegate respondsToSelector:_cmd]) {
        CMTimeRange range = [delegate pictureInPictureControllerTimeRangeForPlayback:self.stockController];
        if (CMTIMERANGE_IS_VALID(range) &&
            (CMTIME_IS_POSITIVE_INFINITY(range.duration) || CMTimeRangeContainsTime(range, CMTimebaseGetTime(_clock)))) {
            return range;
        }
    }
    YTPlayerViewController *player = self.player;
    double duration = [player respondsToSelector:@selector(currentVideoTotalMediaTime)] ?
        [player currentVideoTotalMediaTime] : NAN;
    double now = CMTimeGetSeconds(CMTimebaseGetTime(_clock));
    if (isfinite(duration) && duration > 0 && isfinite(now) && now <= duration + 1) {
        return CMTimeRangeMake(kCMTimeZero, CMTimeMakeWithSeconds(MAX(duration, now + 0.01), 600));
    }
    return _lastFrame ? CMTimeRangeMake(kCMTimeZero, kCMTimePositiveInfinity) : kCMTimeRangeInvalid;
}

- (void)pictureInPictureController:(AVPictureInPictureController *)controller
         didTransitionToRenderSize:(CMVideoDimensions)size {
    id<AVPictureInPictureSampleBufferPlaybackDelegate> delegate = self.playbackDelegate;
    if ([delegate respondsToSelector:_cmd]) {
        [delegate pictureInPictureController:self.stockController didTransitionToRenderSize:size];
    }
}

- (void)acknowledgeSeek {
    NSArray<PiPSubStopCompletion> *completions = [_seekCompletions copy];
    [_seekCompletions removeAllObjects];
    [self.controller invalidatePlaybackState];
    for (PiPSubStopCompletion completion in completions) completion();
}

- (void)finishSeek {
    if (!_seeking) return;
    _seeking = NO;
    _seekIssued = NO;
    [_feed finishSeek];
    [self acknowledgeSeek];
}

- (void)resumeYouTubeAfterSeek {
    [self updateYouTubePiPOwnership];
    YTPlayerPIPController *controller = _youtubePiP;
    if ([controller respondsToSelector:@selector(play)]) {
        [controller play];
        PiPSubLog(@"Resumed through YouTube's PiP player");
        return;
    }
    MLPIPController *owner = self.youtubeOwner;
    if ([owner respondsToSelector:@selector(pictureInPictureControllerStartPlayback)]) {
        [owner pictureInPictureControllerStartPlayback];
        PiPSubLog(@"Resumed through YouTube's media controller");
        return;
    }
    [self pictureInPictureController:self.controller setPlaying:YES];
    PiPSubLog(@"Resumed through YouTube's sample-buffer playback delegate");
}

- (void)issueSeek {
    CFTimeInterval now = CACurrentMediaTime();
    double origin = [self mediaTime];
    if (!isfinite(origin)) origin = _seekOrigin;
    _seekOrigin = origin;
    _usingSeekClock = NO;
    _seekIssued = YES;
    _seekDeadline = now + 3.5;
    _seekAcknowledgmentDeadline = now + 1.0;
    _seekResumeAt = now + 0.35;
    _seekPacketsBefore = _feed.packetCount;
    _seekFramesBefore = _feed.decodedFrameCount;
    _retriedSeekPlayback = NO;
    [_feed beginSeekFrom:origin to:_seekTarget];
    PiPSubLog([NSString stringWithFormat:@"PiP seek %.2f to %.2f (was %@)",
        origin, _seekTarget, _resumeAfterSeek ? @"playing" : @"paused"]);
    [self.player seekToTime:_seekTarget];
}

- (void)seekBy:(double)seconds completion:(PiPSubStopCompletion)completion {
    YTPlayerViewController *player = self.player;
    if (!self.active || self.stopping || ![player respondsToSelector:@selector(seekToTime:)] || !isfinite(seconds)) {
        completion();
        return;
    }
    double position = _seeking ? _seekTarget : [self mediaTime];
    if (!isfinite(position)) {
        completion();
        return;
    }
    double target = MAX(0, position + seconds);
    if ([player respondsToSelector:@selector(currentVideoTotalMediaTime)]) {
        double duration = [player currentVideoTotalMediaTime];
        // Stay inside the video so an end-of-clip skip does not dismiss PiP.
        if (isfinite(duration) && duration > 0) target = MIN(target, MAX(0, duration - 0.05));
    }
    if (fabs(target - position) < 0.05) {
        completion();
        return;
    }
    if (!_seekCompletions) _seekCompletions = [NSMutableArray array];
    [_seekCompletions addObject:completion];
    if (!_seeking) {
        _resumeAfterSeek = ![self youtubePlaybackPaused];
        _seekOrigin = position;
    }
    _seekTarget = target;
    _seeking = YES;
    _seekIssued = NO;
    NSUInteger revision = ++_seekRevision;
    __weak PiPSubSession *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        PiPSubSession *session = weakSelf;
        if (session && session->_seeking && session->_seekRevision == revision && !session.stopping) {
            [session issueSeek];
        }
    });
}

- (void)pictureInPictureController:(AVPictureInPictureController *)controller skipByInterval:(CMTime)interval
                completionHandler:(void (^)(void))completion {
    double seconds = CMTimeGetSeconds(interval);
    if ([NSThread isMainThread]) {
        [self seekBy:seconds completion:completion];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{ [self seekBy:seconds completion:completion]; });
    }
}

- (BOOL)pictureInPictureControllerShouldProhibitBackgroundAudioPlayback:(AVPictureInPictureController *)controller {
    id<AVPictureInPictureSampleBufferPlaybackDelegate> delegate = self.playbackDelegate;
    return [delegate respondsToSelector:_cmd] &&
        [delegate pictureInPictureControllerShouldProhibitBackgroundAudioPlayback:self.stockController];
}
@end

static BOOL PiPSubIsEnabled(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    return PiPSubCaptionsEnabled && ![defaults boolForKey:@"CompatibilityModeKey"];
}

static BOOL PiPSubIsYouTubeOwner(id owner) {
    return [owner isKindOfClass:NSClassFromString(@"MLPIPControllerImpl")] ||
           [owner isKindOfClass:NSClassFromString(@"MLPIPController")];
}

// This session observes the original PiP controller. It never registers as a playback
// delegate or takes over its source layer, timebase, transport commands, or completions.
@interface PiPNativeCaptionSession : PiPSubSession
- (void)observe;
@end

static PiPNativeCaptionSession *PiPSubNativeSession;

@implementation PiPNativeCaptionSession {
    PiPCaptionClock *_captionClock;
    id _timebaseIdentity;
    CFTimeInterval _nextClockDiagnostic;
    UIImageView *_strip;
    PiPCaptionPainter *_stripPainter;
    NSArray<NSString *> *_displayedCaptions;
    CGRect _hostBounds;
    CGFloat _hostScale;
    CFTimeInterval _startDeadline;
    CFTimeInterval _nextTrackCheck;
    CFTimeInterval _lastTick;
    double _lastPosition;
    CFTimeInterval _jumpAt;
    double _jumpPosition;
    BOOL _loggedMissingHost;
    BOOL _loggedFirstCue;
}

- (void)observe {
    _strip = [UIImageView new];
    _strip.userInteractionEnabled = NO;
    _strip.isAccessibilityElement = NO;
    _strip.opaque = NO;
    _stripPainter = [PiPCaptionPainter new];
    _stripPainter.textScale = PiPSubTextScale;
    _stripPainter.backgroundOpacity = PiPSubBackgroundOpacity;
    _stripPainter.alignment = PiPSubCaptionAlignment;
    _startDeadline = CACurrentMediaTime() + 6;
    __weak PiPNativeCaptionSession *weakSelf = self;
    self.timer = [NSTimer timerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *timer) {
        [weakSelf tick];
    }];
    [[NSRunLoop mainRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];
    [self tick];
}

- (void)finish {
    [self.timer invalidate];
    self.timer = nil;
    [_strip removeFromSuperview];
    if (PiPSubNativeSession == self) PiPSubNativeSession = nil;
}

- (void)invalidateCaptionFrame {
    _stripPainter.textScale = PiPSubTextScale;
    _stripPainter.backgroundOpacity = PiPSubBackgroundOpacity;
    _stripPainter.alignment = PiPSubCaptionAlignment;
    _hostBounds = CGRectNull;
}

- (UIView *)presentationHost {
    AVPictureInPictureController *stock = self.stockController;
    AVSampleBufferDisplayLayer *layer = stock.contentSource.sampleBufferDisplayLayer;
    if (layer) self.sourceLayer = layer;
    UIView *video = layer ? [PiPSubHostedVideoViews objectForKey:layer] : nil;
    if (video.window && !CGRectIsEmpty(video.bounds)) return video;
    if ([stock respondsToSelector:@selector(pictureInPictureViewController)]) {
        UIViewController *vc = [stock pictureInPictureViewController];
        if ([vc isKindOfClass:UIViewController.class] && vc.viewIfLoaded.window) return vc.viewIfLoaded;
    }
    return nil;
}

- (double)mediaTime {
    AVSampleBufferDisplayLayer *layer = self.stockController.contentSource.sampleBufferDisplayLayer;
    CMTimebaseRef timebase = layer.controlTimebase;
    if (!timebase) {
        if (@available(iOS 17.0, *)) timebase = layer.sampleBufferRenderer.timebase;
        else timebase = layer.timebase;
    }
    BOOL newClock = !_captionClock || _timebaseIdentity != (__bridge id)timebase;
    if (newClock) {
        _captionClock = [PiPCaptionClock new];
        _timebaseIdentity = (__bridge id)timebase;
    }
    double renderer = timebase ? CMTimeGetSeconds(CMTimebaseGetTime(timebase)) : NAN;
    double player = [self playerTime];
    BOOL wasUsingRenderer = _captionClock.usingRenderer;
    CFTimeInterval now = CACurrentMediaTime();
    double position = [_captionClock timeWithPlayer:player renderer:renderer hostTime:now
                                              paused:[self youtubePlaybackPaused]];
    double gap = _lastTick ? now - _lastTick : 0;
    if (newClock || (now >= _nextClockDiagnostic && (wasUsingRenderer != _captionClock.usingRenderer || gap > 0.25))) {
        PiPSubLog([NSString stringWithFormat:@"Native caption clock using %@ (video %.3f, player %.3f, tick gap %.0f ms)",
            _captionClock.usingRenderer ? @"renderer" : @"player", renderer, player, gap * 1000]);
        _nextClockDiagnostic = now + 2;
    }
    return position;
}

- (void)tick {
    CFTimeInterval now = CACurrentMediaTime();
    if (!self.stockController.pictureInPictureActive) {
        if (self.active || now > _startDeadline || !self.stockController) [self finish];
        return;
    }
    if (!self.active) {
        self.active = YES;
        self.requestedStart = YES;
        PiPSubLog(@"Native YouTube PiP active with caption observer");
    }
    if (!PiPSubCaptionsEnabled) {
        _strip.hidden = YES;
        return;
    }
    if (now >= _nextTrackCheck) {
        [self refreshCaptions];
        _nextTrackCheck = now + 0.25;
    }
    _strip.hidden = self.captionsDisabledInPlayer;
    double position = [self mediaTime];
    if (_lastTick && isfinite(position) && isfinite(_lastPosition) &&
        fabs(position - _lastPosition) > 2.5 + 4 * (now - _lastTick)) {
        _jumpAt = now;
        _jumpPosition = position;
        PiPSubLog([NSString stringWithFormat:@"Native PiP playhead jumped %.2f to %.2f", _lastPosition, position]);
    } else if (_jumpAt && now - _jumpAt >= 1.5) {
        PiPSubLog([NSString stringWithFormat:@"Native PiP playhead after jump %.2f to %.2f", _jumpPosition, position]);
        _jumpAt = 0;
    }
    _lastTick = now;
    _lastPosition = position;
    if (_strip.hidden) return;
    UIView *host = [self presentationHost];
    if (!host || CGRectIsEmpty(host.bounds)) {
        if (!_loggedMissingHost && now > _startDeadline) {
            _loggedMissingHost = YES;
            PiPSubLog(@"Native PiP caption surface is unavailable");
        }
        return;
    }
    BOOL moved = _strip.superview != host;
    if (moved) {
        [host addSubview:_strip];
        PiPSubLog([NSString stringWithFormat:@"Attached captions to native PiP surface %@", NSStringFromClass(host.class)]);
    } else if (host.subviews.lastObject != _strip) {
        [host bringSubviewToFront:_strip];
    }
    NSArray<NSString *> *captions = [self captionsAtPresentationTime:position];
    CGRect bounds = host.bounds;
    CGFloat scale = MIN(host.window.screen.scale, 2048.0 / MAX(bounds.size.width, bounds.size.height));
    if (!moved && _hostScale == scale && CGRectEqualToRect(_hostBounds, bounds) &&
        (_displayedCaptions == captions || [_displayedCaptions isEqualToArray:captions])) return;
    _hostBounds = bounds;
    _hostScale = scale;
    _displayedCaptions = [captions copy];
    CGRect rect = CGRectZero;
    CGImageRef image = [_stripPainter copyCaptionStrip:captions videoWidth:lround(bounds.size.width * scale)
        height:lround(bounds.size.height * scale) pixelRect:&rect];
    _strip.image = image ? [UIImage imageWithCGImage:image scale:scale orientation:UIImageOrientationUp] : nil;
    if (image) {
        _strip.frame = CGRectMake(bounds.origin.x + rect.origin.x / scale, bounds.origin.y + rect.origin.y / scale,
                                  rect.size.width / scale, rect.size.height / scale);
        CGImageRelease(image);
        if (!_loggedFirstCue) {
            _loggedFirstCue = YES;
            PiPSubLog(@"First caption drawn in native PiP window");
        }
    }
}
@end

static PiPSubSession *PiPSubMakeSession(AVPictureInPictureController *stock, Class sessionClass) {
    AVPictureInPictureControllerContentSource *source = stock.contentSource;
    if (source.playerLayer || source.activeVideoCallContentViewController) return nil;
    id owner = [PiPSubControllerOwners objectForKey:stock] ?: stock.delegate;
    if (!PiPSubIsYouTubeOwner(owner)) owner = source.sampleBufferPlaybackDelegate;
    if (!PiPSubIsYouTubeOwner(owner)) return nil;

    AVSampleBufferDisplayLayer *layer = source.sampleBufferDisplayLayer;
    HAMSBDLSampleBufferRenderingView *view = PiPSubValue(owner, @"HAMPlayerView");
    if (![view isKindOfClass:UIView.class]) view = layer ? [PiPSubRenderingViews objectForKey:layer] : nil;
    if (!layer && [view respondsToSelector:@selector(displayLayer)]) layer = view.displayLayer;
    UIWindow *window = view.window;
    YTPlayerViewController *player = PiPSubPlayerForResponder(view);
    if (!player && window) player = [PiPSubPlayersByWindow objectForKey:window];
    if (!player && PiPSubVisibleWindow(PiPSubLastVisiblePlayer.viewIfLoaded)) player = PiPSubLastVisiblePlayer;
    YTFormat3CaptionViewController *caption = player ? [PiPSubCaptionControllers objectForKey:player] : nil;
    if (!caption && player) {
        id candidate = PiPSubValue([player activeVideoPlayerOverlay], @"_captionOverlayViewController");
        if ([candidate isKindOfClass:NSClassFromString(@"YTFormat3CaptionViewController")]) caption = candidate;
    }
    if (!caption) {
        YTFormat3CaptionViewController *lastCaption = PiPSubLastVisibleCaptionController;
        UIWindow *captionWindow = PiPSubVisibleWindow(lastCaption.viewIfLoaded);
        UIWindow *playerWindow = player.viewIfLoaded.window ?: window;
        if (captionWindow && (!playerWindow || captionWindow == playerWindow)) caption = lastCaption;
    }

    PiPSubSession *session = [sessionClass new];
    session.stockController = stock;
    session.youtubeOwner = owner;
    session.stockDelegate = stock.delegate ?: owner;
    session.playbackDelegate = source.sampleBufferPlaybackDelegate ?: owner;
    session.sourceView = view;
    session.sourceLayer = layer;
    session.anchorView = PiPSubVisibleWindow(view) ? view : player.viewIfLoaded;
    if (!PiPSubVisibleWindow(session.anchorView)) session.anchorView = caption.viewIfLoaded;
    session.player = player;
    session.captionController = caption;
    session.startCompletions = [NSMutableArray array];
    return session;
}

static BOOL PiPSubCanUseNativeWindow(AVPictureInPictureController *stock) {
    if (!stock.contentSource.sampleBufferDisplayLayer) return NO;
    Class videoView = NSClassFromString(@"AVPictureInPictureSampleBufferDisplayLayerView");
    return [stock respondsToSelector:@selector(pictureInPictureViewController)] ||
        ([videoView instancesRespondToSelector:@selector(sourceLayer)] && [videoView instancesRespondToSelector:@selector(isPIPModeEnabled)]);
}

static void PiPSubPrepareNativeCaptions(AVPictureInPictureController *stock) {
    if (!stock || !PiPSubIsEnabled() || !PiPSubCanUseNativeWindow(stock) || PiPSubCurrentSession) return;
    if (PiPSubNativeSession.stockController == stock) {
        if (!stock.pictureInPictureActive) [PiPSubNativeSession refreshCaptions];
        return;
    }
    PiPNativeCaptionSession *session = (PiPNativeCaptionSession *)PiPSubMakeSession(stock, PiPNativeCaptionSession.class);
    if (!session.player && !session.captionController) return;
    [session refreshCaptions];
    [PiPSubNativeSession finish];
    PiPSubNativeSession = session;
    [session observe];
}

static BOOL PiPSubStockIsPaused(AVPictureInPictureController *stock) {
    id<AVPictureInPictureSampleBufferPlaybackDelegate> delegate = stock.contentSource.sampleBufferPlaybackDelegate;
    return [delegate respondsToSelector:@selector(pictureInPictureControllerIsPlaybackPaused:)] &&
        [delegate pictureInPictureControllerIsPlaybackPaused:stock];
}

static void PiPSubPrepareAutomaticSession(void) {
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    AVPictureInPictureController *stock = PiPSubLatestStockController;
    PiPSubSession *current = PiPSubCurrentSession;
    if (current) {
        if (current.automatic && !current.requestedStart &&
            (!PiPSubIsEnabled() || PiPSubStockIsPaused(current.stockController))) [current finish];
        return;
    }
    CFTimeInterval now = CACurrentMediaTime();
    if (!stock || now < PiPSubRetryAutomaticAfter || !PiPSubIsEnabled() ||
        !PiPSubAllowsAutomaticStart(stock) || stock.pictureInPictureActive || PiPSubStockIsPaused(stock)) return;

    if (PiPSubCanUseNativeWindow(stock)) return; // YouPiP owns automatic entry on this controller.
    PiPSubSession *session = PiPSubMakeSession(stock, PiPSubSession.class);
    if (!session) return;
    session.automatic = YES;
    __weak AVPictureInPictureController *weakStock = stock;
    session.fallback = ^(PiPSubStartCompletion completion) {
        [weakStock startPictureInPicture];
    };
    NSString *reason = [session prepare];
    if (reason) {
        PiPSubRetryAutomaticAfter = now + 0.75;
        if (session.captionController && PiPSubReportedAutoFailure != stock) {
            PiPSubReportedAutoFailure = stock;
            PiPSubLog([@"Automatic captioned PiP: " stringByAppendingString:reason]);
        }
        return;
    }
    PiPSubReportedAutoFailure = nil;
    PiPSubCurrentSession = session;
    PiPSubLog(@"Preparing automatic captioned PiP");
    [session tick];
}

static BOOL PiPSubStart(AVPictureInPictureController *stock, PiPSubStartCompletion completion,
                        PiPSubFallback fallback) {
    if (![NSThread isMainThread] || stock == PiPSubBypassController) return NO;
    PiPSubSession *current = PiPSubCurrentSession;
    if (stock == current.controller) return NO;
    if (!current && PiPSubCanUseNativeWindow(stock)) {
        PiPSubPrepareNativeCaptions(stock);
        return NO; // Let the original start method and its completion run normally.
    }
    if (stock == current.stockController) {
        if (current.automatic && !current.requestedStart) {
            [current refreshCaptions];
            if (![current hasCaptionTrack]) {
                [current finish];
                return NO;
            }
        }
        if (completion) {
            if (current.active && !current.stopping) completion(nil);
            else if (current.stopping) completion([NSError errorWithDomain:NSCocoaErrorDomain
                    code:NSUserCancelledError userInfo:nil]);
            else [current.startCompletions addObject:completion];
        }
        if (current.automatic && !current.requestedStart && !current.active) {
            current.automatic = NO;
            current.fallback = fallback;
            PiPSubLog(@"PiP start request used the prepared caption session");
            [current tick];
        }
        return YES;
    }
    PiPSubLog([NSString stringWithFormat:@"AVKit PiP start requested (app state %ld, delegate %@)",
               (long)UIApplication.sharedApplication.applicationState, NSStringFromClass([stock.delegate class])]);
    if (current || stock.pictureInPictureActive || !PiPSubIsEnabled() ||
        UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) return NO;

    PiPSubSession *session = PiPSubMakeSession(stock, PiPSubSession.class);
    if (!session) {
        PiPSubLog(@"Using stock PiP: no compatible YouTube sample-buffer controller");
        return NO;
    }
    session.fallback = fallback;
    if (completion) [session.startCompletions addObject:completion];
    NSString *reason = [session prepare];
    if (reason) {
        PiPSubLog([@"Using stock PiP: " stringByAppendingString:reason]);
        return NO;
    }
    PiPSubCurrentSession = session;
    PiPSubLog(@"Starting manual captioned PiP");
    return YES;
}

%hook YTFormat3CaptionViewController
- (void)viewDidLayoutSubviews {
    %orig;
    PiPSubNoteCaptionController(self, PiPSubPlayerForResponder(self.parentViewController));
}
%end

%hook YTMainAppVideoPlayerOverlayViewController
- (void)viewDidLayoutSubviews {
    %orig;
    YTPlayerViewController *player = PiPSubPlayerForResponder(self);
    PiPSubNoteCaptionController(PiPSubValue(self, @"_captionOverlayViewController"), player);
}
%end

%hook YTPlayerViewController
- (void)viewDidLayoutSubviews {
    %orig;
    PiPSubNotePlayer(self);
}
%end

%hook HAMSBDLSampleBufferRenderingView
- (AVSampleBufferDisplayLayer *)displayLayer {
    AVSampleBufferDisplayLayer *layer = %orig;
    if (layer && [NSThread isMainThread]) [PiPSubRenderingViews setObject:self forKey:layer];
    return layer;
}
%end

// AVKit hosts the original video remotely inside this view. Attach captions on
// the presentation side of that boundary and leave YouTube's inline layer alone.
%hook AVPictureInPictureSampleBufferDisplayLayerView
- (void)layoutSubviews {
    %orig;
    if (![NSThread isMainThread] || ![self respondsToSelector:@selector(sourceLayer)] ||
        ![self respondsToSelector:@selector(isPIPModeEnabled)]) return;
    AVSampleBufferDisplayLayer *layer = self.sourceLayer;
    if (!layer) return;
    if (self.window && self.isPIPModeEnabled) [PiPSubHostedVideoViews setObject:self forKey:layer];
    else if ([PiPSubHostedVideoViews objectForKey:layer] == self) [PiPSubHostedVideoViews removeObjectForKey:layer];
}
%end

%hook AVSampleBufferDisplayLayer
- (void)enqueueSampleBuffer:(CMSampleBufferRef)sample {
    PiPVideoFeed *feed = objc_getAssociatedObject(self, &PiPVideoFeedKey);
    [feed receiveSampleBuffer:sample];
    %orig;
}
- (void)flush {
    PiPVideoFeed *feed = objc_getAssociatedObject(self, &PiPVideoFeedKey);
    [feed sourceFlushed];
    %orig;
}
- (void)flushAndRemoveImage {
    PiPVideoFeed *feed = objc_getAssociatedObject(self, &PiPVideoFeedKey);
    [feed sourceFlushed];
    %orig;
}
%end

static void PiPSubStockStarted(AVPictureInPictureController *stock) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ PiPSubStockStarted(stock); });
        return;
    }
    if (stock == PiPSubLastStockStart) return;
    PiPSubSession *current = PiPSubCurrentSession;
    if (current.stockController == stock) {
        if (current.active || current.requestedStart) return; // Forwarded callback from our window.
        [current finish];
    }
    PiPSubLastStockStart = stock;
    PiPSubPrepareNativeCaptions(stock);
    PiPSubLog([NSString stringWithFormat:@"Stock YouTube PiP started (app state %ld)",
               (long)UIApplication.sharedApplication.applicationState]);
}

static void PiPSubStockStopped(AVPictureInPictureController *stock) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ PiPSubStockStopped(stock); });
        return;
    }
    if (PiPSubNativeSession.stockController == stock) [PiPSubNativeSession finish];
    if (PiPSubLastStockStart == stock) PiPSubLastStockStart = nil;
}

%hook MLPIPController
- (void)activatePiPController {
    %orig;
    PiPSubNoteControllerOwner(self);
}
- (void)pictureInPictureControllerDidStartPictureInPicture:(AVPictureInPictureController *)controller {
    %orig;
    PiPSubStockStarted(controller);
}
- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController *)controller {
    %orig;
    PiPSubStockStopped(controller);
}
%end

%hook MLPIPControllerImpl
- (void)activatePiPController {
    %orig;
    PiPSubNoteControllerOwner(self);
}
- (void)pictureInPictureControllerDidStartPictureInPicture:(AVPictureInPictureController *)controller {
    %orig;
    PiPSubStockStarted(controller);
}
- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController *)controller {
    %orig;
    PiPSubStockStopped(controller);
}
%end

%hook YTPlayerPIPController
- (BOOL)isPictureInPictureActive {
    if (objc_getAssociatedObject(self, &PiPForwardedActiveKey)) return YES;
    return %orig;
}
%end

%hook AVPictureInPictureController
- (void)setContentSource:(AVPictureInPictureControllerContentSource *)source {
    %orig;
    if ([NSThread isMainThread] && PiPSubCurrentSession.stockController == self) {
        [PiPSubCurrentSession refreshPlaybackSource];
    }
}

- (void)setDelegate:(id<AVPictureInPictureControllerDelegate>)delegate {
    %orig;
    if (PiPSubIsYouTubeOwner(delegate)) {
        void (^note)(void) = ^{
            PiPSubLatestStockController = self;
            [PiPSubControllerOwners setObject:delegate forKey:self];
        };
        if ([NSThread isMainThread]) note();
        else dispatch_async(dispatch_get_main_queue(), note);
    }
}

- (void)startPictureInPicture {
    if (!PiPSubStart(self, nil, ^(PiPSubStartCompletion combined) {
        if (combined && [self respondsToSelector:@selector(startPictureInPictureWithCompletionHandler:)]) {
            [self startPictureInPictureWithCompletionHandler:combined];
        } else {
            [self startPictureInPicture];
            if (combined) combined(nil);
        }
    })) %orig;
}

- (void)startPictureInPictureWithCompletionHandler:(PiPSubStartCompletion)completion {
    if (!PiPSubStart(self, completion, ^(PiPSubStartCompletion combined) {
        [self startPictureInPictureWithCompletionHandler:combined];
    })) %orig;
}

- (BOOL)isPictureInPictureActive {
    if (objc_getAssociatedObject(self, &PiPForwardedActiveKey)) return YES;
    return %orig;
}

- (void)stopPictureInPicture {
    if ([NSThread isMainThread] && PiPSubCurrentSession.stockController == self) [PiPSubCurrentSession stop];
    else %orig;
}

- (void)stopPictureInPictureWithCompletionHandler:(PiPSubStopCompletion)completion {
    if ([NSThread isMainThread] && PiPSubCurrentSession.stockController == self) {
        if (completion) [PiPSubCurrentSession.stopCompletions addObject:completion];
        [PiPSubCurrentSession stop];
    } else {
        %orig;
    }
}
%end

%ctor {
    PiPSubPlayersByWindow = [NSMapTable weakToWeakObjectsMapTable];
    PiPSubCaptionControllers = [NSMapTable weakToWeakObjectsMapTable];
    PiPSubRenderingViews = [NSMapTable weakToWeakObjectsMapTable];
    PiPSubHostedVideoViews = [NSMapTable weakToWeakObjectsMapTable];
    PiPSubControllerOwners = [NSMapTable weakToWeakObjectsMapTable];
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    PiPSubRegisterDefaults(defaults);
    PiPSubCaptionsEnabled = [defaults boolForKey:PiPSubtitlesKey];
    PiPSubTextScale = PiPSubSizePercent(defaults) / 100.0;
    PiPSubBackgroundOpacity = PiPSubOpacityPercent(defaults) / 100.0;
    PiPSubCaptionAlignment = PiPSubAlignment(defaults);
    PiPSubLog(@"=== launch === loaded (0.2.15, respects YouTube CC off)");
    %init;
    PiPInstallRendererFeed();
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter addObserverForName:PiPSubPreferencesChanged object:nil
            queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            if ([PiPSubLoggingKey isEqual:note.object]) {
                PiPSubLog(@"Logging enabled (PiPSubtitles 0.2.15)");
                return;
            }
            BOOL enabled = [defaults boolForKey:PiPSubtitlesKey];
            CGFloat scale = PiPSubSizePercent(defaults) / 100.0;
            CGFloat opacity = PiPSubOpacityPercent(defaults) / 100.0;
            PiPCaptionAlignment alignment = PiPSubAlignment(defaults);
            if (enabled == PiPSubCaptionsEnabled && scale == PiPSubTextScale &&
                opacity == PiPSubBackgroundOpacity && alignment == PiPSubCaptionAlignment) return;
            PiPSubTextScale = scale;
            PiPSubBackgroundOpacity = opacity;
            PiPSubCaptionAlignment = alignment;
            PiPSubCaptionsEnabled = enabled;
            [PiPSubCurrentSession invalidateCaptionFrame];
            [PiPSubNativeSession invalidateCaptionFrame];
            AVPictureInPictureController *stock = PiPSubLastStockStart ?: PiPSubLatestStockController;
            if (enabled && stock.pictureInPictureActive && !PiPSubNativeSession) PiPSubPrepareNativeCaptions(stock);
            [PiPSubNativeSession tick];
        }];
        NSTimer *timer = [NSTimer timerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *timer) {
            PiPSubPrepareAutomaticSession();
        }];
        [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillResignActiveNotification
            object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) {
            PiPSubSession *session = PiPSubCurrentSession;
            if (session.automaticArmed) [session makePresentationViewVisible];
            AVPictureInPictureController *stock = PiPSubLatestStockController;
            if (stock && PiPSubAllowsAutomaticStart(stock) && !PiPSubStockIsPaused(stock)) PiPSubPrepareNativeCaptions(stock);
        }];
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
            object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) {
            [PiPSubCurrentSession resumeStandbyPresentation];
        }];
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification
            object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) {
            __weak PiPSubSession *session = PiPSubCurrentSession;
            AVPictureInPictureController *stock = PiPSubLatestStockController;
            PiPSubLog([NSString stringWithFormat:@"App entered background (captioned PiP armed: %@, YouPiP auto: %@)",
                session.automaticArmed ? @"yes" : @"no",
                session.automaticArmed ? @"delegated to captioned PiP" :
                (stock ? (PiPSubAllowsAutomaticStart(stock) ? @"allowed" : @"disabled") : @"controller missing")]);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 3), dispatch_get_main_queue(), ^{
                [session startAfterEnteringBackground];
            });
        }];
    });
}
