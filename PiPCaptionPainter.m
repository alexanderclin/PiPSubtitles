#import "PiPCaptionPainter.h"
#import <UIKit/UIKit.h>
#import <VideoToolbox/VideoToolbox.h>
#import <VideoToolbox/VTPixelTransferSession.h>

static void CopyRows(uint8_t *dest, size_t destStride, const uint8_t *source, size_t sourceStride,
                     size_t rows) {
    size_t rowBytes = MIN(destStride, sourceStride);
    for (size_t y = 0; y < rows; y++) {
        memcpy(dest + y * destStride, source + y * sourceStride, rowBytes);
    }
}

static unsigned Blend(unsigned original, unsigned premultiplied, unsigned alpha) {
    return (premultiplied + original * (255 - alpha) + 127) / 255;
}

@implementation PiPCaptionPainter {
    CVPixelBufferPoolRef _pool;
    void *_transferSession; // VTPixelTransferSession requires iOS 16.
    size_t _width;
    size_t _height;
    OSType _format;
    NSString *_overlayText;
    NSData *_overlay;
    size_t _stripHeight;
    size_t _stripTop;
}

- (void)dealloc {
    if (_pool) CVPixelBufferPoolRelease(_pool);
    if (_transferSession) CFRelease(_transferSession);
}

- (BOOL)preparePoolWithWidth:(size_t)width height:(size_t)height format:(OSType)format {
    if (_pool && _width == width && _height == height && _format == format) return YES;
    if (_pool) CVPixelBufferPoolRelease(_pool);
    _pool = NULL;
    _width = width;
    _height = height;
    _format = format;
    _overlay = nil;
    NSDictionary *attributes = @{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(format),
        (__bridge NSString *)kCVPixelBufferWidthKey: @(width),
        (__bridge NSString *)kCVPixelBufferHeightKey: @(height),
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    return CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attributes,
                                   &_pool) == kCVReturnSuccess;
}

- (void)prepareOverlayForCaption:(NSString *)caption {
    if (!caption.length) {
        _overlay = nil;
        _overlayText = nil;
        return;
    }
    if (_overlay && [_overlayText isEqualToString:caption]) return;
    _overlayText = [caption copy];
    size_t bottomMargin = (size_t)(_height * 0.09) & ~(size_t)1;
    _stripHeight = MIN(_height - bottomMargin, (size_t)ceil(_height * 0.16)) & ~(size_t)1;
    _stripTop = (_height - bottomMargin - _stripHeight) & ~(size_t)1;
    if (_width < 32 || _stripHeight < 8) return;

    CGFloat fontSize = MAX(10, _height * 0.047);
    UIFont *font = [UIFont systemFontOfSize:fontSize weight:UIFontWeightSemibold];
    CGFloat padX = MAX(4, fontSize * 0.3);
    CGFloat padY = MAX(1, fontSize * 0.12);
    CGFloat maxTextWidth = _width * 0.86 - padX * 2;
    CGFloat maxTextHeight = MIN(ceil(font.lineHeight * 2), _stripHeight - padY * 2);
    NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
    style.alignment = NSTextAlignmentCenter;
    style.lineBreakMode = NSLineBreakByWordWrapping;
    NSAttributedString *text = [[NSAttributedString alloc] initWithString:caption attributes:@{
        NSFontAttributeName: font, NSForegroundColorAttributeName: UIColor.whiteColor,
        NSParagraphStyleAttributeName: style,
    }];
    NSStringDrawingOptions options = NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading;
    CGRect measured = [text boundingRectWithSize:CGSizeMake(maxTextWidth, CGFLOAT_MAX)
                                        options:options context:nil];
    CGFloat textHeight = MIN(ceil(CGRectGetHeight(measured)), maxTextHeight);
    CGFloat textWidth = textHeight > ceil(font.lineHeight) ? maxTextWidth
                      : MIN(maxTextWidth, ceil(CGRectGetWidth(measured)) + 2);
    CGRect textRect = CGRectMake(floor((_width - textWidth) / 2), _stripHeight - padY - textHeight,
                                 textWidth, textHeight);

    NSMutableData *pixels = [NSMutableData dataWithLength:_width * _stripHeight * 4];
    CGColorSpaceRef colors = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(pixels.mutableBytes, _width, _stripHeight, 8, _width * 4,
                                                 colors, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(colors);
    if (!context) return;
    CGContextTranslateCTM(context, 0, _stripHeight);
    CGContextScaleCTM(context, 1, -1);
    UIGraphicsPushContext(context);
    [[UIColor colorWithWhite:0 alpha:0.78] setFill];
    CGRect background = CGRectInset(textRect, -padX, -padY);
    [[UIBezierPath bezierPathWithRoundedRect:background cornerRadius:MAX(2, fontSize * 0.14)] fill];
    [text drawWithRect:textRect options:options | NSStringDrawingTruncatesLastVisibleLine context:nil];
    UIGraphicsPopContext();
    CGContextRelease(context);
    _overlay = pixels;
}

- (void)paintBGRA:(CVPixelBufferRef)frame overlay:(const uint8_t *)overlay {
    size_t stride = CVPixelBufferGetBytesPerRow(frame);
    uint8_t *dest = (uint8_t *)CVPixelBufferGetBaseAddress(frame) + _stripTop * stride;
    for (size_t y = 0; y < _stripHeight; y++) {
        for (size_t x = 0; x < _width; x++) {
            const uint8_t *color = overlay + (y * _width + x) * 4;
            unsigned alpha = color[3];
            if (!alpha) continue;
            uint8_t *pixel = dest + y * stride + x * 4;
            pixel[0] = Blend(pixel[0], color[2] * 255, alpha);
            pixel[1] = Blend(pixel[1], color[1] * 255, alpha);
            pixel[2] = Blend(pixel[2], color[0] * 255, alpha);
            pixel[3] = 255;
        }
    }
}

- (void)paintNV12:(CVPixelBufferRef)frame overlay:(const uint8_t *)overlay {
    BOOL fullRange = _format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
    unsigned black = fullRange ? 0 : 16;
    unsigned scale = fullRange ? 255 : 219;
    size_t lumaStride = CVPixelBufferGetBytesPerRowOfPlane(frame, 0);
    uint8_t *luma = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(frame, 0) + _stripTop * lumaStride;
    for (size_t y = 0; y < _stripHeight; y++) {
        for (size_t x = 0; x < _width; x++) {
            const uint8_t *color = overlay + (y * _width + x) * 4;
            unsigned alpha = color[3];
            if (!alpha) continue;
            uint8_t *pixel = luma + y * lumaStride + x;
            *pixel = Blend(*pixel, black * alpha + scale * color[0], alpha);
        }
    }

    size_t chromaStride = CVPixelBufferGetBytesPerRowOfPlane(frame, 1);
    uint8_t *chroma = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(frame, 1) + (_stripTop / 2) * chromaStride;
    for (size_t y = 0; y + 1 < _stripHeight; y += 2) {
        for (size_t x = 0; x + 1 < _width; x += 2) {
            const uint8_t *top = overlay + (y * _width + x) * 4;
            const uint8_t *bottom = top + _width * 4;
            unsigned alpha = (top[3] + top[7] + bottom[3] + bottom[7] + 2) / 4;
            if (!alpha) continue;
            uint8_t *pair = chroma + (y / 2) * chromaStride + x;
            pair[0] = Blend(pair[0], 128 * alpha, alpha);
            pair[1] = Blend(pair[1], 128 * alpha, alpha);
        }
    }
}

- (CVPixelBufferRef)copyFrame:(CVPixelBufferRef)frame caption:(NSString *)caption {
    OSType input = CVPixelBufferGetPixelFormatType(frame);
    BOOL direct = input == kCVPixelFormatType_32BGRA || input == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                  input == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
    if (direct && !caption.length) return CVPixelBufferRetain(frame);
    OSType format = direct ? input : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    if (![self preparePoolWithWidth:CVPixelBufferGetWidth(frame) height:CVPixelBufferGetHeight(frame) format:format]) {
        return NULL;
    }
    CVPixelBufferRef output = NULL;
    NSDictionary *limit = @{(__bridge NSString *)kCVPixelBufferPoolAllocationThresholdKey: @6};
    if (CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, _pool,
            (__bridge CFDictionaryRef)limit, &output) != kCVReturnSuccess) return NULL;

    if (!direct) {
        BOOL converted = NO;
        if (@available(iOS 16.0, *)) {
            if (!_transferSession) {
                VTPixelTransferSessionRef session = NULL;
                if (VTPixelTransferSessionCreate(kCFAllocatorDefault, &session) == noErr) _transferSession = session;
            }
            if (_transferSession) {
                converted = VTPixelTransferSessionTransferImage((VTPixelTransferSessionRef)_transferSession,
                                                                frame, output) == noErr;
            }
        }
        if (!converted) {
            CVPixelBufferRelease(output);
            return NULL;
        }
    }

    [self prepareOverlayForCaption:caption];
    if (CVPixelBufferLockBaseAddress(output, 0) != kCVReturnSuccess) {
        CVPixelBufferRelease(output);
        return NULL;
    }
    if (direct) {
        if (CVPixelBufferLockBaseAddress(frame, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
            CVPixelBufferUnlockBaseAddress(output, 0);
            CVPixelBufferRelease(output);
            return NULL;
        }
        if (format == kCVPixelFormatType_32BGRA) {
            CopyRows(CVPixelBufferGetBaseAddress(output), CVPixelBufferGetBytesPerRow(output),
                     CVPixelBufferGetBaseAddress(frame), CVPixelBufferGetBytesPerRow(frame), _height);
        } else {
            for (size_t p = 0; p < 2; p++) {
                CopyRows(CVPixelBufferGetBaseAddressOfPlane(output, p), CVPixelBufferGetBytesPerRowOfPlane(output, p),
                         CVPixelBufferGetBaseAddressOfPlane(frame, p), CVPixelBufferGetBytesPerRowOfPlane(frame, p),
                         CVPixelBufferGetHeightOfPlane(frame, p));
            }
        }
        CVPixelBufferUnlockBaseAddress(frame, kCVPixelBufferLock_ReadOnly);
        CVBufferPropagateAttachments(frame, output);
    }
    if (_overlay && format == kCVPixelFormatType_32BGRA) [self paintBGRA:output overlay:_overlay.bytes];
    else if (_overlay) [self paintNV12:output overlay:_overlay.bytes];
    CVPixelBufferUnlockBaseAddress(output, 0);
    return output;
}
@end
