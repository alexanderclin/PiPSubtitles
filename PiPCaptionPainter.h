#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface PiPCaptionPainter : NSObject
- (nullable CVPixelBufferRef)copyFrame:(CVPixelBufferRef)frame
                              caption:(nullable NSString *)caption CF_RETURNS_RETAINED;
@end

NS_ASSUME_NONNULL_END
