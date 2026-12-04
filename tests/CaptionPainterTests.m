#import "PiPCaptionPainter.h"
#include <math.h>
#include <stdlib.h>

static void Require(BOOL condition, NSString *message) {
    if (condition) return;
    NSLog(@"%@", message);
    exit(1);
}

static NSData *StripPixels(PiPCaptionPainter *painter, NSArray<NSString *> *captions, size_t width, size_t height) {
    CGRect rect;
    CGImageRef strip = [painter copyCaptionStrip:captions videoWidth:width height:height pixelRect:&rect];
    Require(strip && CGRectContainsRect(CGRectMake(0, 0, width, height), rect), @"Caption must fit inside the picture");
    NSData *pixels = CFBridgingRelease(CGDataProviderCopyData(CGImageGetDataProvider(strip)));
    CGImageRelease(strip);
    return pixels;
}

static size_t InkWidth(NSData *rgba, size_t width, size_t rows) {
    const uint8_t *pixels = rgba.bytes;
    size_t left = width, right = 0;
    for (size_t y = 0; y < rows; y++) {
        for (size_t x = 0; x < width; x++) {
            if (pixels[(y * width + x) * 4] < 205) continue;
            left = MIN(left, x);
            right = MAX(right, x);
        }
    }
    return left <= right ? right - left + 1 : 0;
}

static NSRange BackingBoundsAtRow(NSData *rgba, size_t width, size_t row) {
    const uint8_t *pixels = rgba.bytes;
    size_t left = width, right = 0;
    for (size_t x = 0; x < width; x++) {
        if (!pixels[(row * width + x) * 4 + 3]) continue;
        left = MIN(left, x);
        right = MAX(right, x);
    }
    return NSMakeRange(left, left <= right ? right - left + 1 : 0);
}

static void TestCaptionAlignment(PiPCaptionPainter *painter) {
    const size_t width = 640, height = 360;
    NSArray *caption = @[@">> Buddy,\nbuddy, the system is [ __ ] Do you know"];
    NSData *centered = StripPixels(painter, caption, width, height);
    size_t rows = centered.length / (width * 4);
    NSRange centeredTop = BackingBoundsAtRow(centered, width, rows / 4);
    NSRange centeredBottom = BackingBoundsAtRow(centered, width, rows * 3 / 4);
    Require(centeredTop.length > 0 && centeredTop.location > centeredBottom.location + 10,
        @"Center alignment must place the shorter line closer to the center");

    painter.alignment = PiPCaptionAlignmentLeft;
    NSData *leftAligned = StripPixels(painter, caption, width, height);
    NSRange leftTop = BackingBoundsAtRow(leftAligned, width, rows / 4);
    NSRange leftBottom = BackingBoundsAtRow(leftAligned, width, rows * 3 / 4);
    Require(leftTop.location == leftBottom.location && NSEqualRanges(centeredBottom, leftBottom),
        @"Left alignment must share a left edge and keep the block centered");
    Require(abs((int)centeredTop.length - (int)leftTop.length) <= 1 && leftTop.length < leftBottom.length,
        @"Each background must still fit its own line");

    painter.alignment = PiPCaptionAlignmentCenter;
    Require([centered isEqual:StripPixels(painter, caption, width, height)],
        @"Switching back to Center must redraw an already visible caption");
}

static void TestCaptionBackground(PiPCaptionPainter *painter) {
    const size_t width = 640, height = 360;
    NSArray *caption = @[@"The longer first line\nShort"];
    NSData *normal = StripPixels(painter, caption, width, height);
    size_t rows = normal.length / (width * 4);
    size_t backingWidths[2] = {0};
    for (size_t row = 0; row < 2; row++) {
        NSRange bounds = BackingBoundsAtRow(normal, width, rows * (2 * row + 1) / 4);
        Require(bounds.length > 0 && abs((int)(2 * bounds.location + bounds.length - 1) - (int)width) <= 4,
            @"Each line's backing must be centered on its own text");
        backingWidths[row] = bounds.length;
    }
    Require(backingWidths[0] > backingWidths[1] * 2, @"The shorter line's backing must stop earlier");

    NSUInteger inkWidth = InkWidth(normal, width, rows);
    for (NSNumber *setting in @[@0, @0.25, @1]) {
        painter.backgroundOpacity = setting.doubleValue;
        NSData *image = StripPixels(painter, caption, width, height);
        Require(image.length == normal.length && InkWidth(image, width, rows) == inkWidth,
            @"Changing opacity must keep the text at the same size");
        const uint8_t *rgba = image.bytes;
        unsigned backingAlpha = 0;
        for (size_t i = 0; i < image.length; i += 4) {
            unsigned alpha = rgba[i + 3];
            if (rgba[i] == 0) backingAlpha = MAX(backingAlpha, alpha);
            if (setting.doubleValue == 0) {
                Require(rgba[i] == alpha, @"At zero opacity, every visible pixel must come from the white text");
            }
        }
        Require(abs((int)backingAlpha - (int)lround(setting.doubleValue * 255)) <= 1,
            @"The backing must reflect the chosen opacity without a darker overlap");
    }
    painter.backgroundOpacity = PiPSubDefaultOpacityPercent / 100.0;
    Require([normal isEqual:StripPixels(painter, caption, width, height)],
        @"Resetting opacity must redraw an already visible caption");
}

static void TestCaptionSize(PiPCaptionPainter *painter, NSString *helix) {
    for (NSArray<NSNumber *> *size in @[@[@1216, @684], @[@640, @360], @[@320, @180]]) {
        size_t w = size[0].unsignedIntegerValue, h = size[1].unsignedIntegerValue;
        NSData *pixels = StripPixels(painter, @[helix], w, h);
        size_t firstLineWidth = InkWidth(pixels, w, pixels.length / (8 * w));
        // In the inline reference this line covers 820 pixels of a 1280-pixel picture.
        double expected = w * 820.0 / 1280.0;
        NSLog(@"Helix first line in %zu x %zu: measured %zu, reference %.1f", w, h, firstLineWidth, expected);
        Require(fabs(firstLineWidth - expected) < expected * 0.035 + 2, @"Default should match inline text relative to the video");
    }

    NSArray *caption = @[@"Helix Sleep"];
    size_t width = 640, height = 360;
    NSData *standard = StripPixels(painter, caption, width, height);
    size_t reference = InkWidth(standard, width, standard.length / (4 * width));
    for (NSNumber *size in @[@0.75, @0.90, @1.15, @1.30]) {
        painter.textScale = size.doubleValue;
        NSData *scaled = StripPixels(painter, caption, width, height);
        size_t actual = InkWidth(scaled, width, scaled.length / (4 * width));
        Require(fabs(actual - reference * size.doubleValue) < 4,
            @"Changing size must redraw the same visible cue at the selected scale");
    }
    painter.textScale = 1;
    Require([standard isEqual:StripPixels(painter, caption, width, height)], @"Resetting to 100% must restore the same pixels");
}

int main(void) {
    @autoreleasepool {
        const size_t width = 640, height = 360;
        NSDictionary *attributes = @{(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}};
        CVPixelBufferRef source = NULL;
        Require(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
            (__bridge CFDictionaryRef)attributes, &source) == kCVReturnSuccess, @"Cannot allocate test image");
        Require(CVPixelBufferLockBaseAddress(source, 0) == kCVReturnSuccess, @"Cannot write test frame");
        uint8_t *pixels = CVPixelBufferGetBaseAddress(source);
        size_t stride = CVPixelBufferGetBytesPerRow(source);
        for (size_t y = 0; y < height; y++) {
            for (size_t x = 0; x < width; x++) {
                uint8_t *pixel = pixels + y * stride + x * 4;
                pixel[0] = pixel[1] = pixel[2] = 128;
                pixel[3] = 255;
            }
        }
        CVPixelBufferUnlockBaseAddress(source, 0);

        PiPCaptionPainter *painter = [PiPCaptionPainter new];
        CVPixelBufferRef painted = [painter copyFrame:source captions:@[@"longer words\nhi"]];
        Require(painted != NULL, @"The painter returned no frame");
        Require(CVPixelBufferLockBaseAddress(painted, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess,
            @"Cannot inspect the painted frame");
        const uint8_t *output = CVPixelBufferGetBaseAddress(painted);
        stride = CVPixelBufferGetBytesPerRow(painted);
        size_t left = width, right = 0, top = height, bottom = 0;
        for (size_t y = 0; y < height; y++) {
            for (size_t x = 0; x < width; x++) {
                uint8_t color = output[y * stride + x * 4];
                if (color != 128) {
                    left = MIN(left, x);
                    right = MAX(right, x);
                    top = MIN(top, y);
                    bottom = MAX(bottom, y);
                }
            }
        }
        Require(right > left && right - left < width / 3, @"The background should fit a short two-line caption");
        Require(abs((int)(left + right) - (int)width) <= 4, @"The caption block should be centered");
        Require(top > height * 3 / 4 && bottom < height - 10, @"The block should sit near the bottom of the picture");

        // Native PiP displays only this transparent strip over the original video.
        CGRect rect;
        CGImageRef strip = [painter copyCaptionStrip:@[@"longer words\nhi"] videoWidth:width height:height pixelRect:&rect];
        Require(strip && CGImageGetWidth(strip) == width && rect.size.height == CGImageGetHeight(strip),
            @"The native caption image must match its destination");
        CFDataRef stripData = CGDataProviderCopyData(CGImageGetDataProvider(strip));
        const uint8_t *rgba = CFDataGetBytePtr(stripData);
        size_t stripStride = CGImageGetBytesPerRow(strip);
        for (size_t y = 0; y < rect.size.height; y++) {
            for (size_t x = 0; x < width; x++) {
                const uint8_t *pixel = rgba + y * stripStride + 4 * x;
                int overGray = pixel[0] + (128 * (255 - pixel[3]) + 127) / 255;
                size_t videoY = (size_t)rect.origin.y + y;
                Require(abs(overGray - output[videoY * stride + x * 4]) <= 1,
                    @"The native overlay should reproduce the caption at the same position on the video");
            }
        }
        CFRelease(stripData);
        CGImageRelease(strip);
        CGImageRef resized = [painter copyCaptionStrip:@[@"longer words\nhi"] videoWidth:width / 2 height:height / 2 pixelRect:&rect];
        Require(resized && CGImageGetWidth(resized) == width / 2 && CGRectGetMaxY(rect) <= height / 2,
            @"Resizing PiP while a cue is visible must resize its overlay");
        CGImageRelease(resized);
        Require(![painter copyCaptionStrip:nil videoWidth:width height:height pixelRect:&rect] && CGRectIsEmpty(rect),
            @"Seeking into a caption gap must clear the overlay");
        CVPixelBufferUnlockBaseAddress(painted, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferRelease(painted);

        NSString *helix = @"is from Helix Sleep, sponsor of this video, and\nmaker of all the mattresses we have in the house.";
        TestCaptionSize(painter, helix);
        TestCaptionBackground(painter);
        TestCaptionAlignment(painter);
        NSString *simmer = @"This brand says on the bag they need to simmer\nfor half an hour — that seems long? Time";
        for (NSArray<NSNumber *> *size in @[@[@1216, @684], @[@640, @360], @[@320, @180], @[@320, @568]]) {
            size_t w = size[0].unsignedIntegerValue, h = size[1].unsignedIntegerValue;
            // Identical prefixes must produce different pixels when the formerly hidden suffix changes.
            NSData *original = StripPixels(painter, @[helix], w, h);
            Require(![original isEqual:StripPixels(painter, @[[helix stringByReplacingOccurrencesOfString:@"house."
                withString:@"hotel."]], w, h)], @"Final letters of house were clipped");
            original = StripPixels(painter, @[simmer], w, h);
            Require(![original isEqual:StripPixels(painter, @[[simmer stringByReplacingOccurrencesOfString:@"Time"
                withString:@"Done"]], w, h)], @"The second authored line was lost after wrapping the first");
            NSString *old = @">> The video with the where his mouth was\nlike being open, right? Ready to";
            NSString *current = @">> ready for him to, you know, to go crazy.\nWho knows it, bro?";
            NSData *twoRows = StripPixels(painter, @[@"Reference\nTwo rows"], w, h);
            NSData *speaker = StripPixels(painter, @[current], w, h);
            Require([StripPixels(painter, @[old, current], w, h) isEqual:speaker],
                @"An older speaker must roll out when the new speaker fills both rows");
            Require(speaker.length <= twoRows.length, @"The active speaker must fit two rendered rows");
            Require([StripPixels(painter, @[old, @"Now"], w, h) isEqual:
                StripPixels(painter, @[@"like being open, right? Ready to", @"Now"], w, h)],
                @"A spare row can show only the tail of the older speaker");
            Require([StripPixels(painter, @[@"Before", @"Now"], w, h) isEqual:
                StripPixels(painter, @[@"Before\nNow"], w, h)], @"Two short cues should share the window");

            NSString *dense = [simmer stringByAppendingString:@"\nOne more speaker"];
            NSData *fitted = StripPixels(painter, @[dense], w, h);
            Require(fitted.length <= twoRows.length, @"Even a dense individual cue must fit two rendered rows");
            Require(![fitted isEqual:StripPixels(painter, @[[dense stringByReplacingOccurrencesOfString:@"This"
                withString:@"That"]], w, h)], @"The beginning of a dense cue must remain visible");
            Require(![fitted isEqual:StripPixels(painter, @[[dense stringByReplacingOccurrencesOfString:@"speaker"
                withString:@"sentence"]], w, h)], @"The end of a dense cue must remain visible");
        }

        CVPixelBufferRef narrow = [painter copyFrame:source captions:
            @[@"Ground and with 32 HP left takes a few health packs"]];
        Require(narrow != NULL, @"The painter returned no wrapped frame");
        Require(CVPixelBufferLockBaseAddress(narrow, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess,
            @"Cannot inspect the wrapped frame");
        const uint8_t *wrapped = CVPixelBufferGetBaseAddress(narrow);
        size_t wrappedStride = CVPixelBufferGetBytesPerRow(narrow);
        size_t leftLimit = (size_t)(width * 0.22), rightLimit = (size_t)(width * 0.78);
        for (size_t y = (size_t)(height * 0.75); y < height; y++) {
            for (size_t x = 0; x < width; x++) {
                if (x >= leftLimit && x <= rightLimit) continue;
                Require(wrapped[y * wrappedStride + x * 4] == 128, @"Wrapped captions must stay near half the video width");
            }
        }
        CVPixelBufferUnlockBaseAddress(narrow, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferRelease(narrow);

        CVPixelBufferRef unpainted = [painter copyFrame:source captions:nil];
        Require(unpainted == source, @"Caption gaps should reuse the original video frame");
        CVPixelBufferRelease(unpainted);
        CVPixelBufferRelease(source);
    }
    return 0;
}
