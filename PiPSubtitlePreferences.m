#import "Header.h"

NSArray<NSNumber *> *PiPSubSizeChoices(void) {
    return @[@75, @90, @100, @115, @130];
}

NSInteger PiPSubSizePercent(NSUserDefaults *defaults) {
    id saved = [defaults objectForKey:PiPSubSizeKey];
    return [saved isKindOfClass:NSNumber.class] && [PiPSubSizeChoices() containsObject:saved] ? [saved integerValue] : 100;
}

NSInteger PiPSubOpacityPercent(NSUserDefaults *defaults) {
    id saved = [defaults objectForKey:PiPSubOpacityKey];
    if (![saved isKindOfClass:NSNumber.class]) return PiPSubDefaultOpacityPercent;
    double percent = [saved doubleValue];
    if (!(percent >= 0 && percent <= 100) || percent != (NSInteger)percent) return PiPSubDefaultOpacityPercent;
    return (NSInteger)percent;
}

PiPCaptionAlignment PiPSubAlignment(NSUserDefaults *defaults) {
    id saved = [defaults objectForKey:PiPSubAlignmentKey];
    return [@(PiPCaptionAlignmentLeft) isEqual:saved] ? PiPCaptionAlignmentLeft : PiPCaptionAlignmentCenter;
}

void PiPSubRegisterDefaults(NSUserDefaults *defaults) {
    [defaults registerDefaults:@{PiPSubtitlesKey: @YES, PiPSubLoggingKey: @NO, PiPSubSizeKey: @100,
                                 PiPSubOpacityKey: @(PiPSubDefaultOpacityPercent),
                                 PiPSubAlignmentKey: @(PiPCaptionAlignmentCenter)}];
}
