#import "PiPCaptionTimeline.h"
#include <math.h>
#include <stdlib.h>

static PiPCaptionCue *Cue(double start, double end, NSString *text) {
    return [[PiPCaptionCue alloc] initWithStart:start end:end text:text];
}

static void Expect(NSString *actual, NSString *expected) {
    if (actual == expected || [actual isEqualToString:expected]) return;
    NSLog(@"Expected %@, got %@", expected, actual);
    exit(1);
}

int main(void) {
    @autoreleasepool {
        if (Cue(3, 2, @"bad interval") || Cue(0, 1, @"  ") || Cue(NAN, 1, @"bad time")) return 1;
        PiPCaptionTimeline *timeline = [[PiPCaptionTimeline alloc] initWithCues:@[
            Cue(6, 9, @"Long caption"),
            Cue(2.65, 3, @"world"),
            Cue(7, 8, @"Overlapping line"),
            Cue(2, 2.5, @"Hello"),
            Cue(12, 13, @"After a seek"),
            Cue(14, 15.5, @"Line one\nLine two"),
        ]];

        Expect([timeline textAtTime:1.99], nil);
        Expect([timeline textAtTime:2], @"Hello");
        Expect([timeline textAtTime:2.6], @"Hello");
        Expect([timeline textAtTime:2.65], @"Hello world");
        Expect([timeline textAtTime:3], nil);
        Expect([timeline textAtTime:7.4], @"Long caption\nOverlapping line");
        Expect([timeline textAtTime:8], @"Long caption");
        Expect([timeline textAtTime:12.4], @"After a seek");
        Expect([timeline textAtTime:2.2], @"Hello");
        Expect([timeline textAtTime:15.1], @"Line one\nLine two");
        Expect([timeline textAtTime:NAN], nil);
    }
    return 0;
}
