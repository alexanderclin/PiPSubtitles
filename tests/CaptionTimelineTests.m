#import "PiPCaptionTimeline.h"
#import "PiPCaptionClock.h"
#import "Header.h"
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

static void ExpectTime(double actual, double expected) {
    if (isfinite(actual) && fabs(actual - expected) < 0.001) return;
    NSLog(@"Expected media time %.3f, got %.3f", expected, actual);
    exit(1);
}

static void TestCaptionClock(void) {
    PiPCaptionClock *clock = [PiPCaptionClock new];
    // YouTube reports the same time for half a second while actual frames advance at 2x.
    for (int tick = 0; tick <= 40; tick++) {
        double now = tick * 0.05;
        double rendered = 10 + now * 2;
        double reported = 10 + tick / 10;
        ExpectTime([clock timeWithPlayer:reported renderer:rendered hostTime:now paused:NO], rendered);
    }
    ExpectTime([clock timeWithPlayer:24 renderer:14 hostTime:2.05 paused:NO], 24);
    ExpectTime([clock timeWithPlayer:24 renderer:24 hostTime:2.1 paused:NO], 24);
    ExpectTime([clock timeWithPlayer:24 renderer:24 hostTime:3 paused:YES], 24);
    ExpectTime([clock timeWithPlayer:24 renderer:4 hostTime:3.05 paused:NO], 4);
    ExpectTime([clock timeWithPlayer:4 renderer:4.05 hostTime:3.1 paused:NO], 4.05);

    clock = [PiPCaptionClock new];
    // An unrelated host-time epoch must never be interpreted as a caption timestamp.
    ExpectTime([clock timeWithPlayer:10 renderer:50000 hostTime:0 paused:NO], 10);
    ExpectTime([clock timeWithPlayer:10.25 renderer:50000.25 hostTime:0.25 paused:NO], 10.25);
    ExpectTime([clock timeWithPlayer:10.25 renderer:NAN hostTime:0.4 paused:NO], 10.4);
    ExpectTime([clock timeWithPlayer:10.25 renderer:NAN hostTime:5 paused:NO], 10.5);
    ExpectTime([clock timeWithPlayer:10.25 renderer:NAN hostTime:6 paused:YES], 10.25);
    ExpectTime([clock timeWithPlayer:0 renderer:NAN hostTime:6.1 paused:NO], 0);
    if (isfinite([clock timeWithPlayer:NAN renderer:50006 hostTime:6.2 paused:NO])) exit(1);

    clock = [PiPCaptionClock new];
    ExpectTime([clock timeWithPlayer:4 renderer:4 hostTime:0 paused:NO], 4);
    ExpectTime([clock timeWithPlayer:4.4 renderer:4 hostTime:0.4 paused:NO], 4.4);
}

int main(void) {
    @autoreleasepool {
        TestCaptionClock();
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
        PiPCaptionTimeline *overlap = [[PiPCaptionTimeline alloc] initWithCues:@[
            Cue(1, 4, @"First speaker"), Cue(1.2, 4, @"Second speaker"), Cue(1.4, 4, @"Third speaker")]];
        Expect([overlap textAtTime:2], @"First speaker\nSecond speaker\nThird speaker");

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
        NSString *suite = NSUUID.UUID.UUIDString;
        NSUserDefaults *prefs = [[NSUserDefaults alloc] initWithSuiteName:suite];
        PiPSubRegisterDefaults(prefs);
        if (![prefs boolForKey:PiPSubtitlesKey] || [prefs boolForKey:PiPSubLoggingKey] ||
            [prefs boolForKey:PiPSubCustomTimingKey] || PiPSubTimingAdjustment(prefs) != 0) return 1;
        NSTimeInterval adjustment = PiPSubTimingAdjustment(prefs);
        Expect([rolling textForVideoFrameAtTime:10.50 adjustment:adjustment], @"though you");
        Expect([rolling textForVideoFrameAtTime:10.64 adjustment:adjustment], @"though you can't");
        Expect([rolling textForVideoFrameAtTime:13.8 adjustment:adjustment], nil);
        Expect([rolling textForVideoFrameAtTime:13.90 adjustment:adjustment], nil);
        Expect([rolling textForVideoFrameAtTime:14.0 adjustment:adjustment], @"A new line");
        Expect([rolling textForVideoFrameAtTime:NAN adjustment:adjustment], nil);

        [prefs setInteger:250 forKey:PiPSubOffsetKey];
        if (PiPSubTimingAdjustment(prefs) != 0) return 1;
        [prefs setBool:YES forKey:PiPSubCustomTimingKey];
        Expect([rolling textForVideoFrameAtTime:13.8 adjustment:PiPSubTimingAdjustment(prefs)], @"A new line");
        [prefs setInteger:-250 forKey:PiPSubOffsetKey];
        Expect([rolling textForVideoFrameAtTime:14.0 adjustment:PiPSubTimingAdjustment(prefs)], nil);
        Expect([rolling textForVideoFrameAtTime:14.3 adjustment:PiPSubTimingAdjustment(prefs)], @"A new line");
        [prefs setBool:NO forKey:PiPSubCustomTimingKey];
        [prefs setBool:NO forKey:PiPSubtitlesKey];
        [prefs setBool:YES forKey:PiPSubLoggingKey];
        NSUserDefaults *reopened = [[NSUserDefaults alloc] initWithSuiteName:suite];
        PiPSubRegisterDefaults(reopened);
        if ([reopened boolForKey:PiPSubtitlesKey] || ![reopened boolForKey:PiPSubLoggingKey] ||
            PiPSubSavedOffsetMS(reopened) != -250 || PiPSubTimingAdjustment(reopened) != 0) return 1;
        Expect([rolling textForVideoFrameAtTime:14.0 adjustment:PiPSubTimingAdjustment(reopened)], @"A new line");
        [reopened setInteger:NSIntegerMax forKey:PiPSubOffsetKey];
        if (PiPSubSavedOffsetMS(reopened) != PiPSubMaximumOffsetMS) return 1;
        [reopened setInteger:NSIntegerMin forKey:PiPSubOffsetKey];
        if (PiPSubSavedOffsetMS(reopened) != -PiPSubMaximumOffsetMS) return 1;
        [reopened removePersistentDomainForName:suite];
    }
    return 0;
}
