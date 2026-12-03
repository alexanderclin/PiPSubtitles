#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface PiPCaptionCue : NSObject
@property (nonatomic, readonly) double start;
@property (nonatomic, readonly) double end;
@property (nonatomic, copy, readonly) NSString *text;
- (nullable instancetype)initWithStart:(double)start end:(double)end text:(NSString *)text;
@end

@interface PiPCaptionTimeline : NSObject
@property (nonatomic, readonly) BOOL hasCues;
- (instancetype)initWithCues:(NSArray<PiPCaptionCue *> *)cues;
- (nullable NSString *)textAtTime:(double)time;
- (nullable NSString *)textForVideoFrameAtTime:(double)time adjustment:(NSTimeInterval)adjustment;
@end

NS_ASSUME_NONNULL_END
