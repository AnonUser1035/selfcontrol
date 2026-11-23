//
//  CalendarPanelController.h
//  SelfControl
//
//  fork: the panel that opens from the menu bar icon. It shows the running block, a way to start or extend
//  one, and a calendar (today by default, or the week) where blocks can be added, moved and resized by
//  dragging.
//
//  The panel only makes blocking stricter, or loosens things that are far enough out not to need the
//  password. It never asks for the password to loosen anything: removing, skipping and anything else
//  that would need it stays in the Schedules window.
//

#import <Cocoa/Cocoa.h>

@class SCXPCClient;

NS_ASSUME_NONNULL_BEGIN

// implemented by AppController
@protocol SCMenuBarTarget <NSObject>
- (IBAction)showMainWindow:(id)sender;
- (IBAction)showSchedules:(id)sender;
- (IBAction)openPreferences:(id)sender;
- (void)showSchedulesSelectingScheduleID:(nullable NSString*)scheduleID;
@end

@interface CalendarPanelController : NSViewController

- (instancetype)initWithXPCClient:(SCXPCClient*)xpc target:(id<SCMenuBarTarget>)target;

// called by the owner: asked to close the panel (e.g. before opening a window)
@property (nonatomic, copy, nullable) void (^closePanel)(void);
// whether the panel is on screen (errors go in an alert instead when it isn't)
@property (nonatomic, copy, nullable) BOOL (^panelIsShown)(void);

// re-reads schedules and block state (e.g. after the daemon says something changed)
- (void)refresh;
// before the panel opens: back to this week, scrolled to now
- (void)prepareToShow;

// formatting shared with the menu bar icon
+ (NSString*)timeStringForDate:(NSDate*)date;                          // "5:00 PM"
+ (NSString*)dayStringForDate:(NSDate*)date atDate:(NSDate*)now;        // "Today", "Tomorrow", "Fri, Nov 14"
+ (NSString*)dayAndTimeStringForDate:(NSDate*)date atDate:(NSDate*)now; // "5:00 PM", "tomorrow at 9:00 AM", "Fri, Nov 14 at 9:00 AM"
+ (NSString*)durationStringFrom:(NSDate*)from to:(NSDate*)to;           // "2h 13m", "less than a minute"

@end

NS_ASSUME_NONNULL_END
