//
//  CalendarPanelController.m
//  SelfControl
//
//  fork: the menu bar panel. It opens on today's timeline; Day | Week switches to the whole week.
//

#import "CalendarPanelController.h"
#import "SCWeekCalendarView.h"
#import "SCScheduleUtilities.h"
#import "SCBlockHistory.h"
#import "SCSettings.h"
#import "SCUIUtilities.h"
#import "SCXPCClient.h"

typedef NS_ENUM(NSInteger, SCPanelMode) {
    SCPanelModeDay = 0,
    SCPanelModeWeek = 1,
};

static CGFloat const kDayWidth = 340;
static CGFloat const kWeekWidth = 760;
static CGFloat const kPanelHeight = 560;
static CGFloat const kMargin = 14;
static CGFloat const kCalendarTop = 86;
static CGFloat const kWeekHeaderHeight = 26;
static CGFloat const kGutterWidth = 48;
static CGFloat const kHourHeight = 40;
static NSString* const kQuickBlockName = @"Quick block";
static NSString* const kNewBlockDefaultName = @"Focus";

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

// in the current time zone: never keep one of these across a time zone change (see -[CalendarPanelController calendar])
static NSCalendar* SCPanelCalendar(void) {
    NSCalendar* calendar = [SCScheduleUtilities currentCalendar];
    calendar.locale = [NSLocale currentLocale];
    calendar.firstWeekday = [NSCalendar currentCalendar].firstWeekday;
    return calendar;
}

static NSInteger SCMinuteOfDay(NSDate* date, NSCalendar* calendar) {
    NSDateComponents* comps = [calendar components: NSCalendarUnitHour | NSCalendarUnitMinute fromDate: date];
    return comps.hour * 60 + comps.minute;
}

static NSTextField* SCLabel(NSString* text, CGFloat size, NSFontWeight weight, NSColor* color) {
    NSTextField* label = [NSTextField labelWithString: text];
    label.font = [NSFont systemFontOfSize: size weight: weight];
    label.textColor = color;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    return label;
}

static NSString* SCTimeRange(NSDate* start, NSDate* end) {
    return SCTimeRangeString(start, end);
}

#pragma mark - Small views

@interface SCPanelRootView : NSView
@property (nonatomic, copy, nullable) BOOL (^onKey)(NSEvent* event);
@property (nonatomic, copy, nullable) void (^onResize)(void);
@end

@implementation SCPanelRootView
- (BOOL)isFlipped { return YES; }
// the popover resizes us (e.g. day -> week); lay everything out again
- (void)resizeSubviewsWithOldSize:(NSSize)oldSize {
    if (self.onResize) self.onResize(); else [super resizeSubviewsWithOldSize: oldSize];
}
- (BOOL)acceptsFirstResponder { return YES; }
- (void)keyDown:(NSEvent*)event {
    if (self.onKey == nil || !self.onKey(event)) [super keyDown: event];
}
- (BOOL)performKeyEquivalent:(NSEvent*)event {
    if ((event.modifierFlags & NSEventModifierFlagCommand) && self.onKey != nil && self.onKey(event)) return YES;
    return [super performKeyEquivalent: event];
}
@end

// a label that lets clicks through to the calendar underneath
@interface SCPassthroughLabel : NSTextField
@end
@implementation SCPassthroughLabel
- (NSView*)hitTest:(NSPoint)point { return nil; }
@end

// a leading-aligned stack's fitting size leaves out its trailing inset, so popovers get a fixed content width
static NSSize SCStackSize(NSStackView* stack, CGFloat contentWidth) {
    [stack layoutSubtreeIfNeeded];
    return NSMakeSize(contentWidth + stack.edgeInsets.left + stack.edgeInsets.right, stack.fittingSize.height);
}

static NSViewController* SCStackController(NSStackView* stack, CGFloat contentWidth) {
    NSViewController* controller = [NSViewController new];
    controller.view = stack;
    controller.preferredContentSize = SCStackSize(stack, contentWidth);
    return controller;
}

static NSStackView* SCFormStack(void) {
    NSStackView* stack = [NSStackView stackViewWithViews: @[]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 8;
    stack.edgeInsets = NSEdgeInsetsMake(14, 14, 14, 14);
    return stack;
}

// Cancel + default button, right-aligned
static NSStackView* SCButtonRow(NSButton* cancel, NSButton* confirm, CGFloat width) {
    NSView* spacer = [NSView new];
    [spacer setContentHuggingPriority: NSLayoutPriorityDefaultLow forOrientation: NSLayoutConstraintOrientationHorizontal];
    NSStackView* row = [NSStackView stackViewWithViews: @[spacer, cancel, confirm]];
    row.spacing = 8;
    [row.widthAnchor constraintEqualToConstant: width].active = YES;
    return row;
}

#pragma mark - New block form

@interface SCNewBlockViewController : NSViewController
@property (nonatomic, strong) NSDate* start;
@property (nonatomic, strong) NSDate* end;
@property (nonatomic, copy) NSArray<NSString*>* defaultSites;
@property (nonatomic, copy, nullable) void (^onAdd)(NSString* name, BOOL repeatWeekly, NSArray<NSString*>* sites);
@property (nonatomic, copy, nullable) void (^onCancel)(void);
- (void)setBusy:(BOOL)busy;
- (void)showProblem:(NSString*)problem;
@end

@implementation SCNewBlockViewController {
    NSStackView* _stack;
    NSTextField* _nameField;
    NSButton* _repeatCheckbox;
    NSButton* _sitesToggle;
    NSScrollView* _sitesScroll;
    NSTextView* _sitesView;
    NSTextField* _footnote;
    NSButton* _addButton;
    NSButton* _cancelButton;
}

static CGFloat const kFormWidth = 252;

- (void)loadView {
    _stack = SCFormStack();

    _nameField = [NSTextField textFieldWithString: @""];
    _nameField.placeholderString = kNewBlockDefaultName;
    _nameField.font = [NSFont systemFontOfSize: 13];
    [_nameField.widthAnchor constraintEqualToConstant: kFormWidth].active = YES;
    [_stack addArrangedSubview: _nameField];

    NSString* when = [NSString stringWithFormat: @"%@ · %@", [CalendarPanelController dayStringForDate: self.start atDate: [NSDate date]], SCTimeRange(self.start, self.end)];
    NSTextField* whenLabel = SCLabel(when, 11, NSFontWeightRegular, [NSColor secondaryLabelColor]);
    [_stack addArrangedSubview: whenLabel];
    [_stack setCustomSpacing: 12 afterView: whenLabel];

    NSDateFormatter* weekday = [NSDateFormatter new];
    weekday.dateFormat = @"EEEE";
    _repeatCheckbox = [NSButton checkboxWithTitle: [NSString stringWithFormat: @"Repeat every %@", [weekday stringFromDate: self.start]] target: nil action: nil];
    [_stack addArrangedSubview: _repeatCheckbox];

    // sites: collapsed to a count, since they're usually just the blocklist
    _sitesToggle = [NSButton buttonWithTitle: @"" target: self action: @selector(toggleSites:)];
    _sitesToggle.bordered = NO;
    _sitesToggle.imagePosition = NSImageLeading;
    _sitesToggle.font = [NSFont systemFontOfSize: 13];
    [_stack addArrangedSubview: _sitesToggle];

    _sitesScroll = [[NSScrollView alloc] initWithFrame: NSMakeRect(0, 0, kFormWidth, 88)];
    _sitesScroll.hasVerticalScroller = YES;
    _sitesScroll.borderType = NSBezelBorder;
    _sitesView = [[NSTextView alloc] initWithFrame: NSMakeRect(0, 0, _sitesScroll.contentSize.width, _sitesScroll.contentSize.height)];
    _sitesView.font = [NSFont systemFontOfSize: 12];
    _sitesView.autoresizingMask = NSViewWidthSizable;
    _sitesView.richText = NO;
    _sitesView.automaticQuoteSubstitutionEnabled = NO;
    _sitesView.automaticDashSubstitutionEnabled = NO;
    _sitesView.automaticTextReplacementEnabled = NO;
    _sitesView.automaticSpellingCorrectionEnabled = NO;
    _sitesView.automaticLinkDetectionEnabled = NO;
    _sitesView.textContainerInset = NSMakeSize(2, 4);
    _sitesView.string = [self.defaultSites componentsJoinedByString: @"\n"];
    _sitesScroll.documentView = _sitesView;
    [_sitesScroll.widthAnchor constraintEqualToConstant: kFormWidth].active = YES;
    [_sitesScroll.heightAnchor constraintEqualToConstant: 88].active = YES;
    [_stack addArrangedSubview: _sitesScroll];

    _footnote = [NSTextField wrappingLabelWithString: @""];
    _footnote.font = [NSFont systemFontOfSize: 11];
    _footnote.textColor = [NSColor secondaryLabelColor];
    _footnote.preferredMaxLayoutWidth = kFormWidth;
    [_footnote.widthAnchor constraintLessThanOrEqualToConstant: kFormWidth].active = YES;
    [_stack addArrangedSubview: _footnote];

    _cancelButton = [NSButton buttonWithTitle: @"Cancel" target: self action: @selector(cancel:)];
    _cancelButton.keyEquivalent = @"\033";
    _addButton = [NSButton buttonWithTitle: @"Add" target: self action: @selector(add:)];
    _addButton.keyEquivalent = @"\r";
    NSStackView* buttons = SCButtonRow(_cancelButton, _addButton, kFormWidth);
    [_stack addArrangedSubview: buttons];
    [_stack setCustomSpacing: 14 afterView: _footnote];
    [_stack setCustomSpacing: 14 afterView: _sitesScroll];

    // only what changes the decision: a password, or a block that locks the moment it's added
    NSDate* now = [NSDate date];
    if ([self.end timeIntervalSinceDate: self.start] > SCPasswordlessMaxMinutes * 60) {
        _footnote.stringValue = [NSString stringWithFormat: @"Longer than %ld hours, so adding it needs your password.", (long)(SCPasswordlessMaxMinutes / 60)];
    } else if ([self.start timeIntervalSinceDate: now] < SCScheduleChangeNoticeMinutes * 60) {
        _footnote.stringValue = @"Once added, removing it needs your password.";
    }
    _footnote.hidden = _footnote.stringValue.length == 0;

    self.view = _stack;
    [self setSitesExpanded: self.defaultSites.count == 0];
}

- (void)viewDidAppear {
    [super viewDidAppear];
    [self.view.window makeFirstResponder: self.defaultSites.count == 0 ? _sitesView : _nameField];
}

- (NSArray<NSString*>*)enteredSites {
    NSMutableOrderedSet* sites = [NSMutableOrderedSet orderedSet];
    for (NSString* line in [_sitesView.string componentsSeparatedByCharactersInSet: [NSCharacterSet newlineCharacterSet]]) {
        [sites addObjectsFromArray: [SCMiscUtilities cleanBlocklistEntry: line]];
    }
    return sites.array;
}

- (void)setSitesExpanded:(BOOL)expanded {
    _sitesScroll.hidden = !expanded;
    NSUInteger count = [self enteredSites].count;
    _sitesToggle.title = [NSString stringWithFormat: @"Blocks %lu site%@", (unsigned long)count, count == 1 ? @"" : @"s"];
    NSImage* chevron = [NSImage imageWithSystemSymbolName: expanded ? @"chevron.down" : @"chevron.right" accessibilityDescription: nil];
    _sitesToggle.image = [chevron imageWithSymbolConfiguration: [NSImageSymbolConfiguration configurationWithPointSize: 9 weight: NSFontWeightSemibold]];
    _sitesToggle.contentTintColor = [NSColor secondaryLabelColor];
    self.preferredContentSize = SCStackSize(_stack, kFormWidth);
}

- (IBAction)toggleSites:(id)sender {
    [self setSitesExpanded: _sitesScroll.hidden];
    if (!_sitesScroll.hidden) [self.view.window makeFirstResponder: _sitesView];
}

- (void)showProblem:(NSString*)problem {
    _footnote.stringValue = problem;
    _footnote.textColor = [NSColor systemRedColor];
    _footnote.hidden = NO;
    self.preferredContentSize = SCStackSize(_stack, kFormWidth);
}

- (void)setBusy:(BOOL)busy {
    _addButton.enabled = !busy;
    _cancelButton.enabled = !busy;
}

- (IBAction)add:(id)sender {
    [self.view.window makeFirstResponder: nil];
    NSArray* sites = [self enteredSites];
    if (sites.count == 0) {
        [self setSitesExpanded: YES];
        [self showProblem: @"Add at least one site."];
        return;
    }
    NSString* name = [_nameField.stringValue stringByTrimmingCharactersInSet: [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (name.length == 0) name = kNewBlockDefaultName;
    if (self.onAdd) self.onAdd(name, _repeatCheckbox.state == NSControlStateValueOn, sites);
}

- (IBAction)cancel:(id)sender {
    if (self.onCancel) self.onCancel();
}

@end

#pragma mark - "Until…" form

@interface SCUntilViewController : NSViewController
@property (nonatomic, assign) BOOL extending; // a block is running: this extends it
@property (nonatomic, strong) NSDate* initialDate;
@property (nonatomic, strong) NSDate* minimumDate;
@property (nonatomic, copy, nullable) void (^onConfirm)(NSDate* end);
@property (nonatomic, copy, nullable) void (^onCancel)(void);
@end

@implementation SCUntilViewController {
    NSDatePicker* _picker;
    NSTextField* _summary;
    NSButton* _confirm;
}

- (void)loadView {
    NSStackView* stack = SCFormStack();
    CGFloat width = 220;

    NSTextField* label = SCLabel(self.extending ? @"Extend until" : @"Block until", 13, NSFontWeightRegular, [NSColor labelColor]);
    _picker = [NSDatePicker new];
    NSCalendar* calendar = SCPanelCalendar();
    _picker.calendar = calendar;
    _picker.timeZone = calendar.timeZone;
    _picker.datePickerStyle = NSDatePickerStyleTextFieldAndStepper;
    _picker.datePickerElements = NSDatePickerElementFlagHourMinute;
    _picker.dateValue = self.initialDate;
    _picker.target = self;
    _picker.action = @selector(pickerChanged:);
    NSStackView* row = [NSStackView stackViewWithViews: @[label, _picker]];
    row.spacing = 8;
    [stack addArrangedSubview: row];

    _summary = SCLabel(@"", 11, NSFontWeightRegular, [NSColor secondaryLabelColor]);
    [stack addArrangedSubview: _summary];

    NSButton* cancel = [NSButton buttonWithTitle: @"Cancel" target: self action: @selector(cancel:)];
    cancel.keyEquivalent = @"\033";
    _confirm = [NSButton buttonWithTitle: self.extending ? @"Extend" : @"Start" target: self action: @selector(confirm:)];
    _confirm.keyEquivalent = @"\r";
    NSStackView* buttons = SCButtonRow(cancel, _confirm, width);
    [stack addArrangedSubview: buttons];
    [stack setCustomSpacing: 14 afterView: _summary];

    self.view = stack;
    [self pickerChanged: nil];
    self.preferredContentSize = SCStackSize(stack, width);
}

// the next time the picked wall-clock time comes around
- (NSDate*)chosenDate {
    NSCalendar* calendar = SCPanelCalendar();
    NSDate* now = [NSDate date];
    NSDateComponents* picked = [calendar components: NSCalendarUnitHour | NSCalendarUnitMinute fromDate: _picker.dateValue];
    NSDateComponents* comps = [calendar components: NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay fromDate: now];
    comps.hour = picked.hour;
    comps.minute = picked.minute;
    NSDate* date = [calendar dateFromComponents: comps];
    if ([date compare: now] != NSOrderedDescending) date = [calendar dateByAddingUnit: NSCalendarUnitDay value: 1 toDate: date options: 0];
    return date;
}

- (IBAction)pickerChanged:(id)sender {
    NSDate* date = [self chosenDate];
    BOOL tooEarly = self.minimumDate != nil && [date compare: self.minimumDate] != NSOrderedDescending;
    _confirm.enabled = !tooEarly;
    _summary.stringValue = tooEarly ? @"The block already runs past then"
                                    : [@"In " stringByAppendingString: [CalendarPanelController durationStringFrom: [NSDate date] to: date]];
}

- (IBAction)confirm:(id)sender {
    if (self.onConfirm) self.onConfirm([self chosenDate]);
}

- (IBAction)cancel:(id)sender {
    if (self.onCancel) self.onCancel();
}

@end

#pragma mark - Panel

@interface CalendarPanelController () <SCWeekCalendarViewDelegate, NSPopoverDelegate>

@property (nonatomic, strong) SCXPCClient* xpc;
@property (nonatomic, weak) id<SCMenuBarTarget> target;
// always in the current time zone: the menu bar app runs for days, and the Mac's time zone can change meanwhile
@property (nonatomic, readonly) NSCalendar* calendar;

@property (nonatomic, copy) NSArray<NSDictionary*>* schedules;
@property (nonatomic, assign) BOOL blockRunning;
@property (nonatomic, strong, nullable) NSDate* blockEnd;
@property (nonatomic, assign) BOOL busy;
@property (nonatomic, assign) SCPanelMode mode;
@property (nonatomic, strong) NSDate* selectedDay; // local midnight; week view shows the week containing it

@property (nonatomic, strong) NSImageView* statusIcon;
@property (nonatomic, strong) NSTextField* statusTitle;
@property (nonatomic, strong) NSTextField* statusDetail;
@property (nonatomic, strong) NSPopUpButton* actionButton;
@property (nonatomic, assign) NSInteger actionMenuState; // -1 unbuilt, 0 idle, 1 running
@property (nonatomic, strong) NSButton* moreButton;
@property (nonatomic, strong) NSProgressIndicator* spinner;
@property (nonatomic, strong) NSButton* previousButton;
@property (nonatomic, strong) NSButton* nextButton;
@property (nonatomic, strong) NSTextField* dateLabel;
@property (nonatomic, strong) NSButton* todayButton;
@property (nonatomic, strong) NSSegmentedControl* modeControl;
@property (nonatomic, strong) NSBox* calendarRule;
@property (nonatomic, strong) SCWeekHeaderView* headerView;
@property (nonatomic, strong) NSScrollView* scrollView;
@property (nonatomic, strong) SCWeekCalendarView* calendarView;
@property (nonatomic, strong) SCPassthroughLabel* emptyLabel;
@property (nonatomic, strong, nullable) NSTimer* refreshTimer;

@property (nonatomic, strong, nullable) NSPopover* childPopover;
@property (nonatomic, strong, nullable) SCNewBlockViewController* draftForm;
@property (nonatomic, strong, nullable) NSPopover* notePopover;
@property (nonatomic, strong, nullable) NSTimer* noteTimer;

@end

@implementation CalendarPanelController

@synthesize calendar = _calendar;

- (instancetype)initWithXPCClient:(SCXPCClient*)xpc target:(id<SCMenuBarTarget>)target {
    if (self = [super initWithNibName: nil bundle: nil]) {
        _xpc = xpc;
        _target = target;
        _calendar = SCPanelCalendar();
        _schedules = @[];
        _selectedDay = [_calendar startOfDayForDate: [NSDate date]];
        _actionMenuState = -1;
        [[NSNotificationCenter defaultCenter] addObserver: self selector: @selector(timeZoneChanged:)
                                                     name: NSSystemTimeZoneDidChangeNotification object: nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver: self];
    [_refreshTimer invalidate];
    [_noteTimer invalidate];
}

- (NSCalendar*)calendar {
    NSTimeZone* zone = [SCScheduleUtilities currentTimeZone];
    if (![_calendar.timeZone isEqualToTimeZone: zone]) {
        NSCalendar* previous = _calendar;
        _calendar = SCPanelCalendar();
        // keep the same day selected: it's stored as that day's midnight in the old zone
        if (_selectedDay != nil) {
            NSDateComponents* day = [previous components: NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay fromDate: _selectedDay];
            _selectedDay = [_calendar dateFromComponents: day] ?: [_calendar startOfDayForDate: [NSDate date]];
        }
    }
    return _calendar;
}

- (void)timeZoneChanged:(NSNotification*)note {
    if (self.isViewLoaded) [self refresh];
}

#pragma mark Building

- (void)loadView {
    SCPanelRootView* root = [[SCPanelRootView alloc] initWithFrame: NSMakeRect(0, 0, kDayWidth, kPanelHeight)];
    __weak typeof(self) weakSelf = self;
    root.onKey = ^BOOL(NSEvent* event) { return [weakSelf handleKey: event]; };
    root.onResize = ^{ [weakSelf layoutPanel]; };

    // status
    self.statusIcon = [NSImageView new];
    self.statusIcon.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize: 15 weight: NSFontWeightMedium];
    [root addSubview: self.statusIcon];
    self.statusTitle = SCLabel(@"", 13, NSFontWeightSemibold, [NSColor labelColor]);
    [root addSubview: self.statusTitle];
    self.statusDetail = SCLabel(@"", 11, NSFontWeightRegular, [NSColor secondaryLabelColor]);
    self.statusDetail.font = [NSFont monospacedDigitSystemFontOfSize: 11 weight: NSFontWeightRegular];
    [root addSubview: self.statusDetail];

    self.actionButton = [[NSPopUpButton alloc] initWithFrame: NSZeroRect pullsDown: YES];
    [root addSubview: self.actionButton];

    self.moreButton = [NSButton buttonWithImage: [NSImage imageWithSystemSymbolName: @"ellipsis.circle" accessibilityDescription: @"More"]
                                         target: self action: @selector(showMoreMenu:)];
    self.moreButton.bordered = NO;
    self.moreButton.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize: 15 weight: NSFontWeightRegular];
    self.moreButton.contentTintColor = [NSColor secondaryLabelColor];
    self.moreButton.toolTip = @"More";
    [root addSubview: self.moreButton];

    self.spinner = [NSProgressIndicator new];
    self.spinner.style = NSProgressIndicatorStyleSpinning;
    self.spinner.controlSize = NSControlSizeSmall;
    self.spinner.displayedWhenStopped = NO;
    [root addSubview: self.spinner];

    // navigation
    self.previousButton = [self chevronButton: @"chevron.left" label: @"Previous" action: @selector(previous:)];
    [root addSubview: self.previousButton];
    self.nextButton = [self chevronButton: @"chevron.right" label: @"Next" action: @selector(next:)];
    [root addSubview: self.nextButton];
    self.dateLabel = SCLabel(@"", 13, NSFontWeightSemibold, [NSColor labelColor]);
    [root addSubview: self.dateLabel];

    self.todayButton = [NSButton buttonWithTitle: @"Today" target: self action: @selector(today:)];
    self.todayButton.controlSize = NSControlSizeSmall;
    self.todayButton.font = [NSFont systemFontOfSize: [NSFont smallSystemFontSize]];
    [root addSubview: self.todayButton];

    self.modeControl = [NSSegmentedControl segmentedControlWithLabels: @[@"Day", @"Week"]
                                                         trackingMode: NSSegmentSwitchTrackingSelectOne
                                                               target: self
                                                               action: @selector(modeChanged:)];
    self.modeControl.controlSize = NSControlSizeSmall;
    self.modeControl.font = [NSFont systemFontOfSize: [NSFont smallSystemFontSize]];
    self.modeControl.selectedSegment = SCPanelModeDay;
    [self.modeControl setToolTip: @"Day (⌘1)" forSegment: 0];
    [self.modeControl setToolTip: @"Week (⌘2)" forSegment: 1];
    [root addSubview: self.modeControl];

    // calendar
    self.calendarRule = [NSBox new];
    self.calendarRule.boxType = NSBoxSeparator;
    [root addSubview: self.calendarRule];

    self.headerView = [SCWeekHeaderView new];
    self.headerView.gutterWidth = kGutterWidth;
    self.headerView.onSelectDay = ^(NSDate* day) {
        weakSelf.selectedDay = day;
        [weakSelf setMode: SCPanelModeDay];
    };
    [root addSubview: self.headerView];

    self.scrollView = [NSScrollView new];
    self.scrollView.hasVerticalScroller = YES;
    self.scrollView.autohidesScrollers = YES;
    self.scrollView.borderType = NSNoBorder;
    self.scrollView.drawsBackground = NO;
    self.calendarView = [[SCWeekCalendarView alloc] initWithFrame: NSMakeRect(0, 0, kDayWidth, 24 * kHourHeight)];
    self.calendarView.hourHeight = kHourHeight;
    self.calendarView.gutterWidth = kGutterWidth;
    self.calendarView.dayCount = 1;
    self.calendarView.delegate = self;
    self.scrollView.documentView = self.calendarView;
    [root addSubview: self.scrollView];

    self.emptyLabel = [SCPassthroughLabel labelWithString: @"Drag to add a block"];
    self.emptyLabel.font = [NSFont systemFontOfSize: 13];
    self.emptyLabel.textColor = [NSColor tertiaryLabelColor];
    self.emptyLabel.alignment = NSTextAlignmentCenter;
    [root addSubview: self.emptyLabel];

    self.view = root;
    self.preferredContentSize = NSMakeSize(kDayWidth, kPanelHeight);
    [self refresh];
    [self layoutPanel];
}

- (NSButton*)chevronButton:(NSString*)symbol label:(NSString*)label action:(SEL)action {
    NSButton* button = [NSButton buttonWithImage: [NSImage imageWithSystemSymbolName: symbol accessibilityDescription: label] target: self action: action];
    button.bordered = NO;
    button.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize: 13 weight: NSFontWeightMedium];
    button.contentTintColor = [NSColor secondaryLabelColor];
    return button;
}

- (void)viewDidLayout {
    [super viewDidLayout];
    [self layoutPanel];
}

- (void)layoutPanel {
    CGFloat width = NSWidth(self.view.bounds);
    CGFloat height = NSHeight(self.view.bounds);

    // status row: icon and two lines of text on the left, the actions on the right
    self.moreButton.frame = NSMakeRect(width - kMargin - 22, 15, 22, 22);
    [self.actionButton sizeToFit];
    NSSize action = self.actionButton.frame.size;
    self.actionButton.frame = NSMakeRect(NSMinX(self.moreButton.frame) - 8 - action.width, round(26 - action.height / 2), action.width, action.height);
    self.spinner.frame = NSMakeRect(NSMinX(self.actionButton.frame) - 22, 18, 16, 16);
    CGFloat textLeft = kMargin + 26;
    CGFloat textRight = NSMinX(self.actionButton.frame) - (self.busy ? 28 : 10);
    self.statusIcon.frame = NSMakeRect(kMargin, 15, 20, 20);
    self.statusTitle.frame = NSMakeRect(textLeft, 10, textRight - textLeft, 17);
    self.statusDetail.frame = NSMakeRect(textLeft, 27, textRight - textLeft, 15);

    // navigation row
    CGFloat navY = 52;
    self.previousButton.frame = NSMakeRect(kMargin - 5, navY, 22, 22);
    self.nextButton.frame = NSMakeRect(kMargin + 15, navY, 22, 22);
    [self.modeControl sizeToFit];
    NSSize mode = self.modeControl.frame.size;
    self.modeControl.frame = NSMakeRect(width - kMargin - mode.width, round(navY + 11 - mode.height / 2), mode.width, mode.height);
    [self.todayButton sizeToFit];
    NSSize today = self.todayButton.frame.size;
    self.todayButton.frame = NSMakeRect(NSMinX(self.modeControl.frame) - 8 - today.width, round(navY + 11 - today.height / 2), today.width, today.height);
    CGFloat labelLeft = kMargin + 42;
    CGFloat labelRight = (self.todayButton.hidden ? NSMinX(self.modeControl.frame) : NSMinX(self.todayButton.frame)) - 8;
    self.dateLabel.frame = NSMakeRect(labelLeft, navY + 2, labelRight - labelLeft, 18);

    // calendar fills the rest
    self.calendarRule.frame = NSMakeRect(0, kCalendarTop, width, 1);
    CGFloat top = kCalendarTop + 1;
    BOOL week = self.mode == SCPanelModeWeek;
    self.headerView.hidden = !week;
    if (week) {
        self.headerView.frame = NSMakeRect(0, top, width, kWeekHeaderHeight);
        top += kWeekHeaderHeight;
    }
    self.scrollView.frame = NSMakeRect(0, top, width, height - top);
    CGFloat contentWidth = self.scrollView.contentSize.width;
    if (NSWidth(self.calendarView.frame) != contentWidth) {
        [self.calendarView setFrameSize: NSMakeSize(contentWidth, 24 * kHourHeight)];
    }
    if (week) [self.headerView setFrameSize: NSMakeSize(contentWidth, kWeekHeaderHeight)];
    self.emptyLabel.frame = NSMakeRect(kGutterWidth, round(top + (height - top) / 2 - 10), contentWidth - kGutterWidth, 20);
}

- (void)viewWillAppear {
    [super viewWillAppear];
    __weak typeof(self) weakSelf = self;
    [self.refreshTimer invalidate];
    self.refreshTimer = [NSTimer scheduledTimerWithTimeInterval: 30 repeats: YES block:^(NSTimer* timer) {
        [weakSelf refresh];
    }];
    self.refreshTimer.tolerance = 5;
}

- (void)viewDidAppear {
    [super viewDidAppear];
    [self.view.window makeFirstResponder: self.view]; // arrow keys, T, ⌘1 / ⌘2
}

- (void)viewDidDisappear {
    [super viewDidDisappear];
    [self.refreshTimer invalidate];
    self.refreshTimer = nil;
    [self.childPopover close];
    [self.notePopover close];
}

- (void)prepareToShow {
    [self view]; // load it
    self.selectedDay = [self.calendar startOfDayForDate: [NSDate date]];
    [self setMode: SCPanelModeDay];
    [self refresh];
    [self scrollToBestTime];
}

#pragma mark Day and week

- (NSDate*)startOfWeekContaining:(NSDate*)date {
    NSDate* start = nil;
    [self.calendar rangeOfUnit: NSCalendarUnitWeekOfYear startDate: &start interval: NULL forDate: date];
    return start ?: [self.calendar startOfDayForDate: date];
}

- (NSDate*)firstDayShown {
    return self.mode == SCPanelModeWeek ? [self startOfWeekContaining: self.selectedDay] : self.selectedDay;
}

- (NSInteger)daysShown {
    return self.mode == SCPanelModeWeek ? 7 : 1;
}

- (void)setMode:(SCPanelMode)mode {
    BOOL changed = mode != _mode;
    _mode = mode;
    if (!self.isViewLoaded) return;
    self.modeControl.selectedSegment = mode;
    CGFloat scrollY = NSMinY(self.scrollView.contentView.bounds);
    self.calendarView.dayCount = [self daysShown];
    [self reloadEvents];
    if (changed) {
        self.preferredContentSize = NSMakeSize(mode == SCPanelModeWeek ? kWeekWidth : kDayWidth, kPanelHeight);
        [self layoutPanel];
        [self.calendarView scrollPoint: NSMakePoint(0, scrollY)];
    }
}

- (IBAction)modeChanged:(NSSegmentedControl*)sender {
    [self setMode: (SCPanelMode)sender.selectedSegment];
}

- (void)moveBy:(NSInteger)direction {
    NSInteger days = direction * [self daysShown];
    self.selectedDay = [self.calendar dateByAddingUnit: NSCalendarUnitDay value: days toDate: self.selectedDay options: 0];
    [self reloadEvents];
    if (self.mode == SCPanelModeDay) [self scrollToBestTime];
}

- (IBAction)previous:(id)sender { [self moveBy: -1]; }
- (IBAction)next:(id)sender { [self moveBy: 1]; }

- (IBAction)today:(id)sender {
    self.selectedDay = [self.calendar startOfDayForDate: [NSDate date]];
    [self reloadEvents];
    [self scrollToBestTime];
}

- (BOOL)handleKey:(NSEvent*)event {
    NSString* key = event.charactersIgnoringModifiers;
    if (key.length == 0) return NO;
    unichar c = [key characterAtIndex: 0];
    BOOL command = (event.modifierFlags & NSEventModifierFlagCommand) != 0;
    if (command && c == '1') { [self setMode: SCPanelModeDay]; return YES; }
    if (command && c == '2') { [self setMode: SCPanelModeWeek]; return YES; }
    if (command) return NO;
    if (c == NSLeftArrowFunctionKey) { [self previous: nil]; return YES; }
    if (c == NSRightArrowFunctionKey) { [self next: nil]; return YES; }
    if (c == 't' || c == 'T') { [self today: nil]; return YES; }
    return NO;
}

// today: a little before now; another day: just before its first block, or the start of the working day
- (void)scrollToBestTime {
    NSDate* now = [NSDate date];
    NSDate* first = [self firstDayShown];
    NSDate* end = [self.calendar dateByAddingUnit: NSCalendarUnitDay value: [self daysShown] toDate: first options: 0];
    CGFloat minute = 8 * 60;
    if ([now compare: first] != NSOrderedAscending && [now compare: end] == NSOrderedAscending) {
        minute = SCMinuteOfDay(now, self.calendar) - 90;
    } else {
        NSDate* earliest = nil;
        for (SCCalendarEvent* event in self.calendarView.events) {
            if ([event.start compare: first] == NSOrderedAscending) continue;
            if (earliest == nil || SCMinuteOfDay(event.start, self.calendar) < SCMinuteOfDay(earliest, self.calendar)) earliest = event.start;
        }
        if (earliest != nil) minute = SCMinuteOfDay(earliest, self.calendar) - 30;
    }
    CGFloat visible = self.scrollView.contentSize.height;
    // a little headroom so the first hour's label isn't cut in half
    CGFloat y = MIN([self.calendarView yForMinute: MAX(0, minute)] - 10, NSHeight(self.calendarView.frame) - visible);
    [self.calendarView scrollPoint: NSMakePoint(0, MAX(0, y))];
}

#pragma mark Data

- (void)refresh {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self refresh]; });
        return;
    }
    [self reloadStateReadingSchedules: YES];
}

// readSchedules: NO right after the daemon accepted a list, which the settings may not have caught up with yet
- (void)reloadStateReadingSchedules:(BOOL)readSchedules {
    [[SCSettings sharedSettings] reloadSettings];
    if (readSchedules && !self.busy) {
        id stored = [[SCSettings sharedSettings] valueForKey: @"Schedules"];
        self.schedules = [stored isKindOfClass: [NSArray class]] ? stored : @[];
    }
    self.blockRunning = [SCUIUtilities blockIsRunning];
    id end = [[SCSettings sharedSettings] valueForKey: @"BlockEndDate"];
    self.blockEnd = [end isKindOfClass: [NSDate class]] ? end : nil;
    if (!self.isViewLoaded) return;
    [self updateStatus];
    if (!self.busy) [self reloadEvents];
}

- (NSArray<NSString*>*)defaultSites {
    NSUserDefaults* defaults = [NSUserDefaults standardUserDefaults];
    // scheduled blocks are always blocklists, so only use the main list if it isn't an allowlist
    if ([defaults boolForKey: @"BlockAsWhitelist"]) return @[];
    return [SCMiscUtilities cleanBlocklist: [defaults arrayForKey: @"Blocklist"] ?: @[]];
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

- (NSString*)titleForSchedule:(NSDictionary*)schedule {
    return SCTitleForSchedule(schedule);
}

- (NSColor*)colorForSchedule:(NSDictionary*)schedule {
    return SCColorForSchedule(schedule);
}

- (void)reloadEvents {
    NSDate* now = [NSDate date];
    NSCalendar* calendar = self.calendar; // first: it moves selectedDay if the time zone changed
    NSDate* first = [self firstDayShown];
    NSDate* end = [calendar dateByAddingUnit: NSCalendarUnitDay value: [self daysShown] toDate: first options: 0];
    NSDate* noticeEnd = [now dateByAddingTimeInterval: SCScheduleChangeNoticeMinutes * 60];
    long noticeHours = (long)(SCScheduleChangeNoticeMinutes / 60);

    // What already happened comes from the daemon's history, so it stays put once it's over even if its schedule
    // is deleted or changed (one-offs are deleted as soon as they end). Before the history starts (or with an older
    // daemon that doesn't keep one) past windows are worked out from the schedules, as they always were.
    NSDictionary* history = [SCBlockHistory readHistory];
    NSDate* historySince = [SCBlockHistory sinceDateInHistory: history];

    NSMutableArray<SCCalendarEvent*>* events = [NSMutableArray array];
    NSMutableArray<NSArray<NSDate*>*>* runningWindows = [NSMutableArray array];
    NSDate* runningWindowsEnd = nil;
    for (NSDictionary* schedule in self.schedules) {
        if (![schedule isKindOfClass: [NSDictionary class]]) continue;
        NSString* title = [self titleForSchedule: schedule];
        for (NSDictionary* occurrence in [SCScheduleUtilities occurrencesForSchedule: schedule overlappingFrom: first to: end]) {
            NSDate* occurrenceEnd = occurrence[SCOccurrenceKeyEnd];
            if (historySince != nil && [occurrenceEnd compare: now] != NSOrderedDescending && [occurrenceEnd compare: historySince] == NSOrderedDescending) {
                continue; // over, and the history has what actually happened
            }
            SCCalendarEvent* event = [SCCalendarEvent new];
            event.title = title;
            event.start = occurrence[SCOccurrenceKeyStart];
            event.end = occurrenceEnd;
            event.dateString = occurrence[SCOccurrenceKeyDate];
            event.schedule = schedule;
            event.color = [self colorForSchedule: schedule];

            if ([occurrence[SCOccurrenceKeySkipped] boolValue]) {
                event.state = SCCalendarEventStateSkipped;
                event.lockedReason = @"Skipped. Turn it back on in Schedules.";
            } else if ([event.end compare: now] != NSOrderedDescending) {
                event.state = SCCalendarEventStatePast;
                event.lockedReason = @"This block is over.";
            } else if ([event.start compare: now] != NSOrderedDescending) {
                event.state = SCCalendarEventStateRunning;
                event.endAdjustable = YES;
                event.earliestEnd = event.end;
                event.lockedReason = @"Running now. You can only extend it.";
                runningWindowsEnd = runningWindowsEnd ? [runningWindowsEnd laterDate: event.end] : event.end;
                [runningWindows addObject: @[event.start, event.end]];
            } else if ([event.start compare: noticeEnd] == NSOrderedAscending) {
                event.state = SCCalendarEventStateLocked;
                event.startAdjustable = YES;
                event.latestStart = event.start;
                event.endAdjustable = YES;
                event.earliestEnd = event.end;
                event.lockedReason = [NSString stringWithFormat: @"Starts within %ld hours. You can only extend it.", noticeHours];
            } else {
                event.state = SCCalendarEventStateUnlocked;
                event.movable = YES;
                event.startAdjustable = YES;
                event.endAdjustable = YES;
            }
            [events addObject: event];
        }
    }

    BOOL showedRunningBlock = NO;
    if (history != nil) {
        // scheduled windows that are over (one that's still running is shown from its schedule, above)
        NSMutableArray<NSArray<NSDate*>*>* covered = [runningWindows mutableCopy];
        NSDate* lookFrom = [calendar dateByAddingUnit: NSCalendarUnitDay value: -1 toDate: first options: 0];
        for (NSDictionary* window in [SCBlockHistory windowsInHistory: history overlappingFrom: lookFrom to: end]) {
            NSDate* start = window[SCHistoryKeyStart];
            NSDate* windowEnd = window[SCHistoryKeyEnd];
            [covered addObject: @[start, windowEnd]];
            if ([windowEnd compare: now] == NSOrderedDescending || [windowEnd compare: first] != NSOrderedDescending) continue;

            NSString* scheduleID = [window[SCHistoryKeyScheduleID] isKindOfClass: [NSString class]] ? window[SCHistoryKeyScheduleID] : @"";
            NSString* name = [window[SCHistoryKeyName] isKindOfClass: [NSString class]] ? window[SCHistoryKeyName] : nil;
            NSInteger sites = [window[SCHistoryKeySiteCount] integerValue];
            NSMutableDictionary* lookalike = [@{ SCScheduleKeyID: scheduleID } mutableCopy]; // for the schedule's color
            if (name.length > 0) lookalike[SCScheduleKeyName] = name;

            SCCalendarEvent* event = [SCCalendarEvent new];
            event.title = name.length > 0 ? name : [NSString stringWithFormat: @"%ld site%@", (long)sites, sites == 1 ? @"" : @"s"];
            event.start = start;
            event.end = windowEnd;
            event.color = [self colorForSchedule: lookalike];
            event.state = SCCalendarEventStatePast;
            event.historical = YES;
            event.siteCount = sites;
            // a weekly schedule that still exists can be opened from it
            NSDictionary* schedule = [SCScheduleUtilities scheduleWithID: scheduleID inSchedules: self.schedules];
            if (schedule != nil && ![SCScheduleUtilities isOneOffSchedule: schedule]) event.schedule = schedule;
            event.lockedReason = @"This block is over.";
            [events addObject: event];
        }

        // blocking that no scheduled window accounts for: blocks started by hand, and extensions
        for (NSDictionary* block in [SCBlockHistory blocksInHistory: history overlappingFrom: first to: end]) {
            BOOL open = [block[SCHistoryKeyOpen] boolValue];
            BOOL current = open && self.blockRunning && self.blockEnd != nil && [self.blockEnd compare: now] == NSOrderedDescending;
            NSDate* blockEnd = block[SCHistoryKeyEnd];
            if (current) blockEnd = [blockEnd laterDate: self.blockEnd]; // the settings can be a moment ahead of the history
            else if (open) blockEnd = [blockEnd earlierDate: now];        // ...or behind it
            NSArray* pieces = [SCScheduleUtilities windows: @[@[block[SCHistoryKeyStart], blockEnd]] bySubtracting: covered];
            for (NSArray<NSDate*>* piece in pieces) {
                if ([piece[1] timeIntervalSinceDate: piece[0]] < 60) continue; // seconds between a window and its block starting
                SCCalendarEvent* event = [SCCalendarEvent new];
                event.title = @"Blocking";
                event.start = piece[0];
                event.end = piece[1];
                event.color = [NSColor controlAccentColor];
                if (current && [piece[1] compare: now] == NSOrderedDescending) {
                    event.state = SCCalendarEventStateRunning;
                    event.isRunningBlock = YES;
                    event.endAdjustable = YES;
                    event.earliestEnd = self.blockEnd;
                    event.lockedReason = @"Running now. You can only extend it.";
                    showedRunningBlock = YES;
                } else {
                    event.state = SCCalendarEventStatePast;
                    event.historical = YES;
                    event.lockedReason = @"This block is over.";
                }
                [events addObject: event];
            }
        }
    }

    // the part of the running block no scheduled window accounts for (a block started by hand, or extended),
    // when the history doesn't have it yet
    BOOL historyHasRunningBlock = showedRunningBlock || (history != nil && [self historyHasOpenBlock: history]);
    if (!historyHasRunningBlock && self.blockRunning && self.blockEnd != nil && [self.blockEnd compare: now] == NSOrderedDescending) {
        NSDate* from = runningWindowsEnd != nil ? [runningWindowsEnd laterDate: now] : now;
        if ([self.blockEnd timeIntervalSinceDate: from] >= 60 && [from compare: end] == NSOrderedAscending && [self.blockEnd compare: first] == NSOrderedDescending) {
            SCCalendarEvent* event = [SCCalendarEvent new];
            event.title = @"Blocking";
            event.start = from;
            event.end = self.blockEnd;
            event.color = [NSColor controlAccentColor];
            event.state = SCCalendarEventStateRunning;
            event.isRunningBlock = YES;
            event.endAdjustable = YES;
            event.earliestEnd = self.blockEnd;
            event.lockedReason = @"Running now. You can only extend it.";
            [events addObject: event];
        }
    }

    self.calendarView.calendar = calendar;
    self.calendarView.firstDay = first;
    self.calendarView.dayCount = [self daysShown];
    self.calendarView.now = now;
    self.calendarView.events = events;
    self.headerView.calendar = calendar;
    self.headerView.firstDay = first;
    self.headerView.now = now;
    self.emptyLabel.hidden = events.count > 0 || self.calendarView.draftStart != nil;
    [self updateNavigation];
}

- (BOOL)historyHasOpenBlock:(NSDictionary*)history {
    NSArray* blocks = history[SCHistoryKeyBlocks];
    if (![blocks isKindOfClass: [NSArray class]]) return NO;
    for (NSDictionary* block in [blocks reverseObjectEnumerator]) {
        if ([block isKindOfClass: [NSDictionary class]] && [block[SCHistoryKeyOpen] boolValue]) return YES;
    }
    return NO;
}

- (void)updateNavigation {
    NSDate* now = [NSDate date];
    NSDate* today = [self.calendar startOfDayForDate: now];
    BOOL showingToday;
    if (self.mode == SCPanelModeWeek) {
        NSDate* first = [self firstDayShown];
        NSDate* last = [self.calendar dateByAddingUnit: NSCalendarUnitDay value: 6 toDate: first options: 0];
        NSDateIntervalFormatter* formatter = [NSDateIntervalFormatter new];
        BOOL thisYear = [self.calendar component: NSCalendarUnitYear fromDate: first] == [self.calendar component: NSCalendarUnitYear fromDate: now]
                     && [self.calendar component: NSCalendarUnitYear fromDate: last] == [self.calendar component: NSCalendarUnitYear fromDate: now];
        formatter.dateTemplate = thisYear ? @"MMMd" : @"MMMdy";
        self.dateLabel.stringValue = [formatter stringFromDate: first toDate: last];
        showingToday = [[self startOfWeekContaining: now] isEqualToDate: first];
    } else {
        NSInteger offset = [self.calendar components: NSCalendarUnitDay fromDate: today toDate: self.selectedDay options: 0].day;
        if (offset == 0) self.dateLabel.stringValue = @"Today";
        else if (offset == 1) self.dateLabel.stringValue = @"Tomorrow";
        else if (offset == -1) self.dateLabel.stringValue = @"Yesterday";
        else {
            NSDateFormatter* formatter = [NSDateFormatter new];
            formatter.dateFormat = [NSDateFormatter dateFormatFromTemplate: @"EEEEMMMd" options: 0 locale: [NSLocale currentLocale]];
            self.dateLabel.stringValue = [formatter stringFromDate: self.selectedDay];
        }
        showingToday = offset == 0;
    }
    if (self.todayButton.hidden != showingToday) {
        self.todayButton.hidden = showingToday;
        [self layoutPanel];
    }
}

- (void)updateStatus {
    NSDate* now = [NSDate date];
    BOOL running = self.blockRunning && self.blockEnd != nil && [self.blockEnd compare: now] == NSOrderedDescending;
    if (running) {
        self.statusIcon.image = [NSImage imageWithSystemSymbolName: @"lock.fill" accessibilityDescription: @"Blocking"];
        self.statusIcon.contentTintColor = [NSColor labelColor];
        self.statusTitle.stringValue = [NSString stringWithFormat: @"Blocking until %@", [self shortWhen: self.blockEnd atDate: now]];
        self.statusDetail.stringValue = [NSString stringWithFormat: @"%@ left", [CalendarPanelController durationStringFrom: now to: self.blockEnd]];
        self.statusDetail.toolTip = nil;
    } else {
        self.statusIcon.image = [NSImage imageWithSystemSymbolName: @"lock.open" accessibilityDescription: @"Not blocking"];
        self.statusIcon.contentTintColor = [NSColor secondaryLabelColor];
        self.statusTitle.stringValue = self.blockRunning ? @"Finishing block…" : @"Not blocking";
        self.statusDetail.stringValue = [self nextBlockDescriptionAtDate: now];
    }
    [self rebuildActionMenuForRunning: running];
}

- (void)rebuildActionMenuForRunning:(BOOL)running {
    if (self.actionMenuState == (running ? 1 : 0)) return;
    self.actionMenuState = running ? 1 : 0;
    NSMenu* menu = self.actionButton.menu;
    [menu removeAllItems];
    [menu addItemWithTitle: running ? @"Extend" : @"Start Block" action: nil keyEquivalent: @""]; // a pull-down's title
    NSArray* choices = running ? @[@[@"15 Minutes", @15], @[@"30 Minutes", @30], @[@"1 Hour", @60]]
                               : @[@[@"25 Minutes", @25], @[@"1 Hour", @60], @[@"2 Hours", @120]];
    for (NSArray* choice in choices) {
        NSMenuItem* item = [[NSMenuItem alloc] initWithTitle: choice[0] action: @selector(quickBlock:) keyEquivalent: @""];
        item.target = self;
        item.tag = [choice[1] integerValue];
        [menu addItem: item];
    }
    [menu addItem: [NSMenuItem separatorItem]];
    NSMenuItem* until = [[NSMenuItem alloc] initWithTitle: @"Until…" action: @selector(showUntilForm:) keyEquivalent: @""];
    until.target = self;
    [menu addItem: until];
    self.actionButton.toolTip = running ? @"Make the running block last longer" : @"Block the sites on your blocklist, starting now";
    [self layoutPanel];
}

// "11:30 PM" when it's within the next day (no ambiguity), otherwise "Fri 9:00 AM"
- (NSString*)shortWhen:(NSDate*)date atDate:(NSDate*)now {
    NSString* time = [CalendarPanelController timeStringForDate: date];
    if ([date timeIntervalSinceDate: now] < 20 * 60 * 60) return time;
    NSDateFormatter* formatter = [NSDateFormatter new];
    formatter.dateFormat = [NSDateFormatter dateFormatFromTemplate: @"EEE" options: 0 locale: [NSLocale currentLocale]];
    return [NSString stringWithFormat: @"%@ %@", [formatter stringFromDate: date], time];
}

- (NSString*)nextBlockDescriptionAtDate:(NSDate*)now {
    NSDate* horizon = [self.calendar dateByAddingUnit: NSCalendarUnitDay value: 7 toDate: now options: 0];
    NSDate* nextStart = nil;
    NSDictionary* nextSchedule = nil;
    for (NSDictionary* schedule in self.schedules) {
        if (![schedule isKindOfClass: [NSDictionary class]]) continue;
        for (NSArray<NSDate*>* window in [SCScheduleUtilities windowsForSchedule: schedule overlappingFrom: now to: horizon]) {
            if ([window[0] compare: now] != NSOrderedDescending) continue;
            if (nextStart == nil || [window[0] compare: nextStart] == NSOrderedAscending) {
                nextStart = window[0];
                nextSchedule = schedule;
            }
            break;
        }
    }
    if (nextStart == nil) return @"Nothing scheduled";
    self.statusDetail.toolTip = [self titleForSchedule: nextSchedule];

    NSString* when = [CalendarPanelController timeStringForDate: nextStart];
    if (![self.calendar isDateInToday: nextStart]) {
        NSString* day;
        if ([self.calendar isDateInTomorrow: nextStart]) {
            day = @"Tomorrow";
        } else {
            NSDateFormatter* formatter = [NSDateFormatter new];
            formatter.dateFormat = [NSDateFormatter dateFormatFromTemplate: @"EEE" options: 0 locale: [NSLocale currentLocale]];
            day = [formatter stringFromDate: nextStart];
        }
        when = [NSString stringWithFormat: @"%@ %@", day, when];
    }
    return [@"Next: " stringByAppendingString: when];
}

- (void)setBusy:(BOOL)busy {
    _busy = busy;
    if (busy) [self.spinner startAnimation: nil]; else [self.spinner stopAnimation: nil];
    self.actionButton.enabled = !busy;
    [self layoutPanel];
}

#pragma mark Notes

// A short note in a small popover next to what it's about. Errors only: when something works,
// the calendar changing is the confirmation.
- (void)showNote:(NSString*)text relativeToRect:(NSRect)rect ofView:(NSView*)view {
    if (text.length == 0) return;
    if (![self isShown]) {
        // e.g. the panel closed while the password dialog was up
        NSAlert* alert = [NSAlert new];
        alert.messageText = text;
        if (@available(macOS 14.0, *)) {
            [NSApp activate];
        } else {
            [NSApp activateIgnoringOtherApps: YES];
        }
        [alert runModal];
        return;
    }

    NSTextField* label = [NSTextField wrappingLabelWithString: text];
    label.font = [NSFont systemFontOfSize: 12];
    label.preferredMaxLayoutWidth = 220;
    NSSize size = [label.cell cellSizeForBounds: NSMakeRect(0, 0, 220, 400)];
    NSView* container = [[NSView alloc] initWithFrame: NSMakeRect(0, 0, ceil(size.width) + 24, ceil(size.height) + 18)];
    label.frame = NSMakeRect(12, 9, ceil(size.width), ceil(size.height));
    [container addSubview: label];
    NSViewController* controller = [NSViewController new];
    controller.view = container;
    controller.preferredContentSize = container.frame.size;

    [self.notePopover close];
    NSPopover* popover = [NSPopover new];
    popover.behavior = NSPopoverBehaviorTransient;
    popover.contentViewController = controller;
    self.notePopover = popover;
    if (NSIsEmptyRect(rect) || view.window == nil) {
        rect = self.statusTitle.bounds;
        view = self.statusTitle;
    }
    [popover showRelativeToRect: rect ofView: view preferredEdge: NSRectEdgeMaxX];

    [self.noteTimer invalidate];
    __weak NSPopover* weakPopover = popover;
    self.noteTimer = [NSTimer scheduledTimerWithTimeInterval: MAX(3, text.length / 18.0) repeats: NO block:^(NSTimer* timer) {
        [weakPopover performClose: nil];
    }];
}

- (void)showError:(NSError*)error nearEvent:(nullable SCCalendarEvent*)event {
    if (error == nil || [SCMiscUtilities errorIsAuthCanceled: error]) return;
    NSRect rect = event != nil ? [self.calendarView rectFrom: event.start to: event.end] : NSZeroRect;
    [self showNote: SCDisplayableError(error).localizedDescription relativeToRect: rect ofView: self.calendarView];
}

- (BOOL)isShown {
    return self.isViewLoaded && (self.panelIsShown == nil || self.panelIsShown());
}

#pragma mark Saving

// Sends a new schedule list to the daemon. With passwordlessOnly, anything that would need the password fails
// instead of asking: that's how the panel avoids ever asking for the password to loosen a block.
- (void)pushSchedules:(NSArray<NSDictionary*>*)newSchedules passwordlessOnly:(BOOL)passwordlessOnly completion:(void(^)(NSError* _Nullable error))completion {
    if (self.busy) {
        completion([NSError errorWithDomain: SCScheduleErrorDomain code: 0 userInfo: @{ NSLocalizedDescriptionKey: @"Still saving the last change." }]);
        return;
    }
    NSDate* now = [NSDate date];
    NSError* err = [SCScheduleUtilities validateSchedules: newSchedules];
    if (err == nil) err = [SCScheduleUtilities validateChangeFromSchedules: self.schedules toSchedules: newSchedules atDate: now];
    if (err == nil && passwordlessOnly && ![SCScheduleUtilities changeIsPasswordlessFromSchedules: self.schedules toSchedules: newSchedules atDate: now reason: NULL]) {
        err = [NSError errorWithDomain: SCScheduleErrorDomain code: 32 userInfo: @{
            NSLocalizedDescriptionKey: @"That needs your password. Make the change in Schedules."
        }];
    }
    if (err != nil) {
        completion(err);
        return;
    }

    self.busy = YES;
    __weak typeof(self) weakSelf = self;
    void (^finish)(NSError*) = ^(NSError* error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) strongSelf = weakSelf;
            if (strongSelf == nil) return;
            strongSelf.busy = NO;
            // the daemon accepted exactly this list; show it now rather than waiting for the settings sync
            if (error == nil) strongSelf.schedules = [SCScheduleUtilities schedulesByPruningExpired: newSchedules atDate: [NSDate date]];
            [strongSelf reloadStateReadingSchedules: NO];
            completion(error);
            // a block that starts now takes the daemon a moment
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [weakSelf refresh]; });
        });
    };
    SCXPCClient* xpc = self.xpc;
    [xpc ensureDaemonInstalled:^(NSError* installErr) {
        if (installErr != nil) {
            finish(installErr);
            return;
        }
        [xpc updateSchedules: newSchedules passwordlessOnly: passwordlessOnly reply:^(NSError* updateErr) {
            finish(updateErr);
        }];
    }];
}

- (void)extendBlockTo:(NSDate*)newEnd nearEvent:(nullable SCCalendarEvent*)event {
    NSString* problem = nil;
    if (!self.blockRunning || self.blockEnd == nil) problem = @"The block has already ended.";
    else if ([newEnd compare: self.blockEnd] != NSOrderedDescending) {
        problem = [NSString stringWithFormat: @"The block already runs until %@.", [CalendarPanelController dayAndTimeStringForDate: self.blockEnd atDate: [NSDate date]]];
    } else if (self.busy) problem = @"Still saving the last change.";
    if (problem != nil) {
        [self refresh];
        NSRect rect = event != nil ? [self.calendarView rectFrom: event.start to: event.end] : self.actionButton.bounds;
        [self showNote: problem relativeToRect: rect ofView: event != nil ? self.calendarView : self.actionButton];
        return;
    }

    self.busy = YES;
    __weak typeof(self) weakSelf = self;
    SCXPCClient* xpc = self.xpc;
    [[SCSettings sharedSettings] synchronizeSettings];
    [xpc refreshConnectionAndRun:^{
        [xpc updateBlockEndDate: newEnd reply:^(NSError* error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                weakSelf.busy = NO;
                [weakSelf refresh];
                [weakSelf showError: error nearEvent: event];
            });
        }];
    }];
}

// starts a one-off block from now: the daemon starts (or extends) the block as soon as it's saved
- (void)startBlockUntil:(NSDate*)end {
    NSArray* sites = [self defaultSites];
    if (sites.count == 0) {
        NSString* problem = [[NSUserDefaults standardUserDefaults] boolForKey: @"BlockAsWhitelist"]
            ? @"Your list is an allowlist. Start this block from the SelfControl window."
            : @"Your blocklist is empty. Add sites in SelfControl first.";
        [self showNote: problem relativeToRect: self.actionButton.bounds ofView: self.actionButton];
        return;
    }
    NSMutableDictionary* block = [SCScheduleUtilities oneOffScheduleWithName: kQuickBlockName
                                                                       start: [NSDate date]
                                                                         end: end
                                                                   blocklist: sites
                                                               blockSettings: [self currentBlockSettings]];
    [self pushSchedules: [self.schedules arrayByAddingObject: block] passwordlessOnly: NO completion:^(NSError* error) {
        [self showError: error nearEvent: nil];
    }];
}

#pragma mark Actions

- (IBAction)quickBlock:(NSMenuItem*)sender {
    NSTimeInterval seconds = sender.tag * 60;
    if (self.blockRunning && self.blockEnd != nil) {
        [self extendBlockTo: [self.blockEnd dateByAddingTimeInterval: seconds] nearEvent: nil];
    } else {
        [self startBlockUntil: [[NSDate date] dateByAddingTimeInterval: seconds]];
    }
}

- (IBAction)showUntilForm:(id)sender {
    NSDate* now = [NSDate date];
    SCUntilViewController* form = [SCUntilViewController new];
    form.extending = self.blockRunning && self.blockEnd != nil;
    NSDate* base = form.extending ? [self.blockEnd dateByAddingTimeInterval: 30 * 60] : [now dateByAddingTimeInterval: 60 * 60];
    NSTimeInterval quarter = 15 * 60;
    form.initialDate = [NSDate dateWithTimeIntervalSinceReferenceDate: ceil(base.timeIntervalSinceReferenceDate / quarter) * quarter];
    form.minimumDate = form.extending ? self.blockEnd : now;

    __weak typeof(self) weakSelf = self;
    form.onCancel = ^{ [weakSelf.childPopover close]; };
    form.onConfirm = ^(NSDate* end) {
        typeof(self) strongSelf = weakSelf;
        [strongSelf.childPopover close];
        if (strongSelf.blockRunning && strongSelf.blockEnd != nil) [strongSelf extendBlockTo: end nearEvent: nil];
        else [strongSelf startBlockUntil: end];
    };
    // after the pull-down's menu has closed
    dispatch_async(dispatch_get_main_queue(), ^{
        [self showChildPopover: form relativeToRect: self.actionButton.bounds ofView: self.actionButton edge: NSRectEdgeMaxY];
    });
}

- (IBAction)showMoreMenu:(NSButton*)sender {
    NSMenu* menu = [NSMenu new];
    [menu addItem: [self menuItem: @"Schedules…" action: @selector(openSchedules:)]];
    [menu addItem: [self menuItem: @"Open SelfControl" action: @selector(openMainWindow:)]];
    [menu addItem: [NSMenuItem separatorItem]];
    [menu addItem: [self menuItem: @"Preferences…" action: @selector(openPreferences:)]];
    [menu addItem: [NSMenuItem separatorItem]];
    NSMenuItem* quit = [[NSMenuItem alloc] initWithTitle: @"Quit SelfControl" action: @selector(terminate:) keyEquivalent: @"q"];
    quit.target = NSApp;
    [menu addItem: quit];
    [menu popUpMenuPositioningItem: nil atLocation: NSMakePoint(0, NSHeight(sender.bounds) + 4) inView: sender];
}

- (NSMenuItem*)menuItem:(NSString*)title action:(SEL)action {
    NSMenuItem* item = [[NSMenuItem alloc] initWithTitle: title action: action keyEquivalent: @""];
    item.target = self;
    return item;
}

- (IBAction)openSchedules:(id)sender {
    if (self.closePanel) self.closePanel();
    [self.target showSchedules: sender];
}

- (IBAction)openMainWindow:(id)sender {
    if (self.closePanel) self.closePanel();
    [self.target showMainWindow: sender];
}

- (IBAction)openPreferences:(id)sender {
    if (self.closePanel) self.closePanel();
    [self.target openPreferences: sender];
}

#pragma mark Child popovers

- (void)showChildPopover:(NSViewController*)content relativeToRect:(NSRect)rect ofView:(NSView*)view edge:(NSRectEdge)edge {
    [self.childPopover close];
    [self.notePopover close];
    NSPopover* popover = [NSPopover new];
    popover.behavior = NSPopoverBehaviorTransient;
    popover.contentViewController = content;
    popover.delegate = self;
    self.childPopover = popover;
    [popover showRelativeToRect: rect ofView: view preferredEdge: edge];
}

- (void)popoverDidClose:(NSNotification*)notification {
    if (notification.object != self.childPopover) return;
    if (self.draftForm != nil && self.childPopover.contentViewController == self.draftForm) {
        self.draftForm = nil;
        self.calendarView.draftStart = nil;
        self.calendarView.draftEnd = nil;
        self.emptyLabel.hidden = self.calendarView.events.count > 0;
    }
    self.childPopover = nil;
    [self.view.window makeFirstResponder: self.view];
}

#pragma mark Calendar delegate

- (void)calendarView:(SCWeekCalendarView*)view refusedChangeToEvent:(SCCalendarEvent*)event {
    [self showNote: event.lockedReason ?: @"This block can't be changed here." relativeToRect: [view rectFrom: event.start to: event.end] ofView: view];
}

- (void)calendarView:(SCWeekCalendarView*)view didDraftBlockFrom:(NSDate*)start to:(NSDate*)end {
    self.emptyLabel.hidden = YES;
    SCNewBlockViewController* form = [SCNewBlockViewController new];
    form.start = start;
    form.end = end;
    form.defaultSites = [self defaultSites];

    __weak typeof(self) weakSelf = self;
    __weak SCNewBlockViewController* weakForm = form;
    form.onCancel = ^{ [weakSelf.childPopover close]; };
    form.onAdd = ^(NSString* name, BOOL repeatWeekly, NSArray<NSString*>* sites) {
        typeof(self) strongSelf = weakSelf;
        if (strongSelf == nil) return;
        NSCalendar* calendar = strongSelf.calendar;
        NSMutableDictionary* schedule = repeatWeekly
            ? [SCScheduleUtilities scheduleWithName: name
                                           weekdays: @[@([calendar component: NSCalendarUnitWeekday fromDate: start])]
                                        startMinute: SCMinuteOfDay(start, calendar)
                                          endMinute: SCMinuteOfDay(end, calendar)
                                          blocklist: sites
                                      blockSettings: [strongSelf currentBlockSettings]]
            : [SCScheduleUtilities oneOffScheduleWithName: name
                                                    start: start
                                                      end: end
                                                blocklist: sites
                                            blockSettings: [strongSelf currentBlockSettings]];
        [weakForm setBusy: YES];
        [strongSelf pushSchedules: [strongSelf.schedules arrayByAddingObject: schedule] passwordlessOnly: NO completion:^(NSError* error) {
            [weakForm setBusy: NO];
            if (error == nil) {
                [weakSelf.childPopover close];
                return;
            }
            // the form closes with the panel if a password dialog took the focus
            BOOL formShown = weakForm != nil && weakSelf.childPopover.isShown && weakSelf.childPopover.contentViewController == weakForm;
            if (!formShown) [weakSelf showError: error nearEvent: nil];
            else if (![SCMiscUtilities errorIsAuthCanceled: error]) [weakForm showProblem: SCDisplayableError(error).localizedDescription];
        }];
    };
    self.draftForm = form;
    [self showChildPopover: form relativeToRect: [view rectFrom: start to: end] ofView: view edge: self.mode == SCPanelModeDay ? NSRectEdgeMinX : NSRectEdgeMaxX];
}

- (void)calendarView:(SCWeekCalendarView*)view didClickEvent:(SCCalendarEvent*)event {
    [self showChildPopover: [self detailsForEvent: event] relativeToRect: [view rectFrom: event.start to: event.end] ofView: view
                      edge: self.mode == SCPanelModeDay ? NSRectEdgeMinX : NSRectEdgeMaxX];
}

- (void)calendarView:(SCWeekCalendarView*)view didChangeEvent:(SCCalendarEvent*)event toStart:(NSDate*)start end:(NSDate*)end {
    if (event.isRunningBlock || event.state == SCCalendarEventStateRunning) {
        [self extendBlockTo: end nearEvent: event];
        return;
    }
    if (event.schedule == nil) {
        [self reloadEvents];
        return;
    }
    if ([SCScheduleUtilities isOneOffSchedule: event.schedule]) {
        [self retimeEvent: event toStart: start end: end scope: SCScheduleRetimeSeries];
        return;
    }

    // a weekly schedule: this day only, or every week?
    NSMenu* menu = [NSMenu new];
    menu.autoenablesItems = NO;
    NSString* header = [NSString stringWithFormat: @"Change “%@”", event.title];
    if (@available(macOS 14.0, *)) {
        [menu addItem: [NSMenuItem sectionHeaderWithTitle: header]];
    } else {
        NSMenuItem* item = [[NSMenuItem alloc] initWithTitle: header action: nil keyEquivalent: @""];
        item.enabled = NO;
        [menu addItem: item];
    }
    NSArray* choices = @[@[@"Only This Day", @(SCScheduleRetimeOccurrence)], @[@"Every Week", @(SCScheduleRetimeSeries)]];
    for (NSArray* choice in choices) {
        NSMenuItem* item = [[NSMenuItem alloc] initWithTitle: choice[0] action: @selector(chooseRetimeScope:) keyEquivalent: @""];
        item.target = self;
        item.representedObject = @{ @"event": event, @"start": start, @"end": end, @"scope": choice[1] };
        [menu addItem: item];
    }
    [menu addItem: [NSMenuItem separatorItem]];
    [menu addItemWithTitle: @"Cancel" action: nil keyEquivalent: @""];

    BOOL chosen = [menu popUpMenuPositioningItem: nil atLocation: [NSEvent mouseLocation] inView: nil];
    if (!chosen) [self reloadEvents];
}

- (IBAction)chooseRetimeScope:(NSMenuItem*)item {
    NSDictionary* choice = item.representedObject;
    [self retimeEvent: choice[@"event"] toStart: choice[@"start"] end: choice[@"end"] scope: (SCScheduleRetimeScope)[choice[@"scope"] integerValue]];
}

- (void)retimeEvent:(SCCalendarEvent*)event toStart:(NSDate*)start end:(NSDate*)end scope:(SCScheduleRetimeScope)scope {
    NSDictionary* schedule = event.schedule;
    BOOL onlyLonger = [start compare: event.start] != NSOrderedDescending && [end compare: event.end] != NSOrderedAscending;
    NSArray* updated = nil;
    NSError* error = nil;

    if (scope == SCScheduleRetimeOccurrence && event.state == SCCalendarEventStateLocked && ![SCScheduleUtilities isOneOffSchedule: schedule]) {
        // Skipping a locked window to replace it would need the password, even if the replacement is longer.
        // Add the extra time as its own block instead: the daemon runs them back to back.
        BOOL later = [end compare: event.end] == NSOrderedDescending;
        NSDate* extraStart = later ? event.end : start;
        NSDate* extraEnd = later ? end : event.start;
        NSMutableDictionary* extra = [SCScheduleUtilities oneOffScheduleWithName: schedule[SCScheduleKeyName]
                                                                           start: extraStart
                                                                             end: extraEnd
                                                                       blocklist: schedule[SCScheduleKeyBlocklist] ?: @[]
                                                                   blockSettings: schedule[SCScheduleKeyBlockSettings] ?: @{}];
        updated = [self.schedules arrayByAddingObject: extra];
    } else {
        updated = [SCScheduleUtilities schedules: self.schedules byRetimingScheduleID: schedule[SCScheduleKeyID] occurrenceOn: event.dateString
                                         toStart: start end: end scope: scope error: &error];
    }
    if (updated == nil) {
        [self reloadEvents];
        [self showError: error nearEvent: event];
        return;
    }

    // only making a block longer can't loosen anything, so it may ask for the password (if it's over 4 hours);
    // anything else has to be possible without it
    [self pushSchedules: updated passwordlessOnly: !onlyLonger completion:^(NSError* pushError) {
        [self showError: pushError nearEvent: event];
    }];
}

#pragma mark Details

- (NSViewController*)detailsForEvent:(SCCalendarEvent*)event {
    NSDate* now = [NSDate date];
    NSStackView* stack = SCFormStack();
    stack.spacing = 3;
    CGFloat width = 240;

    NSTextField* title = SCLabel(event.title, 13, NSFontWeightSemibold, [NSColor labelColor]);
    [title.widthAnchor constraintLessThanOrEqualToConstant: width].active = YES;
    [stack addArrangedSubview: title];

    NSString* when = [NSString stringWithFormat: @"%@ · %@", [CalendarPanelController dayStringForDate: event.start atDate: now], SCTimeRange(event.start, event.end)];
    [stack addArrangedSubview: SCLabel(when, 11, NSFontWeightRegular, [NSColor secondaryLabelColor])];

    NSDictionary* schedule = event.schedule;
    if (schedule != nil && ![SCScheduleUtilities isOneOffSchedule: schedule]) {
        [stack addArrangedSubview: SCLabel([SCScheduleUtilities daysDescriptionForSchedule: schedule], 11, NSFontWeightRegular, [NSColor secondaryLabelColor])];
    }

    // what can still be done with it, in a few words
    NSString* symbol = nil;
    NSString* status = nil;
    switch (event.state) {
        case SCCalendarEventStateRunning:
            symbol = @"lock.fill"; status = @"Running · can only be extended"; break;
        case SCCalendarEventStateLocked:
            symbol = @"lock.fill"; status = @"Locked · changes need your password"; break;
        case SCCalendarEventStateUnlocked:
            symbol = @"lock.open";
            status = [NSString stringWithFormat: @"Free to change until %@",
                      [CalendarPanelController dayAndTimeStringForDate: [event.start dateByAddingTimeInterval: -SCScheduleChangeNoticeMinutes * 60] atDate: now]];
            break;
        case SCCalendarEventStateSkipped:
            symbol = @"forward.end"; status = @"Skipped"; break;
        case SCCalendarEventStatePast:
            break;
    }
    if (status != nil) {
        NSImageView* icon = [NSImageView imageViewWithImage: [NSImage imageWithSystemSymbolName: symbol accessibilityDescription: nil]];
        icon.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize: 10 weight: NSFontWeightMedium];
        icon.contentTintColor = [NSColor secondaryLabelColor];
        NSTextField* label = SCLabel(status, 11, NSFontWeightRegular, [NSColor secondaryLabelColor]);
        NSStackView* row = [NSStackView stackViewWithViews: @[icon, label]];
        row.spacing = 4;
        [stack setCustomSpacing: 8 afterView: stack.arrangedSubviews.lastObject];
        [stack addArrangedSubview: row];
    }

    NSArray<NSString*>* sites = (event.isRunningBlock || event.historical) ? nil : schedule[SCScheduleKeyBlocklist];
    NSString* sitesText = event.isRunningBlock ? [SCUIUtilities blockTeaserStringWithMaxLength: 60] : [sites componentsJoinedByString: @", "];
    if (event.historical && event.siteCount > 0) {
        sitesText = [NSString stringWithFormat: @"Blocked %ld site%@", (long)event.siteCount, event.siteCount == 1 ? @"" : @"s"];
    }
    if (sitesText.length > 0) {
        NSTextField* label = SCLabel(sitesText, 11, NSFontWeightRegular, [NSColor tertiaryLabelColor]);
        label.toolTip = [sites componentsJoinedByString: @"\n"];
        [label.widthAnchor constraintLessThanOrEqualToConstant: width].active = YES;
        [stack addArrangedSubview: label];
    }

    // something that's over has nothing to edit, unless it was a weekly schedule that's still around
    if (!event.historical || schedule != nil) {
        NSButton* button = event.isRunningBlock
            ? [NSButton buttonWithTitle: @"Open SelfControl" target: self action: @selector(openMainWindow:)]
            : [NSButton buttonWithTitle: @"Edit in Schedules…" target: self action: @selector(openScheduleForEvent:)];
        button.identifier = schedule[SCScheduleKeyID];
        button.controlSize = NSControlSizeSmall;
        button.font = [NSFont systemFontOfSize: [NSFont smallSystemFontSize]];
        [stack setCustomSpacing: 12 afterView: stack.arrangedSubviews.lastObject];
        [stack addArrangedSubview: button];
    }

    return SCStackController(stack, width);
}

- (IBAction)openScheduleForEvent:(NSButton*)sender {
    NSString* scheduleID = sender.identifier;
    [self.childPopover close];
    if (self.closePanel) self.closePanel();
    [self.target showSchedulesSelectingScheduleID: scheduleID];
}

#pragma mark Formatting

+ (NSString*)timeStringForDate:(NSDate*)date {
    static NSDateFormatter* formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [NSDateFormatter new];
        formatter.dateStyle = NSDateFormatterNoStyle;
        formatter.timeStyle = NSDateFormatterShortStyle;
    });
    NSTimeZone* zone = [SCScheduleUtilities currentTimeZone];
    if (![formatter.timeZone isEqualToTimeZone: zone]) formatter.timeZone = zone;
    return [formatter stringFromDate: date];
}

+ (NSString*)dayStringForDate:(NSDate*)date atDate:(NSDate*)now {
    NSCalendar* calendar = SCPanelCalendar();
    if ([calendar isDate: date inSameDayAsDate: now]) return @"Today";
    NSDate* tomorrow = [calendar dateByAddingUnit: NSCalendarUnitDay value: 1 toDate: now options: 0];
    if ([calendar isDate: date inSameDayAsDate: tomorrow]) return @"Tomorrow";

    NSDateFormatter* formatter = [NSDateFormatter new];
    formatter.dateFormat = [NSDateFormatter dateFormatFromTemplate: @"EEEMMMd" options: 0 locale: [NSLocale currentLocale]];
    return [formatter stringFromDate: date];
}

+ (NSString*)dayAndTimeStringForDate:(NSDate*)date atDate:(NSDate*)now {
    NSString* time = [self timeStringForDate: date];
    NSString* day = [self dayStringForDate: date atDate: now];
    if ([day isEqualToString: @"Today"]) return time;
    if ([day isEqualToString: @"Tomorrow"]) return [NSString stringWithFormat: @"tomorrow at %@", time];
    return [NSString stringWithFormat: @"%@ at %@", day, time];
}

+ (NSString*)durationStringFrom:(NSDate*)from to:(NSDate*)to {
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
