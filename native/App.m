#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <ServiceManagement/ServiceManagement.h>
#import "Relay.h"
#import "Preferences.h"
#import <stdatomic.h>

extern void rt_support_start(void);
extern void rt_update_policy(void);
extern void rt_watch(pid_t pid);
static NSString *const AltTabID = @"com.lwouis.alt-tab-macos";
static CFMachPortRef tap;
static CFRunLoopSourceRef source;
static _Atomic(CGDirectDisplayID) displayID;
static NSMutableArray<NSEvent *> *earlySearch;

CGDirectDisplayID rt_display_id(void) { return displayID; }

NSScreen *rt_screen(void) {
    CGDirectDisplayID target = displayID;
    for (NSScreen *screen in NSScreen.screens)
        if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == target) return screen;
    return NSScreen.mainScreen;
}

void rt_session_start(void) {
    earlySearch = nil;
    NSArray<NSScreen *> *screens = NSScreen.screens;
    NSScreen *screen = screens.firstObject;
    if (screens.count > 1 && RTInt(@"showOnScreen") != 2) {
        if (RTInt(@"showOnScreen") == 1) {
            for (NSScreen *s in screens) if (NSPointInRect(NSEvent.mouseLocation, s.frame)) { screen = s; break; }
        } else {
            pid_t front = rt_front();
            NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, 0));
            for (NSDictionary *row in windows) {
                if ([row[@"kCGWindowOwnerPID"] intValue] != front || [row[@"kCGWindowLayer"] intValue]) continue;
                CGRect frame;
                if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)row[@"kCGWindowBounds"], &frame)) continue;
                NSPoint center = NSMakePoint(CGRectGetMidX(frame), NSMaxY(screens.firstObject.frame) - CGRectGetMidY(frame));
                for (NSScreen *s in screens) if (NSPointInRect(center, s.frame)) { screen = s; break; }
                break;
            }
        }
    }
    displayID = [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
}

void rt_flush_text(void) {
    if (!earlySearch.count) return;
    NSArray *events = earlySearch;
    earlySearch = nil;
    NSWindow *window = NSApp.keyWindow;
    if (window.level != NSPopUpMenuWindowLevel) return;
    for (NSEvent *event in events) [window sendEvent:event];
}

void rt_dispatch_frame(void *frame) {
    dispatch_async(dispatch_get_main_queue(), ^{ rt_present(frame); });
}

static CGEventRef intercept(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *context) {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        rt_cancel();
        if (tap) CGEventTapEnable(tap, true);
        return event;
    }
    if (type == kCGEventLeftMouseDown || type == kCGEventRightMouseDown) {
        if (!rt_active()) return event;
        for (NSWindow *window in NSApp.windows) {
            if (window.visible && !window.ignoresMouseEvents && window.level == NSPopUpMenuWindowLevel &&
                NSPointInRect(NSEvent.mouseLocation, window.frame)) return event;
        }
        rt_cancel();
        return event;
    }
    if (rt_recording() || (rt_searching() && type == kCGEventKeyDown && rt_search_marked())) return event;
    uint16_t key = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
    CGEventFlags flags = CGEventGetFlags(event);
    bool repeat = CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat) != 0;
    bool consumed = rt_input(type, key, flags, repeat);
    if (!rt_searching()) earlySearch = nil;
    else if (!consumed && type == kCGEventKeyDown && NSApp.keyWindow.level != NSPopUpMenuWindowLevel) {
        // Keep text out of the previously focused app during discovery and the display delay.
        if (!earlySearch) earlySearch = [NSMutableArray array];
        NSEvent *e = [NSEvent eventWithCGEvent:event];
        if (e && earlySearch.count < 128) [earlySearch addObject:e];
        return NULL;
    }
    return consumed ? NULL : event;
}

static void stop(void) {
    rt_cancel();
    earlySearch = nil;
    rt_gestures(NO);
    if (!tap) return;
    CGEventTapEnable(tap, false);
    CFRunLoopRemoveSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
    CFRelease(source);
    CFMachPortInvalidate(tap);
    CFRelease(tap);
    source = NULL;
    tap = NULL;
    rt_watch(0);
}

static BOOL start(void) {
    if (tap) return YES;
    CGEventMask mask = CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp) |
        CGEventMaskBit(kCGEventFlagsChanged) | CGEventMaskBit(kCGEventLeftMouseDown) | CGEventMaskBit(kCGEventRightMouseDown);
    tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault, mask, intercept, NULL);
    if (!tap) return NO;
    source = CFMachPortCreateRunLoopSource(NULL, tap, 0);
    CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
    CGEventTapEnable(tap, true);
    rt_watch(rt_front());
    rt_warm_inventory();
    rt_gestures(YES);
    return YES;
}

static NSRunningApplication *original(void) {
    return [NSRunningApplication runningApplicationsWithBundleIdentifier:AltTabID].firstObject;
}

void rt_login(void) {
    SMAppService *service = SMAppService.mainAppService;
    NSError *error = nil;
    if (service.status == SMAppServiceStatusEnabled) [service unregisterAndReturnError:&error];
    else if (service.status == SMAppServiceStatusRequiresApproval) [SMAppService openSystemSettingsLoginItems];
    else [service registerAndReturnError:&error];
    if (error) [[NSAlert alertWithError:error] runModal];
}

void rt_permissions(void) {
    BOOL access = AXIsProcessTrusted();
    BOOL images = CGPreflightScreenCaptureAccess();
    NSAlert *alert = [NSAlert new];
    alert.messageText = RTL(@"Check permissions…");
    alert.informativeText = [NSString stringWithFormat:@"%@: %@\n%@: %@\n\n%@",
        RTL(@"Accessibility"), access ? RTL(@"Allowed") : RTL(@"Disabled"),
        RTL(@"Screen Recording"), images ? RTL(@"Allowed") : RTL(@"Disabled"),
        @"Accessibility lets RelayTab switch windows. Screen Recording is optional and enables thumbnails and previews. No images are sent or saved."];
    [alert addButtonWithTitle:RTL(@"Done")];
    [alert addButtonWithTitle:RTL(@"Accessibility")];
    [alert addButtonWithTitle:RTL(@"Screen Recording")];
    NSModalResponse choice = [alert runModal];
    if (choice == NSAlertSecondButtonReturn) {
        if (!access) AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge NSString *)kAXTrustedCheckOptionPrompt:@YES});
        [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"]];
    } else if (choice == NSAlertThirdButtonReturn) {
        if (!images) CGRequestScreenCaptureAccess();
        [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"]];
    }
    rt_capture_settings();
}

@interface RTApp : NSObject <NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate>
@property(strong) NSStatusItem *status;
@property(strong) NSWindow *setup;
@property(strong) NSTextField *heading, *detail;
@property(strong) NSButton *next;
@property(strong) NSTimer *permissionTimer;
@property(copy) NSString *state;
@property BOOL paused;
@property BOOL conflict;
@property BOOL takePriority;
@property BOOL ready;
@end

@implementation RTApp
- (void)applicationDidFinishLaunching:(NSNotification *)note {
    rt_preferences_init();
    self.status = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    self.status.menu = [NSMenu new];
    self.status.menu.delegate = self;
    self.status.menu.autoenablesItems = NO;
    NSNotificationCenter *workspace = NSWorkspace.sharedWorkspace.notificationCenter;
    [workspace addObserver:self selector:@selector(activated:) name:NSWorkspaceDidActivateApplicationNotification object:nil];
    // Workspace launch/termination notifications omit UI agents such as AltTab.
    [NSWorkspace.sharedWorkspace addObserver:self forKeyPath:@"runningApplications" options:0 context:NULL];
    [workspace addObserver:self selector:@selector(suspend:) name:NSWorkspaceWillSleepNotification object:nil];
    for (NSString *event in @[NSWorkspaceDidLaunchApplicationNotification, NSWorkspaceDidTerminateApplicationNotification,
                               NSWorkspaceDidHideApplicationNotification, NSWorkspaceDidUnhideApplicationNotification,
                               NSWorkspaceActiveSpaceDidChangeNotification])
        [workspace addObserver:self selector:@selector(inventory:) name:event object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(configuration:) name:@"RTConfiguration" object:nil];
    [workspace addObserver:self selector:@selector(wake:) name:NSWorkspaceDidWakeNotification object:nil];
    [self reconcile];
    self.ready = YES;
    rt_support_start();
    if (!tap) [self showSetup:nil];
}

- (void)configuration:(NSNotification *)notification {
    [self reconcile];
    rt_gestures(tap != NULL);
    rt_update_policy();
}
- (void)inventory:(NSNotification *)note { rt_refresh(); }
- (void)applicationDidBecomeActive:(NSNotification *)note { if (self.ready) rt_capture_settings(); }
- (void)activated:(NSNotification *)note {
    if (tap) rt_watch([note.userInfo[NSWorkspaceApplicationKey] processIdentifier]);
}
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    dispatch_async(dispatch_get_main_queue(), ^{
        if ((original() != nil) != self.conflict) [self reconcile];
    });
}
- (void)suspend:(id)sender { stop(); }
- (void)wake:(id)sender { [self reconcile]; }
- (void)applicationWillTerminate:(NSNotification *)note {
    [NSWorkspace.sharedWorkspace removeObserver:self forKeyPath:@"runningApplications"];
    stop();
}
- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    if (tap) rt_settings(); else [self showSetup:nil];
    return YES;
}

- (void)reconcile {
    BOOL trusted = AXIsProcessTrusted();
    BOOL conflict = original() != nil;
    self.conflict = conflict;
    BOOL waiting = conflict && !self.takePriority;
    if (self.paused || !trusted || waiting) stop();
    else start();
    self.state = self.paused ? @"Switching paused" : !trusted ? @"Allow Accessibility" :
        waiting ? @"AltTab is running" : tap ? @"Ready to switch" : @"Shortcut unavailable";
    NSInteger style = MAX(0, MIN(5, RTInt(@"menubarIcon")));
    NSArray *symbols = @[@"rectangle.on.rectangle",@"rectangle.on.rectangle.fill",@"rectangle.on.rectangle.fill",
                         @"macwindow.on.rectangle",@"square.stack.fill",@"square.stack.fill"];
    NSImage *image = [NSImage imageWithSystemSymbolName:tap ? symbols[style] : @"pause.rectangle" accessibilityDescription:@"RelayTab"];
    self.status.button.image = image;
    self.status.button.contentTintColor = tap && style%3==2 ? NSColor.controlAccentColor : nil;
    self.status.visible = !tap || RTInt(@"menubarIconShown");
    self.status.button.toolTip = [@"RelayTab · " stringByAppendingString:self.state];
    if (!self.setup) return;
    self.heading.stringValue = self.state;
    self.detail.stringValue = self.paused ? @"RelayTab is not handling keyboard shortcuts." :
        !trusted ? @"In System Settings → Privacy & Security → Accessibility, allow RelayTab to list and focus windows. Screen Recording is optional and only needed for thumbnails and previews." :
        waiting ? @"Both apps use ⌘Tab. Try RelayTab without quitting AltTab or changing login items. Pause or quit RelayTab to switch back." :
        tap ? [NSString stringWithFormat:@"RelayTab is active. Configure search, appearance and shortcuts in Settings. %lu exception rules loaded.", (unsigned long)[NSUserDefaults.standardUserDefaults arrayForKey:@"Exclusions"].count] :
        @"macOS did not allow the keyboard shortcut. Check RelayTab in Accessibility, then try again.";
    self.next.title = self.paused ? @"Resume" : !trusted ? @"Open Accessibility…" : waiting ?
        @"Use RelayTab" : tap ? @"Done" : @"Try Again";
    [self.permissionTimer invalidate];
    self.permissionTimer = nil;
    if (!trusted && !self.paused) {
        self.permissionTimer = [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer) {
            if (AXIsProcessTrusted()) [self reconcile];
        }];
    }
}

- (void)advance:(id)sender {
    if (self.paused) self.paused = NO;
    else if (!AXIsProcessTrusted()) {
        AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge NSString *)kAXTrustedCheckOptionPrompt:@YES});
        [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"]];
        return;
    } else if (tap) { [self.setup close]; return; }
    else if (original()) self.takePriority = YES;
    [self reconcile];
}

static NSTextField *label(NSString *text, NSRect frame, NSFont *font) {
    NSTextField *v = [NSTextField wrappingLabelWithString:text];
    v.frame = frame;
    v.font = font;
    return v;
}

- (void)showSetup:(id)sender {
    if (!self.setup) {
        NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,474,354)
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
        self.setup = w;
        w.title = @"RelayTab";
        w.delegate = self;
        w.releasedWhenClosed = NO;
        [w center];
        NSImageView *icon = [NSImageView imageViewWithImage:NSApp.applicationIconImage];
        icon.frame = NSMakeRect(21, 273, 60, 60);
        [w.contentView addSubview:icon];
        self.heading = label(@"", NSMakeRect(91, 284, 360, 34), [NSFont boldSystemFontOfSize:23]);
        self.detail = label(@"", NSMakeRect(28, 200, 418, 68), [NSFont systemFontOfSize:14]);
        [w.contentView addSubview:self.heading];
        [w.contentView addSubview:self.detail];
        NSBox *box = [[NSBox alloc] initWithFrame:NSMakeRect(25, 70, 424, 123)];
        box.titlePosition = NSNoTitle;
        [w.contentView addSubview:box];
        NSMutableArray *keys = [NSMutableArray array], *help = [NSMutableArray array];
        for (NSUInteger i = 0; i < MIN(3, RTInt(@"shortcutCount")); i++) {
            [keys addObject:[NSString stringWithFormat:@"%@ %@", rt_shortcut_label(RTKey(@"holdShortcut", i)),rt_shortcut_label(RTKey(@"nextWindowShortcut", i))]];
            NSArray *modes = @[@"All apps",@"Active app",@"Non-active apps",@"Windows under the cursor",@"App under the cursor"];
            [help addObject:RTL(modes[RTOption(@"appsToShow",i)])];
        }
        [keys addObjectsFromArray:@[rt_shortcut_label(@"searchShortcut"),rt_shortcut_label(@"cancelShortcut")]];
        [help addObjectsFromArray:@[RTL(@"Find a window by typing"),RTL(@"Cancel")]];
        for (NSUInteger i = 0; i < keys.count; ++i) {
            CGFloat y = 88 - i*21;
            [box.contentView addSubview:label(keys[i], NSMakeRect(12,y,134,20), [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold])];
            [box.contentView addSubview:label(help[i], NSMakeRect(146,y,261,20), [NSFont systemFontOfSize:13])];
        }
        self.next = [NSButton buttonWithTitle:@"" target:self action:@selector(advance:)];
        self.next.frame = NSMakeRect(247, 19, 204, 32);
        self.next.bezelStyle = NSBezelStyleRounded;
        self.next.keyEquivalent = @"\r";
        [w.contentView addSubview:self.next];
    }
    [self reconcile];
    [NSApp activateIgnoringOtherApps:YES];
    [self.setup makeKeyAndOrderFront:nil];
}

- (void)windowWillClose:(NSNotification *)note {
    [self.permissionTimer invalidate];
    self.permissionTimer = nil;
    self.setup = nil;
    self.heading = self.detail = nil;
    self.next = nil;
}

- (void)showSwitcher:(id)sender { if (tap) rt_open(); }
- (void)pause:(id)sender { self.paused = !self.paused; [self reconcile]; }
- (void)settings:(id)sender { rt_settings(); }
- (void)permissions:(id)sender { rt_permissions(); }
- (void)login:(id)sender { rt_login(); }
- (void)about:(id)sender {
    NSURL *url = [NSBundle.mainBundle URLForResource:@"NOTICE" withExtension:nil];
    NSString *text = [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:NULL];
    [NSApp activateIgnoringOtherApps:YES];
    [NSApp orderFrontStandardAboutPanelWithOptions:@{NSAboutPanelOptionCredits:[[NSAttributedString alloc] initWithString:text]}];
}
- (void)source:(id)sender {
    [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[[NSBundle.mainBundle URLForResource:@"RelayTab-source" withExtension:@"zip"]]];
}
- (void)updates:(id)sender { rt_check_updates(); }
- (void)diagnostics:(id)sender { rt_diagnostics(); }
- (void)feedback:(id)sender { rt_feedback(); }

- (void)menuNeedsUpdate:(NSMenu *)menu {
    [self reconcile];
    [menu removeAllItems];
    [menu addItemWithTitle:[@"RelayTab · " stringByAppendingString:self.state] action:nil keyEquivalent:@""].enabled = NO;
    [menu addItemWithTitle:@"Show Switcher" action:@selector(showSwitcher:) keyEquivalent:@""].enabled = tap != NULL;
    [menu addItemWithTitle:RTL(@"Settings…") action:@selector(settings:) keyEquivalent:@","];
    [menu addItemWithTitle:RTL(@"Check permissions…") action:@selector(permissions:) keyEquivalent:@""];
    [menu addItemWithTitle:self.paused ? @"Resume Switching" : @"Pause Switching" action:@selector(pause:) keyEquivalent:@""];
    [menu addItem:NSMenuItem.separatorItem];
    SMAppServiceStatus status = SMAppService.mainAppService.status;
    NSMenuItem *login = [menu addItemWithTitle:status == SMAppServiceStatusRequiresApproval ? @"Approve in Login Items…" : @"Launch at Login"
                                        action:@selector(login:) keyEquivalent:@""];
    login.state = status == SMAppServiceStatusEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:[NSString stringWithFormat:RTL(@"About %@"),@"RelayTab"] action:@selector(about:) keyEquivalent:@""];
    [menu addItemWithTitle:RTL(@"Check for updates…") action:@selector(updates:) keyEquivalent:@""];
    [menu addItemWithTitle:RTL(@"Send feedback") action:@selector(feedback:) keyEquivalent:@""];
    [menu addItemWithTitle:RTL(@"Debug Logs") action:@selector(diagnostics:) keyEquivalent:@""];
    [menu addItemWithTitle:RTL(@"Source code") action:@selector(source:) keyEquivalent:@""];
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:@"Quit RelayTab" action:@selector(terminate:) keyEquivalent:@"q"];
    for (NSMenuItem *item in menu.itemArray) item.target = item.action == @selector(terminate:) ? NSApp : self;
}
@end

void rt_run(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        RTApp *delegate __attribute__((objc_precise_lifetime)) = [RTApp new];
        NSApp.delegate = delegate;
        [NSApp run];
    }
}
