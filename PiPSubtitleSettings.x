#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <YouTubeHeader/YTSettingsViewController.h>
#import "Header.h"

static void PiPSubSavePreference(NSString *key, NSNumber *value) {
    [NSUserDefaults.standardUserDefaults setObject:value forKey:key];
    [NSNotificationCenter.defaultCenter postNotificationName:PiPSubPreferencesChanged object:key];
}

@interface PiPSubSettingsController : UITableViewController
@end

@implementation PiPSubSettingsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"PiP Subtitles";
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? 2 : PiPSubSizeChoices().count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 1 ? @"Subtitle size" : nil;
}

- (void)togglePreference:(UISwitch *)sender {
    PiPSubSavePreference(sender.accessibilityIdentifier, @(sender.on));
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 0) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"toggle"];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"toggle"];
            UISwitch *toggle = [UISwitch new];
            [toggle addTarget:self action:@selector(togglePreference:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = toggle;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            cell.detailTextLabel.numberOfLines = 0;
        }
        BOOL logging = indexPath.row == 1;
        NSString *key = logging ? PiPSubLoggingKey : PiPSubtitlesKey;
        cell.textLabel.text = logging ? @"Diagnostic logging" : @"PiP captions";
        cell.detailTextLabel.text = logging ? @"Write PiP events to Documents/PiPSubtitles-log.txt." :
            @"Show the selected YouTube captions in Picture in Picture.";
        UISwitch *toggle = (UISwitch *)cell.accessoryView;
        toggle.accessibilityLabel = cell.textLabel.text;
        toggle.accessibilityIdentifier = key;
        toggle.on = [NSUserDefaults.standardUserDefaults boolForKey:key];
        return cell;
    }

    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"size"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"size"];
    NSInteger percent = PiPSubSizeChoices()[indexPath.row].integerValue;
    cell.textLabel.text = percent == 100 ? @"100% (Default)" : [NSString stringWithFormat:@"%ld%%", (long)percent];
    cell.accessoryType = percent == PiPSubSizePercent(NSUserDefaults.standardUserDefaults) ?
        UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (NSIndexPath *)tableView:(UITableView *)tableView willSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    return indexPath.section == 1 ? indexPath : nil;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    PiPSubSavePreference(PiPSubSizeKey, PiPSubSizeChoices()[indexPath.row]);
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    [tableView reloadSections:[NSIndexSet indexSetWithIndex:indexPath.section] withRowAnimation:UITableViewRowAnimationNone];
}
@end

static NSMutableArray *PiPSubGeneralItems(YTSettingsViewController *controller, NSMutableArray *items,
                                          NSInteger category, NSString *title) {
    // General is category 1 on the standard iOS settings screen.
    if (category != 1 && ![title isEqualToString:@"General"]) return items;
    if (!items) return nil;
    static char entryKey;
    YTSettingsSectionItem *entry = objc_getAssociatedObject(controller, &entryKey);
    if (!entry) {
        Class itemClass = NSClassFromString(@"YTSettingsSectionItem");
        __weak YTSettingsViewController *weakController = controller;
        BOOL (^open)(YTSettingsCell *, NSUInteger) = ^BOOL(YTSettingsCell *cell, NSUInteger index) {
            YTSettingsViewController *host = weakController;
            PiPSubSettingsController *settings = [[PiPSubSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped];
            if ([host respondsToSelector:@selector(pushViewController:)]) [host pushViewController:settings];
            else if (host.navigationController) [host.navigationController pushViewController:settings animated:YES];
            else return NO;
            return YES;
        };
        if ([itemClass respondsToSelector:@selector(itemWithTitle:accessibilityIdentifier:detailTextBlock:selectBlock:)]) {
            entry = [itemClass itemWithTitle:@"PiP Subtitles" accessibilityIdentifier:@"PiPSubtitles.Settings"
                             detailTextBlock:nil selectBlock:open];
        } else if ([itemClass respondsToSelector:@selector(itemWithTitle:titleDescription:accessibilityIdentifier:detailTextBlock:selectBlock:)]) {
            entry = [itemClass itemWithTitle:@"PiP Subtitles" titleDescription:nil accessibilityIdentifier:@"PiPSubtitles.Settings"
                             detailTextBlock:nil selectBlock:open];
        }
        if (!entry) return items;
        objc_setAssociatedObject(controller, &entryKey, entry, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (items.lastObject == entry) return items;
    NSMutableArray *updated = items.mutableCopy;
    [updated removeObjectIdenticalTo:entry];
    [updated addObject:entry];
    return updated;
}

%group SettingsWithIcon
%hook YTSettingsViewController
- (void)setSectionItems:(NSMutableArray *)items forCategory:(NSInteger)category title:(NSString *)title icon:(YTIIcon *)icon titleDescription:(NSString *)description headerHidden:(BOOL)hidden {
    %orig(PiPSubGeneralItems(self, items, category, title), category, title, icon, description, hidden);
}
%end
%end

%group SettingsWithoutIcon
%hook YTSettingsViewController
- (void)setSectionItems:(NSMutableArray *)items forCategory:(NSInteger)category title:(NSString *)title titleDescription:(NSString *)description headerHidden:(BOOL)hidden {
    %orig(PiPSubGeneralItems(self, items, category, title), category, title, description, hidden);
}
%end
%end

%ctor {
    Class controller = NSClassFromString(@"YTSettingsViewController");
    if ([controller instancesRespondToSelector:@selector(setSectionItems:forCategory:title:icon:titleDescription:headerHidden:)]) {
        %init(SettingsWithIcon);
    }
    if ([controller instancesRespondToSelector:@selector(setSectionItems:forCategory:title:titleDescription:headerHidden:)]) {
        %init(SettingsWithoutIcon);
    }
}
