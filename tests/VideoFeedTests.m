#import "PiPVideoFeed.h"
#import <VideoToolbox/VideoToolbox.h>
#include <math.h>
#include <stdlib.h>

static void Require(BOOL condition, NSString *message) {
    if (condition) return;
    NSLog(@"%@", message);
    exit(1);
}

static void CollectPacket(void *context, void *frame, OSStatus status, VTEncodeInfoFlags info,
                          CMSampleBufferRef packet) {
    (void)frame;
    (void)info;
    if (status != noErr || !packet) return;
    NSMutableArray *packets = (__bridge NSMutableArray *)context;
    @synchronized (packets) { [packets addObject:(__bridge id)packet]; }
}

static NSArray *MakePackets(void) {
    NSMutableArray *packets = [NSMutableArray array];
    VTCompressionSessionRef encoder = NULL;
    OSStatus result = VTCompressionSessionCreate(kCFAllocatorDefault, 96, 64, kCMVideoCodecType_H264,
        NULL, NULL, NULL, CollectPacket, (__bridge void *)packets, &encoder);
    Require(result == noErr, [NSString stringWithFormat:@"Cannot create H.264 fixture encoder (%d)", (int)result]);
    VTSessionSetProperty(encoder, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    Require(VTCompressionSessionPrepareToEncodeFrames(encoder) == noErr, @"Cannot prepare encoder");
    NSDictionary *attributes = @{(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}};
    for (int i = 0; i < 4; i++) {
        CVPixelBufferRef image = NULL;
        Require(CVPixelBufferCreate(kCFAllocatorDefault, 96, 64, kCVPixelFormatType_32BGRA,
            (__bridge CFDictionaryRef)attributes, &image) == kCVReturnSuccess, @"Cannot allocate frame");
        Require(CVPixelBufferLockBaseAddress(image, 0) == kCVReturnSuccess, @"Cannot lock fixture");
        memset(CVPixelBufferGetBaseAddress(image), 35 + i * 55, CVPixelBufferGetDataSize(image));
        CVPixelBufferUnlockBaseAddress(image, 0);
        Require(VTCompressionSessionEncodeFrame(encoder, image, CMTimeMake(i, 10), CMTimeMake(1, 10),
            NULL, NULL, NULL) == noErr, @"Cannot encode frame");
        CVPixelBufferRelease(image);
    }
    Require(VTCompressionSessionCompleteFrames(encoder, kCMTimeInvalid) == noErr, @"Cannot finish fixture");
    VTCompressionSessionInvalidate(encoder);
    CFRelease(encoder);
    Require(packets.count == 4, @"Expected four H.264 packets");
    return packets;
}

static int WaitForPixel(PiPVideoFeed *feed, double seconds) {
    for (int i = 0; i < 200; i++) {
        double pts = NAN;
        CVPixelBufferRef frame = [feed copyFrameAtTime:seconds presentationTime:&pts];
        if (frame) {
            BOOL matching = fabs(pts - seconds) < 0.01;
            if (matching) {
                Require(CVPixelBufferGetWidth(frame) == 96, @"Decoded frame has the wrong size");
                Require(CVPixelBufferLockBaseAddress(frame, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess,
                    @"Cannot inspect decoded frame");
                const uint8_t *luma = CVPixelBufferGetBaseAddressOfPlane(frame, 0);
                Require(luma != NULL, @"Expected decoded NV12 pixels");
                int level = luma[0];
                CVPixelBufferUnlockBaseAddress(frame, kCVPixelBufferLock_ReadOnly);
                CVPixelBufferRelease(frame);
                return level;
            }
            CVPixelBufferRelease(frame);
        }
        [NSThread sleepForTimeInterval:0.01];
    }
    Require(NO, [NSString stringWithFormat:@"Missing frame at %.2f (packets %lu, frames %lu, error %d)", seconds,
        (unsigned long)feed.packetCount, (unsigned long)feed.decodedFrameCount, (int)feed.lastDecodeError]);
    return -1;
}

static void SendShiftedPackets(PiPVideoFeed *feed, NSArray *packets, CMTime offset) {
    for (id item in packets) {
        CMSampleBufferRef packet = (__bridge CMSampleBufferRef)item;
        CMSampleTimingInfo timing;
        Require(CMSampleBufferGetSampleTimingInfo(packet, 0, &timing) == noErr, @"Cannot read source timing");
        timing.presentationTimeStamp = CMTimeAdd(timing.presentationTimeStamp, offset);
        if (CMTIME_IS_NUMERIC(timing.decodeTimeStamp)) timing.decodeTimeStamp = CMTimeAdd(timing.decodeTimeStamp, offset);
        CMSampleBufferRef shifted = NULL;
        Require(CMSampleBufferCreateCopyWithNewTiming(kCFAllocatorDefault, packet, 1, &timing, &shifted) == noErr,
            @"Cannot create packets for the seek target");
        [feed receiveSampleBuffer:shifted];
        CFRelease(shifted);
    }
}

int main(void) {
    @autoreleasepool {
        NSArray *packets = MakePackets();
        PiPVideoFeed *feed = [PiPVideoFeed new];
        for (id packet in packets) [feed receiveSampleBuffer:(__bridge CMSampleBufferRef)packet];
        [feed receiveSampleBuffer:(__bridge CMSampleBufferRef)packets.lastObject];
        Require(feed.packetCount == 4, @"Duplicate enqueue should not decode twice");
        int first = WaitForPixel(feed, 0);
        int last = WaitForPixel(feed, 0.3);
        Require(last > first + 30, @"The playback clock should select different video pixels");
        CVPixelBufferRef stale = [feed copyFrameAtTime:1 presentationTime:NULL];
        Require(stale == NULL, @"A stale video frame should not be delivered as a new frame");
        [feed reset];
        Require([feed copyFrameAtTime:0 presentationTime:NULL] == NULL, @"Reset should discard old frames");
        for (id packet in packets) [feed receiveSampleBuffer:(__bridge CMSampleBufferRef)packet];
        Require(WaitForPixel(feed, 0) == first, @"The feed should decode again after a reset");

        [feed beginSeekFrom:0.3 to:10.3];
        for (id packet in packets) [feed receiveSampleBuffer:(__bridge CMSampleBufferRef)packet];
        SendShiftedPackets(feed, packets, CMTimeMake(10, 1));
        [feed sourceFlushed];
        Require(WaitForPixel(feed, 10.3) == last, @"Forward seek must keep the new keyframe through repeated flushes");
        [feed finishSeek];

        [feed beginSeekFrom:10.3 to:0.3];
        SendShiftedPackets(feed, packets, CMTimeMake(10, 1));
        [feed sourceChanged];
        for (id packet in packets) [feed receiveSampleBuffer:(__bridge CMSampleBufferRef)packet];
        [feed sourceFlushed];
        Require(WaitForPixel(feed, 0.3) == last, @"Backward seek must decode at the new position after renderer replacement");
        [feed finishSeek];
    }
    return 0;
}
