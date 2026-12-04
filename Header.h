#ifndef PIPSUBTITLES_H_
#define PIPSUBTITLES_H_

#import <Foundation/Foundation.h>

#define PiPSubtitlesKey @"PiPSubtitlesKey"
#define PiPSubLoggingKey @"PiPSubtitles.Logging"
#define PiPSubSizeKey @"PiPSubtitles.SizePercent"
#define PiPSubPreferencesChanged @"PiPSubtitles.PreferencesChanged"

NSArray<NSNumber *> *PiPSubSizeChoices(void);
NSInteger PiPSubSizePercent(NSUserDefaults *defaults);
void PiPSubRegisterDefaults(NSUserDefaults *defaults);

#endif
