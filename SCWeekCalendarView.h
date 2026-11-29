//
//  SCWeekCalendarView.h
//  SelfControl
//
//  fork: one day or a week of blocks drawn as a calendar grid (days across, hours down), for the menu bar panel.
//  Drag on empty space to draft a new block, drag a block to move it, drag its top or bottom edge to
//  resize it. The view only proposes changes; its delegate decides and saves them.
//

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

// "9:00 – 11:30 AM", or "11:00 PM – 1:00 AM" across midnight
FOUNDATION_EXPORT NSString* SCTimeRangeString(NSDate* start, NSDate* end);
// a schedule's color in every view: the same name always gets the same color (e.g. every block an agent plans)
FOUNDATION_EXPORT NSColor* SCColorForSchedule(NSDictionary* schedule);
// its name, or "3 sites" if it has none
FOUNDATION_EXPORT NSString* SCTitleForSchedule(NSDictionary* schedule);

typedef NS_ENUM(NSInteger, SCCalendarEventState) {
    SCCalendarEventStatePast,
    SCCalendarEventStateRunning,
    SCCalendarEventStateLocked,   // starts within the notice period: loosening it needs the password
    SCCalendarEventStateUnlocked,
    SCCalendarEventStateSkipped,  // a recurring window that's been skipped (drawn as a ghost)
};

@interface SCCalendarEvent : NSObject

@property (nonatomic, copy) NSString* title;
@property (nonatomic, strong) NSDate* start;
@property (nonatomic, strong) NSDate* end;
@property (nonatomic, strong) NSColor* color;
@property (nonatomic, assign) SCCalendarEventState state;

@property (nonatomic, copy, nullable) NSDictionary* schedule; // nil for the running block itself
@property (nonatomic, copy, nullable) NSString* dateString;   // the day this window starts ("yyyy-MM-dd")
@property (nonatomic, assign) BOOL isRunningBlock;            // the part of a running block no scheduled window covers
@property (nonatomic, assign) BOOL historical;                // from the block history: something that already happened
@property (nonatomic, assign) NSInteger siteCount;            // historical events: how many sites it blocked (0 if unknown)

// what dragging may change. Limits are inclusive; nil means no limit beyond "not in the past".
@property (nonatomic, assign) BOOL movable;
@property (nonatomic, assign) BOOL startAdjustable;
@property (nonatomic, assign) BOOL endAdjustable;
@property (nonatomic, strong, nullable) NSDate* latestStart;  // e.g. a locked block's start can only move earlier
@property (nonatomic, strong, nullable) NSDate* earliestEnd;  // ...and its end only later
@property (nonatomic, copy, nullable) NSString* lockedReason; // shown when a drag isn't allowed

@end

@class SCWeekCalendarView;

@protocol SCWeekCalendarViewDelegate <NSObject>
// a new block was dragged out (or double-clicked); the view keeps drawing it until `draftStart` is cleared
- (void)calendarView:(SCWeekCalendarView*)view didDraftBlockFrom:(NSDate*)start to:(NSDate*)end;
- (void)calendarView:(SCWeekCalendarView*)view didClickEvent:(SCCalendarEvent*)event;
// a block was dropped at a new time; the view draws it there until `events` is set again
- (void)calendarView:(SCWeekCalendarView*)view didChangeEvent:(SCCalendarEvent*)event toStart:(NSDate*)start end:(NSDate*)end;
// the user tried to drag a block in a way it can't change (e.g. moving a locked block)
- (void)calendarView:(SCWeekCalendarView*)view refusedChangeToEvent:(SCCalendarEvent*)event;
@end

@interface SCWeekCalendarView : NSView

@property (nonatomic, weak, nullable) id<SCWeekCalendarViewDelegate> delegate;
// lays out days and hours. The owner hands over a new one when the time zone changes (see SCScheduleUtilities).
@property (nonatomic, strong) NSCalendar* calendar;
@property (nonatomic, strong) NSDate* firstDay;               // local midnight of the first day shown
@property (nonatomic, assign) NSInteger dayCount;             // 1 (day view) or 7 (week view)
@property (nonatomic, copy) NSArray<SCCalendarEvent*>* events; // setting this also drops any pending change
@property (nonatomic, strong) NSDate* now;
@property (nonatomic, assign) CGFloat hourHeight;
@property (nonatomic, assign) CGFloat gutterWidth;

// the new block being set up, drawn dashed
@property (nonatomic, strong, nullable) NSDate* draftStart;
@property (nonatomic, strong, nullable) NSDate* draftEnd;

// geometry, in this view's (flipped) coordinates
- (NSRect)rectFrom:(NSDate*)start to:(NSDate*)end; // the first day's part
- (CGFloat)yForMinute:(CGFloat)minute;
- (NSDate*)dateForDay:(NSInteger)day; // local midnight, `day` days after firstDay

@end

// the row of day names above the week grid; clicking one opens that day
@interface SCWeekHeaderView : NSView
@property (nonatomic, strong) NSCalendar* calendar;
@property (nonatomic, strong) NSDate* firstDay;
@property (nonatomic, copy, nullable) void (^onSelectDay)(NSDate* day);
@property (nonatomic, strong) NSDate* now;
@property (nonatomic, assign) CGFloat gutterWidth;
@end

NS_ASSUME_NONNULL_END
