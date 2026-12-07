#import "PiPCaptionSelection.h"
#import "PiPCaptionTimeline.h"
#import "PiPCaptionClock.h"
#import "Header.h"
#include <math.h>
#include <stdlib.h>

static PiPCaptionCue *Cue(double start, double end, NSString *text) {
    return [[PiPCaptionCue alloc] initWithStart:start end:end text:text];
}

static void Expect(NSArray<NSString *> *actual, NSArray<NSString *> *expected) {
    if (actual == expected || [actual isEqualToArray:expected]) return;
    NSLog(@"Expected %@, got %@", expected, actual);
    exit(1);
}

static void ExpectTime(double actual, double expected) {
    if (isfinite(actual) && fabs(actual - expected) < 0.001) return;
    NSLog(@"Expected media time %.3f, got %.3f", expected, actual);
    exit(1);
}

static void TestCaptionSelection(void) {
    PiPCaptionSelection selection = PiPCaptionSelectionAfterUpdate(PiPCaptionSelectionUnknown,
        PiPCaptionSelectionOn, NO, YES);
    if (selection != PiPCaptionSelectionOn) exit(1);

    // Turning CC off in YouTube wins even while the cue data is still cached.
    selection = PiPCaptionSelectionAfterUpdate(selection, PiPCaptionSelectionOff, YES, YES);
    if (selection != PiPCaptionSelectionOff) exit(1);
    selection = PiPCaptionSelectionAfterUpdate(selection, PiPCaptionSelectionUnknown, YES, NO);
    if (selection != PiPCaptionSelectionOff) exit(1);

    selection = PiPCaptionSelectionAfterUpdate(selection, PiPCaptionSelectionOn, YES, YES);
    if (selection != PiPCaptionSelectionOn) exit(1);
    // PiP may temporarily lose the inline caption selection on backgrounding.
    if (PiPCaptionSelectionAfterUpdate(selection, PiPCaptionSelectionOff, YES, NO) != PiPCaptionSelectionOn) exit(1);
    // The selection of a previous video must not leak into the next one.
    if (PiPCaptionSelectionAfterUpdate(selection, PiPCaptionSelectionOff, NO, NO) != PiPCaptionSelectionOff) exit(1);
    if (PiPCaptionSelectionAfterUpdate(PiPCaptionSelectionOff, PiPCaptionSelectionUnknown, NO, YES)
        != PiPCaptionSelectionUnknown) exit(1);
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
        TestCaptionSelection();
        if (Cue(3, 2, @"bad interval") || Cue(0, 1, @"  ") || Cue(NAN, 1, @"bad time")) return 1;
        PiPCaptionTimeline *timeline = [[PiPCaptionTimeline alloc] initWithCues:@[
            Cue(6, 9, @"Long caption"),
            Cue(2.65, 3, @"world"),
            Cue(7, 8, @"Overlapping line"),
            Cue(2, 2.5, @"Hello"),
            Cue(12, 13, @"After a seek"),
            Cue(14, 15.5, @"Line one\nLine two"),
        ]];

        Expect([timeline captionsAtTime:1.99], nil);
        Expect([timeline captionsAtTime:2], @[@"Hello"]);
        Expect([timeline captionsAtTime:2.6], @[@"Hello"]);
        Expect([timeline captionsAtTime:2.65], @[@"Hello world"]);
        Expect([timeline captionsAtTime:3], nil);
        Expect([timeline captionsAtTime:7.4], @[@"Long caption", @"Overlapping line"]);
        Expect([timeline captionsAtTime:8], @[@"Long caption"]);
        Expect([timeline captionsAtTime:12.4], @[@"After a seek"]);
        Expect([timeline captionsAtTime:2.2], @[@"Hello"]);
        Expect([timeline captionsAtTime:15.1], @[@"Line one\nLine two"]);
        Expect([timeline captionsAtTime:NAN], nil);
        PiPCaptionTimeline *overlap = [[PiPCaptionTimeline alloc] initWithCues:@[
            Cue(1, 4, @"First speaker"), Cue(1.2, 4, @"Second speaker"), Cue(1.4, 4, @"Third speaker")]];
        Expect([overlap captionsAtTime:2], @[@"Second speaker", @"Third speaker"]);

        PiPCaptionTimeline *rolling = [[PiPCaptionTimeline alloc] initWithCues:@[
            Cue(10, 12.4, @"though"),
            Cue(10.26, 12.4, @"you"),
            Cue(10.64, 12.4, @"can't"),
            Cue(11.10, 12.4, @"have"),
            Cue(11.35, 12.4, @","),
            Cue(14, 15, @"A new line"),
        ]];
        Expect([rolling captionsAtTime:10.59], @[@"though you"]);
        Expect([rolling captionsAtTime:10.68], @[@"though you can't"]);
        Expect([rolling captionsAtTime:11.40], @[@"though you can't have,"]);
        Expect([rolling captionsAtTime:12.41], nil);
        NSString *suite = NSUUID.UUID.UUIDString;
        NSUserDefaults *prefs = [[NSUserDefaults alloc] initWithSuiteName:suite];
        PiPSubRegisterDefaults(prefs);
        if (![prefs boolForKey:PiPSubtitlesKey] || [prefs boolForKey:PiPSubLoggingKey]) return 1;
        if (PiPSubSizePercent(prefs) != 100) return 1;
        for (NSNumber *size in PiPSubSizeChoices()) {
            [prefs setObject:size forKey:PiPSubSizeKey];
            if (PiPSubSizePercent(prefs) != size.integerValue) return 1;
        }
        for (id invalid in @[@0, @(-10), @1000, @"bad"]) {
            [prefs setObject:invalid forKey:PiPSubSizeKey];
            if (PiPSubSizePercent(prefs) != 100) return 1;
        }
        if (PiPSubOpacityPercent(prefs) != PiPSubDefaultOpacityPercent) return 1;
        for (id invalid in @[@(-1), @101, @55.5, @"bad"]) {
            [prefs setObject:invalid forKey:PiPSubOpacityKey];
            if (PiPSubOpacityPercent(prefs) != PiPSubDefaultOpacityPercent) return 1;
        }
        [prefs setInteger:100 forKey:PiPSubOpacityKey];
        if (PiPSubOpacityPercent(prefs) != 100) return 1;
        [prefs setInteger:0 forKey:PiPSubOpacityKey];
        if (PiPSubAlignment(prefs) != PiPCaptionAlignmentCenter) return 1;
        [prefs setObject:@"invalid" forKey:PiPSubAlignmentKey];
        if (PiPSubAlignment(prefs) != PiPCaptionAlignmentCenter) return 1;
        [prefs setInteger:PiPCaptionAlignmentLeft forKey:PiPSubAlignmentKey];
        [prefs setInteger:115 forKey:PiPSubSizeKey];
        [prefs setBool:NO forKey:PiPSubtitlesKey];
        [prefs setBool:YES forKey:PiPSubLoggingKey];
        NSUserDefaults *reopened = [[NSUserDefaults alloc] initWithSuiteName:suite];
        PiPSubRegisterDefaults(reopened);
        if ([reopened boolForKey:PiPSubtitlesKey] || ![reopened boolForKey:PiPSubLoggingKey]) return 1;
        if (PiPSubSizePercent(reopened) != 115 || PiPSubOpacityPercent(reopened) != 0) return 1;
        if (PiPSubAlignment(reopened) != PiPCaptionAlignmentLeft) return 1;
        Expect([rolling captionsAtTime:13.90], nil);
        Expect([rolling captionsAtTime:14.0], @[@"A new line"]);
        [reopened removePersistentDomainForName:suite];
    }
    return 0;
}
