#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Receives the same video packets as YouTube and decodes against its media clock.
@interface PiPVideoFeed : NSObject
@property (nonatomic, readonly) NSUInteger packetCount;
@property (nonatomic, readonly) NSUInteger decodedFrameCount;
@property (nonatomic, readonly) OSStatus lastDecodeError;
- (void)receiveSampleBuffer:(CMSampleBufferRef)sample;
- (void)sourceFlushed;
- (void)sourceChanged;
- (void)beginSeekFrom:(double)origin to:(double)target;
- (void)finishSeek;
- (void)reset;
- (nullable CVPixelBufferRef)copyFrameAtTime:(double)seconds
                           presentationTime:(nullable double *)presentationTime CF_RETURNS_RETAINED;
@end

NS_ASSUME_NONNULL_END
