#import <CoreGraphics/CoreGraphics.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface PiPCaptionPainter : NSObject
@property (nonatomic) CGFloat textScale;
@property (nonatomic) CGFloat backgroundOpacity;
- (nullable CGImageRef)copyCaptionStrip:(nullable NSArray<NSString *> *)captions
                             videoWidth:(size_t)width height:(size_t)height
                              pixelRect:(CGRect *)rect CF_RETURNS_RETAINED;
- (nullable CVPixelBufferRef)copyFrame:(CVPixelBufferRef)frame
                              captions:(nullable NSArray<NSString *> *)captions CF_RETURNS_RETAINED;
@end

NS_ASSUME_NONNULL_END
