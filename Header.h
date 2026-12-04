#ifndef PIPSUBTITLES_H_
#define PIPSUBTITLES_H_

#import <Foundation/Foundation.h>

#define PiPSubtitlesKey @"PiPSubtitlesKey"
#define PiPSubLoggingKey @"PiPSubtitles.Logging"
#define PiPSubPreferencesChanged @"PiPSubtitles.PreferencesChanged"

void PiPSubRegisterDefaults(NSUserDefaults *defaults);

#endif
