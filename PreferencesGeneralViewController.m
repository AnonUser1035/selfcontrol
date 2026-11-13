//
//  PreferencesGeneralViewController.m
//  SelfControl
//
//  Created by Charles Stigler on 9/27/14.
//
//

#import "PreferencesGeneralViewController.h"
#import "SCSettings.h"
#import "SCUIUtilities.h"
#import <ServiceManagement/ServiceManagement.h>

@interface PreferencesGeneralViewController ()

@property (nonatomic, strong) NSButton* openAtLoginCheckbox; // fork

@end

@implementation PreferencesGeneralViewController

- (instancetype)init {
    return [super initWithNibName: @"PreferencesGeneralViewController" bundle: nil];
}

- (void)viewDidLoad  {
    // set the valid sounds in the Block Sound menu
    [self.soundMenu removeAllItems];
    [self.soundMenu addItemsWithTitles: SCConstants.systemSoundNames];

    [self addMenuBarControls];
}

- (void)viewWillAppear {
    [super viewWillAppear];
    [self updateOpenAtLoginCheckbox]; // may have changed in System Settings
}

#pragma mark Menu bar (fork)

// The rest of this pane is in the xib; these two go underneath, built in code like the Schedules window.
- (void)addMenuBarControls {
    NSView* view = self.view;
    CGFloat rowSpacing = 34;
    CGFloat extraHeight = 2 * rowSpacing;

    // grow the pane downwards: everything already in it keeps its distance from the top
    BOOL autoresizes = view.autoresizesSubviews;
    view.autoresizesSubviews = NO;
    [view setFrameSize: NSMakeSize(view.frame.size.width, view.frame.size.height + extraHeight)];
    for (NSView* subview in view.subviews) {
        [subview setFrameOrigin: NSMakePoint(subview.frame.origin.x, subview.frame.origin.y + extraHeight)];
    }
    view.autoresizesSubviews = autoresizes;

    NSButton* menuBarCheckbox = [NSButton checkboxWithTitle: NSLocalizedString(@"Show SelfControl in the menu bar", @"Menu bar icon preference")
                                                     target: nil
                                                     action: nil];
    menuBarCheckbox.toolTip = NSLocalizedString(@"Shows whether a block is running and your upcoming scheduled blocks. SelfControl keeps running in the menu bar when you close its windows.", @"Menu bar icon preference tooltip");
    menuBarCheckbox.frame = NSMakeRect(18, 19 + rowSpacing, view.frame.size.width - 36, 18);
    menuBarCheckbox.autoresizingMask = NSViewMaxXMargin | NSViewMinYMargin;
    [menuBarCheckbox bind: NSValueBinding
                 toObject: [NSUserDefaultsController sharedUserDefaultsController]
              withKeyPath: @"values.ShowMenuBarIcon"
                  options: nil];
    [view addSubview: menuBarCheckbox];

    self.openAtLoginCheckbox = [NSButton checkboxWithTitle: NSLocalizedString(@"Open SelfControl at login", @"Open at login preference")
                                                    target: self
                                                    action: @selector(toggleOpenAtLogin:)];
    self.openAtLoginCheckbox.frame = NSMakeRect(18, 19, view.frame.size.width - 36, 18);
    self.openAtLoginCheckbox.autoresizingMask = NSViewMaxXMargin | NSViewMinYMargin;
    [view addSubview: self.openAtLoginCheckbox];
    [self updateOpenAtLoginCheckbox];
}

- (void)updateOpenAtLoginCheckbox {
    SMAppServiceStatus status = [SMAppService mainAppService].status;
    self.openAtLoginCheckbox.state = (status == SMAppServiceStatusEnabled) ? NSControlStateValueOn : NSControlStateValueOff;
}

- (IBAction)toggleOpenAtLogin:(NSButton*)sender {
    SMAppService* service = [SMAppService mainAppService];
    NSError* error = nil;
    BOOL ok = (sender.state == NSControlStateValueOn) ? [service registerAndReturnError: &error] : [service unregisterAndReturnError: &error];
    if (service.status == SMAppServiceStatusRequiresApproval) {
        // the user has to allow it in System Settings > General > Login Items
        [SMAppService openSystemSettingsLoginItems];
    } else if (!ok && error != nil) {
        [[NSAlert alertWithError: error] beginSheetModalForWindow: self.view.window completionHandler: nil];
    }
    [self updateOpenAtLoginCheckbox];
}

- (IBAction)soundSelectionChanged:(NSPopUpButton*)sender {
	// Map the tags used in interface builder to the sound
    NSArray<NSString*>* systemSoundNames = SCConstants.systemSoundNames;
	
    NSString* selectedSoundName = sender.titleOfSelectedItem;
    NSUInteger blockSoundIndex = [systemSoundNames indexOfObject: selectedSoundName];
    if (blockSoundIndex == NSNotFound) {
        NSLog(@"WARNING: User selected unknown alert sound %@.", selectedSoundName);
        NSError* err = [SCErr errorWithCode: 310];
        [SCSentry captureError: err];
        [SCUIUtilities presentError: err];
        return;
    }

    // now play the sound to preview it for the user
    NSSound* alertSound = [NSSound soundNamed: systemSoundNames[blockSoundIndex]];
	if(!alertSound) {
		NSLog(@"WARNING: Alert sound not found.");
        NSError* err = [SCErr errorWithCode: 311];
        [SCSentry captureError: err];
        [SCUIUtilities presentError: err];
	} else {
		[alertSound play];
	}
}

#pragma mark MASPreferencesViewController

- (NSString*)identifier {
	return @"GeneralPreferences";
}
- (NSImage *)toolbarItemImage {
	return [NSImage imageNamed: NSImageNamePreferencesGeneral];
}

- (NSString *)toolbarItemLabel {
	return NSLocalizedString(@"General", @"Toolbar item name for the General preference pane");
}

@end
