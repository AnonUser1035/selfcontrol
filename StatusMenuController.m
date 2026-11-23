//
//  StatusMenuController.m
//  SelfControl
//
//  fork: the menu bar icon, its panel and its right-click menu.
//

#import "StatusMenuController.h"
#import "SCUIUtilities.h"

@interface StatusMenuController () <NSPopoverDelegate>

@property (nonatomic, strong, nullable) NSStatusItem* statusItem;
@property (nonatomic, weak) id<SCMenuBarTarget> target;
@property (nonatomic, strong) CalendarPanelController* panel;
@property (nonatomic, strong) NSPopover* popover;
@property (nonatomic, strong, nullable) NSTimer* refreshTimer;

@end

static void* kPanelSizeContext = &kPanelSizeContext;

@implementation StatusMenuController

- (instancetype)initWithTarget:(id<SCMenuBarTarget>)target xpc:(SCXPCClient*)xpc {
    if (self = [super init]) {
        _target = target;
        _statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength: NSSquareStatusItemLength];
        _statusItem.autosaveName = @"SelfControlStatusItem"; // keeps the spot the user dragged it to
        _statusItem.button.target = self;
        _statusItem.button.action = @selector(statusItemClicked:);
        [_statusItem.button sendActionOn: NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp];

        _panel = [[CalendarPanelController alloc] initWithXPCClient: xpc target: target];
        __weak typeof(self) weakSelf = self;
        _panel.closePanel = ^{ [weakSelf.popover performClose: nil]; };
        _panel.panelIsShown = ^BOOL{ return weakSelf.popover.isShown; };

        _popover = [NSPopover new];
        _popover.behavior = NSPopoverBehaviorTransient;
        _popover.contentViewController = _panel;
        _popover.delegate = self;
        // the panel widens for the week view; follow it (animated)
        [_panel addObserver: self forKeyPath: @"preferredContentSize" options: 0 context: kPanelSizeContext];

        _blockRunning = [SCUIUtilities blockIsRunning];
        [self updateIcon];

        // the app refreshes us when the daemon says something changed; this catches anything it misses
        _refreshTimer = [NSTimer scheduledTimerWithTimeInterval: 60 repeats: YES block:^(NSTimer* timer) {
            weakSelf.blockRunning = [SCUIUtilities blockIsRunning];
        }];
        _refreshTimer.tolerance = 10;
    }
    return self;
}

- (void)dealloc {
    [_panel removeObserver: self forKeyPath: @"preferredContentSize" context: kPanelSizeContext];
    [self remove];
}

- (void)observeValueForKeyPath:(NSString*)keyPath ofObject:(id)object change:(NSDictionary*)change context:(void*)context {
    if (context != kPanelSizeContext) {
        [super observeValueForKeyPath: keyPath ofObject: object change: change context: context];
        return;
    }
    NSSize size = self.panel.preferredContentSize;
    if (!NSEqualSizes(self.popover.contentSize, size)) self.popover.contentSize = size;
}

- (void)remove {
    [self.refreshTimer invalidate];
    self.refreshTimer = nil;
    [self.popover close];
    if (self.statusItem != nil) {
        [[NSStatusBar systemStatusBar] removeStatusItem: self.statusItem];
        self.statusItem = nil;
    }
}

- (void)refresh {
    self.blockRunning = [SCUIUtilities blockIsRunning];
    if (self.popover.isShown) [self.panel refresh];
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

#pragma mark Clicks

- (void)statusItemClicked:(id)sender {
    NSEvent* event = NSApp.currentEvent;
    BOOL secondary = event.type == NSEventTypeRightMouseUp || (event.modifierFlags & NSEventModifierFlagControl);
    if (secondary) {
        [self.popover performClose: nil];
        [self showContextMenu];
    } else if (self.popover.isShown) {
        [self.popover performClose: nil];
    } else {
        [self showPanel];
    }
}

- (void)showPanel {
    NSStatusBarButton* button = self.statusItem.button;
    if (button == nil) return;
    // so the panel's text fields get the keyboard, even when we're running from the menu bar only
    if (@available(macOS 14.0, *)) {
        [NSApp activate];
    } else {
        [NSApp activateIgnoringOtherApps: YES];
    }
    [self.panel prepareToShow];
    [self.popover showRelativeToRect: button.bounds ofView: button preferredEdge: NSRectEdgeMinY];
    button.highlighted = YES;
}

- (void)popoverDidClose:(NSNotification*)notification {
    self.statusItem.button.highlighted = NO;
}

- (void)showContextMenu {
    NSMenu* menu = [NSMenu new];
    menu.autoenablesItems = NO;
    [menu addItem: [self itemWithTitle: @"Schedules…" action: @selector(showSchedules:) target: self.target]];
    [menu addItem: [self itemWithTitle: @"Open SelfControl" action: @selector(showMainWindow:) target: self.target]];
    [menu addItem: [NSMenuItem separatorItem]];
    [menu addItem: [self itemWithTitle: @"Preferences…" action: @selector(openPreferences:) target: self.target]];
    [menu addItem: [NSMenuItem separatorItem]];
    [menu addItem: [self itemWithTitle: @"Quit SelfControl" action: @selector(terminate:) target: NSApp]];

    NSStatusBarButton* button = self.statusItem.button;
    [menu popUpMenuPositioningItem: nil atLocation: NSMakePoint(0, NSHeight(button.bounds) + 5) inView: button];
}

- (NSMenuItem*)itemWithTitle:(NSString*)title action:(SEL)action target:(id)target {
    NSMenuItem* item = [[NSMenuItem alloc] initWithTitle: title action: action keyEquivalent: @""];
    item.target = target;
    return item;
}

@end
