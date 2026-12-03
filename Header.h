#ifndef PIPSUBTITLES_H_
#define PIPSUBTITLES_H_

#import <Foundation/Foundation.h>

#define PiPSubtitlesKey @"PiPSubtitlesKey"
#define PiPSubLoggingKey @"PiPSubtitles.Logging"
#define PiPSubCustomTimingKey @"PiPSubtitles.CustomTiming"
#define PiPSubOffsetKey @"PiPSubtitles.OffsetMilliseconds"
#define PiPSubPreferencesChanged @"PiPSubtitles.PreferencesChanged"

enum { PiPSubMaximumOffsetMS = 5000 };
void PiPSubRegisterDefaults(NSUserDefaults *defaults);
NSInteger PiPSubSavedOffsetMS(NSUserDefaults *defaults);
NSTimeInterval PiPSubTimingAdjustment(NSUserDefaults *defaults);

#endif
