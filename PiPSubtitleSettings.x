#import <UIKit/UIKit.h>
#import <YouTubeHeader/YTSettingsGroupData.h>
#import <YouTubeHeader/YTSettingsSectionItemManager.h>
#import <YouTubeHeader/YTSettingsViewController.h>
#import "Header.h"

static const NSInteger PiPSubSettingsCategory = 0x70537562;

static NSArray<NSNumber *> *PiPSubInsertCategory(NSArray<NSNumber *> *order) {
    NSNumber *category = @(PiPSubSettingsCategory);
    if (!order || [order containsObject:category]) return order;
    NSMutableArray *updated = order.mutableCopy;
    NSUInteger anchor = [order indexOfObject:@1];
    [updated insertObject:category atIndex:anchor == NSNotFound ? updated.count : anchor + 1];
    return updated;
}

%hook YTAppSettingsPresentationData
+ (NSArray<NSNumber *> *)settingsCategoryOrder {
    return PiPSubInsertCategory(%orig);
}
%end

%hook YTSettingsGroupData
- (NSArray<NSNumber *> *)orderedCategories {
    NSArray *categories = %orig;
    return self.type == 1 ? PiPSubInsertCategory(categories) : categories;
}
- (NSArray<NSNumber *> *)orderedCategoriesForGroupType:(NSUInteger)type {
    NSArray *categories = %orig;
    return type == 1 ? PiPSubInsertCategory(categories) : categories;
}
%end

static void PiPSubSavePreference(NSString *key, NSNumber *value) {
    [NSUserDefaults.standardUserDefaults setObject:value forKey:key];
    [NSNotificationCenter.defaultCenter postNotificationName:PiPSubPreferencesChanged object:key];
}

static YTSettingsSectionItem *PiPSubSwitch(NSString *title, NSString *description, NSString *key) {
    Class item = NSClassFromString(@"YTSettingsSectionItem");
    BOOL on = [NSUserDefaults.standardUserDefaults boolForKey:key];
    BOOL (^changed)(YTSettingsCell *, BOOL) = ^BOOL(YTSettingsCell *cell, BOOL enabled) {
        PiPSubSavePreference(key, @(enabled));
        return YES;
    };
    if ([item respondsToSelector:@selector(switchItemWithTitle:titleDescription:accessibilityIdentifier:switchOn:switchBlock:settingItemId:)]) {
        return [item switchItemWithTitle:title titleDescription:description accessibilityIdentifier:key
                                switchOn:on switchBlock:changed settingItemId:0];
    }
    if ([item respondsToSelector:@selector(switchItemWithTitle:switchOn:switchBlock:)]) {
        return [item switchItemWithTitle:title switchOn:on switchBlock:changed];
    }
    return nil;
}

static YTSettingsViewController *PiPSubSettingsController(YTSettingsSectionItemManager *manager) {
    for (NSString *key in @[@"_settingsViewControllerDelegate", @"_dataDelegate"]) {
        id candidate = nil;
        @try { candidate = [manager valueForKey:key]; }
        @catch (__unused NSException *exception) { continue; }
        if ([candidate isKindOfClass:UIViewController.class] &&
            ([candidate respondsToSelector:@selector(setSectionItems:forCategory:title:icon:titleDescription:headerHidden:)] ||
             [candidate respondsToSelector:@selector(setSectionItems:forCategory:title:titleDescription:headerHidden:)])) return candidate;
    }
    return nil;
}

%hook YTSettingsSectionItemManager
- (void)updateSectionForCategory:(NSUInteger)category withEntry:(id)entry {
    if (category != PiPSubSettingsCategory) {
        %orig;
        return;
    }
    YTSettingsViewController *controller = PiPSubSettingsController(self);
    if (!controller) return;
    NSMutableArray *items = [NSMutableArray array];
    YTSettingsSectionItem *enabled = PiPSubSwitch(@"PiP captions", @"Show the selected YouTube captions in Picture in Picture.", PiPSubtitlesKey);
    YTSettingsSectionItem *logging = PiPSubSwitch(@"Diagnostic logging", @"Write PiP events to Documents/PiPSubtitles-log.txt.", PiPSubLoggingKey);
    if (enabled) [items addObject:enabled];
    if (logging) [items addObject:logging];
    if ([controller respondsToSelector:@selector(setSectionItems:forCategory:title:icon:titleDescription:headerHidden:)]) {
        [controller setSectionItems:items forCategory:category title:@"PiP Subtitles" icon:nil titleDescription:nil headerHidden:NO];
    } else {
        [controller setSectionItems:items forCategory:category title:@"PiP Subtitles" titleDescription:nil headerHidden:NO];
    }
}
%end
