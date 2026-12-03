#import "PiPCaptionPainter.h"
#include <stdlib.h>

static void Require(BOOL condition, NSString *message) {
    if (condition) return;
    NSLog(@"%@", message);
    exit(1);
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
        CVPixelBufferRef painted = [painter copyFrame:source caption:@"longer words\nhi"];
        Require(painted != NULL, @"The painter returned no frame");
        Require(CVPixelBufferLockBaseAddress(painted, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess,
            @"Cannot inspect the painted frame");
        const uint8_t *output = CVPixelBufferGetBaseAddress(painted);
        stride = CVPixelBufferGetBytesPerRow(painted);
        size_t left = width, right = 0, top = height, bottom = 0;
        size_t firstLineX = width, secondLineX = width, firstLineY = height;
        for (size_t y = 0; y < height; y++) {
            for (size_t x = 0; x < width; x++) {
                uint8_t color = output[y * stride + x * 4];
                if (color != 128) {
                    left = MIN(left, x);
                    right = MAX(right, x);
                    top = MIN(top, y);
                    bottom = MAX(bottom, y);
                }
                if (color > 190) {
                    firstLineY = MIN(firstLineY, y);
                    if (y < firstLineY + 17) firstLineX = MIN(firstLineX, x);
                    else secondLineX = MIN(secondLineX, x);
                }
            }
        }
        Require(right > left && right - left < width / 3, @"The background should fit a short two-line caption");
        Require(abs((int)(left + right) - (int)width) <= 4, @"The caption block should be centered");
        Require(top > height * 3 / 4 && bottom < height - 10, @"The block should sit near the bottom of the picture");
        Require(firstLineX < width && secondLineX < width && abs((int)firstLineX - (int)secondLineX) < 7,
            @"The text lines should share a left edge");
        CVPixelBufferUnlockBaseAddress(painted, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferRelease(painted);

        CVPixelBufferRef narrow = [painter copyFrame:source caption:
            @"Ground and with 32 HP left takes a few health packs while heading back to spawn"];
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

        CVPixelBufferRef unpainted = [painter copyFrame:source caption:nil];
        Require(unpainted == source, @"Caption gaps should reuse the original video frame");
        CVPixelBufferRelease(unpainted);
        CVPixelBufferRelease(source);
    }
    return 0;
}
