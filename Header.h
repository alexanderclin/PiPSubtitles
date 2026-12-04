#ifndef PIPSUBTITLES_H_
#define PIPSUBTITLES_H_

#import <Foundation/Foundation.h>

#define PiPSubtitlesKey @"PiPSubtitlesKey"
#define PiPSubLoggingKey @"PiPSubtitles.Logging"
#define PiPSubSizeKey @"PiPSubtitles.SizePercent"
#define PiPSubOpacityKey @"PiPSubtitles.OpacityPercent"
#define PiPSubAlignmentKey @"PiPSubtitles.Alignment"
#define PiPSubPreferencesChanged @"PiPSubtitles.PreferencesChanged"

enum { PiPSubDefaultOpacityPercent = 61 };

typedef NS_ENUM(NSInteger, PiPCaptionAlignment) {
    PiPCaptionAlignmentCenter,
    PiPCaptionAlignmentLeft,
};

NSArray<NSNumber *> *PiPSubSizeChoices(void);
NSInteger PiPSubSizePercent(NSUserDefaults *defaults);
NSInteger PiPSubOpacityPercent(NSUserDefaults *defaults);
PiPCaptionAlignment PiPSubAlignment(NSUserDefaults *defaults);
void PiPSubRegisterDefaults(NSUserDefaults *defaults);

#endif
