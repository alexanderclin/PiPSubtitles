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

// A nil result means the text would exceed this row budget at the requested width.
static NSArray *CaptionLines(NSAttributedString *text, CGFloat width, NSUInteger limit) {
    CTTypesetterRef typesetter = CTTypesetterCreateWithAttributedString((__bridge CFAttributedStringRef)text);
    NSMutableArray *lines = [NSMutableArray array];
    for (NSUInteger index = 0; index < text.length;) {
        if (lines.count == limit) {
            lines = nil;
            break;
        }
        CFIndex count = CTTypesetterSuggestLineBreak(typesetter, index, width);
        if (!count) count = CTTypesetterSuggestClusterBreak(typesetter, index, width);
        if (!count) count = [text.string rangeOfComposedCharacterSequenceAtIndex:index].length;
        CTLineRef line = CTTypesetterCreateLine(typesetter, CFRangeMake(index, count));
        [lines addObject:CFBridgingRelease(line)];
        index += count;
    }
    CFRelease(typesetter);
    return lines;
}

static NSArray *TwoLineWindow(NSArray<NSString *> *captions, NSDictionary *attributes,
                              CGFloat compactWidth, CGFloat wideWidth) {
    NSString *newest = captions.lastObject;
    NSAttributedString *text = [[NSAttributedString alloc] initWithString:newest attributes:attributes];
    NSArray *lines = CaptionLines(text, compactWidth, 2) ?: CaptionLines(text, wideWidth, 2);
    if (!lines) {
        // One dense cue owns this entire time interval. Reflow its full text into two
        // rows and let the painter scale them to fit, keeping the cue's original timing.
        NSString *flat = [[newest componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]
                          componentsJoinedByString:@" "];
        text = [[NSAttributedString alloc] initWithString:flat attributes:attributes];
        CTTypesetterRef typesetter = CTTypesetterCreateWithAttributedString((__bridge CFAttributedStringRef)text);
        CTLineRef full = CTTypesetterCreateLine(typesetter, CFRangeMake(0, text.length));
        CGFloat half = CTLineGetTypographicBounds(full, NULL, NULL, NULL) / 2;
        CFIndex split = CTTypesetterSuggestLineBreak(typesetter, 0, MAX(wideWidth, ceil(half)));
        if (split > 0 && split < (CFIndex)text.length) {
            CTLineRef first = CTTypesetterCreateLine(typesetter, CFRangeMake(0, split));
            CTLineRef second = CTTypesetterCreateLine(typesetter, CFRangeMake(split, text.length - split));
            lines = @[CFBridgingRelease(first), CFBridgingRelease(second)];
        } else {
            lines = @[(__bridge id)full];
        }
        CFRelease(full);
        CFRelease(typesetter);
        return lines;
    }
    if (lines.count == 1 && captions.count > 1) {
        // An overlapping cue can supply context only while the newest cue has a spare row.
        NSString *previous = captions[captions.count - 2];
        NSString *tail = [previous componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet].lastObject;
        NSAttributedString *older = [[NSAttributedString alloc] initWithString:tail attributes:attributes];
        NSArray *wrapped = CaptionLines(older, wideWidth, NSUIntegerMax);
        if (wrapped.lastObject) return @[wrapped.lastObject, lines.firstObject];
    }
    return lines;
}

@implementation PiPCaptionPainter {
    CVPixelBufferPoolRef _pool;
    void *_transferSession; // VTPixelTransferSession requires iOS 16.
    size_t _width;
    size_t _height;
    OSType _format;
    NSArray<NSString *> *_overlayCaptions;
    NSData *_overlay;
    size_t _overlayWidth;
    size_t _overlayHeight;
    size_t _stripHeight;
    size_t _stripTop;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _textScale = 1;
        _backgroundOpacity = PiPSubDefaultOpacityPercent / 100.0;
    }
    return self;
}

- (void)setTextScale:(CGFloat)scale {
    if (_textScale == scale) return;
    _textScale = scale;
    _overlay = nil;
}

- (void)setBackgroundOpacity:(CGFloat)opacity {
    if (_backgroundOpacity == opacity) return;
    _backgroundOpacity = opacity;
    _overlay = nil;
}

- (void)setAlignment:(PiPCaptionAlignment)alignment {
    if (_alignment == alignment) return;
    _alignment = alignment;
    _overlay = nil;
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

- (void)prepareOverlayForCaptions:(NSArray<NSString *> *)captions width:(size_t)width height:(size_t)height {
    if (!captions.count) {
        _overlay = nil;
        _overlayCaptions = nil;
        return;
    }
    if (_overlay && _overlayWidth == width && _overlayHeight == height && [_overlayCaptions isEqualToArray:captions]) return;
    _overlay = nil;
    _overlayCaptions = [captions copy];
    _overlayWidth = width;
    _overlayHeight = height;
    if (width < 32 || height < 16) return;

    // Measure at one reference size so optical sizing and rounded glyph advances do
    // not make the line wider relative to the video in smaller windows. At 1216x684
    // the Helix Sleep line should span 779 pixels, matching 820/1280 in YouTube.
    CGFloat fontSize = 41.4;
    CGFloat requestedScale = MIN(height / 684.0, width / 285.0) * _textScale;
    CGFloat layoutWidth = width / requestedScale;
    CTFontRef font = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, fontSize, NULL);
    if (!font) return;
    CGFloat lineHeight = ceil(CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font));
    CGFloat descent = ceil(CTFontGetDescent(font));
    NSDictionary *attributes = @{
        (__bridge NSString *)kCTFontAttributeName: (__bridge id)font,
        (__bridge NSString *)kCTForegroundColorFromContextAttributeName: @YES,
    };
    CFRelease(font);
    CGFloat padX = ceil(fontSize * 0.42);
    CGFloat padY = ceil(fontSize * 0.19);
    NSArray *lines = TwoLineWindow(captions, attributes, layoutWidth * 0.54 - 2 * padX, layoutWidth * 0.90 - 2 * padX);
    CGFloat lineWidths[2] = {0};
    CGFloat textWidth = 0;
    for (NSUInteger i = 0; i < lines.count; i++) {
        CTLineRef line = (__bridge CTLineRef)lines[i];
        CGFloat advance = CTLineGetTypographicBounds(line, NULL, NULL, NULL) - CTLineGetTrailingWhitespaceWidth(line);
        lineWidths[i] = ceil(advance);
        textWidth = MAX(textWidth, lineWidths[i]);
    }
    if (!textWidth) return;

    size_t bottomMargin = (size_t)(height * 0.065) & ~(size_t)1;
    size_t availableHeight = (height - bottomMargin) & ~(size_t)1;
    CGFloat boxHeight = lines.count * lineHeight + 2 * padY;
    CGFloat boxWidth = textWidth + 2 * padX;
    CGFloat scale = MIN(requestedScale, MIN(availableHeight / boxHeight, width * 0.90 / boxWidth));
    _stripHeight = MIN(availableHeight, ((size_t)ceil(boxHeight * scale) + 1) & ~(size_t)1);
    _stripTop = (height - bottomMargin - _stripHeight) & ~(size_t)1;
    NSMutableData *pixels = [NSMutableData dataWithLength:width * _stripHeight * 4];
    CGColorSpaceRef colors = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(pixels.mutableBytes, width, _stripHeight, 8, width * 4,
                                                  colors, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(colors);
    if (!context) return;
    CGContextScaleCTM(context, scale, scale);
    CGFloat center = width / (2 * scale);
    CGFloat lineOrigins[2];
    for (NSUInteger i = 0; i < lines.count; i++) {
        CGFloat alignmentWidth = _alignment == PiPCaptionAlignmentLeft ? textWidth : lineWidths[i];
        lineOrigins[i] = floor(center - alignmentWidth / 2);
    }
    if (_backgroundOpacity > 0) {
        CGMutablePathRef backing = CGPathCreateMutable();
        for (NSUInteger i = 0; i < lines.count; i++) {
            if (lineWidths[i] <= 0) continue;
            CGFloat rowBottom = padY + (lines.count - 1 - i) * lineHeight;
            // Overlap adjoining edges slightly and fill once to avoid a darker seam.
            CGFloat lowerPad = i == lines.count - 1 ? padY : 1;
            CGFloat upperPad = i == 0 ? padY : 1;
            CGRect box = CGRectMake(lineOrigins[i] - padX, rowBottom - lowerPad,
                                    lineWidths[i] + 2 * padX, lineHeight + lowerPad + upperPad);
            CGFloat radius = MAX(2, fontSize * 0.10);
            CGPathAddRoundedRect(backing, NULL, box, radius, radius);
        }
        CGContextSetRGBFillColor(context, 0, 0, 0, _backgroundOpacity);
        CGContextAddPath(context, backing);
        CGContextFillPath(context);
        CGPathRelease(backing);
    }
    CGContextSetRGBFillColor(context, 1, 1, 1, 1);
    CGContextSetTextMatrix(context, CGAffineTransformIdentity);
    for (NSUInteger i = 0; i < lines.count; i++) {
        CGFloat baseline = padY + descent + (lines.count - 1 - i) * lineHeight;
        CGContextSetTextPosition(context, lineOrigins[i], baseline);
        CTLineDraw((__bridge CTLineRef)lines[i], context);
    }
    CGContextRelease(context);
    _overlay = pixels;
}

- (CGImageRef)copyCaptionStrip:(NSArray<NSString *> *)captions videoWidth:(size_t)width height:(size_t)height
                     pixelRect:(CGRect *)rect {
    *rect = CGRectZero;
    [self prepareOverlayForCaptions:captions width:width height:height];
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

- (CVPixelBufferRef)copyFrame:(CVPixelBufferRef)frame captions:(NSArray<NSString *> *)captions {
    OSType input = CVPixelBufferGetPixelFormatType(frame);
    BOOL direct = input == kCVPixelFormatType_32BGRA || input == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                  input == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
    if (direct && !captions.count) return CVPixelBufferRetain(frame);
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

    [self prepareOverlayForCaptions:captions width:_width height:_height];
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
