#import <CoreGraphics/CoreGraphics.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface PiPCaptionPainter : NSObject
- (nullable CGImageRef)copyCaptionStrip:(nullable NSString *)caption
                             videoWidth:(size_t)width height:(size_t)height
                              pixelRect:(CGRect *)rect CF_RETURNS_RETAINED;
- (nullable CVPixelBufferRef)copyFrame:(CVPixelBufferRef)frame
                              caption:(nullable NSString *)caption CF_RETURNS_RETAINED;
@end

NS_ASSUME_NONNULL_END
