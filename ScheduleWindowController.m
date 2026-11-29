//
//  ScheduleWindowController.m
//  SelfControl
//
//  fork: the Schedules window. A list of weekly schedules and one-off blocks, with the
//  things the menu bar panel deliberately leaves out: turning off, removing, skipping a day,
//  and any change that needs the administrator password.
//

#import "ScheduleWindowController.h"
#import "SCXPCClient.h"
#import "SCScheduleUtilities.h"
#import "SCUIUtilities.h"
#import "SCWeekCalendarView.h"

static NSInteger const kMinutesPerDay = 24 * 60;
static NSString* const kWeeklyHeader = @"Weekly";
static NSString* const kOneOffHeader = @"One-Off";

static NSArray<NSString*>* SCBlockSettingKeys(void) {
    return @[@"ClearCaches", @"AllowLocalNetworks", @"EvaluateCommonSubdomains", @"IncludeLinkedDomains",
             @"BlockSoundShouldPlay", @"BlockSound", @"EnableErrorReporting"];
}

// errors from the daemon don't have access to our .strings, so re-create them here (same as SCUIUtilities)
static NSError* SCDisplayableError(NSError* err) {
    if ([err.domain isEqualToString: kSelfControlErrorDomain] && [err.userInfo[@"SCDescriptionNotFound"] boolValue]) {
        return [SCErr errorWithCode: err.code];
    }
    return err;
}

static NSTextField* SCLabel(NSString* text, CGFloat size, NSFontWeight weight, NSColor* color) {
    NSTextField* label = [NSTextField labelWithString: text];
    label.font = [NSFont systemFontOfSize: size weight: weight];
    label.textColor = color;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    return label;
}

// in the current time zone (the app can run for days, across a time zone change)
static NSCalendar* SCLocalCalendar(void) {
    NSCalendar* calendar = [SCScheduleUtilities currentCalendar];
    calendar.locale = [NSLocale currentLocale];
    calendar.firstWeekday = [NSCalendar currentCalendar].firstWeekday;
    return calendar;
}

// "Today 3:00 PM", "Tomorrow 9:00 AM", "Fri 9:00 AM" within a week, "Dec 4" further out
static NSString* SCWhenString(NSDate* date, NSDate* now) {
    NSCalendar* calendar = SCLocalCalendar();
    NSDateFormatter* time = [NSDateFormatter new];
    time.dateStyle = NSDateFormatterNoStyle;
    time.timeStyle = NSDateFormatterShortStyle;
    if ([calendar isDate: date inSameDayAsDate: now]) return [time stringFromDate: date];
    if ([calendar isDateInTomorrow: date]) return [NSString stringWithFormat: @"Tomorrow %@", [time stringFromDate: date]];
    NSDateFormatter* day = [NSDateFormatter new];
    BOOL thisWeek = [date timeIntervalSinceDate: now] < 6 * 24 * 60 * 60;
    day.dateFormat = [NSDateFormatter dateFormatFromTemplate: thisWeek ? @"EEE" : @"MMMd" options: 0 locale: [NSLocale currentLocale]];
    return thisWeek ? [NSString stringWithFormat: @"%@ %@", [day stringFromDate: date], [time stringFromDate: date]] : [day stringFromDate: date];
}

#pragma mark - Editor sheet

@interface ScheduleEditorController : NSWindowController

@property (nonatomic, copy, nullable) void (^onSave)(NSDictionary* schedule, ScheduleEditorController* editor);

- (instancetype)initWithSchedule:(nullable NSDictionary*)schedule
                defaultBlocklist:(NSArray<NSString*>*)defaultBlocklist
                   blockSettings:(NSDictionary*)blockSettings;
- (void)setBusy:(BOOL)busy;
// for a running schedule: days and times can't change, but sites can still be added
- (void)lockTiming;

@end

@implementation ScheduleEditorController {
    NSDictionary* _originalSchedule;
    NSDictionary* _blockSettings;
    NSArray<NSNumber*>* _segmentWeekdays; // weekday (1 = Sunday) for each segment, in the user's week order
    NSTextField* _nameField;
    NSPopUpButton* _repeatPopUp;
    NSSegmentedControl* _daysControl;
    NSDatePicker* _datePicker;
    NSDatePicker* _startPicker;
    NSDatePicker* _endPicker;
    NSTextField* _nextDayLabel;
    NSTextView* _sitesView;
    NSStackView* _lockNote;
    NSButton* _saveButton;
    NSButton* _cancelButton;
    NSProgressIndicator* _spinner;
    NSStackView* _stack;
    BOOL _timingLocked;
}

static CGFloat const kFieldWidth = 300;
static CGFloat const kLabelWidth = 64;
static CGFloat const kSheetInset = 20;

- (instancetype)initWithSchedule:(NSDictionary*)schedule defaultBlocklist:(NSArray<NSString*>*)defaultBlocklist blockSettings:(NSDictionary*)blockSettings {
    NSWindow* window = [[NSWindow alloc] initWithContentRect: NSMakeRect(0, 0, 420, 300)
                                                   styleMask: NSWindowStyleMaskTitled
                                                     backing: NSBackingStoreBuffered
                                                       defer: YES];
    if (self = [super initWithWindow: window]) {
        _originalSchedule = [schedule copy];
        _blockSettings = [blockSettings copy];
        [self buildInterface];

        NSDate* today = [SCLocalCalendar() startOfDayForDate: [NSDate date]];
        if (schedule != nil) {
            _nameField.stringValue = schedule[SCScheduleKeyName] ?: @"";
            BOOL oneOff = [SCScheduleUtilities isOneOffSchedule: schedule];
            [_repeatPopUp selectItemAtIndex: oneOff ? 1 : 0];
            [self setSelectedDays: oneOff ? @[] : schedule[SCScheduleKeyWeekdays]];
            _datePicker.dateValue = oneOff ? ([SCScheduleUtilities dateForDateString: schedule[SCScheduleKeyDate]] ?: today) : today;
            [self setMinute: [schedule[SCScheduleKeyStartMinute] integerValue] onPicker: _startPicker];
            [self setMinute: [schedule[SCScheduleKeyEndMinute] integerValue] onPicker: _endPicker];
            _sitesView.string = [schedule[SCScheduleKeyBlocklist] componentsJoinedByString: @"\n"];
        } else {
            [self setSelectedDays: @[@2, @3, @4, @5, @6]];
            _datePicker.dateValue = today;
            [self setMinute: 9 * 60 onPicker: _startPicker];
            [self setMinute: 17 * 60 onPicker: _endPicker];
            _sitesView.string = [defaultBlocklist componentsJoinedByString: @"\n"];
        }
        [self formChanged: nil];
    }
    return self;
}

- (NSTextField*)formLabel:(NSString*)text {
    NSTextField* label = [NSTextField labelWithString: text];
    label.alignment = NSTextAlignmentRight;
    return label;
}

- (void)buildInterface {
    _nameField = [NSTextField textFieldWithString: @""];
    _nameField.placeholderString = @"Work, Evenings…";
    [_nameField.widthAnchor constraintEqualToConstant: kFieldWidth].active = YES;

    // Repeat: weekly on some days, or once on a date
    _repeatPopUp = [[NSPopUpButton alloc] initWithFrame: NSZeroRect pullsDown: NO];
    [_repeatPopUp addItemsWithTitles: @[@"Weekly", @"Once"]];
    _repeatPopUp.target = self;
    _repeatPopUp.action = @selector(formChanged:);

    NSCalendar* calendar = SCLocalCalendar();
    NSDateFormatter* formatter = [NSDateFormatter new];
    NSArray<NSString*>* initials = formatter.veryShortStandaloneWeekdaySymbols;
    NSArray<NSString*>* names = formatter.standaloneWeekdaySymbols;
    NSMutableArray* weekdays = [NSMutableArray array];
    NSMutableArray* labels = [NSMutableArray array];
    for (NSInteger i = 0; i < 7; i++) {
        NSInteger weekday = ((NSInteger)calendar.firstWeekday - 1 + i) % 7 + 1;
        [weekdays addObject: @(weekday)];
        [labels addObject: initials[(NSUInteger)(weekday - 1)]];
    }
    _segmentWeekdays = weekdays;
    _daysControl = [NSSegmentedControl segmentedControlWithLabels: labels trackingMode: NSSegmentSwitchTrackingSelectAny target: self action: @selector(formChanged:)];
    for (NSInteger i = 0; i < 7; i++) {
        [_daysControl setWidth: 26 forSegment: i];
        [_daysControl setToolTip: names[(NSUInteger)([weekdays[(NSUInteger)i] integerValue] - 1)] forSegment: i];
    }

    _datePicker = [NSDatePicker new];
    _datePicker.calendar = calendar; // same zone that SCScheduleUtilities reads the picked day in
    _datePicker.timeZone = calendar.timeZone;
    _datePicker.datePickerStyle = NSDatePickerStyleTextFieldAndStepper;
    _datePicker.datePickerElements = NSDatePickerElementFlagYearMonthDay;
    _datePicker.minDate = [calendar startOfDayForDate: [NSDate date]];
    _datePicker.target = self;
    _datePicker.action = @selector(formChanged:);

    NSStackView* repeatRow = [NSStackView stackViewWithViews: @[_repeatPopUp, _daysControl, _datePicker]];
    repeatRow.spacing = 8;

    _startPicker = [self timePicker];
    _endPicker = [self timePicker];
    _nextDayLabel = SCLabel(@"next day", 11, NSFontWeightRegular, [NSColor secondaryLabelColor]);
    NSStackView* timeRow = [NSStackView stackViewWithViews: @[_startPicker, [NSTextField labelWithString: @"to"], _endPicker, _nextDayLabel]];
    timeRow.spacing = 6;

    NSScrollView* sitesScroll = [[NSScrollView alloc] initWithFrame: NSMakeRect(0, 0, kFieldWidth, 104)];
    sitesScroll.hasVerticalScroller = YES;
    sitesScroll.borderType = NSBezelBorder;
    _sitesView = [[NSTextView alloc] initWithFrame: NSMakeRect(0, 0, sitesScroll.contentSize.width, sitesScroll.contentSize.height)];
    _sitesView.font = [NSFont systemFontOfSize: 12];
    _sitesView.textContainerInset = NSMakeSize(2, 4);
    _sitesView.autoresizingMask = NSViewWidthSizable;
    _sitesView.richText = NO;
    _sitesView.automaticQuoteSubstitutionEnabled = NO;
    _sitesView.automaticDashSubstitutionEnabled = NO;
    _sitesView.automaticTextReplacementEnabled = NO;
    _sitesView.automaticSpellingCorrectionEnabled = NO;
    _sitesView.automaticLinkDetectionEnabled = NO;
    sitesScroll.documentView = _sitesView;
    [sitesScroll.widthAnchor constraintEqualToConstant: kFieldWidth].active = YES;
    [sitesScroll.heightAnchor constraintEqualToConstant: 104].active = YES;

    NSGridView* grid = [NSGridView gridViewWithViews: @[
        @[[self formLabel: @"Name:"], _nameField],
        @[[self formLabel: @"Repeat:"], repeatRow],
        @[[self formLabel: @"Time:"], timeRow],
        @[[self formLabel: @"Sites:"], sitesScroll],
    ]];
    grid.rowSpacing = 12;
    grid.columnSpacing = 8;
    grid.rowAlignment = NSGridRowAlignmentFirstBaseline;
    [grid columnAtIndex: 0].xPlacement = NSGridCellPlacementTrailing;
    [grid columnAtIndex: 0].width = kLabelWidth;
    [grid rowAtIndex: 3].yPlacement = NSGridCellPlacementTop;
    [grid rowAtIndex: 3].rowAlignment = NSGridRowAlignmentNone;

    // shown only for a running schedule
    NSImageView* lock = [NSImageView imageViewWithImage: [NSImage imageWithSystemSymbolName: @"lock.fill" accessibilityDescription: nil]];
    lock.contentTintColor = [NSColor secondaryLabelColor];
    _lockNote = [NSStackView stackViewWithViews: @[lock, SCLabel(@"Running now. You can only add sites until it ends.", 11, NSFontWeightRegular, [NSColor secondaryLabelColor])]];
    _lockNote.spacing = 4;
    _lockNote.hidden = YES;

    _spinner = [NSProgressIndicator new];
    _spinner.style = NSProgressIndicatorStyleSpinning;
    _spinner.controlSize = NSControlSizeSmall;
    _spinner.displayedWhenStopped = NO;
    _cancelButton = [NSButton buttonWithTitle: @"Cancel" target: self action: @selector(cancel:)];
    _cancelButton.keyEquivalent = @"\033";
    _saveButton = [NSButton buttonWithTitle: @"Save" target: self action: @selector(save:)];
    _saveButton.keyEquivalent = @"\r";
    NSView* spacer = [NSView new];
    [spacer setContentHuggingPriority: NSLayoutPriorityDefaultLow forOrientation: NSLayoutConstraintOrientationHorizontal];
    NSStackView* buttons = [NSStackView stackViewWithViews: @[_spinner, spacer, _cancelButton, _saveButton]];
    buttons.spacing = 8;

    _stack = [NSStackView stackViewWithViews: @[grid, _lockNote, buttons]];
    _stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    _stack.alignment = NSLayoutAttributeLeading;
    _stack.spacing = 16;
    _stack.edgeInsets = NSEdgeInsetsMake(kSheetInset, kSheetInset, kSheetInset, kSheetInset);
    [buttons.widthAnchor constraintEqualToAnchor: grid.widthAnchor].active = YES;
    [_stack setCustomSpacing: 20 afterView: _lockNote];

    self.window.contentView = _stack;
    self.window.initialFirstResponder = _nameField;
    [self fitWindow];
}

- (void)fitWindow {
    [_stack layoutSubtreeIfNeeded];
    // the width is the form's own; a leading-aligned stack's fitting width isn't reliable
    [self.window setContentSize: NSMakeSize(kSheetInset * 2 + kLabelWidth + 8 + kFieldWidth, _stack.fittingSize.height)];
}

- (NSDatePicker*)timePicker {
    // the pickers work in GMT on the reference date, so they represent a pure wall-clock time with no DST effects
    NSCalendar* calendar = [[NSCalendar alloc] initWithCalendarIdentifier: NSCalendarIdentifierGregorian];
    calendar.timeZone = [NSTimeZone timeZoneForSecondsFromGMT: 0];
    NSDatePicker* picker = [NSDatePicker new];
    picker.datePickerStyle = NSDatePickerStyleTextFieldAndStepper;
    picker.datePickerElements = NSDatePickerElementFlagHourMinute;
    picker.calendar = calendar;
    picker.timeZone = calendar.timeZone;
    picker.target = self;
    picker.action = @selector(formChanged:);
    return picker;
}

- (void)setMinute:(NSInteger)minute onPicker:(NSDatePicker*)picker {
    picker.dateValue = [NSDate dateWithTimeIntervalSinceReferenceDate: minute * 60];
}

- (NSInteger)minuteFromPicker:(NSDatePicker*)picker {
    NSInteger minute = (NSInteger)floor(picker.dateValue.timeIntervalSinceReferenceDate / 60.0) % kMinutesPerDay;
    return minute < 0 ? minute + kMinutesPerDay : minute;
}

- (void)setSelectedDays:(NSArray<NSNumber*>*)days {
    for (NSInteger i = 0; i < 7; i++) {
        [_daysControl setSelected: [days containsObject: _segmentWeekdays[(NSUInteger)i]] forSegment: i];
    }
}

- (NSArray<NSNumber*>*)selectedDays {
    NSMutableArray* days = [NSMutableArray array];
    for (NSInteger i = 0; i < 7; i++) {
        if ([_daysControl isSelectedForSegment: i]) [days addObject: _segmentWeekdays[(NSUInteger)i]];
    }
    return [days sortedArrayUsingSelector: @selector(compare:)];
}

- (BOOL)once {
    return _repeatPopUp.indexOfSelectedItem == 1;
}

- (IBAction)formChanged:(id)sender {
    BOOL once = [self once];
    _daysControl.hidden = once;
    _datePicker.hidden = !once;
    NSInteger start = [self minuteFromPicker: _startPicker];
    NSInteger end = [self minuteFromPicker: _endPicker];
    _nextDayLabel.hidden = end >= start;
    // only what can be saved: at least one day, and a window that isn't zero minutes
    _saveButton.enabled = start != end && (once || [self selectedDays].count > 0);
}

- (NSArray<NSString*>*)enteredSites {
    NSMutableOrderedSet* sites = [NSMutableOrderedSet orderedSet];
    for (NSString* line in [_sitesView.string componentsSeparatedByCharactersInSet: [NSCharacterSet newlineCharacterSet]]) {
        [sites addObjectsFromArray: [SCMiscUtilities cleanBlocklistEntry: line]];
    }
    return sites.array;
}

- (void)setBusy:(BOOL)busy {
    _saveButton.enabled = !busy;
    _cancelButton.enabled = !busy;
    if (busy) [_spinner startAnimation: nil]; else [_spinner stopAnimation: nil];
    if (!busy) [self formChanged: nil];
}

- (void)lockTiming {
    _timingLocked = YES;
    for (NSControl* control in @[_repeatPopUp, _daysControl, _datePicker, _startPicker, _endPicker]) control.enabled = NO;
    _lockNote.hidden = NO;
    [self fitWindow];
}

- (IBAction)cancel:(id)sender {
    [self.window.sheetParent endSheet: self.window returnCode: NSModalResponseCancel];
}

- (IBAction)save:(id)sender {
    [self.window makeFirstResponder: nil]; // commit any in-progress edit

    NSString* name = [_nameField.stringValue stringByTrimmingCharactersInSet: [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSInteger start = [self minuteFromPicker: _startPicker];
    NSInteger end = [self minuteFromPicker: _endPicker];
    NSString* date = [SCScheduleUtilities dateStringForDate: _datePicker.dateValue];

    NSMutableDictionary* schedule;
    if (_originalSchedule != nil) {
        schedule = [_originalSchedule mutableCopy];
        schedule[SCScheduleKeyBlocklist] = [self enteredSites];
        if (name.length > 0) schedule[SCScheduleKeyName] = name; else [schedule removeObjectForKey: SCScheduleKeyName];
        if (!_timingLocked) {
            schedule[SCScheduleKeyStartMinute] = @(start);
            schedule[SCScheduleKeyEndMinute] = @(end);
            if ([self once]) {
                schedule[SCScheduleKeyDate] = date;
                schedule[SCScheduleKeyWeekdays] = @[];
                [schedule removeObjectForKey: SCScheduleKeySkipDates];
            } else {
                [schedule removeObjectForKey: SCScheduleKeyDate];
                schedule[SCScheduleKeyWeekdays] = [self selectedDays];
            }
        }
    } else if ([self once]) {
        schedule = [SCScheduleUtilities oneOffScheduleWithName: name date: date startMinute: start endMinute: end
                                                     blocklist: [self enteredSites] blockSettings: _blockSettings];
    } else {
        schedule = [SCScheduleUtilities scheduleWithName: name weekdays: [self selectedDays] startMinute: start endMinute: end
                                               blocklist: [self enteredSites] blockSettings: _blockSettings];
    }

    NSError* err = [SCScheduleUtilities validateSchedule: schedule];
    if (err == nil && [SCScheduleUtilities oneOffScheduleIsExpired: schedule atDate: [NSDate date]]) {
        err = [NSError errorWithDomain: SCScheduleErrorDomain code: 42 userInfo: @{ NSLocalizedDescriptionKey: @"That time has already passed." }];
    }
    if (err != nil) {
        [[NSAlert alertWithError: err] beginSheetModalForWindow: self.window completionHandler: nil];
        return;
    }
    if (self.onSave != nil) self.onSave(schedule, self);
}

@end

#pragma mark - Rows

@interface SCScheduleTableView : NSTableView
@property (nonatomic, copy, nullable) void (^onDelete)(void);
@end

@implementation SCScheduleTableView
- (void)keyDown:(NSEvent*)event {
    unichar key = event.charactersIgnoringModifiers.length > 0 ? [event.charactersIgnoringModifiers characterAtIndex: 0] : 0;
    if ((key == NSDeleteCharacter || key == NSBackspaceCharacter || key == NSDeleteFunctionKey) && self.onDelete != nil) {
        self.onDelete();
        return;
    }
    [super keyDown: event];
}
@end

// a color dot, the name, one line of when, then status and the on/off switch
@interface SCScheduleCellView : NSTableCellView
@property (nonatomic, strong) NSView* dot;
@property (nonatomic, strong) NSTextField* titleLabel;
@property (nonatomic, strong) NSTextField* detailLabel;
@property (nonatomic, strong) NSImageView* lockIcon;
@property (nonatomic, strong) NSTextField* statusLabel;
@property (nonatomic, strong) NSSwitch* toggle;
@end

@implementation SCScheduleCellView

- (instancetype)initWithFrame:(NSRect)frame {
    if (self = [super initWithFrame: frame]) {
        _dot = [NSView new];
        _dot.wantsLayer = YES;
        _dot.layer.cornerRadius = 4;
        _dot.translatesAutoresizingMaskIntoConstraints = NO;
        [_dot.widthAnchor constraintEqualToConstant: 8].active = YES;
        [_dot.heightAnchor constraintEqualToConstant: 8].active = YES;

        _titleLabel = SCLabel(@"", 13, NSFontWeightRegular, [NSColor labelColor]);
        _detailLabel = SCLabel(@"", 11, NSFontWeightRegular, [NSColor secondaryLabelColor]);
        NSStackView* text = [NSStackView stackViewWithViews: @[_titleLabel, _detailLabel]];
        text.orientation = NSUserInterfaceLayoutOrientationVertical;
        text.alignment = NSLayoutAttributeLeading;
        text.spacing = 1;
        [text setContentCompressionResistancePriority: NSLayoutPriorityDefaultLow forOrientation: NSLayoutConstraintOrientationHorizontal];
        [_titleLabel setContentCompressionResistancePriority: NSLayoutPriorityDefaultLow forOrientation: NSLayoutConstraintOrientationHorizontal];
        [_detailLabel setContentCompressionResistancePriority: NSLayoutPriorityDefaultLow forOrientation: NSLayoutConstraintOrientationHorizontal];

        _lockIcon = [NSImageView imageViewWithImage: [NSImage imageWithSystemSymbolName: @"lock.fill" accessibilityDescription: @"Locked"]];
        _lockIcon.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize: 10 weight: NSFontWeightMedium];
        _lockIcon.contentTintColor = [NSColor secondaryLabelColor];
        _statusLabel = SCLabel(@"", 11, NSFontWeightRegular, [NSColor secondaryLabelColor]);
        _statusLabel.font = [NSFont monospacedDigitSystemFontOfSize: 11 weight: NSFontWeightRegular];
        [_statusLabel setContentCompressionResistancePriority: NSLayoutPriorityRequired forOrientation: NSLayoutConstraintOrientationHorizontal];

        _toggle = [NSSwitch new];
        _toggle.controlSize = NSControlSizeSmall;

        NSView* spacer = [NSView new];
        [spacer setContentHuggingPriority: 1 forOrientation: NSLayoutConstraintOrientationHorizontal];
        NSStackView* row = [NSStackView stackViewWithViews: @[_dot, text, spacer, _lockIcon, _statusLabel, _toggle]];
        row.spacing = 8;
        [row setCustomSpacing: 10 afterView: _dot];
        [row setCustomSpacing: 4 afterView: _lockIcon];
        [row setCustomSpacing: 12 afterView: _statusLabel];
        row.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview: row];
        [NSLayoutConstraint activateConstraints: @[
            [row.leadingAnchor constraintEqualToAnchor: self.leadingAnchor constant: 4],
            [row.trailingAnchor constraintEqualToAnchor: self.trailingAnchor constant: -4],
            [row.centerYAnchor constraintEqualToAnchor: self.centerYAnchor],
        ]];
        self.textField = _titleLabel;
    }
    return self;
}

@end

#pragma mark - Schedules window

@interface ScheduleWindowController () <NSMenuDelegate>

@property (nonatomic, strong) SCXPCClient* xpc;
@property (nonatomic, copy) NSArray<NSDictionary*>* schedules;
@property (nonatomic, copy) NSArray* rows; // section titles (NSString) and schedules (NSDictionary), in display order
@property (nonatomic, strong, nullable) ScheduleEditorController* activeEditor;
@property (nonatomic, assign) BOOL busy;
@property (nonatomic, strong) NSTimer* statusTimer;

@property (nonatomic, strong) SCScheduleTableView* tableView;
@property (nonatomic, strong) NSScrollView* scrollView;
@property (nonatomic, strong) NSStackView* emptyState;
@property (nonatomic, strong) NSSegmentedControl* addRemoveControl;
@property (nonatomic, strong) NSButton* actionButton;
@property (nonatomic, strong) NSProgressIndicator* spinner;
@property (nonatomic, strong, nullable) NSPopover* helpPopover;

@end

@implementation ScheduleWindowController

- (instancetype)initWithXPCClient:(SCXPCClient*)xpc {
    NSWindow* window = [[NSWindow alloc] initWithContentRect: NSMakeRect(0, 0, 520, 440)
                                                   styleMask: NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                                     backing: NSBackingStoreBuffered
                                                       defer: YES];
    window.title = @"Schedules";
    window.contentMinSize = NSMakeSize(440, 280);
    window.releasedWhenClosed = NO;

    if (self = [super initWithWindow: window]) {
        _xpc = xpc;
        _schedules = @[];
        _rows = @[];
        [self buildInterface];
        // the old window was much wider; start fresh at the new size
        if (![window setFrameUsingName: @"SCSchedulesList"]) [window center];
        window.frameAutosaveName = @"SCSchedulesList";
        [self refresh];

        // keep the status ("Until…", "Tomorrow 9:00 AM") current
        __weak typeof(self) weakSelf = self;
        _statusTimer = [NSTimer scheduledTimerWithTimeInterval: 30 repeats: YES block:^(NSTimer* timer) {
            if (weakSelf.window.isVisible) [weakSelf refresh];
        }];
        _statusTimer.tolerance = 5;
    }
    return self;
}

- (void)dealloc {
    [_statusTimer invalidate];
}

- (void)buildInterface {
    NSView* content = self.window.contentView;
    NSRect bounds = content.bounds;
    CGFloat barHeight = 36;

    self.scrollView = [[NSScrollView alloc] initWithFrame: NSMakeRect(0, barHeight, NSWidth(bounds), NSHeight(bounds) - barHeight)];
    self.scrollView.hasVerticalScroller = YES;
    self.scrollView.autohidesScrollers = YES;
    self.scrollView.borderType = NSNoBorder;
    self.scrollView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    SCScheduleTableView* table = [[SCScheduleTableView alloc] initWithFrame: self.scrollView.bounds];
    table.style = NSTableViewStyleInset;
    table.headerView = nil;
    table.rowHeight = 44;
    table.intercellSpacing = NSMakeSize(0, 2);
    table.allowsMultipleSelection = NO;
    table.allowsEmptySelection = YES;
    table.floatsGroupRows = NO;
    // one column, always as wide as the list
    table.columnAutoresizingStyle = NSTableViewLastColumnOnlyAutoresizingStyle;
    NSTableColumn* column = [[NSTableColumn alloc] initWithIdentifier: @"schedule"];
    column.resizingMask = NSTableColumnAutoresizingMask;
    column.width = NSWidth(self.scrollView.bounds);
    [table addTableColumn: column];
    [table sizeLastColumnToFit];
    table.dataSource = self;
    table.delegate = self;
    table.target = self;
    table.doubleAction = @selector(editSchedule:);
    __weak typeof(self) weakSelf = self;
    table.onDelete = ^{ [weakSelf removeSchedule: nil]; };
    NSMenu* contextMenu = [NSMenu new];
    contextMenu.delegate = self;
    table.menu = contextMenu;
    self.scrollView.documentView = table;
    [content addSubview: self.scrollView];
    self.tableView = table;

    // empty: say so, and offer the one thing to do
    NSTextField* emptyTitle = SCLabel(@"No Schedules", 13, NSFontWeightSemibold, [NSColor secondaryLabelColor]);
    NSButton* emptyAdd = [NSButton buttonWithTitle: @"Add Schedule…" target: self action: @selector(addSchedule:)];
    self.emptyState = [NSStackView stackViewWithViews: @[emptyTitle, emptyAdd]];
    self.emptyState.orientation = NSUserInterfaceLayoutOrientationVertical;
    self.emptyState.spacing = 12;
    self.emptyState.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview: self.emptyState];
    [NSLayoutConstraint activateConstraints: @[
        [self.emptyState.centerXAnchor constraintEqualToAnchor: self.scrollView.centerXAnchor],
        [self.emptyState.centerYAnchor constraintEqualToAnchor: self.scrollView.centerYAnchor],
    ]];

    // bottom bar: + − and an actions menu on the left, help on the right
    NSBox* rule = [[NSBox alloc] initWithFrame: NSMakeRect(0, barHeight, NSWidth(bounds), 1)];
    rule.boxType = NSBoxSeparator;
    rule.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    [content addSubview: rule];

    self.addRemoveControl = [NSSegmentedControl segmentedControlWithImages: @[
        [NSImage imageWithSystemSymbolName: @"plus" accessibilityDescription: @"Add"],
        [NSImage imageWithSystemSymbolName: @"minus" accessibilityDescription: @"Remove"]]
                                                              trackingMode: NSSegmentSwitchTrackingMomentary
                                                                    target: self
                                                                    action: @selector(addOrRemove:)];
    self.addRemoveControl.segmentStyle = NSSegmentStyleSmallSquare;
    [self.addRemoveControl setWidth: 26 forSegment: 0];
    [self.addRemoveControl setWidth: 26 forSegment: 1];
    [self.addRemoveControl setToolTip: @"Add a schedule" forSegment: 0];
    [self.addRemoveControl setToolTip: @"Remove the selected schedule" forSegment: 1];
    [self.addRemoveControl sizeToFit];
    self.addRemoveControl.frameOrigin = NSMakePoint(12, round((barHeight - NSHeight(self.addRemoveControl.frame)) / 2));
    self.addRemoveControl.autoresizingMask = NSViewMaxXMargin | NSViewMaxYMargin;
    [content addSubview: self.addRemoveControl];

    self.actionButton = [NSButton buttonWithImage: [NSImage imageWithSystemSymbolName: @"ellipsis.circle" accessibilityDescription: @"Actions"]
                                           target: self action: @selector(showActionMenu:)];
    self.actionButton.bordered = NO;
    self.actionButton.contentTintColor = [NSColor secondaryLabelColor];
    self.actionButton.toolTip = @"Edit or skip a day";
    self.actionButton.frame = NSMakeRect(NSMaxX(self.addRemoveControl.frame) + 8, round((barHeight - 22) / 2), 22, 22);
    self.actionButton.autoresizingMask = NSViewMaxXMargin | NSViewMaxYMargin;
    [content addSubview: self.actionButton];

    NSButton* help = [[NSButton alloc] initWithFrame: NSZeroRect];
    help.bezelStyle = NSBezelStyleHelpButton;
    help.title = @"";
    help.target = self;
    help.action = @selector(showHelp:);
    help.toolTip = @"How schedules work";
    [help sizeToFit];
    help.frameOrigin = NSMakePoint(NSWidth(bounds) - 12 - NSWidth(help.frame), round((barHeight - NSHeight(help.frame)) / 2));
    help.autoresizingMask = NSViewMinXMargin | NSViewMaxYMargin;
    [content addSubview: help];

    self.spinner = [[NSProgressIndicator alloc] initWithFrame: NSMakeRect(NSMinX(help.frame) - 24, round((barHeight - 16) / 2), 16, 16)];
    self.spinner.style = NSProgressIndicatorStyleSpinning;
    self.spinner.controlSize = NSControlSizeSmall;
    self.spinner.displayedWhenStopped = NO;
    self.spinner.autoresizingMask = NSViewMinXMargin | NSViewMaxYMargin;
    [content addSubview: self.spinner];
}

#pragma mark Data

- (void)refresh {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self refresh]; });
        return;
    }
    if (self.busy) return; // don't clobber an in-flight change

    id stored = [[SCSettings sharedSettings] valueForKey: @"Schedules"];
    self.schedules = [stored isKindOfClass: [NSArray class]] ? stored : @[];
    [self reloadTable];
}

// weekly schedules as stored, then one-offs by when they start
- (NSArray*)rowsForSchedules:(NSArray<NSDictionary*>*)schedules {
    NSMutableArray* weekly = [NSMutableArray array];
    NSMutableArray* oneOffs = [NSMutableArray array];
    for (NSDictionary* schedule in schedules) {
        if (![schedule isKindOfClass: [NSDictionary class]]) continue;
        [([SCScheduleUtilities isOneOffSchedule: schedule] ? oneOffs : weekly) addObject: schedule];
    }
    [oneOffs sortUsingComparator:^NSComparisonResult(NSDictionary* a, NSDictionary* b) {
        NSComparisonResult byDate = [a[SCScheduleKeyDate] compare: b[SCScheduleKeyDate]];
        if (byDate != NSOrderedSame) return byDate;
        return [a[SCScheduleKeyStartMinute] compare: b[SCScheduleKeyStartMinute]];
    }];
    NSMutableArray* rows = [NSMutableArray array];
    if (weekly.count > 0) { [rows addObject: kWeeklyHeader]; [rows addObjectsFromArray: weekly]; }
    if (oneOffs.count > 0) { [rows addObject: kOneOffHeader]; [rows addObjectsFromArray: oneOffs]; }
    return rows;
}

- (void)reloadTable {
    NSString* selectedID = [self selectedSchedule][SCScheduleKeyID];
    self.rows = [self rowsForSchedules: self.schedules];
    [self.tableView reloadData];
    if (selectedID != nil) [self selectRowForScheduleID: selectedID];
    self.emptyState.hidden = self.schedules.count > 0;
    self.scrollView.hidden = self.schedules.count == 0;
    [self updateButtons];
}

- (nullable NSDictionary*)scheduleAtRow:(NSInteger)row {
    if (row < 0 || row >= (NSInteger)self.rows.count) return nil;
    id item = self.rows[(NSUInteger)row];
    return [item isKindOfClass: [NSDictionary class]] ? item : nil;
}

- (nullable NSDictionary*)selectedSchedule {
    return [self scheduleAtRow: self.tableView.selectedRow];
}

- (BOOL)selectRowForScheduleID:(NSString*)scheduleID {
    NSUInteger row = [self.rows indexOfObjectPassingTest:^BOOL(id item, NSUInteger i, BOOL* stop) {
        return [item isKindOfClass: [NSDictionary class]] && [item[SCScheduleKeyID] isEqual: scheduleID];
    }];
    if (row == NSNotFound) return NO;
    [self.tableView selectRowIndexes: [NSIndexSet indexSetWithIndex: row] byExtendingSelection: NO];
    [self.tableView scrollRowToVisible: (NSInteger)row];
    return YES;
}

- (void)selectScheduleWithID:(NSString*)scheduleID {
    [self refresh];
    [self selectRowForScheduleID: scheduleID];
}

- (void)updateButtons {
    NSDictionary* selected = [self selectedSchedule];
    BOOL running = selected != nil && [SCScheduleUtilities scheduleIsActive: selected atDate: [NSDate date]];
    [self.addRemoveControl setEnabled: !self.busy && self.schedules.count < SCScheduleMaxCount forSegment: 0];
    [self.addRemoveControl setEnabled: !self.busy && selected != nil && !running forSegment: 1];
    [self.addRemoveControl setToolTip: running ? @"It's running. You can remove it after it ends." : @"Remove the selected schedule" forSegment: 1];
    self.actionButton.enabled = !self.busy && selected != nil;
}

- (void)setBusy:(BOOL)busy {
    _busy = busy;
    if (busy) [self.spinner startAnimation: nil]; else [self.spinner stopAnimation: nil];
    [self.tableView reloadData];
    [self updateButtons];
}

- (NSDictionary*)currentBlockSettings {
    NSUserDefaults* defaults = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary* blockSettings = [NSMutableDictionary dictionary];
    for (NSString* key in SCBlockSettingKeys()) {
        id value = [defaults objectForKey: key];
        if (value != nil) blockSettings[key] = value;
    }
    return blockSettings;
}

#pragma mark Saving

- (void)presentScheduleError:(NSError*)error {
    if (error == nil || [SCMiscUtilities errorIsAuthCanceled: error]) return;
    NSWindow* host = self.activeEditor.window ?: self.window;
    [[NSAlert alertWithError: SCDisplayableError(error)] beginSheetModalForWindow: host completionHandler: nil];
}

- (void)pushSchedules:(NSArray<NSDictionary*>*)newSchedules completion:(void(^)(BOOL success))completion {
    NSError* err = [SCScheduleUtilities validateSchedules: newSchedules];
    if (err == nil) {
        err = [SCScheduleUtilities validateChangeFromSchedules: self.schedules toSchedules: newSchedules atDate: [NSDate date]];
    }
    if (err != nil) {
        [self presentScheduleError: err];
        [self reloadTable]; // e.g. revert a switch that was flipped
        completion(NO);
        return;
    }

    self.busy = YES;
    __weak typeof(self) weakSelf = self;
    void (^finish)(NSError*) = ^(NSError* error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            strongSelf.busy = NO;
            if (error != nil) {
                [strongSelf presentScheduleError: error];
                [strongSelf reloadTable]; // e.g. revert a switch that was flipped
                completion(NO);
                return;
            }
            // the daemon accepted exactly this list; show it now rather than waiting for the settings sync
            strongSelf.schedules = newSchedules;
            [strongSelf reloadTable];
            completion(YES);
        });
    };

    [self.xpc ensureDaemonInstalled:^(NSError* installErr) {
        if (installErr != nil) {
            finish(installErr);
            return;
        }
        [weakSelf.xpc updateSchedules: newSchedules reply:^(NSError* updateErr) {
            finish(updateErr);
        }];
    }];
}

- (void)replaceSchedule:(NSDictionary*)old with:(nullable NSDictionary*)replacement {
    NSMutableArray* updated = [self.schedules mutableCopy];
    NSUInteger index = [updated indexOfObjectIdenticalTo: old];
    if (index == NSNotFound) return;
    if (replacement != nil) updated[index] = replacement; else [updated removeObjectAtIndex: index];
    [self pushSchedules: updated completion:^(BOOL success) {}];
}

- (void)runEditor:(ScheduleEditorController*)editor {
    self.activeEditor = editor;
    __weak typeof(self) weakSelf = self;
    editor.onSave = ^(NSDictionary* schedule, ScheduleEditorController* ed) {
        typeof(self) strongSelf = weakSelf;
        if (strongSelf == nil) return;
        NSMutableArray* updated = [strongSelf.schedules mutableCopy];
        NSDictionary* existing = [SCScheduleUtilities scheduleWithID: schedule[SCScheduleKeyID] inSchedules: updated];
        if (existing != nil) {
            updated[[updated indexOfObjectIdenticalTo: existing]] = schedule;
        } else {
            [updated addObject: schedule];
        }
        [ed setBusy: YES];
        [strongSelf pushSchedules: updated completion:^(BOOL success) {
            [ed setBusy: NO];
            if (!success) return;
            [strongSelf.window endSheet: ed.window returnCode: NSModalResponseOK];
            [strongSelf selectRowForScheduleID: schedule[SCScheduleKeyID]];
        }];
    };
    [self.window beginSheet: editor.window completionHandler:^(NSModalResponse returnCode) {
        weakSelf.activeEditor = nil;
    }];
}

#pragma mark Actions

- (IBAction)addOrRemove:(NSSegmentedControl*)sender {
    if (sender.selectedSegment == 0) [self addSchedule: sender];
    else [self removeSchedule: sender];
}

- (IBAction)addSchedule:(id)sender {
    if (self.busy) return;
    NSUserDefaults* defaults = [NSUserDefaults standardUserDefaults];
    // scheduled blocks are always blocklists, so only prefill from the main list if it isn't an allowlist
    NSArray* defaultSites = [defaults boolForKey: @"BlockAsWhitelist"] ? @[] : [SCMiscUtilities cleanBlocklist: [defaults arrayForKey: @"Blocklist"] ?: @[]];
    [self runEditor: [[ScheduleEditorController alloc] initWithSchedule: nil
                                                       defaultBlocklist: defaultSites
                                                          blockSettings: [self currentBlockSettings]]];
}

- (IBAction)editSchedule:(id)sender {
    NSInteger row = (sender == self.tableView && self.tableView.clickedRow >= 0) ? self.tableView.clickedRow : self.tableView.selectedRow;
    NSDictionary* schedule = [self scheduleAtRow: row];
    if (self.busy || schedule == nil) return;
    ScheduleEditorController* editor = [[ScheduleEditorController alloc] initWithSchedule: schedule
                                                                         defaultBlocklist: @[]
                                                                            blockSettings: [self currentBlockSettings]];
    if ([SCScheduleUtilities scheduleIsActive: schedule atDate: [NSDate date]]) [editor lockTiming];
    [self runEditor: editor];
}

- (IBAction)removeSchedule:(id)sender {
    NSDictionary* schedule = [sender isKindOfClass: [NSMenuItem class]] ? [sender representedObject] : [self selectedSchedule];
    if (self.busy || schedule == nil) return;
    NSDate* now = [NSDate date];
    if ([SCScheduleUtilities scheduleIsActive: schedule atDate: now]) {
        NSBeep();
        return;
    }

    NSAlert* alert = [NSAlert new];
    alert.messageText = [NSString stringWithFormat: @"Remove “%@”?", SCTitleForSchedule(schedule)];
    NSDate* locksAt = [SCScheduleUtilities lockDateForSchedule: schedule atDate: now];
    if (locksAt != nil && [locksAt compare: now] != NSOrderedDescending) {
        alert.informativeText = [NSString stringWithFormat: @"It starts within %ld hours, so removing it needs your administrator password.", (long)(SCScheduleChangeNoticeMinutes / 60)];
    }
    NSButton* remove = [alert addButtonWithTitle: @"Remove"];
    remove.hasDestructiveAction = YES;
    [alert addButtonWithTitle: @"Cancel"];
    [alert beginSheetModalForWindow: self.window completionHandler:^(NSModalResponse response) {
        if (response == NSAlertFirstButtonReturn) [self replaceSchedule: schedule with: nil];
    }];
}

- (IBAction)toggleEnabled:(NSSwitch*)sender {
    NSDictionary* schedule = [self scheduleAtRow: [self.tableView rowForView: sender]];
    if (self.busy || schedule == nil) return;
    NSMutableDictionary* changed = [schedule mutableCopy];
    changed[SCScheduleKeyEnabled] = @(sender.state == NSControlStateValueOn);
    [self replaceSchedule: schedule with: changed];
}

- (IBAction)toggleSkip:(NSMenuItem*)item {
    NSDictionary* info = item.representedObject;
    NSDictionary* schedule = [SCScheduleUtilities scheduleWithID: info[@"id"] inSchedules: self.schedules];
    if (self.busy || schedule == nil) return;
    [self replaceSchedule: schedule with: [SCScheduleUtilities schedule: schedule bySettingSkipped: [info[@"skip"] boolValue] onDateString: info[@"date"]]];
}

- (IBAction)showActionMenu:(NSButton*)sender {
    NSDictionary* schedule = [self selectedSchedule];
    if (schedule == nil) return;
    NSMenu* menu = [NSMenu new];
    menu.autoenablesItems = NO;
    [self addActionsForSchedule: schedule toMenu: menu includeRemove: NO];
    [menu popUpMenuPositioningItem: nil atLocation: NSMakePoint(0, NSHeight(sender.bounds) + 4) inView: sender];
}

- (IBAction)showHelp:(NSButton*)sender {
    if (self.helpPopover.isShown) {
        [self.helpPopover performClose: nil];
        return;
    }
    NSArray* lines = @[
        @"Schedules start blocks on their own, even when SelfControl is closed.",
        @"A running schedule can't be turned off, removed or shortened until it ends.",
        [NSString stringWithFormat: @"Within %ld hours of starting, loosening a schedule needs your password.", (long)(SCScheduleChangeNoticeMinutes / 60)],
        [NSString stringWithFormat: @"Adding one with windows over %ld hours needs it too.", (long)(SCPasswordlessMaxMinutes / 60)],
    ];
    NSStackView* stack = [NSStackView stackViewWithViews: @[]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 8;
    stack.edgeInsets = NSEdgeInsetsMake(14, 14, 14, 14);
    for (NSString* line in lines) {
        NSTextField* label = [NSTextField wrappingLabelWithString: line];
        label.font = [NSFont systemFontOfSize: 12];
        label.preferredMaxLayoutWidth = 260;
        [label.widthAnchor constraintEqualToConstant: 260].active = YES;
        [stack addArrangedSubview: label];
    }
    NSViewController* controller = [NSViewController new];
    controller.view = stack;
    [stack layoutSubtreeIfNeeded];
    controller.preferredContentSize = NSMakeSize(288, stack.fittingSize.height);
    self.helpPopover = [NSPopover new];
    self.helpPopover.behavior = NSPopoverBehaviorTransient;
    self.helpPopover.contentViewController = controller;
    [self.helpPopover showRelativeToRect: sender.bounds ofView: sender preferredEdge: NSRectEdgeMaxY];
}

// Edit…, Skip a Day ▸, Turn On/Off, and (for the context menu) Remove
- (void)addActionsForSchedule:(NSDictionary*)schedule toMenu:(NSMenu*)menu includeRemove:(BOOL)includeRemove {
    NSDate* now = [NSDate date];
    BOOL running = [SCScheduleUtilities scheduleIsActive: schedule atDate: now];
    BOOL oneOff = [SCScheduleUtilities isOneOffSchedule: schedule];
    BOOL enabled = [schedule[SCScheduleKeyEnabled] boolValue];

    NSMenuItem* edit = [[NSMenuItem alloc] initWithTitle: @"Edit…" action: @selector(editSelected:) keyEquivalent: @""];
    edit.target = self;
    edit.representedObject = schedule;
    [menu addItem: edit];

    if (!oneOff && enabled) {
        NSMenuItem* skip = [[NSMenuItem alloc] initWithTitle: @"Skip a Day" action: nil keyEquivalent: @""];
        skip.submenu = [self skipMenuForSchedule: schedule atDate: now];
        [menu addItem: skip];
    }

    NSMenuItem* toggle = [[NSMenuItem alloc] initWithTitle: enabled ? @"Turn Off" : @"Turn On" action: @selector(toggleFromMenu:) keyEquivalent: @""];
    toggle.target = self;
    toggle.representedObject = schedule;
    toggle.enabled = !(running && enabled);
    [menu addItem: toggle];

    if (includeRemove) {
        [menu addItem: [NSMenuItem separatorItem]];
        NSMenuItem* remove = [[NSMenuItem alloc] initWithTitle: @"Remove…" action: @selector(removeSchedule:) keyEquivalent: @""];
        remove.target = self;
        remove.representedObject = schedule;
        remove.enabled = !running;
        [menu addItem: remove];
    }
    for (NSMenuItem* item in menu.itemArray) {
        if (self.busy) item.enabled = NO;
    }
}

- (NSMenu*)skipMenuForSchedule:(NSDictionary*)schedule atDate:(NSDate*)now {
    NSMenu* menu = [NSMenu new];
    menu.autoenablesItems = NO;
    NSDate* lockDate = [now dateByAddingTimeInterval: SCScheduleChangeNoticeMinutes * 60];
    NSDateFormatter* dayFormatter = [NSDateFormatter new];
    dayFormatter.dateFormat = [NSDateFormatter dateFormatFromTemplate: @"EEEMMMd" options: 0 locale: [NSLocale currentLocale]];
    NSUInteger count = 0;
    for (NSDictionary* occurrence in [SCScheduleUtilities occurrencesForSchedule: schedule overlappingFrom: now to: [now dateByAddingTimeInterval: 60 * 24 * 60 * 60]]) {
        NSDate* start = occurrence[SCOccurrenceKeyStart];
        if ([start compare: now] != NSOrderedDescending) continue; // running: can't be skipped
        BOOL skipped = [occurrence[SCOccurrenceKeySkipped] boolValue];
        NSMenuItem* item = [[NSMenuItem alloc] initWithTitle: [NSString stringWithFormat: @"%@, %@", [dayFormatter stringFromDate: start], SCTimeRangeString(start, occurrence[SCOccurrenceKeyEnd])]
                                                      action: @selector(toggleSkip:) keyEquivalent: @""];
        item.target = self;
        item.state = skipped ? NSControlStateValueOn : NSControlStateValueOff;
        if (!skipped && [start compare: lockDate] == NSOrderedAscending) {
            item.image = [NSImage imageWithSystemSymbolName: @"lock.fill" accessibilityDescription: @"Needs your password"];
            item.toolTip = @"Starts within 12 hours, so skipping it needs your password.";
        }
        item.representedObject = @{ @"id": schedule[SCScheduleKeyID], @"date": occurrence[SCOccurrenceKeyDate], @"skip": @(!skipped) };
        [menu addItem: item];
        if (++count >= 14) break;
    }
    if (count == 0) {
        NSMenuItem* none = [[NSMenuItem alloc] initWithTitle: @"No upcoming days" action: nil keyEquivalent: @""];
        none.enabled = NO;
        [menu addItem: none];
    }
    return menu;
}

- (IBAction)editSelected:(NSMenuItem*)item {
    NSDictionary* schedule = item.representedObject;
    if (schedule == nil) return;
    [self selectRowForScheduleID: schedule[SCScheduleKeyID]];
    [self editSchedule: nil];
}

- (IBAction)toggleFromMenu:(NSMenuItem*)item {
    NSDictionary* schedule = item.representedObject;
    if (self.busy || schedule == nil) return;
    NSMutableDictionary* changed = [schedule mutableCopy];
    changed[SCScheduleKeyEnabled] = @(![schedule[SCScheduleKeyEnabled] boolValue]);
    [self replaceSchedule: schedule with: changed];
}

// right-click on a row
- (void)menuNeedsUpdate:(NSMenu*)menu {
    [menu removeAllItems];
    NSDictionary* schedule = [self scheduleAtRow: self.tableView.clickedRow];
    if (schedule == nil) return;
    menu.autoenablesItems = NO;
    [self addActionsForSchedule: schedule toMenu: menu includeRemove: YES];
}

#pragma mark Table

- (NSInteger)numberOfRowsInTableView:(NSTableView*)tableView {
    return (NSInteger)self.rows.count;
}

- (BOOL)tableView:(NSTableView*)tableView isGroupRow:(NSInteger)row {
    return [self.rows[(NSUInteger)row] isKindOfClass: [NSString class]];
}

- (CGFloat)tableView:(NSTableView*)tableView heightOfRow:(NSInteger)row {
    return [self tableView: tableView isGroupRow: row] ? 28 : 44;
}

- (BOOL)tableView:(NSTableView*)tableView shouldSelectRow:(NSInteger)row {
    return ![self tableView: tableView isGroupRow: row];
}

// "Weekdays · 9:00 – 11:30 AM" or "Tue, Nov 24 · 2:00 – 4:00 PM"
- (NSString*)detailForSchedule:(NSDictionary*)schedule {
    NSInteger startMinute = [schedule[SCScheduleKeyStartMinute] integerValue];
    NSInteger endMinute = [schedule[SCScheduleKeyEndMinute] integerValue];
    NSDate* day = [SCScheduleUtilities isOneOffSchedule: schedule] ? [SCScheduleUtilities dateForDateString: schedule[SCScheduleKeyDate]] : nil;
    NSDate* base = day ?: [SCLocalCalendar() startOfDayForDate: [NSDate date]];
    NSDate* start = [base dateByAddingTimeInterval: startMinute * 60];
    NSDate* end = [base dateByAddingTimeInterval: (endMinute + (endMinute <= startMinute ? kMinutesPerDay : 0)) * 60];
    NSString* time = SCTimeRangeString(start, end);
    if (day != nil) {
        NSDateFormatter* formatter = [NSDateFormatter new];
        formatter.dateFormat = [NSDateFormatter dateFormatFromTemplate: @"EEEMMMd" options: 0 locale: [NSLocale currentLocale]];
        return [NSString stringWithFormat: @"%@ · %@", [formatter stringFromDate: day], time];
    }
    NSString* detail = [NSString stringWithFormat: @"%@ · %@", [SCScheduleUtilities daysDescriptionForSchedule: schedule], time];
    NSUInteger skips = [SCScheduleUtilities skipDatesForSchedule: schedule].count;
    if (skips > 0) detail = [detail stringByAppendingFormat: @" · %lu skipped", (unsigned long)skips];
    return detail;
}

- (NSView*)tableView:(NSTableView*)tableView viewForTableColumn:(NSTableColumn*)tableColumn row:(NSInteger)row {
    id item = self.rows[(NSUInteger)row];
    if ([item isKindOfClass: [NSString class]]) {
        NSTableCellView* header = [tableView makeViewWithIdentifier: @"header" owner: self];
        if (header == nil) {
            header = [NSTableCellView new];
            header.identifier = @"header";
            NSTextField* label = SCLabel(@"", 11, NSFontWeightSemibold, [NSColor secondaryLabelColor]);
            label.translatesAutoresizingMaskIntoConstraints = NO;
            [header addSubview: label];
            [label.leadingAnchor constraintEqualToAnchor: header.leadingAnchor constant: 4].active = YES;
            [label.bottomAnchor constraintEqualToAnchor: header.bottomAnchor constant: -4].active = YES;
            header.textField = label;
        }
        header.textField.stringValue = item;
        return header;
    }

    NSDictionary* schedule = item;
    SCScheduleCellView* cell = [tableView makeViewWithIdentifier: @"schedule" owner: self];
    if (cell == nil) {
        cell = [SCScheduleCellView new];
        cell.identifier = @"schedule";
        cell.toggle.target = self;
        cell.toggle.action = @selector(toggleEnabled:);
    }

    NSDate* now = [NSDate date];
    BOOL enabled = [schedule[SCScheduleKeyEnabled] boolValue];
    NSDate* activeEnd = [SCScheduleUtilities activeWindowEndForSchedule: schedule atDate: now];
    NSDate* lockDate = [SCScheduleUtilities lockDateForSchedule: schedule atDate: now];
    BOOL locked = enabled && lockDate != nil && [lockDate compare: now] != NSOrderedDescending;

    cell.titleLabel.stringValue = SCTitleForSchedule(schedule);
    cell.titleLabel.textColor = enabled ? [NSColor labelColor] : [NSColor secondaryLabelColor];
    cell.detailLabel.stringValue = [self detailForSchedule: schedule];
    NSColor* color = SCColorForSchedule(schedule);
    cell.dot.layer.backgroundColor = (enabled ? color : [color colorWithAlphaComponent: 0.35]).CGColor;

    NSString* status = @"";
    NSString* statusTip = nil;
    if (!enabled) {
        status = @"Off";
    } else if (activeEnd != nil) {
        // within the next day the time alone is unambiguous
        NSDateFormatter* time = [NSDateFormatter new];
        time.dateStyle = NSDateFormatterNoStyle;
        time.timeStyle = NSDateFormatterShortStyle;
        NSString* until = [activeEnd timeIntervalSinceDate: now] < 20 * 60 * 60 ? [time stringFromDate: activeEnd] : SCWhenString(activeEnd, now);
        status = [NSString stringWithFormat: @"Until %@", until];
        statusTip = @"Running. It can't be turned off, removed or shortened until it ends.";
    } else {
        // a one-off's row already says when; a weekly schedule's says which days, so show its next one
        NSDate* next = [SCScheduleUtilities isOneOffSchedule: schedule] ? nil : [SCScheduleUtilities nextWindowStartForSchedule: schedule afterDate: now];
        if (next != nil) status = SCWhenString(next, now);
        statusTip = locked ? [NSString stringWithFormat: @"Starts within %ld hours, so loosening it needs your password.", (long)(SCScheduleChangeNoticeMinutes / 60)]
                           : (lockDate != nil ? [NSString stringWithFormat: @"No password needed to change it until %@.", SCWhenString(lockDate, now)] : nil);
    }
    cell.statusLabel.stringValue = status;
    cell.statusLabel.textColor = activeEnd != nil ? [NSColor labelColor] : [NSColor secondaryLabelColor];
    cell.statusLabel.toolTip = statusTip;
    cell.lockIcon.hidden = !locked;
    cell.lockIcon.toolTip = statusTip;

    cell.toggle.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;
    cell.toggle.enabled = !self.busy && !(activeEnd != nil && enabled);
    cell.toggle.toolTip = activeEnd != nil ? @"Running. You can turn it off after it ends." : nil;
    cell.toggle.accessibilityLabel = [NSString stringWithFormat: @"%@ on", SCTitleForSchedule(schedule)];
    return cell;
}

- (void)tableViewSelectionDidChange:(NSNotification*)notification {
    [self updateButtons];
}

@end
