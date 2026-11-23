//
//  StatusMenuController.h
//  SelfControl
//
//  fork: the menu bar icon. Clicking it opens a panel (CalendarPanelController) with the running block,
//  a way to start or extend one, and a calendar of today's (or the week's) blocks. Right-clicking it shows
//  a short menu instead.
//

#import <Cocoa/Cocoa.h>
#import "CalendarPanelController.h"

@class SCXPCClient;

NS_ASSUME_NONNULL_BEGIN

@interface StatusMenuController : NSObject

- (instancetype)initWithTarget:(id<SCMenuBarTarget>)target xpc:(SCXPCClient*)xpc;

// switches the icon between idle and blocking
@property (nonatomic, assign) BOOL blockRunning;

// re-reads block and schedule state (call when the daemon says something changed)
- (void)refresh;

// opens the panel
- (void)showPanel;

// takes the icon out of the menu bar
- (void)remove;

@end

NS_ASSUME_NONNULL_END
