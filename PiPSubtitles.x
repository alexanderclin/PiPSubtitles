#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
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
#import <YouTubeHeader/YTPlayerViewController.h>
#import "Header.h"
#import "PiPCaptionTimeline.h"
#include <math.h>

@interface HAMSBDLSampleBufferRenderingView (PiPSubtitles)
- (CVPixelBufferRef)copyDisplayedPixelBuffer CF_RETURNS_RETAINED;
@end

@interface AVPictureInPictureController (PiPSubtitles)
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

@interface PiPSubSession : NSObject <AVPictureInPictureControllerDelegate>
@property (nonatomic, weak) AVPictureInPictureController *stockController;
@property (nonatomic, weak) id<AVPictureInPictureControllerDelegate> stockDelegate;
@property (nonatomic, weak) HAMSBDLSampleBufferRenderingView *sourceView;
@property (nonatomic, weak) YTPlayerViewController *player;
@property (nonatomic, strong) PiPSubContentController *content;
@property (nonatomic, strong) AVPictureInPictureController *controller;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, copy) PiPSubFallback fallback;
@property (nonatomic, strong) NSMutableArray<PiPSubStartCompletion> *startCompletions;
@property (nonatomic, strong) NSMutableArray<PiPSubStopCompletion> *stopCompletions;
@property (nonatomic, assign) BOOL requestedStart;
@property (nonatomic, assign) BOOL active;
@property (nonatomic, assign) BOOL stopping;
- (BOOL)prepare;
- (void)tick;
- (void)stop;
- (void)beginFallback:(NSString *)reason;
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
}

- (void)dealloc {
    if (_lastFrame) CVPixelBufferRelease(_lastFrame);
    if (_transferPool) CVPixelBufferPoolRelease(_transferPool);
    if (_transferSession) CFRelease(_transferSession);
}

- (void)refreshCaptions {
    YTFormat3CaptionViewController *vc = [PiPSubCaptionControllers objectForKey:self.player];
    id overlay = [self.player respondsToSelector:@selector(activeVideoPlayerOverlay)]
        ? [self.player activeVideoPlayerOverlay] : nil;
    id currentVC = PiPSubValue(overlay, @"_captionOverlayViewController");
    if ([currentVC isKindOfClass:NSClassFromString(@"YTFormat3CaptionViewController")]) vc = currentVC;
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

- (BOOL)renderFrameAtTime:(double)mediaTime {
    CVPixelBufferRef frame = [self.sourceView copyDisplayedPixelBuffer];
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

- (BOOL)prepare {
    if (![AVPictureInPictureController isPictureInPictureSupported] ||
        ![self.sourceView respondsToSelector:@selector(copyDisplayedPixelBuffer)] ||
        ![self.player respondsToSelector:@selector(currentVideoMediaTime)]) return NO;
    [self refreshCaptions];
    if (!_timeline.hasCues) return NO;

    self.content = [PiPSubContentController new];
    [self.content loadViewIfNeeded];
    AVPictureInPictureControllerContentSource *source = [[AVPictureInPictureControllerContentSource alloc]
        initWithActiveVideoCallSourceView:self.sourceView contentViewController:self.content];
    self.controller = [[AVPictureInPictureController alloc] initWithContentSource:source];
    if (!self.controller) return NO;
    self.controller.delegate = self;
    self.controller.canStartPictureInPictureAutomaticallyFromInline = NO;
    self.stopCompletions = [NSMutableArray array];
    _deadline = CACurrentMediaTime() + 1.5;
    __weak PiPSubSession *weakSelf = self;
    self.timer = [NSTimer timerWithTimeInterval:1.0 / 30.0 repeats:YES block:^(NSTimer *timer) {
        [weakSelf tick];
    }];
    [[NSRunLoop mainRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];
    return YES;
}

- (void)tick {
    if (self.stopping) return;
    CFTimeInterval now = CACurrentMediaTime();
    YTPlayerViewController *player = self.player;
    double mediaTime = player ? [player currentVideoMediaTime] : NAN;
    if (now >= _nextCaptionRefresh) {
        [self refreshCaptions];
        _nextCaptionRefresh = now + 0.25;
    }
    NSString *text = player.isPlayingAd ? nil : [_timeline textAtTime:mediaTime];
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
    [self renderFrameAtTime:mediaTime];
    if (!self.requestedStart && _lastFrame && self.controller.pictureInPicturePossible) {
        self.requestedStart = YES;
        _deadline = now + 4;
        [self.controller startPictureInPicture];
    } else if (!self.active && now > _deadline) {
        [self beginFallback:_lastFrame ? @"AVKit did not start the caption view" : @"No usable video frame"];
    } else if (self.active && (!player || !self.sourceView ||
               (now - _lastFrameAt > 3 && fabs(mediaTime - _lastFrameMediaTime) > 2))) {
        PiPSubLog(@"Video frame capture stalled during playback");
        [self stop];
    }
}

- (void)finish {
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

- (void)pictureInPictureController:(AVPictureInPictureController *)controller
    failedToStartPictureInPictureWithError:(NSError *)error {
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
        return YES;
    }
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (current || stock.pictureInPictureActive || ![defaults boolForKey:PiPSubtitlesKey] ||
        [defaults boolForKey:@"CompatibilityModeKey"] ||
        UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return NO;

    id delegate = stock.delegate;
    if (![delegate isKindOfClass:NSClassFromString(@"MLPIPControllerImpl")] &&
        ![delegate isKindOfClass:NSClassFromString(@"MLPIPController")]) return NO;
    HAMSBDLSampleBufferRenderingView *view = PiPSubValue(delegate, @"HAMPlayerView");
    if (![view isKindOfClass:UIView.class] || !view.window) return NO;
    YTPlayerViewController *player = PiPSubPlayerForResponder(view) ?: [PiPSubPlayersByWindow objectForKey:view.window];
    if (!player) return NO;

    PiPSubSession *session = [PiPSubSession new];
    session.stockController = stock;
    session.stockDelegate = delegate;
    session.sourceView = view;
    session.player = player;
    session.fallback = fallback;
    session.startCompletions = [NSMutableArray array];
    if (completion) [session.startCompletions addObject:completion];
    if (![session prepare]) return NO;
    PiPSubCurrentSession = session;
    PiPSubLog(@"Starting captioned PiP with a separate AVKit view");
    return YES;
}

%hook YTFormat3CaptionViewController
- (void)viewDidLayoutSubviews {
    %orig;
    YTPlayerViewController *player = PiPSubPlayerForResponder(self.parentViewController);
    UIWindow *window = self.view.window;
    if (player && window) {
        [PiPSubCaptionControllers setObject:self forKey:player];
        [PiPSubPlayersByWindow setObject:player forKey:window];
    }
}
%end

%hook AVPictureInPictureController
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
    [NSUserDefaults.standardUserDefaults registerDefaults:@{PiPSubtitlesKey: @YES}];
    PiPSubLog(@"=== launch === loaded (captioned PiP view)");
    %init;
}
