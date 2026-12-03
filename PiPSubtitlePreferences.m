#import "Header.h"

void PiPSubRegisterDefaults(NSUserDefaults *defaults) {
    [defaults registerDefaults:@{PiPSubtitlesKey: @YES, PiPSubLoggingKey: @NO,
                                 PiPSubCustomTimingKey: @NO, PiPSubOffsetKey: @0}];
}

NSInteger PiPSubSavedOffsetMS(NSUserDefaults *defaults) {
    NSInteger value = [defaults integerForKey:PiPSubOffsetKey];
    return MAX(-PiPSubMaximumOffsetMS, MIN(PiPSubMaximumOffsetMS, value));
}

NSTimeInterval PiPSubTimingAdjustment(NSUserDefaults *defaults) {
    return [defaults boolForKey:PiPSubCustomTimingKey] ? PiPSubSavedOffsetMS(defaults) / 1000.0 : 0;
}
