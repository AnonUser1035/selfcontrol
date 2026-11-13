//
//  StatusMenuController.h
//  SelfControl
//
//  fork: the menu bar icon. Its menu shows whether a block is running and the scheduled
//  blocks coming up in the next week. It's read-only on purpose: loosening a schedule
//  stays in the Schedules window, a few clicks further away.
//

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@interface StatusMenuController : NSObject <NSMenuDelegate>

// `target` handles the menu's showMainWindow: and showSchedules: actions
- (instancetype)initWithTarget:(id)target;

// switches the icon between idle and blocking
@property (nonatomic, assign) BOOL blockRunning;

// takes the icon out of the menu bar
- (void)remove;

@end

NS_ASSUME_NONNULL_END
