#import <UIKit/UIKit.h>
#import <YouTubeHeader/YTSettingsGroupData.h>
#import <YouTubeHeader/YTSettingsSectionItemManager.h>
#import <YouTubeHeader/YTSettingsViewController.h>
#import "Header.h"
#include <stdlib.h>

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

static NSString *PiPSubOffsetLabel(void) {
    NSInteger ms = PiPSubSavedOffsetMS(NSUserDefaults.standardUserDefaults);
    if (!ms) return @"Standard timing";
    return [NSString stringWithFormat:@"%ld ms %@", (long)labs(ms), ms > 0 ? @"earlier" : @"later"];
}

static BOOL PiPSubValidMagnitude(NSString *text) {
    NSCharacterSet *digits = [NSCharacterSet characterSetWithCharactersInString:@"0123456789"];
    return text.length && text.length <= 4 &&
           [text rangeOfCharacterFromSet:digits.invertedSet].location == NSNotFound &&
           text.integerValue <= PiPSubMaximumOffsetMS;
}

static void PiPSubEditOffset(YTSettingsViewController *controller) {
    if (controller.presentedViewController) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Caption offset"
        message:@"Enter 0–5000 milliseconds from standard timing. This offset applies when Custom timing is on."
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.keyboardType = UIKeyboardTypeNumberPad;
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
        field.accessibilityLabel = @"Offset in milliseconds";
        field.text = [NSString stringWithFormat:@"%ld", (long)labs(PiPSubSavedOffsetMS(NSUserDefaults.standardUserDefaults))];
    }];
    __weak UITextField *input = alert.textFields.firstObject;
    for (NSNumber *direction in @[@1, @(-1)]) {
        UIAlertAction *action = [UIAlertAction actionWithTitle:direction.integerValue > 0 ? @"Show earlier" : @"Show later"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *sender) {
                PiPSubSavePreference(PiPSubOffsetKey, @(direction.integerValue * input.text.integerValue));
                [controller reloadData];
            }];
        [alert addAction:action];
    }
    NSArray<UIAlertAction *> *directions = alert.actions.copy;
    [input addAction:[UIAction actionWithHandler:^(UIAction *event) {
        BOOL valid = PiPSubValidMagnitude(input.text);
        for (UIAlertAction *action in directions) action.enabled = valid;
    }] forControlEvents:UIControlEventEditingChanged];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [controller presentViewController:alert animated:YES completion:^{ [input selectAll:nil]; }];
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
    YTSettingsSectionItem *timing = PiPSubSwitch(@"Custom timing", @"Apply your saved offset to PiP captions.", PiPSubCustomTimingKey);
    if (enabled) [items addObject:enabled];
    if (logging) [items addObject:logging];
    if (timing) [items addObject:timing];
    __weak YTSettingsViewController *weakController = controller;
    Class item = NSClassFromString(@"YTSettingsSectionItem");
    if ([item respondsToSelector:@selector(itemWithTitle:accessibilityIdentifier:detailTextBlock:selectBlock:)]) {
        YTSettingsSectionItem *offset = [item itemWithTitle:@"Caption offset" accessibilityIdentifier:PiPSubOffsetKey
            detailTextBlock:^NSString *{ return PiPSubOffsetLabel(); }
            selectBlock:^BOOL(YTSettingsCell *cell, NSUInteger index) {
                PiPSubEditOffset(weakController);
                return YES;
            }];
        if (offset) [items addObject:offset];
    }
    if ([controller respondsToSelector:@selector(setSectionItems:forCategory:title:icon:titleDescription:headerHidden:)]) {
        [controller setSectionItems:items forCategory:category title:@"PiP Subtitles" icon:nil titleDescription:nil headerHidden:NO];
    } else {
        [controller setSectionItems:items forCategory:category title:@"PiP Subtitles" titleDescription:nil headerHidden:NO];
    }
}
%end
