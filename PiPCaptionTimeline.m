#import "PiPCaptionTimeline.h"
#include <math.h>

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
    return cue && cue.end - cue.start <= 1.0 && cue.text.length <= 24 &&
        [cue.text rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location == NSNotFound;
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
    double longestEnd = -INFINITY;
    for (NSUInteger i = 0; i < _cues.count; i++) {
        PiPCaptionCue *cue = _cues[i];
        double gap = cue.start - previous.end;
        NSString *line = displayText.lastObject;
        BOOL continuesLine = IsShortFragment(previous) && IsShortFragment(cue) &&
            gap >= 0 && gap <= 0.22 && cue.start - lineStart < 3 && line.length + cue.text.length < 76;
        if (continuesLine) {
            // Hold the preceding fragment through a brief word gap. Reveal new words at their own start times.
            ends[i - 1] = cue.start;
            maxEnds[i - 1] = MAX(maxEnds[i - 1], cue.start);
            longestEnd = maxEnds[i - 1];
            line = [NSString stringWithFormat:@"%@ %@", line, cue.text];
        } else {
            lineStart = cue.start;
            line = cue.text;
        }
        [displayText addObject:line];
        ends[i] = cue.end;
        longestEnd = MAX(longestEnd, cue.end);
        maxEnds[i] = longestEnd;
        previous = cue;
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
    for (NSUInteger i = lower; i > 0; i--) {
        NSUInteger index = i - 1;
        if (maxEnds[index] <= time) break;
        if (ends[index] <= time) continue;
        NSString *line = _displayText[index];
        if (![lines containsObject:line]) [lines insertObject:line atIndex:0];
        if (lines.count == 3) break;
    }
    return lines.count ? [lines componentsJoinedByString:@"\n"] : nil;
}
@end
