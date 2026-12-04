#import <Foundation/Foundation.h>

// Resolves the native PiP renderer and YouTube's sampled media position to caption time.
@interface PiPCaptionClock : NSObject
@property (nonatomic, readonly) BOOL usingRenderer;
- (double)timeWithPlayer:(double)player renderer:(double)renderer hostTime:(double)now paused:(BOOL)paused;
@end
