#import "PiPCaptionPainter.h"
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <VideoToolbox/VideoToolbox.h>
#import <VideoToolbox/VTPixelTransferSession.h>
#include <math.h>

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
    size_t _overlayWidth;
    size_t _overlayHeight;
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

- (void)prepareOverlayForCaption:(NSString *)caption width:(size_t)width height:(size_t)height {
    if (!caption.length) {
        _overlay = nil;
        _overlayText = nil;
        return;
    }
    if (_overlay && _overlayWidth == width && _overlayHeight == height && [_overlayText isEqualToString:caption]) return;
    _overlay = nil;
    _overlayText = [caption copy];
    _overlayWidth = width;
    _overlayHeight = height;
    size_t bottomMargin = (size_t)(height * 0.065) & ~(size_t)1;
    _stripHeight = MIN(height - bottomMargin, (size_t)ceil(height * 0.18)) & ~(size_t)1;
    _stripTop = (height - bottomMargin - _stripHeight) & ~(size_t)1;
    if (width < 32 || _stripHeight < 8) return;

    CGFloat fontSize = MAX(9, MIN(height * 0.046, width * 0.11));
    CGFloat padX = ceil(fontSize * 0.42);
    CGFloat padY = ceil(fontSize * 0.19);
    CGFloat maxTextWidth = width * 0.54 - padX * 2;
    NSMutableData *pixels = [NSMutableData dataWithLength:width * _stripHeight * 4];
    CGColorSpaceRef colors = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(pixels.mutableBytes, width, _stripHeight, 8, width * 4,
                                                 colors, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorRef white = CGColorCreate(colors, (CGFloat[]){ 1, 1, 1, 1 });
    CGColorSpaceRelease(colors);
    CTFontRef font = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, fontSize, NULL);
    if (!context || !font || !white) {
        if (context) CGContextRelease(context);
        if (font) CFRelease(font);
        if (white) CGColorRelease(white);
        return;
    }
    NSDictionary *attributes = @{
        (__bridge NSString *)kCTFontAttributeName: (__bridge id)font,
        (__bridge NSString *)kCTForegroundColorAttributeName: (__bridge id)white,
    };
    NSAttributedString *text = [[NSAttributedString alloc] initWithString:caption attributes:attributes];
    CTTypesetterRef typesetter = CTTypesetterCreateWithAttributedString((__bridge CFAttributedStringRef)text);
    NSAttributedString *ellipsis = [[NSAttributedString alloc] initWithString:@"…" attributes:attributes];
    CTLineRef token = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)ellipsis);
    CTLineRef lines[2] = { NULL, NULL };
    NSUInteger lineCount = 0;
    CGFloat textWidth = 0;
    CGFloat lineHeight = ceil(CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font));
    NSUInteger maxLines = lineHeight * 2 + padY * 2 <= _stripHeight ? 2 : 1;
    for (CFIndex index = 0; index < (CFIndex)text.length && lineCount < maxLines; lineCount++) {
        CFIndex count = CTTypesetterSuggestLineBreak(typesetter, index, maxTextWidth);
        if (!count) count = MAX(1, CTTypesetterSuggestClusterBreak(typesetter, index, maxTextWidth));
        CTLineRef line = CTTypesetterCreateLine(typesetter, CFRangeMake(index, count));
        if (lineCount + 1 == maxLines && index + count < (CFIndex)text.length) {
            NSRange newline = [caption rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet
                options:0 range:NSMakeRange(index, text.length - index)];
            CFIndex available = newline.location == NSNotFound ? (CFIndex)text.length - index
                                                              : (CFIndex)newline.location - index;
            if (available > count) {
                CTLineRef remaining = CTTypesetterCreateLine(typesetter, CFRangeMake(index, available));
                CTLineRef truncated = CTLineCreateTruncatedLine(remaining, maxTextWidth, kCTLineTruncationEnd, token);
                CFRelease(remaining);
                if (truncated) {
                    CFRelease(line);
                    line = truncated;
                }
            }
        }
        lines[lineCount] = line;
        CGFloat width = CTLineGetTypographicBounds(line, NULL, NULL, NULL) - CTLineGetTrailingWhitespaceWidth(line);
        textWidth = MAX(textWidth, ceil(width));
        index += count;
    }
    if (lineCount && textWidth > 0) {
        CGFloat textX = floor((width - textWidth) / 2);
        CGRect box = CGRectMake(textX - padX, 0, textWidth + padX * 2, lineHeight * lineCount + padY * 2);
        CGFloat radius = MAX(2, fontSize * 0.10);
        CGPathRef background = CGPathCreateWithRoundedRect(box, radius, radius, NULL);
        CGContextSetRGBFillColor(context, 0, 0, 0, 0.61);
        CGContextAddPath(context, background);
        CGContextFillPath(context);
        CGPathRelease(background);
        CGContextSetTextMatrix(context, CGAffineTransformIdentity);
        for (NSUInteger i = 0; i < lineCount; i++) {
            CGFloat baseline = padY + ceil(CTFontGetDescent(font)) + (lineCount - 1 - i) * lineHeight;
            CGContextSetTextPosition(context, textX, baseline);
            CTLineDraw(lines[i], context);
        }
        _overlay = pixels;
    }
    for (NSUInteger i = 0; i < lineCount; i++) CFRelease(lines[i]);
    CFRelease(token);
    CFRelease(typesetter);
    CFRelease(font);
    CGColorRelease(white);
    CGContextRelease(context);
}

- (CGImageRef)copyCaptionStrip:(NSString *)caption videoWidth:(size_t)width height:(size_t)height
                     pixelRect:(CGRect *)rect {
    *rect = CGRectZero;
    [self prepareOverlayForCaption:caption width:width height:height];
    if (!_overlay) return NULL;
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)_overlay);
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGImageRef strip = CGImageCreate(width, _stripHeight, 8, 32, width * 4, space,
        (CGBitmapInfo)kCGImageAlphaPremultipliedLast, provider, NULL, true, kCGRenderingIntentDefault);
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(space);
    if (strip) *rect = CGRectMake(0, _stripTop, width, _stripHeight);
    return strip;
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

    [self prepareOverlayForCaption:caption width:_width height:_height];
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
