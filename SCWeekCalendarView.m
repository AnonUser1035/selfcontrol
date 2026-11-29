//
//  SCWeekCalendarView.m
//  SelfControl
//
//  fork: the week grid in the menu bar panel.
//

#import "SCWeekCalendarView.h"
#import "SCScheduleUtilities.h"

static NSInteger const kMinutesPerDay = 24 * 60;
static NSInteger const kSnapMinutes = 15;
static NSTimeInterval const kMinBlockSeconds = 15 * 60;
static NSTimeInterval const kMaxBlockSeconds = 24 * 60 * 60 - 15 * 60; // a window has to be shorter than a day
static CGFloat const kEdgeGrab = 5;       // how close to a block's top or bottom edge counts as grabbing the edge
static CGFloat const kEdgeSlop = 3;       // ...including this far outside it
static CGFloat const kDragThreshold = 3;

typedef NS_ENUM(NSInteger, SCDragMode) {
    SCDragModeNone,
    SCDragModePending, // mouse is down but hasn't moved far enough to be a drag (could still be a click)
    SCDragModeCreate,
    SCDragModeMove,
    SCDragModeResizeTop,
    SCDragModeResizeBottom,
    SCDragModeRefused, // the user tried to drag something that can't be changed that way
};

static NSCalendar* SCCalendar(void) {
    // Gregorian in the current time zone, like SCScheduleUtilities, but with the user's first day of the week
    NSCalendar* calendar = [SCScheduleUtilities currentCalendar];
    calendar.locale = [NSLocale currentLocale];
    calendar.firstWeekday = [NSCalendar currentCalendar].firstWeekday;
    return calendar;
}

// cached formatters keep the time zone they were made with
static void SCFollowTimeZone(id formatter, NSTimeZone* zone) {
    if (![[formatter timeZone] isEqualToTimeZone: zone]) [formatter setTimeZone: zone];
}

static NSDate* SCLaterDate(NSDate* a, NSDate* b) { return [a laterDate: b]; }

NSString* SCTimeRangeString(NSDate* start, NSDate* end) {
    static NSDateIntervalFormatter* interval;
    static NSDateFormatter* time;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        interval = [NSDateIntervalFormatter new];
        interval.dateStyle = NSDateIntervalFormatterNoStyle;
        interval.timeStyle = NSDateIntervalFormatterShortStyle;
        time = [NSDateFormatter new];
        time.dateStyle = NSDateFormatterNoStyle;
        time.timeStyle = NSDateFormatterShortStyle;
    });
    NSCalendar* calendar = [SCScheduleUtilities currentCalendar];
    SCFollowTimeZone(interval, calendar.timeZone);
    SCFollowTimeZone(time, calendar.timeZone);
    // the interval formatter adds full dates when the range crosses midnight; a block is always shorter than a day
    if ([calendar isDate: start inSameDayAsDate: end]) return [interval stringFromDate: start toDate: end];
    return [NSString stringWithFormat: @"%@ – %@", [time stringFromDate: start], [time stringFromDate: end]];
}
static NSDate* SCEarlierDate(NSDate* a, NSDate* b) { return [a earlierDate: b]; }

NSColor* SCColorForSchedule(NSDictionary* schedule) {
    NSArray<NSColor*>* palette = @[[NSColor systemBlueColor], [NSColor systemPurpleColor], [NSColor systemTealColor],
                                   [NSColor systemOrangeColor], [NSColor systemPinkColor], [NSColor systemGreenColor],
                                   [NSColor systemIndigoColor], [NSColor systemBrownColor]];
    NSString* key = schedule[SCScheduleKeyName];
    if (![key isKindOfClass: [NSString class]] || key.length == 0) key = schedule[SCScheduleKeyID] ?: @"";
    uint32_t hash = 5381;
    for (NSUInteger i = 0; i < key.length; i++) hash = hash * 33 + [key characterAtIndex: i];
    return palette[hash % palette.count];
}

NSString* SCTitleForSchedule(NSDictionary* schedule) {
    NSString* name = schedule[SCScheduleKeyName];
    if ([name isKindOfClass: [NSString class]] && name.length > 0) return name;
    NSUInteger sites = [schedule[SCScheduleKeyBlocklist] count];
    return [NSString stringWithFormat: @"%lu site%@", (unsigned long)sites, sites == 1 ? @"" : @"s"];
}

#pragma mark - Event

@implementation SCCalendarEvent
@end

#pragma mark - Segment

// the part of an event that falls on one day, laid out in that day's column
@interface SCEventSegment : NSObject
@property (nonatomic, strong) SCCalendarEvent* event;
@property (nonatomic, assign) NSInteger day;
@property (nonatomic, assign) CGFloat topMinute;
@property (nonatomic, assign) CGFloat bottomMinute;
@property (nonatomic, assign) BOOL isFirst; // the event starts in this segment
@property (nonatomic, assign) BOOL isLast;  // ...ends in it
@property (nonatomic, assign) NSInteger column;
@property (nonatomic, assign) NSInteger columnCount;
@property (nonatomic, assign) NSRect rect;
@end

@implementation SCEventSegment
@end

#pragma mark - Accessibility element

@class SCWeekCalendarView;
@interface SCEventAccessibilityElement : NSAccessibilityElement
@property (nonatomic, weak) SCWeekCalendarView* calendarView;
@property (nonatomic, strong) SCCalendarEvent* event;
@end

@interface SCWeekCalendarView (Accessibility)
- (void)openEventFromAccessibility:(SCCalendarEvent*)event;
@end

@implementation SCEventAccessibilityElement
- (BOOL)accessibilityPerformPress {
    [self.calendarView openEventFromAccessibility: self.event];
    return YES;
}
@end

#pragma mark - Week view

@interface SCWeekCalendarView () <NSViewToolTipOwner>

@property (nonatomic, copy) NSArray<SCEventSegment*>* segments;

@property (nonatomic, assign) SCDragMode dragMode;
@property (nonatomic, assign) SCDragMode intendedMode;
@property (nonatomic, assign) NSPoint mouseDownPoint;
@property (nonatomic, strong, nullable) NSDate* mouseDownDate;
@property (nonatomic, strong, nullable) SCCalendarEvent* dragEvent;
@property (nonatomic, strong, nullable) NSDate* dragStart;
@property (nonatomic, strong, nullable) NSDate* dragEnd;
@property (nonatomic, strong, nullable) NSDate* createAnchor;
@property (nonatomic, assign) NSInteger createDay;

// dropped somewhere new and being saved: drawn at the new time until `events` is set again
@property (nonatomic, strong, nullable) SCCalendarEvent* pendingEvent;
@property (nonatomic, strong, nullable) NSDate* pendingStart;
@property (nonatomic, strong, nullable) NSDate* pendingEnd;

@property (nonatomic, strong, nullable) NSTrackingArea* trackingArea;

@end

@implementation SCWeekCalendarView

- (instancetype)initWithFrame:(NSRect)frame {
    if (self = [super initWithFrame: frame]) {
        _calendar = SCCalendar();
        _hourHeight = 36;
        _gutterWidth = 52;
        _events = @[];
        _segments = @[];
        _now = [NSDate date];
        _dayCount = 7;
        _firstDay = [_calendar startOfDayForDate: _now];
        if (@available(macOS 14.0, *)) self.clipsToBounds = YES;
        [self addToolTipRect: self.bounds owner: self userData: NULL];
    }
    return self;
}

- (BOOL)isFlipped {
    return YES;
}

- (BOOL)acceptsFirstMouse:(NSEvent*)event {
    return YES;
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize: newSize];
    [self rebuildSegments];
    [self removeAllToolTips];
    [self addToolTipRect: self.bounds owner: self userData: NULL];
}

- (void)setEvents:(NSArray<SCCalendarEvent*>*)events {
    _events = [events copy];
    self.pendingEvent = nil;
    self.pendingStart = nil;
    self.pendingEnd = nil;
    [self rebuildSegments];
    [self setNeedsDisplay: YES];
}

- (void)setFirstDay:(NSDate*)firstDay {
    _firstDay = firstDay;
    [self rebuildSegments];
    [self setNeedsDisplay: YES];
}

- (void)setDayCount:(NSInteger)dayCount {
    _dayCount = MAX(1, dayCount);
    [self rebuildSegments];
    [self setNeedsDisplay: YES];
}

- (void)setNow:(NSDate*)now {
    _now = now;
    [self setNeedsDisplay: YES];
}

- (void)setCalendar:(NSCalendar*)calendar {
    if (calendar == nil || [calendar isEqual: _calendar]) return;
    _calendar = calendar;
    [self rebuildSegments];
    [self setNeedsDisplay: YES];
}

- (void)setDraftStart:(NSDate*)draftStart {
    _draftStart = draftStart;
    [self setNeedsDisplay: YES];
}

#pragma mark Geometry

- (CGFloat)columnWidth {
    return MAX(1, (NSWidth(self.bounds) - self.gutterWidth) / self.dayCount);
}

- (CGFloat)xForDay:(NSInteger)day {
    return self.gutterWidth + day * [self columnWidth];
}

- (CGFloat)yForMinute:(CGFloat)minute {
    return minute / 60.0 * self.hourHeight;
}

- (NSDate*)dateForDay:(NSInteger)day {
    return [self.calendar dateByAddingUnit: NSCalendarUnitDay value: day toDate: self.firstDay options: 0];
}

// wall-clock `minute` (may be 1440 or more) on day `day`
- (NSDate*)dateForDay:(NSInteger)day minute:(NSInteger)minute {
    NSDateComponents* comps = [self.calendar components: NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay
                                               fromDate: [self dateForDay: day + minute / kMinutesPerDay]];
    minute %= kMinutesPerDay;
    comps.hour = minute / 60;
    comps.minute = minute % 60;
    return [self.calendar dateFromComponents: comps];
}

// minutes since the start of day `day`, clamped to the day
- (CGFloat)minuteOfDate:(NSDate*)date inDay:(NSInteger)day {
    if ([date compare: [self dateForDay: day]] != NSOrderedDescending) return 0;
    if ([date compare: [self dateForDay: day + 1]] != NSOrderedAscending) return kMinutesPerDay;
    NSDateComponents* comps = [self.calendar components: NSCalendarUnitHour | NSCalendarUnitMinute | NSCalendarUnitSecond fromDate: date];
    return comps.hour * 60 + comps.minute + comps.second / 60.0;
}

- (NSInteger)dayForPoint:(NSPoint)point {
    NSInteger day = (NSInteger)floor((point.x - self.gutterWidth) / [self columnWidth]);
    return MAX(0, MIN(self.dayCount - 1, day));
}

- (CGFloat)minuteForPoint:(NSPoint)point {
    return MAX(0, MIN(kMinutesPerDay, point.y / self.hourHeight * 60.0));
}

- (NSDate*)dateForPoint:(NSPoint)point snapped:(BOOL)snapped {
    CGFloat minute = [self minuteForPoint: point];
    NSInteger m = snapped ? (NSInteger)lround(minute / kSnapMinutes) * kSnapMinutes : (NSInteger)floor(minute);
    return [self dateForDay: [self dayForPoint: point] minute: m];
}

// rounds to the nearest (or next, with `up`) 15 minutes on the wall clock
- (NSDate*)snapDate:(NSDate*)date up:(BOOL)up {
    NSDateComponents* comps = [self.calendar components: NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay | NSCalendarUnitHour | NSCalendarUnitMinute | NSCalendarUnitSecond fromDate: date];
    double minute = comps.hour * 60 + comps.minute + comps.second / 60.0;
    NSInteger snapped = (NSInteger)(up ? ceil(minute / kSnapMinutes) : round(minute / kSnapMinutes)) * kSnapMinutes;
    comps.hour = 0;
    comps.minute = snapped;
    comps.second = 0;
    return [self.calendar dateFromComponents: comps];
}

- (NSDate*)nowMinute {
    NSDateComponents* comps = [self.calendar components: NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay | NSCalendarUnitHour | NSCalendarUnitMinute fromDate: self.now];
    return [self.calendar dateFromComponents: comps];
}

- (NSRect)rectForDay:(NSInteger)day top:(CGFloat)topMinute bottom:(CGFloat)bottomMinute column:(NSInteger)column of:(NSInteger)columnCount {
    CGFloat width = [self columnWidth] / MAX(1, columnCount);
    CGFloat x = [self xForDay: day] + width * column;
    CGFloat top = [self yForMinute: topMinute];
    CGFloat height = MAX([self yForMinute: bottomMinute] - top, 14);
    return NSMakeRect(round(x) + 1, round(top) + 1, floor(width) - 3, round(height) - 2);
}

- (NSRect)rectFrom:(NSDate*)start to:(NSDate*)end {
    for (NSInteger day = 0; day < self.dayCount; day++) {
        if ([end compare: [self dateForDay: day]] != NSOrderedDescending || [start compare: [self dateForDay: day + 1]] != NSOrderedAscending) continue;
        return [self rectForDay: day top: [self minuteOfDate: start inDay: day] bottom: [self minuteOfDate: end inDay: day] column: 0 of: 1];
    }
    return NSZeroRect;
}

#pragma mark Layout

- (NSArray<SCEventSegment*>*)segmentsForEvent:(SCCalendarEvent*)event from:(NSDate*)start to:(NSDate*)end {
    NSMutableArray* segments = [NSMutableArray array];
    for (NSInteger day = 0; day < self.dayCount; day++) {
        NSDate* dayStart = [self dateForDay: day];
        NSDate* dayEnd = [self dateForDay: day + 1];
        if ([end compare: dayStart] != NSOrderedDescending || [start compare: dayEnd] != NSOrderedAscending) continue;
        SCEventSegment* segment = [SCEventSegment new];
        segment.event = event;
        segment.day = day;
        segment.topMinute = [self minuteOfDate: start inDay: day];
        segment.bottomMinute = [self minuteOfDate: end inDay: day];
        segment.isFirst = [start compare: dayStart] != NSOrderedAscending;
        segment.isLast = [end compare: dayEnd] != NSOrderedDescending;
        segment.columnCount = 1;
        [segments addObject: segment];
    }
    return segments;
}

- (void)rebuildSegments {
    if (self.firstDay == nil) return;
    NSMutableArray<SCEventSegment*>* all = [NSMutableArray array];
    for (SCCalendarEvent* event in self.events) {
        BOOL pending = event == self.pendingEvent;
        [all addObjectsFromArray: [self segmentsForEvent: event
                                                    from: pending ? self.pendingStart : event.start
                                                      to: pending ? self.pendingEnd : event.end]];
    }

    // overlapping blocks share their day's column side by side, like in Calendar
    for (NSInteger day = 0; day < self.dayCount; day++) {
        NSArray* daySegments = [[all filteredArrayUsingPredicate: [NSPredicate predicateWithBlock:^BOOL(SCEventSegment* s, id bindings) {
            return s.day == day;
        }]] sortedArrayUsingComparator:^NSComparisonResult(SCEventSegment* a, SCEventSegment* b) {
            if (a.topMinute != b.topMinute) return a.topMinute < b.topMinute ? NSOrderedAscending : NSOrderedDescending;
            if (a.bottomMinute != b.bottomMinute) return a.bottomMinute > b.bottomMinute ? NSOrderedAscending : NSOrderedDescending;
            return NSOrderedSame;
        }];

        NSMutableArray<SCEventSegment*>* cluster = [NSMutableArray array];
        NSMutableArray<NSNumber*>* columnBottoms = [NSMutableArray array];
        CGFloat clusterBottom = -1;
        void (^finishCluster)(void) = ^{
            for (SCEventSegment* s in cluster) s.columnCount = (NSInteger)columnBottoms.count;
            [cluster removeAllObjects];
            [columnBottoms removeAllObjects];
        };
        for (SCEventSegment* segment in daySegments) {
            if (cluster.count > 0 && segment.topMinute >= clusterBottom) finishCluster();
            NSUInteger column = [columnBottoms indexOfObjectPassingTest:^BOOL(NSNumber* bottom, NSUInteger i, BOOL* stop) {
                return bottom.doubleValue <= segment.topMinute;
            }];
            if (column == NSNotFound) {
                column = columnBottoms.count;
                [columnBottoms addObject: @(segment.bottomMinute)];
            } else {
                columnBottoms[column] = @(segment.bottomMinute);
            }
            segment.column = (NSInteger)column;
            clusterBottom = cluster.count == 0 ? segment.bottomMinute : MAX(clusterBottom, segment.bottomMinute);
            [cluster addObject: segment];
        }
        finishCluster();
    }

    for (SCEventSegment* segment in all) {
        segment.rect = [self rectForDay: segment.day top: segment.topMinute bottom: segment.bottomMinute column: segment.column of: segment.columnCount];
    }
    self.segments = all;
}

- (nullable SCEventSegment*)segmentAtPoint:(NSPoint)point {
    // later segments are drawn on top
    for (SCEventSegment* segment in [self.segments reverseObjectEnumerator]) {
        if (NSPointInRect(point, segment.rect)) return segment;
    }
    // just outside a block's top or bottom edge still grabs that edge
    for (SCEventSegment* segment in [self.segments reverseObjectEnumerator]) {
        if (NSPointInRect(point, NSInsetRect(segment.rect, 0, -kEdgeSlop))) return segment;
    }
    return nil;
}

#pragma mark Drawing

- (NSDateFormatter*)hourFormatter {
    static NSDateFormatter* formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [NSDateFormatter new];
        formatter.dateFormat = [NSDateFormatter dateFormatFromTemplate: @"j" options: 0 locale: [NSLocale currentLocale]];
    });
    SCFollowTimeZone(formatter, self.calendar.timeZone);
    return formatter;
}

- (NSString*)timeRangeFrom:(NSDate*)start to:(NSDate*)end {
    return SCTimeRangeString(start, end);
}

- (void)drawRect:(NSRect)dirtyRect {
    NSRect bounds = self.bounds;
    // since macOS 14 views don't clip to their bounds and dirtyRect can reach outside them: fill only our own area
    [[NSColor controlBackgroundColor] setFill];
    NSRectFill(NSIntersectionRect(dirtyRect, bounds));

    NSInteger today = -1;
    for (NSInteger day = 0; day < self.dayCount; day++) {
        NSDate* dayStart = [self dateForDay: day];
        NSDate* dayEnd = [self dateForDay: day + 1];
        NSRect column = NSMakeRect([self xForDay: day], 0, [self columnWidth], NSHeight(bounds));
        if ([self.now compare: dayEnd] != NSOrderedAscending) {
            // over: shade it, so it's clear new blocks can't go there
            [[[NSColor labelColor] colorWithAlphaComponent: 0.035] setFill];
            NSRectFillUsingOperation(column, NSCompositingOperationSourceOver);
        } else if ([self.now compare: dayStart] != NSOrderedAscending) {
            today = day;
            if (self.dayCount > 1) {
                [[[NSColor controlAccentColor] colorWithAlphaComponent: 0.05] setFill];
                NSRectFillUsingOperation(column, NSCompositingOperationSourceOver);
            }
            NSRect past = column;
            past.size.height = [self yForMinute: [self minuteOfDate: self.now inDay: day]];
            [[[NSColor labelColor] colorWithAlphaComponent: 0.035] setFill];
            NSRectFillUsingOperation(past, NSCompositingOperationSourceOver);
        }
    }

    // hour and half-hour lines
    for (NSInteger hour = 0; hour <= 24; hour++) {
        CGFloat y = floor([self yForMinute: hour * 60]) + 0.5;
        [[NSColor separatorColor] setStroke];
        [NSBezierPath strokeLineFromPoint: NSMakePoint(self.gutterWidth - 4, y) toPoint: NSMakePoint(NSMaxX(bounds), y)];
        if (hour < 24) {
            // half as strong as the hour lines (separatorColor is already translucent, so fade it rather than set its alpha)
            CGFloat half = floor([self yForMinute: hour * 60 + 30]) + 0.5;
            CGContextRef context = [NSGraphicsContext currentContext].CGContext;
            CGContextSaveGState(context);
            CGContextSetAlpha(context, 0.5);
            [NSBezierPath strokeLineFromPoint: NSMakePoint(self.gutterWidth, half) toPoint: NSMakePoint(NSMaxX(bounds), half)];
            CGContextRestoreGState(context);
        }
    }
    [[NSColor separatorColor] setStroke];
    for (NSInteger day = 0; day <= self.dayCount; day++) {
        CGFloat x = floor([self xForDay: day]) + 0.5;
        [NSBezierPath strokeLineFromPoint: NSMakePoint(x, 0) toPoint: NSMakePoint(x, NSHeight(bounds))];
    }

    // hour labels, centered on their line
    NSDictionary* labelAttributes = @{
        NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize: 10 weight: NSFontWeightRegular],
        NSForegroundColorAttributeName: [NSColor secondaryLabelColor],
    };
    for (NSInteger hour = 1; hour < 24; hour++) {
        NSString* label = [[self hourFormatter] stringFromDate: [self dateForDay: 0 minute: hour * 60]];
        NSSize size = [label sizeWithAttributes: labelAttributes];
        CGFloat y = [self yForMinute: hour * 60];
        [label drawAtPoint: NSMakePoint(self.gutterWidth - 8 - size.width, y - size.height / 2) withAttributes: labelAttributes];
    }

    // blocks
    BOOL changing = self.dragEvent != nil && (self.dragMode == SCDragModeMove || self.dragMode == SCDragModeResizeTop || self.dragMode == SCDragModeResizeBottom);
    for (SCEventSegment* segment in self.segments) {
        if (!NSIntersectsRect(segment.rect, dirtyRect)) continue;
        BOOL beingDragged = changing && segment.event == self.dragEvent;
        BOOL pending = segment.event == self.pendingEvent;
        [self drawEvent: segment.event
                 inRect: segment.rect
                  start: pending ? self.pendingStart : segment.event.start
                    end: pending ? self.pendingEnd : segment.event.end
                opacity: beingDragged ? 0.35 : (pending ? 0.75 : 1)
            highlighted: NO];
    }
    if (changing) {
        for (SCEventSegment* segment in [self segmentsForEvent: self.dragEvent from: self.dragStart to: self.dragEnd]) {
            NSRect rect = [self rectForDay: segment.day top: segment.topMinute bottom: segment.bottomMinute column: 0 of: 1];
            [self drawEvent: self.dragEvent inRect: rect start: self.dragStart end: self.dragEnd opacity: 1 highlighted: YES];
        }
    }

    // the new block being set up
    if (self.draftStart != nil && self.draftEnd != nil) {
        for (SCEventSegment* segment in [self segmentsForEvent: [SCCalendarEvent new] from: self.draftStart to: self.draftEnd]) {
            NSRect rect = [self rectForDay: segment.day top: segment.topMinute bottom: segment.bottomMinute column: 0 of: 1];
            [self drawDraftInRect: rect];
        }
    }

    // now
    if (today >= 0) {
        CGFloat y = round([self yForMinute: [self minuteOfDate: self.now inDay: today]]);
        CGFloat x = [self xForDay: today];
        [[NSColor systemRedColor] set];
        NSRectFillUsingOperation(NSMakeRect(x, y - 0.75, [self columnWidth], 1.5), NSCompositingOperationSourceOver);
        [[NSBezierPath bezierPathWithOvalInRect: NSMakeRect(x - 4, y - 4, 8, 8)] fill];
    }
}

- (void)drawEvent:(SCCalendarEvent*)event inRect:(NSRect)rect start:(NSDate*)start end:(NSDate*)end opacity:(CGFloat)opacity highlighted:(BOOL)highlighted {
    NSColor* base = event.color ?: [NSColor controlAccentColor];
    SCCalendarEventState state = event.state;
    BOOL past = state == SCCalendarEventStatePast;
    BOOL skipped = state == SCCalendarEventStateSkipped;

    NSBezierPath* path = [NSBezierPath bezierPathWithRoundedRect: rect xRadius: 4 yRadius: 4];
    if (skipped) {
        [[base colorWithAlphaComponent: 0.55 * opacity] setStroke];
        CGFloat dash[] = {3, 2};
        [path setLineDash: dash count: 2 phase: 0];
        path.lineWidth = 1;
        [path stroke];
    } else {
        CGFloat fill = 0.18;
        if (state == SCCalendarEventStateRunning) fill = 0.42;
        else if (state == SCCalendarEventStateLocked) fill = 0.30;
        else if (past) fill = 0.10;
        // an opaque base first, so the grid lines don't show through the tint
        [[[NSColor controlBackgroundColor] colorWithAlphaComponent: opacity] setFill];
        [path fill];
        [[base colorWithAlphaComponent: fill * opacity] setFill];
        [path fill];

        [NSGraphicsContext saveGraphicsState];
        [path addClip];
        [[base colorWithAlphaComponent: (past ? 0.45 : 1.0) * opacity] setFill];
        NSRectFillUsingOperation(NSMakeRect(NSMinX(rect), NSMinY(rect), 3, NSHeight(rect)), NSCompositingOperationSourceOver);
        [NSGraphicsContext restoreGraphicsState];
    }
    if (highlighted) {
        NSBezierPath* outline = [NSBezierPath bezierPathWithRoundedRect: NSInsetRect(rect, 0.75, 0.75) xRadius: 4 yRadius: 4];
        outline.lineWidth = 1.5;
        [base setStroke];
        [outline stroke];
    }

    // lock badge for blocks that are running or can't be loosened without the password
    BOOL locked = state == SCCalendarEventStateRunning || state == SCCalendarEventStateLocked;
    NSRect textRect = NSMakeRect(NSMinX(rect) + 7, NSMinY(rect) + 2, NSWidth(rect) - 10, NSHeight(rect) - 3);
    if (locked && NSWidth(rect) > 30) {
        NSImageSymbolConfiguration* config = [[NSImageSymbolConfiguration configurationWithPointSize: 8 weight: NSFontWeightSemibold]
                                              configurationByApplyingConfiguration: [NSImageSymbolConfiguration configurationWithHierarchicalColor: [NSColor secondaryLabelColor]]];
        NSImage* lock = [[NSImage imageWithSystemSymbolName: @"lock.fill" accessibilityDescription: @"Locked"] imageWithSymbolConfiguration: config];
        if (lock != nil) {
            NSSize size = lock.size;
            [lock drawInRect: NSMakeRect(NSMaxX(rect) - size.width - 4, NSMinY(rect) + 4, size.width, size.height)
                    fromRect: NSZeroRect operation: NSCompositingOperationSourceOver fraction: opacity respectFlipped: YES hints: nil];
            textRect.size.width -= size.width + 3;
        }
    }
    if (NSWidth(textRect) < 8) return;

    NSMutableParagraphStyle* paragraph = [NSMutableParagraphStyle new];
    paragraph.lineBreakMode = NSLineBreakByTruncatingTail;
    NSColor* titleColor = (past || skipped) ? [NSColor secondaryLabelColor] : [NSColor labelColor];
    NSMutableDictionary* titleAttributes = [@{
        NSFontAttributeName: [NSFont systemFontOfSize: 11 weight: NSFontWeightSemibold],
        NSForegroundColorAttributeName: [titleColor colorWithAlphaComponent: opacity],
        NSParagraphStyleAttributeName: paragraph,
    } mutableCopy];
    if (skipped) titleAttributes[NSStrikethroughStyleAttributeName] = @(NSUnderlineStyleSingle);
    NSDictionary* timeAttributes = @{
        NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize: 10 weight: NSFontWeightRegular],
        NSForegroundColorAttributeName: [[NSColor secondaryLabelColor] colorWithAlphaComponent: opacity],
        NSParagraphStyleAttributeName: paragraph,
    };
    NSString* title = event.title ?: @"";
    NSString* time = [self timeRangeFrom: start to: end];

    if (NSHeight(rect) < 28) {
        // one line: title, then the time if it fits
        NSMutableAttributedString* line = [[NSMutableAttributedString alloc] initWithString: title attributes: titleAttributes];
        [line appendAttributedString: [[NSAttributedString alloc] initWithString: [@"  " stringByAppendingString: time] attributes: timeAttributes]];
        [line drawWithRect: NSMakeRect(NSMinX(textRect), NSMinY(rect) + MAX(0, (NSHeight(rect) - 14) / 2), NSWidth(textRect), 14)
                   options: NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingTruncatesLastVisibleLine];
        return;
    }
    [title drawWithRect: NSMakeRect(NSMinX(textRect), NSMinY(textRect), NSWidth(textRect), 14)
                options: NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingTruncatesLastVisibleLine
             attributes: titleAttributes];
    [time drawWithRect: NSMakeRect(NSMinX(textRect), NSMinY(textRect) + 14, NSWidth(textRect), 13)
               options: NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingTruncatesLastVisibleLine
            attributes: timeAttributes];
}

- (void)drawDraftInRect:(NSRect)rect {
    NSColor* accent = [NSColor controlAccentColor];
    NSBezierPath* path = [NSBezierPath bezierPathWithRoundedRect: NSInsetRect(rect, 0.75, 0.75) xRadius: 4 yRadius: 4];
    [[accent colorWithAlphaComponent: 0.22] setFill];
    [path fill];
    CGFloat dash[] = {4, 2};
    [path setLineDash: dash count: 2 phase: 0];
    path.lineWidth = 1.5;
    [accent setStroke];
    [path stroke];

    NSMutableParagraphStyle* paragraph = [NSMutableParagraphStyle new];
    paragraph.lineBreakMode = NSLineBreakByTruncatingTail;
    NSString* text = [self timeRangeFrom: self.draftStart to: self.draftEnd];
    [text drawWithRect: NSMakeRect(NSMinX(rect) + 6, NSMinY(rect) + MIN(3, MAX(0, (NSHeight(rect) - 14) / 2)), NSWidth(rect) - 10, 14)
               options: NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingTruncatesLastVisibleLine
            attributes: @{
                NSFontAttributeName: [NSFont systemFontOfSize: 11 weight: NSFontWeightSemibold],
                NSForegroundColorAttributeName: [NSColor labelColor],
                NSParagraphStyleAttributeName: paragraph,
            }];
}

#pragma mark Mouse

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.trackingArea != nil) [self removeTrackingArea: self.trackingArea];
    self.trackingArea = [[NSTrackingArea alloc] initWithRect: NSZeroRect
                                                     options: NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect
                                                       owner: self
                                                    userInfo: nil];
    [self addTrackingArea: self.trackingArea];
}

// which part of a block the point is on
- (SCDragMode)modeForSegment:(SCEventSegment*)segment atPoint:(NSPoint)point {
    BOOL tall = NSHeight(segment.rect) >= 16;
    if (segment.isLast && NSMaxY(segment.rect) - point.y <= kEdgeGrab) return SCDragModeResizeBottom;
    if (tall && segment.isFirst && point.y - NSMinY(segment.rect) <= kEdgeGrab) return SCDragModeResizeTop;
    return SCDragModeMove;
}

- (void)mouseMoved:(NSEvent*)event {
    if (self.dragMode != SCDragModeNone) return;
    NSPoint point = [self convertPoint: event.locationInWindow fromView: nil];
    SCEventSegment* segment = [self segmentAtPoint: point];
    NSCursor* cursor = [NSCursor arrowCursor];
    if (segment != nil && segment.event != self.pendingEvent) {
        SCDragMode mode = [self modeForSegment: segment atPoint: point];
        SCCalendarEvent* e = segment.event;
        if ((mode == SCDragModeResizeBottom && e.endAdjustable) || (mode == SCDragModeResizeTop && e.startAdjustable)) {
            cursor = [NSCursor resizeUpDownCursor];
        } else if (mode == SCDragModeMove && e.movable) {
            cursor = [NSCursor openHandCursor];
        }
    }
    [cursor set];
}

- (void)mouseExited:(NSEvent*)event {
    if (self.dragMode == SCDragModeNone) [[NSCursor arrowCursor] set];
}

- (void)mouseDown:(NSEvent*)event {
    NSPoint point = [self convertPoint: event.locationInWindow fromView: nil];
    self.mouseDownPoint = point;
    self.dragEvent = nil;
    self.dragMode = SCDragModeNone;
    if (point.x < self.gutterWidth) return;

    SCEventSegment* segment = [self segmentAtPoint: point];
    if (segment != nil && segment.event == self.pendingEvent) return; // still saving

    if (segment == nil && event.clickCount == 2) {
        [self draftDefaultBlockAtPoint: point];
        return;
    }

    self.dragMode = SCDragModePending;
    self.mouseDownDate = [self dateForPoint: point snapped: NO];
    if (segment != nil) {
        self.dragEvent = segment.event;
        self.dragStart = segment.event.start;
        self.dragEnd = segment.event.end;
        self.intendedMode = [self modeForSegment: segment atPoint: point];
    } else {
        self.intendedMode = SCDragModeCreate;
        self.createDay = [self dayForPoint: point];
        self.createAnchor = [self dateForPoint: point snapped: YES];
    }
}

- (SCDragMode)startDragWithMode:(SCDragMode)mode {
    SCCalendarEvent* event = self.dragEvent;
    BOOL allowed = YES;
    switch (mode) {
        case SCDragModeCreate: return mode;
        case SCDragModeMove: allowed = event.movable; break;
        case SCDragModeResizeTop: allowed = event.startAdjustable; break;
        case SCDragModeResizeBottom: allowed = event.endAdjustable; break;
        default: allowed = NO;
    }
    if (allowed) {
        if (mode == SCDragModeMove) [[NSCursor closedHandCursor] set];
        return mode;
    }
    [self.delegate calendarView: self refusedChangeToEvent: event];
    return SCDragModeRefused;
}

- (void)mouseDragged:(NSEvent*)event {
    NSPoint point = [self convertPoint: event.locationInWindow fromView: nil];
    if (self.dragMode == SCDragModePending) {
        if (hypot(point.x - self.mouseDownPoint.x, point.y - self.mouseDownPoint.y) < kDragThreshold) return;
        self.dragMode = [self startDragWithMode: self.intendedMode];
    }

    switch (self.dragMode) {
        case SCDragModeCreate: [self updateCreateAtPoint: point]; break;
        case SCDragModeMove: [self updateMoveAtPoint: point]; break;
        case SCDragModeResizeTop: [self updateResizeTopAtPoint: point]; break;
        case SCDragModeResizeBottom: [self updateResizeBottomAtPoint: point]; break;
        default: return;
    }
    [self autoscroll: event];
    [self setNeedsDisplay: YES];
}

- (void)mouseUp:(NSEvent*)event {
    SCDragMode mode = self.dragMode;
    SCCalendarEvent* dragged = self.dragEvent;
    self.dragMode = SCDragModeNone;
    self.dragEvent = nil;
    [[NSCursor arrowCursor] set];

    switch (mode) {
        case SCDragModePending:
            if (dragged != nil) [self.delegate calendarView: self didClickEvent: dragged];
            break;
        case SCDragModeCreate:
            if (self.draftStart != nil && self.draftEnd != nil) {
                [self.delegate calendarView: self didDraftBlockFrom: self.draftStart to: self.draftEnd];
            }
            break;
        case SCDragModeMove:
        case SCDragModeResizeTop:
        case SCDragModeResizeBottom:
            if (![self.dragStart isEqualToDate: dragged.start] || ![self.dragEnd isEqualToDate: dragged.end]) {
                self.pendingEvent = dragged;
                self.pendingStart = self.dragStart;
                self.pendingEnd = self.dragEnd;
                [self rebuildSegments];
                [self.delegate calendarView: self didChangeEvent: dragged toStart: self.dragStart end: self.dragEnd];
            }
            break;
        default:
            break;
    }
    [self setNeedsDisplay: YES];
}

- (void)draftDefaultBlockAtPoint:(NSPoint)point {
    NSDate* start = [self dateForDay: [self dayForPoint: point] minute: (NSInteger)floor([self minuteForPoint: point] / kSnapMinutes) * kSnapMinutes];
    NSDate* nowMinute = [self nowMinute];
    if ([start compare: nowMinute] == NSOrderedAscending) {
        // double-clicking today's column at or before now: start right away
        if (![[self.calendar startOfDayForDate: start] isEqualToDate: [self.calendar startOfDayForDate: nowMinute]]) return;
        start = nowMinute;
    }
    self.draftStart = start;
    self.draftEnd = [self snapDate: [start dateByAddingTimeInterval: 60 * 60] up: NO];
    [self.delegate calendarView: self didDraftBlockFrom: self.draftStart to: self.draftEnd];
}

- (void)updateCreateAtPoint:(NSPoint)point {
    // new blocks stay within the day they were started on (they can end at midnight)
    NSInteger minute = (NSInteger)lround([self minuteForPoint: point] / kSnapMinutes) * kSnapMinutes;
    NSDate* other = [self dateForDay: self.createDay minute: minute];
    NSDate* start = SCEarlierDate(self.createAnchor, other);
    NSDate* end = SCLaterDate(self.createAnchor, other);

    // a block dragged across "now" starts now
    NSDate* nowMinute = [self nowMinute];
    start = SCLaterDate(start, nowMinute);
    if ([end timeIntervalSinceDate: start] < kMinBlockSeconds) {
        self.draftStart = nil;
        self.draftEnd = nil;
        return;
    }
    self.draftEnd = end;
    self.draftStart = start;
}

- (void)updateMoveAtPoint:(NSPoint)point {
    SCCalendarEvent* event = self.dragEvent;
    NSTimeInterval delta = [[self dateForPoint: point snapped: NO] timeIntervalSinceDate: self.mouseDownDate];
    NSTimeInterval length = [event.end timeIntervalSinceDate: event.start];
    NSDate* start = [self snapDate: [event.start dateByAddingTimeInterval: delta] up: NO];
    NSDate* earliest = [self snapDate: self.now up: YES];
    if ([start compare: earliest] == NSOrderedAscending) start = earliest;
    self.dragStart = start;
    self.dragEnd = [start dateByAddingTimeInterval: length];
}

- (void)updateResizeBottomAtPoint:(NSPoint)point {
    SCCalendarEvent* event = self.dragEvent;
    NSDate* end = [self dateForPoint: point snapped: YES];
    NSDate* minEnd = SCLaterDate([event.start dateByAddingTimeInterval: kMinBlockSeconds], [[self nowMinute] dateByAddingTimeInterval: kMinBlockSeconds]);
    if (event.earliestEnd != nil) minEnd = SCLaterDate(minEnd, event.earliestEnd);
    NSDate* maxEnd = [event.start dateByAddingTimeInterval: kMaxBlockSeconds];
    if ([minEnd compare: maxEnd] == NSOrderedDescending) return;
    end = SCLaterDate(SCEarlierDate(end, maxEnd), minEnd);
    self.dragStart = event.start;
    self.dragEnd = end;
}

- (void)updateResizeTopAtPoint:(NSPoint)point {
    SCCalendarEvent* event = self.dragEvent;
    NSDate* start = [self dateForPoint: point snapped: YES];
    NSDate* maxStart = [event.end dateByAddingTimeInterval: -kMinBlockSeconds];
    if (event.latestStart != nil) maxStart = SCEarlierDate(maxStart, event.latestStart);
    NSDate* minStart = SCLaterDate([event.end dateByAddingTimeInterval: -kMaxBlockSeconds], [self snapDate: self.now up: YES]);
    if ([minStart compare: maxStart] == NSOrderedDescending) return;
    start = SCLaterDate(SCEarlierDate(start, maxStart), minStart);
    self.dragStart = start;
    self.dragEnd = event.end;
}

#pragma mark Tooltips

- (NSString*)view:(NSView*)view stringForToolTip:(NSToolTipTag)tag point:(NSPoint)point userData:(void*)data {
    SCEventSegment* segment = [self segmentAtPoint: point];
    if (segment == nil) return nil;
    return [NSString stringWithFormat: @"%@\n%@", segment.event.title, [self timeRangeFrom: segment.event.start to: segment.event.end]];
}

#pragma mark Accessibility

- (BOOL)isAccessibilityElement {
    return YES;
}

- (NSAccessibilityRole)accessibilityRole {
    return NSAccessibilityGroupRole;
}

- (NSString*)accessibilityLabel {
    return self.dayCount == 1 ? @"Day" : @"Week";
}

- (NSString*)accessibilityLabelForEvent:(SCCalendarEvent*)event {
    NSString* state = @"";
    switch (event.state) {
        case SCCalendarEventStateRunning: state = @", running"; break;
        case SCCalendarEventStateLocked: state = @", locked"; break;
        case SCCalendarEventStateSkipped: state = @", skipped"; break;
        case SCCalendarEventStatePast: state = @", over"; break;
        case SCCalendarEventStateUnlocked: break;
    }
    NSDateFormatter* day = [NSDateFormatter new];
    day.timeZone = self.calendar.timeZone;
    day.dateFormat = [NSDateFormatter dateFormatFromTemplate: @"EEEEMMMMd" options: 0 locale: [NSLocale currentLocale]];
    return [NSString stringWithFormat: @"%@, %@, %@%@", event.title, [day stringFromDate: event.start], [self timeRangeFrom: event.start to: event.end], state];
}

// one element per block (at its first visible part), so VoiceOver can read and open them
- (NSArray*)accessibilityChildren {
    NSMutableArray* children = [NSMutableArray array];
    NSMutableSet* seen = [NSMutableSet set];
    for (SCEventSegment* segment in self.segments) {
        NSValue* key = [NSValue valueWithNonretainedObject: segment.event];
        if ([seen containsObject: key]) continue;
        [seen addObject: key];
        SCEventAccessibilityElement* element = [SCEventAccessibilityElement new];
        element.calendarView = self;
        element.event = segment.event;
        element.accessibilityParent = self;
        element.accessibilityRole = NSAccessibilityButtonRole;
        element.accessibilityLabel = [self accessibilityLabelForEvent: segment.event];
        element.accessibilityFrameInParentSpace = segment.rect;
        [children addObject: element];
    }
    return children;
}

- (void)openEventFromAccessibility:(SCCalendarEvent*)event {
    [self.delegate calendarView: self didClickEvent: event];
}

@end

#pragma mark - Header

static NSInteger const kWeekDays = 7;

@implementation SCWeekHeaderView {
    NSDateFormatter* _weekdayFormatter;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if (self = [super initWithFrame: frame]) {
        _calendar = SCCalendar();
        _gutterWidth = 52;
        _now = [NSDate date];
        _firstDay = [_calendar startOfDayForDate: _now];
        if (@available(macOS 14.0, *)) self.clipsToBounds = YES;
        _weekdayFormatter = [NSDateFormatter new];
        _weekdayFormatter.timeZone = _calendar.timeZone;
        _weekdayFormatter.dateFormat = [NSDateFormatter dateFormatFromTemplate: @"EEE" options: 0 locale: [NSLocale currentLocale]];
    }
    return self;
}

- (BOOL)isFlipped {
    return YES;
}

- (void)setFirstDay:(NSDate*)firstDay {
    _firstDay = firstDay;
    [self setNeedsDisplay: YES];
}

- (void)setNow:(NSDate*)now {
    _now = now;
    [self setNeedsDisplay: YES];
}

- (void)setCalendar:(NSCalendar*)calendar {
    if (calendar == nil || [calendar isEqual: _calendar]) return;
    _calendar = calendar;
    _weekdayFormatter.timeZone = calendar.timeZone;
    [self setNeedsDisplay: YES];
}

- (CGFloat)columnWidth {
    return (NSWidth(self.bounds) - self.gutterWidth) / kWeekDays;
}

- (void)mouseUp:(NSEvent*)event {
    NSPoint point = [self convertPoint: event.locationInWindow fromView: nil];
    if (point.x < self.gutterWidth || self.onSelectDay == nil) return;
    NSInteger day = MIN(kWeekDays - 1, (NSInteger)floor((point.x - self.gutterWidth) / [self columnWidth]));
    self.onSelectDay([_calendar dateByAddingUnit: NSCalendarUnitDay value: day toDate: self.firstDay options: 0]);
}

- (void)resetCursorRects {
    [self addCursorRect: NSMakeRect(self.gutterWidth, 0, NSWidth(self.bounds) - self.gutterWidth, NSHeight(self.bounds)) cursor: [NSCursor pointingHandCursor]];
}

- (void)drawRect:(NSRect)dirtyRect {
    NSRect bounds = self.bounds;
    // only our own area (see the week view): filling all of dirtyRect painted over the panel above
    [[NSColor controlBackgroundColor] setFill];
    NSRectFill(NSIntersectionRect(dirtyRect, bounds));
    CGFloat columnWidth = [self columnWidth];

    for (NSInteger day = 0; day < kWeekDays; day++) {
        NSDate* date = [_calendar dateByAddingUnit: NSCalendarUnitDay value: day toDate: self.firstDay options: 0];
        BOOL isToday = [_calendar isDate: date inSameDayAsDate: self.now];
        BOOL isPast = !isToday && [date compare: self.now] == NSOrderedAscending;

        NSString* weekday = [_weekdayFormatter stringFromDate: date];
        NSString* number = [NSString stringWithFormat: @"%ld", (long)[_calendar component: NSCalendarUnitDay fromDate: date]];
        NSColor* textColor = isPast ? [NSColor tertiaryLabelColor] : [NSColor secondaryLabelColor];
        NSDictionary* weekdayAttributes = @{
            NSFontAttributeName: [NSFont systemFontOfSize: 11],
            NSForegroundColorAttributeName: textColor,
        };
        NSDictionary* numberAttributes = @{
            NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize: 11 weight: NSFontWeightSemibold],
            NSForegroundColorAttributeName: isToday ? [NSColor whiteColor] : (isPast ? [NSColor tertiaryLabelColor] : [NSColor labelColor]),
        };
        NSSize weekdaySize = [weekday sizeWithAttributes: weekdayAttributes];
        NSSize numberSize = [number sizeWithAttributes: numberAttributes];
        CGFloat pill = MAX(numberSize.width + 8, 18);
        CGFloat total = weekdaySize.width + 3 + pill;
        CGFloat x = round(self.gutterWidth + day * columnWidth + (columnWidth - total) / 2);
        CGFloat midY = NSMidY(bounds);

        [weekday drawAtPoint: NSMakePoint(x, round(midY - weekdaySize.height / 2)) withAttributes: weekdayAttributes];
        NSRect pillRect = NSMakeRect(x + weekdaySize.width + 3, round(midY - 9), pill, 18);
        if (isToday) {
            [[NSColor systemRedColor] setFill];
            [[NSBezierPath bezierPathWithRoundedRect: pillRect xRadius: 9 yRadius: 9] fill];
        }
        [number drawAtPoint: NSMakePoint(round(NSMidX(pillRect) - numberSize.width / 2), round(midY - numberSize.height / 2)) withAttributes: numberAttributes];
    }

    [[NSColor separatorColor] setFill];
    NSRectFillUsingOperation(NSMakeRect(0, NSHeight(bounds) - 1, NSWidth(bounds), 1), NSCompositingOperationSourceOver);
}

- (BOOL)isAccessibilityElement {
    return NO;
}

@end
