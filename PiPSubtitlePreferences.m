#import "Header.h"

NSArray<NSNumber *> *PiPSubSizeChoices(void) {
    return @[@75, @90, @100, @115, @130];
}

NSInteger PiPSubSizePercent(NSUserDefaults *defaults) {
    id saved = [defaults objectForKey:PiPSubSizeKey];
    return [saved isKindOfClass:NSNumber.class] && [PiPSubSizeChoices() containsObject:saved] ? [saved integerValue] : 100;
}

void PiPSubRegisterDefaults(NSUserDefaults *defaults) {
    [defaults registerDefaults:@{PiPSubtitlesKey: @YES, PiPSubLoggingKey: @NO, PiPSubSizeKey: @100}];
}
