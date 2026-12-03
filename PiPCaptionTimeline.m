#import "PiPCaptionTimeline.h"
#include <math.h>

static const NSUInteger MaximumRollingTextLength = 54;

@implementation PiPCaptionCue
- (instancetype)initWithStart:(double)start end:(double)end text:(NSString *)text {
    NSString *trimmed = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!isfinite(start) || !isfinite(end) || end <= start || !trimmed.length) return nil;
    self = [super init];
    if (self) {
        _start = start;
        _end = end;
        _text = [trimmed copy];
    }
    return self;
}
@end

static BOOL IsShortFragment(PiPCaptionCue *cue) {
    return cue && cue.text.length <= 24 && ![cue.text hasPrefix:@"["] &&
        [cue.text rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location == NSNotFound;
}

static NSString *JoinFragments(NSString *before, NSString *after) {
    unichar first = [after characterAtIndex:0];
    BOOL punctuation = [@".,!?;:%…)]" rangeOfString:[NSString stringWithCharacters:&first length:1]].location != NSNotFound;
    return [NSString stringWithFormat:@"%@%@%@", before, punctuation ? @"" : @" ", after];
}

@implementation PiPCaptionTimeline {
    NSArray<PiPCaptionCue *> *_cues;
    NSData *_endTimes;
    NSData *_maxEndTimes;
    NSArray<NSString *> *_displayText;
}

- (instancetype)initWithCues:(NSArray<PiPCaptionCue *> *)cues {
    self = [super init];
    if (!self) return nil;
    _cues = [cues sortedArrayWithOptions:NSSortStable usingComparator:^NSComparisonResult(PiPCaptionCue *a,
                                                                                            PiPCaptionCue *b) {
        if (a.start < b.start) return NSOrderedAscending;
        if (a.start > b.start) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    NSMutableArray<NSString *> *displayText = [NSMutableArray arrayWithCapacity:_cues.count];
    NSMutableData *endData = [NSMutableData dataWithLength:_cues.count * sizeof(double)];
    NSMutableData *maxData = [NSMutableData dataWithLength:_cues.count * sizeof(double)];
    double *ends = endData.mutableBytes;
    double *maxEnds = maxData.mutableBytes;
    PiPCaptionCue *previous = nil;
    double lineStart = 0;
    for (NSUInteger i = 0; i < _cues.count; i++) {
        PiPCaptionCue *cue = _cues[i];
        double previousEnd = i ? ends[i - 1] : 0;
        NSString *line = displayText.lastObject;
        BOOL continuesLine = IsShortFragment(previous) && IsShortFragment(cue) &&
            cue.start - previous.start <= 0.85 && cue.start - previousEnd <= 0.22 &&
            cue.start - lineStart < 3 && line.length + cue.text.length < MaximumRollingTextLength;
        if (continuesLine) {
            // YouTube word intervals often overlap. At the next word, replace the preceding
            // version of the line while keeping context for as long as its cues are visible.
            ends[i - 1] = cue.start;
            ends[i] = MAX(previousEnd, cue.end);
            line = JoinFragments(line, cue.text);
        } else {
            lineStart = cue.start;
            line = cue.text;
            ends[i] = cue.end;
        }
        [displayText addObject:line];
        previous = cue;
    }
    double longestEnd = -INFINITY;
    for (NSUInteger i = 0; i < _cues.count; i++) {
        longestEnd = MAX(longestEnd, ends[i]);
        maxEnds[i] = longestEnd;
    }
    _endTimes = endData;
    _maxEndTimes = maxData;
    _displayText = displayText;
    return self;
}

- (BOOL)hasCues {
    return _cues.count > 0;
}

- (NSString *)textAtTime:(double)time {
    if (!isfinite(time)) return nil;
    NSUInteger lower = 0;
    NSUInteger upper = _cues.count;
    while (lower < upper) {
        NSUInteger middle = lower + (upper - lower) / 2;
        if (_cues[middle].start <= time) lower = middle + 1;
        else upper = middle;
    }
    const double *ends = _endTimes.bytes;
    const double *maxEnds = _maxEndTimes.bytes;
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    BOOL nextIsFragment = NO;
    for (NSUInteger i = lower; i > 0; i--) {
        NSUInteger index = i - 1;
        if (maxEnds[index] <= time) break;
        if (ends[index] <= time) continue;
        NSString *line = _displayText[index];
        if ([lines containsObject:line]) continue;
        BOOL isFragment = IsShortFragment(_cues[index]);
        if (isFragment && nextIsFragment) {
            if (line.length + lines[0].length >= MaximumRollingTextLength) break;
            lines[0] = JoinFragments(line, lines[0]);
        } else {
            if (lines.count == 2) break;
            [lines insertObject:line atIndex:0];
        }
        nextIsFragment = isFragment;
    }
    return lines.count ? [lines componentsJoinedByString:@"\n"] : nil;
}

- (NSString *)textForVideoFrameAtTime:(double)time adjustment:(NSTimeInterval)adjustment {
    // Account for the short handoff from decoding/compositing to the floating window.
    return [self textAtTime:time + 0.12 + adjustment];
}
@end
