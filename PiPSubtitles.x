#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <VideoToolbox/VideoToolbox.h>
#import <VideoToolbox/VTPixelTransferSession.h>
#import <YouTubeHeader/HAMSBDLSampleBufferRenderingView.h>
#import <YouTubeHeader/MLCaption.h>
#import <YouTubeHeader/MLFormat3Captions.h>
#import <YouTubeHeader/MLPIPController.h>
#import <YouTubeHeader/MLPIPControllerImpl.h>
#import <YouTubeHeader/YTFormat3CaptionViewController.h>
#import <YouTubeHeader/YTIntervalTree.h>
#import <YouTubeHeader/YTMainAppVideoPlayerOverlayViewController.h>
#import <YouTubeHeader/YTPlayerViewController.h>
#import "Header.h"
#import "PiPCaptionTimeline.h"
#include <math.h>

@interface HAMSBDLSampleBufferRenderingView (PiPSubtitles)
- (CVPixelBufferRef)copyDisplayedPixelBuffer CF_RETURNS_RETAINED;
@end

@interface AVPictureInPictureController (PiPSubtitles)
@property (nonatomic) BOOL canStartAutomaticallyWhenEnteringBackground;
- (void)startPictureInPictureWithCompletionHandler:(void (^)(NSError *))completion;
- (void)stopPictureInPictureWithCompletionHandler:(void (^)(void))completion;
@end

static void PiPSubLog(NSString *message) {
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

static id PiPSubValue(id object, NSString *key) {
    @try {
        return [object valueForKey:key];
    } @catch (NSException *exception) {
        return nil;
    }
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
static NSMapTable<AVPictureInPictureController *, id> *PiPSubControllerOwners;
static __weak YTPlayerViewController *PiPSubLastVisiblePlayer;
static __weak YTFormat3CaptionViewController *PiPSubLastVisibleCaptionController;
static __weak AVPictureInPictureController *PiPSubLastStockStart;
static __weak AVPictureInPictureController *PiPSubLatestStockController;
static __weak AVPictureInPictureController *PiPSubReportedAutoFailure;
static NSTimeInterval PiPSubRetryAutomaticAfter;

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

@interface PiPSubContentController : AVPictureInPictureVideoCallViewController
@property (nonatomic, strong) PiPSubVideoView *videoView;
@property (nonatomic, strong) UILabel *caption;
@end

@implementation PiPSubContentController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    self.videoView = [[PiPSubVideoView alloc] initWithFrame:self.view.bounds];
    self.videoView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.videoView.displayLayer.videoGravity = AVLayerVideoGravityResizeAspect;
    [self.view addSubview:self.videoView];

    self.caption = [[UILabel alloc] initWithFrame:CGRectZero];
    self.caption.backgroundColor = [UIColor colorWithWhite:0 alpha:0.82];
    self.caption.textColor = UIColor.whiteColor;
    self.caption.textAlignment = NSTextAlignmentCenter;
    self.caption.numberOfLines = 3;
    self.caption.layer.cornerRadius = 4;
    self.caption.layer.masksToBounds = YES;
    self.caption.hidden = YES;
    [self.view addSubview:self.caption];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect bounds = self.view.bounds;
    CGFloat width = CGRectGetWidth(bounds) * 0.9;
    if (width <= 12) return;
    self.caption.font = [UIFont boldSystemFontOfSize:MAX(11, MIN(45, CGRectGetHeight(bounds) * 0.095))];
    CGSize size = [self.caption sizeThatFits:CGSizeMake(width - 12, CGFLOAT_MAX)];
    CGFloat textWidth = MIN(width, ceil(size.width) + 12);
    CGFloat height = ceil(size.height) + 6;
    CGFloat bottom = CGRectGetMaxY(bounds) - MAX(8, CGRectGetHeight(bounds) * 0.07);
    self.caption.frame = CGRectMake(CGRectGetMidX(bounds) - textWidth / 2, bottom - height, textWidth, height);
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

@interface PiPSubSession : NSObject <AVPictureInPictureControllerDelegate>
@property (nonatomic, weak) AVPictureInPictureController *stockController;
@property (nonatomic, weak) id<AVPictureInPictureControllerDelegate> stockDelegate;
@property (nonatomic, weak) HAMSBDLSampleBufferRenderingView *sourceView;
@property (nonatomic, weak) UIView *anchorView;
@property (nonatomic, weak) AVSampleBufferDisplayLayer *sourceLayer;
@property (nonatomic, weak) YTPlayerViewController *player;
@property (nonatomic, weak) YTFormat3CaptionViewController *captionController;
@property (nonatomic, strong) PiPSubContentController *content;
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
- (NSString *)prepare;
- (void)tick;
- (void)stop;
- (void)beginFallback:(NSString *)reason;
- (void)finish;
- (void)startAfterEnteringBackground;
@end

static PiPSubSession *PiPSubCurrentSession;
static __weak AVPictureInPictureController *PiPSubBypassController;

@implementation PiPSubSession {
    MLFormat3Captions *_captionTrack;
    YTIntervalTree *_captionTree;
    NSUInteger _captionCount;
    PiPCaptionTimeline *_timeline;
    NSTimeInterval _nextCaptionRefresh;
    NSTimeInterval _deadline;
    CFTimeInterval _lastFrameAt;
    double _lastFrameMediaTime;
    CVPixelBufferRef _lastFrame;
    CVPixelBufferPoolRef _transferPool;
    void *_transferSession; // VTPixelTransferSession requires iOS 16.
    size_t _transferWidth;
    size_t _transferHeight;
    BOOL _loggedCaption;
    BOOL _restoreStockInlineAuto;
    BOOL _restoreStockBackgroundAuto;
    NSTimeInterval _nextStandbyFrame;
}

- (void)dealloc {
    if (_lastFrame) CVPixelBufferRelease(_lastFrame);
    if (_transferPool) CVPixelBufferPoolRelease(_transferPool);
    if (_transferSession) CFRelease(_transferSession);
}

- (void)refreshCaptions {
    YTFormat3CaptionViewController *vc = self.player ? [PiPSubCaptionControllers objectForKey:self.player] : nil;
    id overlay = [self.player respondsToSelector:@selector(activeVideoPlayerOverlay)]
        ? [self.player activeVideoPlayerOverlay] : nil;
    id currentVC = PiPSubValue(overlay, @"_captionOverlayViewController");
    if ([currentVC isKindOfClass:NSClassFromString(@"YTFormat3CaptionViewController")]) vc = currentVC;
    if (!vc) vc = self.captionController;
    MLFormat3Captions *track = PiPSubValue(vc, @"_currentCaptions");
    // During a video call, YouTube may hide its inline overlay. The user-selected
    // track captured before starting can still be displayed while the view is hidden.
    if (!self.requestedStart && [PiPSubValue(vc, @"_captionsHidden") boolValue]) track = nil;
    YTIntervalTree *tree = [track respondsToSelector:@selector(captions)] ? track.captions : nil;
    if (![tree respondsToSelector:@selector(enumerateAllIntervalsWithBlock:)] ||
        ![tree respondsToSelector:@selector(count)]) tree = nil;
    NSUInteger count = tree.count;
    if (track == _captionTrack && tree == _captionTree && count == _captionCount) return;
    _captionTrack = track;
    _captionTree = tree;
    _captionCount = count;
    NSMutableArray<PiPCaptionCue *> *cues = [NSMutableArray array];
    [tree enumerateAllIntervalsWithBlock:^(YTInterval *interval) {
        MLCaption *caption = (MLCaption *)interval;
        if (![caption respondsToSelector:@selector(segments)] ||
            ![caption respondsToSelector:@selector(startTime)] ||
            ![caption respondsToSelector:@selector(endTime)]) return;
        NSMutableString *text = [NSMutableString string];
        for (MLCaptionSegment *segment in caption.segments) {
            if ([segment respondsToSelector:@selector(text)] && segment.text.length) {
                [text appendString:segment.text];
            }
        }
        PiPCaptionCue *cue = [[PiPCaptionCue alloc] initWithStart:caption.startTime
                                                            end:caption.endTime
                                                           text:text];
        if (cue) [cues addObject:cue];
    }];
    _timeline = [[PiPCaptionTimeline alloc] initWithCues:cues];
    PiPSubLog([NSString stringWithFormat:@"Caption track updated (%lu cues)", (unsigned long)cues.count]);
}

- (CVPixelBufferRef)newDisplayBufferFromFrame:(CVPixelBufferRef)frame CF_RETURNS_RETAINED {
    OSType format = CVPixelBufferGetPixelFormatType(frame);
    if (format == kCVPixelFormatType_32BGRA || format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
        format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
        format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
        format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange) {
        return CVPixelBufferRetain(frame);
    }
    if (@available(iOS 16.0, *)) {
        if (!_transferSession) {
            VTPixelTransferSessionRef session = NULL;
            if (VTPixelTransferSessionCreate(kCFAllocatorDefault, &session) != noErr) return NULL;
            _transferSession = session;
        }
        size_t width = CVPixelBufferGetWidth(frame), height = CVPixelBufferGetHeight(frame);
        if (_transferWidth != width || _transferHeight != height) {
            if (_transferPool) CVPixelBufferPoolRelease(_transferPool);
            _transferPool = NULL;
            _transferWidth = width;
            _transferHeight = height;
        }
        if (!_transferPool) {
            NSDictionary *attributes = @{
                (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
                (__bridge NSString *)kCVPixelBufferWidthKey: @(width),
                (__bridge NSString *)kCVPixelBufferHeightKey: @(height),
                (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
            };
            if (CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attributes,
                                        &_transferPool) != kCVReturnSuccess) return NULL;
        }
        CVPixelBufferRef converted = NULL;
        NSDictionary *limit = @{(__bridge NSString *)kCVPixelBufferPoolAllocationThresholdKey: @6};
        if (CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, _transferPool,
                (__bridge CFDictionaryRef)limit, &converted) != kCVReturnSuccess) return NULL;
        if (VTPixelTransferSessionTransferImage((VTPixelTransferSessionRef)_transferSession, frame, converted) == noErr) {
            return converted;
        }
        CVPixelBufferRelease(converted);
    }
    return NULL;
}

- (CVPixelBufferRef)copyVideoFrame CF_RETURNS_RETAINED {
    HAMSBDLSampleBufferRenderingView *view = self.sourceView;
    if ([view respondsToSelector:@selector(copyDisplayedPixelBuffer)]) {
        CVPixelBufferRef frame = [view copyDisplayedPixelBuffer];
        if (frame) return frame;
    }
    if (@available(iOS 17.0, *)) {
        return [self.sourceLayer.sampleBufferRenderer copyDisplayedPixelBuffer];
    }
    return NULL;
}

- (BOOL)renderFrameAtTime:(double)mediaTime {
    CVPixelBufferRef frame = [self copyVideoFrame];
    if (!frame) return NO;
    if (frame == _lastFrame) {
        CVPixelBufferRelease(frame);
        return NO;
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    id<AVQueuedSampleBufferRendering> renderer = self.content.videoView.displayLayer;
    if (@available(iOS 17.0, *)) renderer = self.content.videoView.displayLayer.sampleBufferRenderer;
    if (!renderer.readyForMoreMediaData) {
        CVPixelBufferRelease(frame);
        return NO;
    }
    CVPixelBufferRef displayBuffer = [self newDisplayBufferFromFrame:frame];
    if (!displayBuffer) {
        CVPixelBufferRelease(frame);
        return NO;
    }
    CMVideoFormatDescriptionRef format = NULL;
    CMSampleBufferRef sample = NULL;
    if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, displayBuffer, &format) == noErr) {
        // The image already corresponds to the player playhead. Avoid applying a second clock.
        CMSampleTimingInfo timing = { kCMTimeInvalid, CMClockGetTime(CMClockGetHostTimeClock()), kCMTimeInvalid };
        CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, displayBuffer, format, &timing, &sample);
    }
    if (format) CFRelease(format);
    CFArrayRef attachments = sample ? CMSampleBufferGetSampleAttachmentsArray(sample, true) : NULL;
    BOOL enqueued = attachments && CFArrayGetCount(attachments) > 0;
    if (enqueued) {
        CFMutableDictionaryRef attachment = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
        CFDictionarySetValue(attachment, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
        [renderer enqueueSampleBuffer:sample];
        if (_lastFrame) CVPixelBufferRelease(_lastFrame);
        else PiPSubLog(@"First VIDEO frame enqueued");
        _lastFrame = frame;
        _lastFrameAt = CACurrentMediaTime();
        _lastFrameMediaTime = mediaTime;
        CGSize size = CGSizeMake(CVPixelBufferGetWidth(displayBuffer), CVPixelBufferGetHeight(displayBuffer));
        if (!CGSizeEqualToSize(size, self.content.preferredContentSize)) self.content.preferredContentSize = size;
    } else {
        CVPixelBufferRelease(frame);
    }
#pragma clang diagnostic pop
    if (sample) CFRelease(sample);
    CVPixelBufferRelease(displayBuffer);
    return enqueued;
}

- (NSString *)prepare {
    if (![AVPictureInPictureController isPictureInPictureSupported]) return @"AVKit reports PiP is unsupported";
    if (![self.sourceView respondsToSelector:@selector(copyDisplayedPixelBuffer)]) {
        if (@available(iOS 17.0, *)) {
            if (!self.sourceLayer.sampleBufferRenderer) return @"Decoded video view unavailable";
        } else {
            return @"Decoded video view unavailable";
        }
    }
    if (!PiPSubVisibleWindow(self.anchorView)) return @"YouTube has no visible source view for AVKit";
    [self refreshCaptions];
    if (!_timeline.hasCues) {
        return self.captionController ? @"Caption view has no selected, readable track" : @"YouTube caption view unavailable";
    }

    self.content = [PiPSubContentController new];
    [self.content loadViewIfNeeded];
    AVPictureInPictureControllerContentSource *source = [[AVPictureInPictureControllerContentSource alloc]
        initWithActiveVideoCallSourceView:self.anchorView contentViewController:self.content];
    self.controller = [[AVPictureInPictureController alloc] initWithContentSource:source];
    if (!self.controller) return @"AVKit could not create the caption controller";
    self.controller.delegate = self;
    self.controller.canStartPictureInPictureAutomaticallyFromInline = NO;
    self.stopCompletions = [NSMutableArray array];
    _deadline = CACurrentMediaTime() + (self.automatic ? 3 : 1.5);
    __weak PiPSubSession *weakSelf = self;
    self.timer = [NSTimer timerWithTimeInterval:1.0 / 30.0 repeats:YES block:^(NSTimer *timer) {
        [weakSelf tick];
    }];
    [[NSRunLoop mainRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];
    return nil;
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
    if (!self.controller.pictureInPicturePossible) {
        [self beginFallback:@"Captioned PiP lost readiness during the Home gesture"];
        return;
    }
    self.requestedStart = YES;
    _deadline = CACurrentMediaTime() + 4;
    PiPSubLog(@"Requesting captioned PiP after entering the background");
    [self.controller startPictureInPicture];
}

- (double)mediaTime {
    YTPlayerViewController *player = self.player;
    if ([player respondsToSelector:@selector(currentVideoMediaTime)]) {
        double seconds = [player currentVideoMediaTime];
        if (isfinite(seconds) && seconds >= 0) return seconds;
    }
    CMTimebaseRef timebase = self.sourceLayer.controlTimebase;
    return timebase ? CMTimeGetSeconds(CMTimebaseGetTime(timebase)) : NAN;
}

- (NSString *)visibleCaptionText {
    id visible = PiPSubValue(self.captionController, @"_visibleCaptions");
    if (![visible isKindOfClass:NSSet.class]) return nil;
    NSArray<MLCaption *> *captions = [[visible allObjects] sortedArrayUsingComparator:^NSComparisonResult(MLCaption *a, MLCaption *b) {
        double first = [a respondsToSelector:@selector(startTime)] ? a.startTime : 0;
        double second = [b respondsToSelector:@selector(startTime)] ? b.startTime : 0;
        return [@(first) compare:@(second)];
    }];
    NSMutableArray<NSString *> *pieces = [NSMutableArray array];
    for (MLCaption *caption in captions) {
        if (![caption respondsToSelector:@selector(segments)]) continue;
        NSMutableString *text = [NSMutableString string];
        for (MLCaptionSegment *segment in caption.segments) {
            if ([segment respondsToSelector:@selector(text)] && segment.text.length) [text appendString:segment.text];
        }
        if (text.length) [pieces addObject:text];
    }
    return pieces.count ? [pieces componentsJoinedByString:@" "] : nil;
}

- (void)tick {
    if (self.stopping) return;
    CFTimeInterval now = CACurrentMediaTime();
    YTPlayerViewController *player = self.player;
    double mediaTime = [self mediaTime];
    if (now >= _nextCaptionRefresh) {
        [self refreshCaptions];
        _nextCaptionRefresh = now + 0.25;
    }
    NSString *text = nil;
    if (!player.isPlayingAd) {
        text = isfinite(mediaTime) ? [_timeline textAtTime:mediaTime] : [self visibleCaptionText];
    }
    UILabel *caption = self.content.caption;
    if (caption.text != text && ![caption.text isEqualToString:text]) {
        caption.text = text;
        caption.hidden = text.length == 0;
        [self.content.view setNeedsLayout];
        if (text.length && !_loggedCaption) {
            _loggedCaption = YES;
            PiPSubLog(@"First caption laid out");
        }
    }
    if (self.automatic && !self.requestedStart && !self.active) {
        AVPictureInPictureController *stock = self.stockController;
        if (!stock || stock.pictureInPictureActive || !_timeline.hasCues ||
            (UIApplication.sharedApplication.applicationState == UIApplicationStateActive &&
             (!PiPSubVisibleWindow(self.anchorView) || PiPSubLatestStockController != stock))) {
            [self finish];
            return;
        }
        if (now >= _nextStandbyFrame) {
            [self renderFrameAtTime:mediaTime];
            _nextStandbyFrame = now + 1.0 / 6.0;
        }
        if (!self.automaticArmed && _lastFrame && self.controller.pictureInPicturePossible) {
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
    [self renderFrameAtTime:mediaTime];
    if (!self.requestedStart && _lastFrame && self.controller.pictureInPicturePossible) {
        self.requestedStart = YES;
        _deadline = now + 4;
        [self.controller startPictureInPicture];
    } else if (!self.active && now > _deadline) {
        [self beginFallback:_lastFrame ? @"AVKit did not start the caption view" : @"No usable video frame"];
    } else if (self.active && ((!self.sourceView && !self.sourceLayer) ||
               (now - _lastFrameAt > 3 && fabs(mediaTime - _lastFrameMediaTime) > 2))) {
        PiPSubLog(@"Video frame capture stalled during playback");
        [self stop];
    }
}

- (void)finish {
    [self restoreAutomaticStart];
    NSArray<PiPSubStopCompletion> *completions = [self.stopCompletions copy];
    [self.stopCompletions removeAllObjects];
    [self.timer invalidate];
    self.timer = nil;
    self.controller.delegate = nil;
    if (PiPSubCurrentSession == self) PiPSubCurrentSession = nil;
    for (PiPSubStopCompletion completion in completions) completion();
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
    NSArray<PiPSubStartCompletion> *completions = [self.startCompletions copy];
    [self.startCompletions removeAllObjects];
    self.fallback = nil;
    if ([self.stockDelegate respondsToSelector:_cmd]) {
        [self.stockDelegate pictureInPictureControllerDidStartPictureInPicture:self.stockController];
    }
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
@end

static BOOL PiPSubIsEnabled(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    return [defaults boolForKey:PiPSubtitlesKey] && ![defaults boolForKey:@"CompatibilityModeKey"];
}

static BOOL PiPSubIsYouTubeOwner(id owner) {
    return [owner isKindOfClass:NSClassFromString(@"MLPIPControllerImpl")] ||
           [owner isKindOfClass:NSClassFromString(@"MLPIPController")];
}

static PiPSubSession *PiPSubMakeSession(AVPictureInPictureController *stock) {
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

    PiPSubSession *session = [PiPSubSession new];
    session.stockController = stock;
    session.stockDelegate = stock.delegate ?: owner;
    session.sourceView = view;
    session.sourceLayer = layer;
    session.anchorView = PiPSubVisibleWindow(view) ? view : player.viewIfLoaded;
    if (!PiPSubVisibleWindow(session.anchorView)) session.anchorView = caption.viewIfLoaded;
    session.player = player;
    session.captionController = caption;
    session.startCompletions = [NSMutableArray array];
    return session;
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

    PiPSubSession *session = PiPSubMakeSession(stock);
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
    if (stock == current.stockController) {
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

    PiPSubSession *session = PiPSubMakeSession(stock);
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
    PiPSubLog([NSString stringWithFormat:@"Stock YouTube PiP started (app state %ld)",
               (long)UIApplication.sharedApplication.applicationState]);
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
    if ([NSThread isMainThread] && PiPSubLastStockStart == controller) PiPSubLastStockStart = nil;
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
    if ([NSThread isMainThread] && PiPSubLastStockStart == controller) PiPSubLastStockStart = nil;
}
%end

%hook AVPictureInPictureController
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
    if ([NSThread isMainThread] && PiPSubCurrentSession.stockController == self &&
        PiPSubCurrentSession.active) return YES;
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
    PiPSubControllerOwners = [NSMapTable weakToWeakObjectsMapTable];
    [NSUserDefaults.standardUserDefaults registerDefaults:@{PiPSubtitlesKey: @YES}];
    PiPSubLog(@"=== launch === loaded (0.2.1, automatic captioned PiP)");
    %init;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSTimer *timer = [NSTimer timerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *timer) {
            PiPSubPrepareAutomaticSession();
        }];
        [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification
            object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) {
            __weak PiPSubSession *session = PiPSubCurrentSession;
            PiPSubLog([NSString stringWithFormat:@"App entered background (captioned PiP armed: %@, stock controller: %@)",
                session.automaticArmed ? @"yes" : @"no", PiPSubLatestStockController ? @"found" : @"missing"]);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 3), dispatch_get_main_queue(), ^{
                [session startAfterEnteringBackground];
            });
        }];
    });
}
