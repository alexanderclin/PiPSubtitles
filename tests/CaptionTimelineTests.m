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

        PiPCaptionTimeline *rolling = [[PiPCaptionTimeline alloc] initWithCues:@[
            Cue(10, 12.4, @"though"),
            Cue(10.26, 12.4, @"you"),
            Cue(10.64, 12.4, @"can't"),
            Cue(11.10, 12.4, @"have"),
            Cue(11.35, 12.4, @","),
            Cue(14, 15, @"A new line"),
        ]];
        Expect([rolling textAtTime:10.59], @"though you");
        Expect([rolling textAtTime:10.68], @"though you can't");
        Expect([rolling textAtTime:11.40], @"though you can't have,");
        Expect([rolling textAtTime:12.41], nil);
        Expect([rolling textForVideoFrameAtTime:10.50], @"though you");
        Expect([rolling textForVideoFrameAtTime:10.54], @"though you can't");
        Expect([rolling textForVideoFrameAtTime:13.8], nil);
        Expect([rolling textForVideoFrameAtTime:13.90], @"A new line");
        Expect([rolling textForVideoFrameAtTime:NAN], nil);
    }
    return 0;
}
