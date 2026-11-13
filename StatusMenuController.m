//
//  StatusMenuController.m
//  SelfControl
//
//  fork: the menu bar icon and its menu.
//

#import "StatusMenuController.h"
#import "SCScheduleUtilities.h"
#import "SCUIUtilities.h"

// how far ahead the menu looks, in days (today included), and how many windows it lists at most
static NSInteger const kUpcomingDays = 7;
static NSUInteger const kMaxWindowItems = 12;

// implemented by AppController
@protocol SCStatusMenuTarget <NSObject>
- (IBAction)showMainWindow:(id)sender;
- (IBAction)showSchedules:(id)sender;
@end

@interface StatusMenuController ()

@property (nonatomic, strong, nullable) NSStatusItem* statusItem;
@property (nonatomic, weak) id target;
@property (nonatomic, strong, nullable) NSTimer* refreshTimer;

@end

@implementation StatusMenuController

- (instancetype)initWithTarget:(id)target {
    if (self = [super init]) {
        _target = target;
        _statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength: NSSquareStatusItemLength];
        _statusItem.autosaveName = @"SelfControlStatusItem"; // keeps the spot the user dragged it to

        NSMenu* menu = [NSMenu new];
        menu.delegate = self;
        menu.autoenablesItems = NO;
        _statusItem.menu = menu;

        _blockRunning = [SCUIUtilities blockIsRunning];
        [self updateIcon];

        // the app refreshes us when the daemon says something changed; this catches anything it misses
        __weak typeof(self) weakSelf = self;
        _refreshTimer = [NSTimer scheduledTimerWithTimeInterval: 60 repeats: YES block:^(NSTimer* timer) {
            weakSelf.blockRunning = [SCUIUtilities blockIsRunning];
        }];
        _refreshTimer.tolerance = 10;
    }
    return self;
}

- (void)dealloc {
    [self remove];
}

- (void)remove {
    [self.refreshTimer invalidate];
    self.refreshTimer = nil;
    if (self.statusItem != nil) {
        [[NSStatusBar systemStatusBar] removeStatusItem: self.statusItem];
        self.statusItem = nil;
    }
}

- (void)setBlockRunning:(BOOL)blockRunning {
    if (blockRunning == _blockRunning) return;
    _blockRunning = blockRunning;
    [self updateIcon];
}

- (void)updateIcon {
    NSImage* image = nil;
    if (self.blockRunning) {
        image = [NSImage imageWithSystemSymbolName: @"calendar.badge.lock" accessibilityDescription: @"SelfControl (block running)"]
             ?: [NSImage imageWithSystemSymbolName: @"lock.fill" accessibilityDescription: @"SelfControl (block running)"];
    } else {
        image = [NSImage imageWithSystemSymbolName: @"calendar.badge.clock" accessibilityDescription: @"SelfControl"];
    }
    image.template = YES;
    self.statusItem.button.image = image;
    self.statusItem.button.toolTip = self.blockRunning ? @"SelfControl: block running" : @"SelfControl";
}

#pragma mark Menu

- (void)menuNeedsUpdate:(NSMenu*)menu {
    [menu removeAllItems];

    // the daemon may have changed things since the last notification we saw
    [[SCSettings sharedSettings] reloadSettings];
    NSDate* now = [NSDate date];

    [self addBlockStatusToMenu: menu atDate: now];
    [menu addItem: [NSMenuItem separatorItem]];
    [self addSchedulesToMenu: menu atDate: now];
    [menu addItem: [NSMenuItem separatorItem]];

    NSMenuItem* schedulesItem = [self itemWithTitle: @"Schedules…" action: @selector(showSchedules:)];
    schedulesItem.keyEquivalent = @"S"; // same as the app menu: cmd-shift-S
    [menu addItem: schedulesItem];
    [menu addItem: [self itemWithTitle: @"Open SelfControl" action: @selector(showMainWindow:)]];
    [menu addItem: [NSMenuItem separatorItem]];

    NSMenuItem* quitItem = [[NSMenuItem alloc] initWithTitle: @"Quit SelfControl" action: @selector(terminate:) keyEquivalent: @"q"];
    quitItem.target = NSApp;
    [menu addItem: quitItem];
}

- (NSMenuItem*)itemWithTitle:(NSString*)title action:(SEL)action {
    NSMenuItem* item = [[NSMenuItem alloc] initWithTitle: title action: action keyEquivalent: @""];
    item.target = self.target;
    return item;
}

- (NSMenuItem*)headerItemWithTitle:(NSString*)title {
    if (@available(macOS 14.0, *)) {
        return [NSMenuItem sectionHeaderWithTitle: title];
    }
    NSMenuItem* item = [[NSMenuItem alloc] initWithTitle: title action: nil keyEquivalent: @""];
    item.enabled = NO;
    return item;
}

- (void)addBlockStatusToMenu:(NSMenu*)menu atDate:(NSDate*)now {
    BOOL running = [SCUIUtilities blockIsRunning];
    self.blockRunning = running;

    // clicking either line opens the main window: the timer if a block is running, otherwise the start screen
    if (!running) {
        [menu addItem: [self itemWithTitle: @"No block running" action: @selector(showMainWindow:)]];
        return;
    }

    NSString* title = @"Block running";
    id end = [[SCSettings sharedSettings] valueForKey: @"BlockEndDate"];
    if ([end isKindOfClass: [NSDate class]]) {
        if ([end compare: now] == NSOrderedDescending) {
            title = [NSString stringWithFormat: @"Block running until %@ (%@ left)",
                     [self dayAndTimeStringForDate: end atDate: now], [self durationStringFrom: now to: end]];
        } else {
            title = @"Block finishing…";
        }
    }
    [menu addItem: [self itemWithTitle: title action: @selector(showMainWindow:)]];
    [menu addItem: [self itemWithTitle: [SCUIUtilities blockTeaserStringWithMaxLength: 60] action: @selector(showMainWindow:)]];
}

- (void)addSchedulesToMenu:(NSMenu*)menu atDate:(NSDate*)now {
    id stored = [[SCSettings sharedSettings] valueForKey: @"Schedules"];
    NSArray* schedules = [stored isKindOfClass: [NSArray class]] ? stored : @[];
    if (schedules.count == 0) {
        [menu addItem: [self itemWithTitle: @"No schedules yet" action: @selector(showSchedules:)]];
        return;
    }

    NSCalendar* calendar = [NSCalendar currentCalendar];
    NSDate* horizon = [calendar dateByAddingUnit: NSCalendarUnitDay value: kUpcomingDays toDate: [calendar startOfDayForDate: now] options: 0];

    // every window (of every enabled schedule) that's running now or starts in the next week
    NSMutableArray<NSDictionary*>* windows = [NSMutableArray array];
    for (NSDictionary* schedule in schedules) {
        if (![schedule isKindOfClass: [NSDictionary class]]) continue;
        for (NSArray<NSDate*>* window in [SCScheduleUtilities windowsForSchedule: schedule overlappingFrom: now to: horizon]) {
            [windows addObject: @{ @"start": window[0], @"end": window[1], @"schedule": schedule }];
        }
    }
    [windows sortUsingComparator:^NSComparisonResult(NSDictionary* a, NSDictionary* b) {
        NSComparisonResult byStart = [a[@"start"] compare: b[@"start"]];
        if (byStart != NSOrderedSame) return byStart;
        return [[self nameForSchedule: a[@"schedule"]] localizedStandardCompare: [self nameForSchedule: b[@"schedule"]]];
    }];

    if (windows.count == 0) {
        NSString* title = [SCScheduleUtilities anyEnabledSchedules: schedules] ? @"Nothing scheduled this week" : @"All schedules are off";
        [menu addItem: [self itemWithTitle: title action: @selector(showSchedules:)]];
        return;
    }

    NSArray<NSDictionary*>* shown = [windows subarrayWithRange: NSMakeRange(0, MIN(windows.count, kMaxWindowItems))];

    // times go in a column; names line up after the widest one
    NSFont* font = [NSFont menuFontOfSize: 0];
    NSFont* timeFont = [NSFont monospacedDigitSystemFontOfSize: font.pointSize weight: NSFontWeightRegular];
    CGFloat timeColumnWidth = 0;
    for (NSDictionary* window in shown) {
        NSString* time = [self timeRangeStringFrom: window[@"start"] to: window[@"end"]];
        timeColumnWidth = MAX(timeColumnWidth, [time sizeWithAttributes: @{ NSFontAttributeName: timeFont }].width);
    }
    NSMutableParagraphStyle* paragraph = [NSMutableParagraphStyle new];
    paragraph.tabStops = @[[[NSTextTab alloc] initWithTextAlignment: NSTextAlignmentLeft location: ceil(timeColumnWidth) + 16 options: @{}]];

    NSString* currentSection = nil;
    for (NSDictionary* window in shown) {
        NSDate* start = window[@"start"];
        NSDate* end = window[@"end"];
        BOOL active = [start compare: now] != NSOrderedDescending;

        NSString* section = active ? @"Now" : [self dayStringForDate: start atDate: now];
        if (![section isEqualToString: currentSection]) {
            [menu addItem: [self headerItemWithTitle: section]];
            currentSection = section;
        }

        NSMutableAttributedString* title = [[NSMutableAttributedString alloc]
            initWithString: [[self timeRangeStringFrom: start to: end] stringByAppendingString: @"\t"]
                attributes: @{ NSFontAttributeName: timeFont, NSParagraphStyleAttributeName: paragraph }];
        [title appendAttributedString: [[NSAttributedString alloc]
            initWithString: [self nameForSchedule: window[@"schedule"]]
                attributes: @{ NSFontAttributeName: font, NSParagraphStyleAttributeName: paragraph }]];

        // within the notice period (or running), loosening this window needs the admin password
        NSDate* lockDate = [start dateByAddingTimeInterval: -SCScheduleChangeNoticeMinutes * 60];
        BOOL locked = [lockDate compare: now] != NSOrderedDescending;
        NSString* tooltip;
        if (active) {
            tooltip = @"Running now. It can't be turned off, removed or shortened until it ends.";
        } else if (locked) {
            tooltip = [NSString stringWithFormat: @"Starts within %ld hours, so turning it off, skipping or shortening it needs your password.",
                       (long)(SCScheduleChangeNoticeMinutes / 60)];
        } else {
            tooltip = [NSString stringWithFormat: @"No password needed to skip or change it until %@.",
                       [self dayAndTimeStringForDate: lockDate atDate: now]];
        }

        NSMenuItem* item = [self itemWithTitle: @"" action: @selector(showSchedules:)];
        item.attributedTitle = title;
        item.image = locked ? [self lockImageNamed: @"lock.fill" description: @"Locked"]
                            : [self lockImageNamed: @"lock.open" description: @"Unlocked"];
        item.toolTip = tooltip;
        [menu addItem: item];
    }

    if (windows.count > shown.count) {
        NSUInteger more = windows.count - shown.count;
        [menu addItem: [self itemWithTitle: [NSString stringWithFormat: @"%lu more this week…", (unsigned long)more]
                                    action: @selector(showSchedules:)]];
    }
}

// lock.open is wider than lock.fill, which would push its row's text right. Draw both, left-aligned,
// on the same size canvas so the time column lines up.
- (NSImage*)lockImageNamed:(NSString*)name description:(NSString*)description {
    NSImage* symbol = [NSImage imageWithSystemSymbolName: name accessibilityDescription: description];
    if (symbol == nil) return nil;
    NSImage* closed = [NSImage imageWithSystemSymbolName: @"lock.fill" accessibilityDescription: nil];
    NSImage* open = [NSImage imageWithSystemSymbolName: @"lock.open" accessibilityDescription: nil];
    NSSize canvas = NSMakeSize(MAX(closed.size.width, open.size.width), MAX(closed.size.height, open.size.height));
    NSSize size = symbol.size;
    NSImage* image = [NSImage imageWithSize: canvas flipped: NO drawingHandler:^BOOL(NSRect rect) {
        [symbol drawInRect: NSMakeRect(0, (canvas.height - size.height) / 2, size.width, size.height)];
        return YES;
    }];
    image.template = YES;
    image.accessibilityDescription = description;
    return image;
}

#pragma mark Formatting

- (NSString*)nameForSchedule:(NSDictionary*)schedule {
    NSString* name = schedule[SCScheduleKeyName];
    if ([name isKindOfClass: [NSString class]] && name.length > 0) return name;
    NSUInteger sites = [schedule[SCScheduleKeyBlocklist] count];
    return [NSString stringWithFormat: @"%lu site%@", (unsigned long)sites, sites == 1 ? @"" : @"s"];
}

- (NSString*)timeStringForDate:(NSDate*)date {
    static NSDateFormatter* formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [NSDateFormatter new];
        formatter.dateStyle = NSDateFormatterNoStyle;
        formatter.timeStyle = NSDateFormatterShortStyle;
    });
    return [formatter stringFromDate: date];
}

- (NSString*)timeRangeStringFrom:(NSDate*)start to:(NSDate*)end {
    return [NSString stringWithFormat: @"%@ – %@", [self timeStringForDate: start], [self timeStringForDate: end]];
}

// "Today", "Tomorrow", or "Fri, Nov 14"
- (NSString*)dayStringForDate:(NSDate*)date atDate:(NSDate*)now {
    NSCalendar* calendar = [NSCalendar currentCalendar];
    if ([calendar isDate: date inSameDayAsDate: now]) return @"Today";
    NSDate* tomorrow = [calendar dateByAddingUnit: NSCalendarUnitDay value: 1 toDate: now options: 0];
    if ([calendar isDate: date inSameDayAsDate: tomorrow]) return @"Tomorrow";

    NSDateFormatter* formatter = [NSDateFormatter new];
    formatter.dateFormat = [NSDateFormatter dateFormatFromTemplate: @"EEEMMMd" options: 0 locale: [NSLocale currentLocale]];
    return [formatter stringFromDate: date];
}

// "5:00 PM" (today), "tomorrow at 9:00 AM", "Fri, Nov 14 at 9:00 AM"
- (NSString*)dayAndTimeStringForDate:(NSDate*)date atDate:(NSDate*)now {
    NSString* time = [self timeStringForDate: date];
    NSString* day = [self dayStringForDate: date atDate: now];
    if ([day isEqualToString: @"Today"]) return time;
    if ([day isEqualToString: @"Tomorrow"]) return [NSString stringWithFormat: @"tomorrow at %@", time];
    return [NSString stringWithFormat: @"%@ at %@", day, time];
}

// "2h 13m", "3d 4h", "less than a minute". Rounds up to the minute, like the Dock badge.
- (NSString*)durationStringFrom:(NSDate*)from to:(NSDate*)to {
    NSTimeInterval seconds = [to timeIntervalSinceDate: from];
    if (seconds < 60) return @"less than a minute";
    seconds = ceil(seconds / 60) * 60;

    NSDateComponentsFormatter* formatter = [NSDateComponentsFormatter new];
    formatter.unitsStyle = NSDateComponentsFormatterUnitsStyleAbbreviated;
    formatter.allowedUnits = seconds >= 24 * 60 * 60 ? (NSCalendarUnitDay | NSCalendarUnitHour) : (NSCalendarUnitHour | NSCalendarUnitMinute);
    formatter.zeroFormattingBehavior = NSDateComponentsFormatterZeroFormattingBehaviorDropAll;
    return [formatter stringFromTimeInterval: seconds] ?: @"";
}

@end
