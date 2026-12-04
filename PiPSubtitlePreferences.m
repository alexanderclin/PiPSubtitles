#import "Header.h"

void PiPSubRegisterDefaults(NSUserDefaults *defaults) {
    [defaults registerDefaults:@{PiPSubtitlesKey: @YES, PiPSubLoggingKey: @NO}];
}
