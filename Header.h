#ifndef PIPSUBTITLES_H_
#define PIPSUBTITLES_H_

#import <Foundation/Foundation.h>

#define PiPSubtitlesKey @"PiPSubtitlesKey"
#define PiPSubLoggingKey @"PiPSubtitles.Logging"
#define PiPSubSizeKey @"PiPSubtitles.SizePercent"
#define PiPSubOpacityKey @"PiPSubtitles.OpacityPercent"
#define PiPSubPreferencesChanged @"PiPSubtitles.PreferencesChanged"

enum { PiPSubDefaultOpacityPercent = 61 };

NSArray<NSNumber *> *PiPSubSizeChoices(void);
NSInteger PiPSubSizePercent(NSUserDefaults *defaults);
NSInteger PiPSubOpacityPercent(NSUserDefaults *defaults);
void PiPSubRegisterDefaults(NSUserDefaults *defaults);

#endif
