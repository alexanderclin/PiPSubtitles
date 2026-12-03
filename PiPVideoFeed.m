#import "PiPVideoFeed.h"
#import <VideoToolbox/VideoToolbox.h>
#include <math.h>

static const NSUInteger MaximumPackets = 96;
static const size_t MaximumPacketBytes = 12 * 1024 * 1024;
static const NSUInteger MaximumDecodedFrames = 24;
static const double DecodeLookahead = 0.30;
static const double DisplayLookahead = 0.045;
static const double MaximumFrameAge = 0.40;

static size_t PacketSize(CMSampleBufferRef sample) {
    CVPixelBufferRef pixels = CMSampleBufferGetImageBuffer(sample);
    return pixels ? CVPixelBufferGetDataSize(pixels) : CMSampleBufferGetTotalSampleSize(sample);
}

@interface PiPVideoFrame : NSObject
@property (nonatomic, readonly) CVPixelBufferRef image;
@property (nonatomic, readonly) double time;
- (instancetype)initWithImage:(CVPixelBufferRef)image time:(double)time;
@end

@implementation PiPVideoFrame
- (instancetype)initWithImage:(CVPixelBufferRef)image time:(double)time {
    self = [super init];
    if (self) {
        _image = CVPixelBufferRetain(image);
        _time = time;
    }
    return self;
}
- (void)dealloc {
    CVPixelBufferRelease(_image);
}
@end

static CMItemCount FirstSyncSample(CMSampleBufferRef sample) {
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, false);
    if (!attachments) return 0;
    CFIndex count = CFArrayGetCount(attachments);
    for (CFIndex i = 0; i < count; i++) {
        CFDictionaryRef values = CFArrayGetValueAtIndex(attachments, i);
        if (CFDictionaryGetValue(values, kCMSampleAttachmentKey_NotSync) != kCFBooleanTrue &&
            CFDictionaryGetValue(values, kCMSampleAttachmentKey_DependsOnOthers) != kCFBooleanTrue) {
            return i;
        }
    }
    return kCFNotFound;
}

@implementation PiPVideoFeed {
    // Shared between the player, main thread, and decoder. The lock never covers a decoder call.
    NSMutableArray *_packets;
    NSMutableArray<PiPVideoFrame *> *_frames;
    id _lastPacket;
    size_t _pendingBytes;
    NSUInteger _generation;
    NSUInteger _packetCount;
    NSUInteger _decodedFrameCount;
    OSStatus _lastDecodeError;
    double _requestedTime;
    double _seekOrigin;
    double _seekTarget;
    BOOL _seeking;
    BOOL _acceptedSeekPacket;
    BOOL _drainScheduled;
    dispatch_queue_t _queue;

    // Only used by the serial decode worker.
    VTDecompressionSessionRef _decoder;
    CMVideoFormatDescriptionRef _format;
    NSUInteger _decoderGeneration;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _packets = [NSMutableArray array];
        _frames = [NSMutableArray array];
        _requestedTime = NAN;
        _queue = dispatch_queue_create("com.alexanderclin.pipsubtitles.decode",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    }
    return self;
}

- (void)dealloc {
    [self releaseDecoder];
}

- (void)releaseDecoder {
    if (_decoder) {
        VTDecompressionSessionInvalidate(_decoder);
        CFRelease(_decoder);
        _decoder = NULL;
    }
    if (_format) {
        CFRelease(_format);
        _format = NULL;
    }
}

- (NSUInteger)packetCount {
    @synchronized (self) { return _packetCount; }
}

- (NSUInteger)decodedFrameCount {
    @synchronized (self) { return _decodedFrameCount; }
}

- (OSStatus)lastDecodeError {
    @synchronized (self) { return _lastDecodeError; }
}

- (void)clearBufferedVideo {
    ++_generation;
    [_packets removeAllObjects];
    [_frames removeAllObjects];
    _lastPacket = nil;
    _pendingBytes = 0;
    _lastDecodeError = noErr;
    _acceptedSeekPacket = NO;
}

- (void)sourceFlushed {
    @synchronized (self) {
        // The native layer and its renderer can both flush during the same seek.
        // Keep packets for the new position once they have begun arriving.
        if (!_seeking || !_acceptedSeekPacket) [self clearBufferedVideo];
    }
}

- (void)sourceChanged {
    @synchronized (self) { [self clearBufferedVideo]; }
}

- (void)beginSeekFrom:(double)origin to:(double)target {
    @synchronized (self) {
        [self clearBufferedVideo];
        _seeking = YES;
        _seekOrigin = origin;
        _seekTarget = target;
        _requestedTime = target;
    }
}

- (void)finishSeek {
    @synchronized (self) { _seeking = NO; }
}

- (void)reset {
    @synchronized (self) {
        _seeking = NO;
        [self clearBufferedVideo];
    }
}

- (void)receiveSampleBuffer:(CMSampleBufferRef)sample {
    if (!sample || !CMSampleBufferDataIsReady(sample) || CMSampleBufferGetNumSamples(sample) <= 0) return;
    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
    if (!format || CMFormatDescriptionGetMediaType(format) != kCMMediaType_Video) return;
    size_t bytes = PacketSize(sample);
    if (bytes > MaximumPacketBytes) return;
    @synchronized (self) {
        id packet = (__bridge id)sample;
        if (_lastPacket == packet) return; // The layer and renderer may both see this packet.
        _lastPacket = packet;
        ++_packetCount;
        if (_seeking) {
            double pts = CMTimeGetSeconds(CMSampleBufferGetOutputPresentationTimeStamp(sample));
            double jump = _seekTarget - _seekOrigin;
            // A seek can begin decoding at a keyframe several seconds before the target.
            // Reject packets near the old playback position that are still in flight.
            if (isfinite(pts) &&
                ((jump >= 5 && pts < MAX(_seekTarget - 8, _seekOrigin + 2)) ||
                 (jump <= -5 && pts > MIN(_seekTarget + 3, _seekOrigin - 2)))) return;
            _acceptedSeekPacket = YES;
        }
        BOOL skipped = NO;
        while (_packets.count >= MaximumPackets || _pendingBytes + bytes > MaximumPacketBytes) {
            _pendingBytes -= PacketSize((__bridge CMSampleBufferRef)_packets.firstObject);
            [_packets removeObjectAtIndex:0];
            skipped = YES;
        }
        if (skipped) ++_generation; // The remaining packets may depend on what was dropped.
        _pendingBytes += bytes;
        [_packets addObject:packet];
    }
}

- (void)receiveDecodedImage:(CVPixelBufferRef)image time:(CMTime)pts generation:(NSUInteger)generation {
    double time = CMTimeGetSeconds(pts);
    if (!image || !isfinite(time)) return;
    @synchronized (self) {
        if (generation != _generation || time < _requestedTime - MaximumFrameAge) return;
        NSUInteger index = _frames.count;
        while (index > 0 && _frames[index - 1].time > time) index--;
        if (index && _frames[index - 1].time == time) return;
        [_frames insertObject:[[PiPVideoFrame alloc] initWithImage:image time:time] atIndex:index];
        ++_decodedFrameCount;
        while (_frames.count > MaximumDecodedFrames) {
            if (_frames[1].time <= _requestedTime) [_frames removeObjectAtIndex:0];
            else [_frames removeLastObject];
        }
    }
}

- (OSStatus)decodeSample:(CMSampleBufferRef)sample generation:(NSUInteger)generation {
    CVPixelBufferRef image = CMSampleBufferGetImageBuffer(sample);
    if (image) {
        [self receiveDecodedImage:image time:CMSampleBufferGetOutputPresentationTimeStamp(sample) generation:generation];
        return noErr;
    }

    CMVideoFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
    if (_decoder && !CMFormatDescriptionEqual(_format, format)) [self releaseDecoder];
    CMSampleBufferRef trimmed = NULL;
    if (!_decoder) {
        CMItemCount first = FirstSyncSample(sample);
        if (first == kCFNotFound) return noErr;
        if (first > 0) {
            OSStatus status = CMSampleBufferCopySampleBufferForRange(kCFAllocatorDefault, sample,
                CFRangeMake(first, CMSampleBufferGetNumSamples(sample) - first), &trimmed);
            if (status != noErr) return status;
            sample = trimmed;
        }
        NSDictionary *pixels = @{
            (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
        };
        OSStatus status = VTDecompressionSessionCreate(kCFAllocatorDefault, format, NULL,
            (__bridge CFDictionaryRef)pixels, NULL, &_decoder);
        if (status != noErr) {
            if (trimmed) CFRelease(trimmed);
            return status;
        }
        _format = (CMVideoFormatDescriptionRef)CFRetain(format);
    }

    // Synchronous output on the worker keeps decode order and limits outstanding surfaces.
    __block OSStatus outputError = noErr;
    OSStatus status = VTDecompressionSessionDecodeFrameWithOutputHandler(_decoder, sample, 0, NULL,
        ^(OSStatus result, VTDecodeInfoFlags flags, CVImageBufferRef decoded, CMTime pts, CMTime duration) {
            (void)flags;
            (void)duration;
            if (result != noErr) outputError = result;
            else [self receiveDecodedImage:decoded time:pts generation:generation];
        });
    if (trimmed) CFRelease(trimmed);
    if (status == kVTInvalidSessionErr || status == kVTVideoDecoderMalfunctionErr) [self releaseDecoder];
    return status == noErr ? outputError : status;
}

- (void)drain {
    for (;;) {
        @autoreleasepool {
            id packet;
            NSUInteger generation;
            @synchronized (self) {
                packet = _packets.firstObject;
                generation = _generation;
                double time = packet ? CMTimeGetSeconds(CMSampleBufferGetOutputPresentationTimeStamp(
                    (__bridge CMSampleBufferRef)packet)) : NAN;
                if (!packet || time > _requestedTime + DecodeLookahead) {
                    _drainScheduled = NO;
                    return;
                }
                _pendingBytes -= PacketSize((__bridge CMSampleBufferRef)packet);
                [_packets removeObjectAtIndex:0];
            }
            if (_decoderGeneration != generation) {
                [self releaseDecoder];
                _decoderGeneration = generation;
            }
            OSStatus status = [self decodeSample:(__bridge CMSampleBufferRef)packet generation:generation];
            if (status != noErr) {
                @synchronized (self) {
                    if (generation == _generation) _lastDecodeError = status;
                }
            }
        }
    }
}

- (CVPixelBufferRef)copyFrameAtTime:(double)seconds presentationTime:(double *)presentationTime {
    if (!isfinite(seconds)) return NULL;
    @synchronized (self) {
        _requestedTime = seconds;
        if (_packets.count && !_drainScheduled) {
            _drainScheduled = YES;
            dispatch_async(_queue, ^{ [self drain]; });
        }
        while (_frames.count > 1 && _frames[1].time <= seconds + DisplayLookahead) [_frames removeObjectAtIndex:0];
        PiPVideoFrame *frame = _frames.firstObject;
        if (!frame || frame.time > seconds + DisplayLookahead || frame.time < seconds - MaximumFrameAge) return NULL;
        if (presentationTime) *presentationTime = frame.time;
        return CVPixelBufferRetain(frame.image);
    }
}
@end
