// Adapted 2026-12-14 from AltTab 11.11.0, GPL-3.0:
// src/switcher/state/{Application,ExceptionMatcher,Spaces,Window,WindowAdmissionResolver,
// WindowFilterResolver,WindowTitle,TabGroupResolver}.swift, src/macos/CGSCallScheduler.swift,
// src/macos/api-wrappers/{AXUIElement,SkyLight.framework,WindowFocusEvent}.swift.
#import <ApplicationServices/ApplicationServices.h>
#import <dlfcn.h>
#import "Preferences.h"
#import "Relay.h"

// These bridges are optional. Do not depend on WindowServer pixels or use
// unbounded accessibility traversals to discover windows on other Spaces.
extern AXError _AXUIElementGetWindow(AXUIElementRef, CGWindowID *) __attribute__((weak_import));
extern AXUIElementRef _AXUIElementCreateWithRemoteToken(CFDataRef) __attribute__((weak_import));
extern int CGSMainConnectionID(void) __attribute__((weak_import));
extern CFArrayRef CGSCopyManagedDisplaySpaces(int) __attribute__((weak_import));
extern CFArrayRef CGSCopySpacesForWindows(int, int, CFArrayRef) __attribute__((weak_import));
extern CFArrayRef CGSCopyWindowsWithOptionsAndTags(int, NSInteger, CFArrayRef, NSInteger, NSInteger *, NSInteger *) __attribute__((weak_import));
extern CFStringRef CGSCopyActiveMenuBarDisplayIdentifier(int) __attribute__((weak_import));

static uint64_t now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static AXUIElementRef axElement(id object) {
    if (!object || CFGetTypeID((__bridge CFTypeRef)object) != AXUIElementGetTypeID()) return NULL;
    AXUIElementRef element = (__bridge AXUIElementRef)object;
    AXUIElementSetMessagingTimeout(element, 0.025);
    return element;
}

static CGWindowID number(AXUIElementRef window) {
    if (!_AXUIElementGetWindow) return (uint32_t)CFHash(window) ?: UINT32_MAX;
    CGWindowID wid = 0;
    return _AXUIElementGetWindow(window, &wid) == kAXErrorSuccess ? wid : 0;
}

static id value(AXUIElementRef element, NSString *attribute) {
    CFTypeRef result = NULL;
    if (element) AXUIElementCopyAttributeValue(element, (__bridge CFStringRef)attribute, &result);
    return CFBridgingRelease(result);
}

static BOOL flag(id item) {
    return [item isKindOfClass:NSNumber.class] && [item boolValue];
}

static NSArray *copyValues(AXUIElementRef element, NSArray *attributes, AXError *error) {
    CFArrayRef result = NULL;
    *error = element ? AXUIElementCopyMultipleAttributeValues(element, (__bridge CFArrayRef)attributes, 0, &result)
                     : kAXErrorInvalidUIElement;
    if (*error != kAXErrorSuccess) return nil;
    return CFBridgingRelease(result);
}

static NSArray *values(AXUIElementRef element, NSArray *attributes) {
    AXError error;
    return copyValues(element, attributes, &error);
}

static NSArray *applicationWindows(pid_t pid) {
    AXUIElementRef ax = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(ax, 0.055);
    NSArray *fields = values(ax, @[@"AXWindows", @"AXMainWindow", @"AXFocusedWindow"]);
    CFRelease(ax);
    return fields.count == 3 ? fields : nil;
}

// Bound concurrent IPC, including when a summon overlaps the launch warmup.
// Only the inventory thread touches Space/remote caches and emits Rust rows.
static NSOperationQueue *inventoryQueue(void) {
    static NSOperationQueue *queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = [NSOperationQueue new];
        queue.name = @"dev.relaytab.inventory";
        queue.qualityOfService = NSQualityOfServiceUtility;
        queue.maxConcurrentOperationCount = 4;
    });
    return queue;
}

void rt_warm_inventory(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ @autoreleasepool {
            for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications) {
                pid_t pid = app.processIdentifier;
                if (pid <= 0 || pid == getpid() || app.activationPolicy != NSApplicationActivationPolicyRegular ||
                    app.terminated || !app.finishedLaunching) continue;
                [inventoryQueue() addOperationWithBlock:^{ @autoreleasepool {
                    // First AX access can start the app's accessibility service.
                    // Discard the handles immediately; never ask for window content.
                    AXUIElementRef ax = AXUIElementCreateApplication(pid);
                    AXUIElementSetMessagingTimeout(ax, 0.10);
                    value(ax, @"AXWindows");
                    CFRelease(ax);
                }}];
            }
        }});
    });
}

@interface RTAppRead : NSOperation {
@public
    NSRunningApplication *application;
    NSArray *rules, *attributes;
    uint32_t status;
}
@end
@implementation RTAppRead
- (void)main {
    @autoreleasepool { attributes = applicationWindows(application.processIdentifier); }
}
@end

static BOOL applies(NSDictionary *rule, NSString *bundle) {
    NSString *prefix = rule[@"bundleIdentifier"];
    return prefix.length && [bundle hasPrefix:prefix];
}

static BOOL excluded(NSArray *rules, NSString *title, BOOL windowless, BOOL explicitApp) {
    for (NSDictionary *rule in rules) {
        NSInteger mode = [rule[@"hide"] integerValue];
        if (!mode && [rule[@"windowTitleDoesNotContain"] boolValue]) mode = 4;
        if (!explicitApp && (mode == 1 || (mode == 2 && windowless))) return YES;
        if (!title || (mode != 3 && mode != 4)) continue;
        id patterns = rule[@"windowTitleContains"];
        if ([patterns isKindOfClass:NSString.class]) patterns = @[patterns];
        if (![patterns isKindOfClass:NSArray.class]) continue;
        BOOL any = NO, matches = NO;
        for (NSString *pattern in patterns) {
            if (![pattern isKindOfClass:NSString.class] || !pattern.length) continue;
            any = YES;
            if ([title containsString:pattern]) { matches = YES; break; }
        }
        if (any && (mode == 3 ? matches : !matches)) return YES;
    }
    return NO;
}

int32_t rt_front(void) {
    return NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier ?: -1;
}

// Called on trigger chords only. A blanket rule must win even if an earlier
// matching prefix requested only fullscreen passthrough.
BOOL rt_passthrough(void) {
    NSRunningApplication *app = NSWorkspace.sharedWorkspace.frontmostApplication;
    if (app.processIdentifier == getpid()) return NO;
    BOOL checkFullscreen = NO;
    for (NSDictionary *rule in [NSUserDefaults.standardUserDefaults arrayForKey:@"Exclusions"]) {
        if (!applies(rule, app.bundleIdentifier)) continue;
        NSInteger mode = [rule[@"ignore"] integerValue];
        if (mode == 1) return YES;
        if (mode == 2) checkFullscreen = YES;
    }
    if (!checkFullscreen) return NO;
    AXUIElementRef ax = AXUIElementCreateApplication(app.processIdentifier);
    AXUIElementSetMessagingTimeout(ax, 0.025);
    NSArray *fields = values(ax, @[@"AXFocusedWindow", @"AXMainWindow"]);
    CFRelease(ax);
    for (id object in fields) {
        AXUIElementRef window = axElement(object);
        if (window) return flag(value(window, @"AXFullScreen"));
    }
    return NO;
}

// Watch only the active application. Keep focus IPC off the main run loop.
static dispatch_queue_t focusQueue;
static AXObserverRef observer;
static pid_t watched;
static void recordFocus(pid_t pid) {
    if (watched != pid) return;
    AXUIElementRef ax = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(ax, 0.05);
    NSArray *fields = values(ax, @[@"AXMainWindow", @"AXFocusedWindow"]);
    CFRelease(ax);
    // A sheet has its own id; remember its main window instead.
    for (id object in fields) {
        AXUIElementRef focused = axElement(object);
        if (!focused) continue;
        CGWindowID wid = number(focused);
        if (!wid) continue;
        rt_record(pid, wid);
        if (_AXUIElementGetWindow && [NSUserDefaults.standardUserDefaults boolForKey:@"captureWindowsInBackground"])
            rt_background_capture(pid, wid);
        break;
    }
}

static void changed(AXObserverRef source, AXUIElementRef element, CFStringRef name, void *context) {
    if (!CFEqual(name, kAXFocusedWindowChangedNotification)) {
        // This observer's source is installed on the main run loop. Rust
        // checks the active session there before enqueuing a refresh.
        rt_refresh();
        return;
    }
    pid_t pid = (pid_t)(intptr_t)context;
    dispatch_async(focusQueue, ^{ @autoreleasepool { recordFocus(pid); } });
}

void rt_watch(pid_t pid) {
    if (pid == getpid()) pid = 0;
    if (!focusQueue) focusQueue = dispatch_queue_create("dev.relaytab.focus", DISPATCH_QUEUE_SERIAL);
    dispatch_async(focusQueue, ^{ @autoreleasepool {
        if (observer) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), kCFRunLoopCommonModes);
            CFRelease(observer);
            observer = NULL;
        }
        watched = pid;
        if (pid <= 0) return;
        if (AXObserverCreate(pid, changed, &observer) == kAXErrorSuccess) {
            AXUIElementRef app = AXUIElementCreateApplication(pid);
            AXUIElementSetMessagingTimeout(app, 0.075);
            AXObserverAddNotification(observer, app, kAXFocusedWindowChangedNotification, (void *)(intptr_t)pid);
            AXObserverAddNotification(observer, app, kAXWindowMiniaturizedNotification, NULL);
            AXObserverAddNotification(observer, app, kAXWindowDeminiaturizedNotification, NULL);
            AXObserverAddNotification(observer, app, kAXWindowCreatedNotification, NULL);
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), kCFRunLoopCommonModes);
            CFRelease(app);
        }
        recordFocus(pid);
    }});
}

// One request-driven cache, confined to the inventory worker. Never wake up
// while idle. An unresponsive Dock cannot stall us for one timeout per icon.
static NSDictionary *badges(void) {
    static NSDictionary *cache;
    static uint64_t expires;
    uint64_t start = now();
    if (start < expires) return cache;
    expires = start + 2 * NSEC_PER_SEC;
    cache = nil;
    pid_t pid = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.dock"].firstObject.processIdentifier;
    if (!pid) return nil;
    AXUIElementRef dock = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(dock, 0.025);
    id list = [value(dock, @"AXChildren") firstObject];
    CFRelease(dock);
    NSMutableDictionary *labels = [NSMutableDictionary dictionary];
    for (id item in value(axElement(list), @"AXChildren")) {
        if (now() - start > 30 * NSEC_PER_MSEC) break;
        NSArray *fields = values(axElement(item), @[@"AXStatusLabel", @"AXURL"]);
        if (fields.count != 2 || ![fields[0] isKindOfClass:NSString.class] || ![fields[0] length]) continue;
        NSURL *url = fields[1];
        if ([url isKindOfClass:NSURL.class] && url.path) labels[url.path] = fields[0];
    }
    return cache = labels;
}

static NSString *displayUUID(CGDirectDisplayID display) {
    CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(display);
    if (!uuid) return nil;
    NSString *result = CFBridgingRelease(CFUUIDCreateString(NULL, uuid));
    CFRelease(uuid);
    return result;
}

static CGPoint cursorPosition(void) {
    CGEventRef event = CGEventCreate(NULL);
    if (!event) return CGPointMake(NAN, NAN);
    CGPoint point = CGEventGetLocation(event);
    CFRelease(event);
    return point;
}

static CGRect bounds(NSDictionary *info) {
    CGRect frame = CGRectZero;
    if (info[@"kCGWindowBounds"]) CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)info[@"kCGWindowBounds"], &frame);
    return frame;
}

// An inventory snapshot owns the Space topology for exactly one scan.
// Invert one query per Space instead of a round trip for every window.
@interface RTSpaces : NSObject {
@public
    int connection;
    NSMutableDictionary *indexes, *membership;
    NSMutableSet *visible, *preferred;
    CGRect displayBounds;
}
@end
@implementation RTSpaces
- (instancetype)init {
    if (!(self = [super init])) return nil;
    CGDirectDisplayID display = rt_display_id() ?: CGMainDisplayID();
    displayBounds = CGDisplayBounds(display);
    if (!CGSMainConnectionID || !CGSCopyManagedDisplaySpaces) return self;
    connection = CGSMainConnectionID();
    NSArray *screens = CFBridgingRelease(CGSCopyManagedDisplaySpaces(connection));
    NSString *uuid = displayUUID(display);
    indexes = [NSMutableDictionary dictionary];
    membership = [NSMutableDictionary dictionary];
    visible = [NSMutableSet set];
    for (NSDictionary *screen in screens) {
        NSDictionary *current = screen[@"Current Space"];
        NSNumber *active = current[@"id64"] ?: current[@"ManagedSpaceID"];
        if (active) [visible addObject:active];
        BOOL here = [uuid isEqual:screen[@"Display Identifier"]];
        if (here) preferred = [NSMutableSet set];
        for (NSDictionary *entry in screen[@"Spaces"]) {
            NSNumber *sid = entry[@"id64"] ?: entry[@"ManagedSpaceID"];
            if (!sid) continue;
            indexes[sid] = @(indexes.count + 1);
            if (here) [preferred addObject:sid];
            if (!CGSCopyWindowsWithOptionsAndTags) continue;
            NSInteger set = 0, clear = 0;
            NSArray *ids = CFBridgingRelease(CGSCopyWindowsWithOptionsAndTags(connection, 0, (__bridge CFArrayRef)@[sid], 7, &set, &clear));
            for (NSNumber *wid in ids) {
                id previous = membership[wid];
                if (!previous) membership[wid] = sid;
                else if ([previous isKindOfClass:NSNumber.class]) membership[wid] = [NSMutableArray arrayWithObjects:previous, sid, nil];
                else [previous addObject:sid];
            }
        }
    }
    return self;
}
- (id)spacesFor:(NSNumber *)wid {
    id result = membership[wid];
    if (!result && indexes.count && CGSCopySpacesForWindows && _AXUIElementGetWindow) {
        NSArray *ids = CFBridgingRelease(CGSCopySpacesForWindows(connection, 7, (__bridge CFArrayRef)@[wid]));
        result = ids.count == 1 ? ids.firstObject : ids;
        if (result) membership[wid] = result;
    }
    return result;
}
@end

// Deliberately retain neither a window inventory nor titles after a frame
// is dropped. The opaque handle also captures the active sibling's geometry
// for commands against an inactive native tab.
@interface RTTarget : NSObject {
@public
    id element;
    NSString *title, *app;
    CGRect frame;
    uint32_t wid, status, space, z;
    BOOL visible, onDisplay, onscreen, main, focused, tab, transparent;
}
@end
@implementation RTTarget
@end

NSInteger rt_compare_names(const void *left, const void *right) {
    @autoreleasepool {
        RTTarget *a = (__bridge RTTarget *)left, *b = (__bridge RTTarget *)right;
        NSComparisonResult result = [a->app localizedStandardCompare:b->app];
        return result ?: [a->title localizedStandardCompare:b->title];
    }
}

static void locate(RTTarget *target, RTSpaces *spaces, id ids) {
    target->visible = target->onscreen || !spaces->visible.count;
    if ([ids isKindOfClass:NSNumber.class]) {
        target->space = [spaces->indexes[ids] unsignedIntValue];
        target->visible |= [spaces->visible containsObject:ids];
        target->onDisplay = [spaces->preferred containsObject:ids];
    } else if ([ids count] > 1) {
        target->space = UINT32_MAX;
        for (NSNumber *sid in ids) {
            target->visible |= [spaces->visible containsObject:sid];
            target->onDisplay |= [spaces->preferred containsObject:sid];
        }
    }
    if (!spaces->preferred.count || !target->space)
        target->onDisplay = CGRectIsEmpty(target->frame) || CGRectIntersectsRect(target->frame, spaces->displayBounds);
}

// The AXWindows array can omit other Spaces and native background tabs.
// Recover ONLY specific missing WindowServer ids, sharing a monotonic time
// budget across the whole scan. Reuse one token and resume sparse apps on a
// later summon. A cached AX root still has to pass this scan's live reads.
static NSMutableDictionary *remoteHandles, *probeOffsets;
static void recover(pid_t pid, NSMutableSet *missing, NSMutableDictionary *roots, uint64_t *deadline) {
    if (!missing.count || !_AXUIElementCreateWithRemoteToken || !_AXUIElementGetWindow) return;
    for (NSNumber *wid in missing.allObjects) {
        id object = remoteHandles[wid];
        if (!object) continue;
        AXUIElementRef ax = axElement(object);
        pid_t owner = 0;
        if (ax && AXUIElementGetPid(ax, &owner) == kAXErrorSuccess && owner == pid && number(ax) == wid.unsignedIntValue) {
            roots[wid] = object;
            [missing removeObject:wid];
        } else [remoteHandles removeObjectForKey:wid];
    }
    if (!missing.count) return;
    if (!*deadline) *deadline = now() + 25 * NSEC_PER_MSEC;
    uint64_t end = MIN(*deadline, now() + 12 * NSEC_PER_MSEC);
    if (!probeOffsets) probeOffsets = [NSMutableDictionary dictionary];
    if (!remoteHandles) remoteHandles = [NSMutableDictionary dictionary];
    NSMutableData *token = [NSMutableData dataWithLength:20];
    uint8_t *bytes = token.mutableBytes;
    uint32_t cocoa = 0x636f636f;
    memcpy(bytes, &pid, 4);
    memcpy(bytes + 8, &cocoa, 4);
    uint64_t index = [probeOffsets[@(pid)] unsignedLongLongValue];
    for (; missing.count && now() < end; ++index) {
        memcpy(bytes + 12, &index, 8);
        AXUIElementRef ax = _AXUIElementCreateWithRemoteToken((__bridge CFDataRef)token);
        if (!ax) continue;
        AXUIElementSetMessagingTimeout(ax, 0.01);
        uint32_t wid = number(ax);
        if (wid && [missing containsObject:@(wid)] && [value(ax, @"AXRole") isEqual:@"AXWindow"]) {
            roots[@(wid)] = (__bridge id)ax;
            remoteHandles[@(wid)] = (__bridge id)ax;
            [missing removeObject:@(wid)];
        }
        CFRelease(ax);
    }
    if (missing.count && index < 65536) probeOffsets[@(pid)] = @(index);
    else [probeOffsets removeObjectForKey:@(pid)];
}

static NSString *singleLine(NSString *title) {
    NSCharacterSet *breaks = NSCharacterSet.newlineCharacterSet;
    if ([title rangeOfCharacterFromSet:breaks].location == NSNotFound) return title;
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *line in [title componentsSeparatedByCharactersInSet:breaks]) {
        NSString *text = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (text.length) [parts addObject:text];
    }
    return [parts componentsJoinedByString:@" "];
}

static RTTarget *readTarget(id object, NSNumber *wid, NSDictionary *info, NSArray *fields,
                            NSString *appName, uint32_t status, BOOL main, BOOL focused) {
    if (fields.count != 8) return nil;
    NSString *subrole = [fields[0] isKindOfClass:NSString.class] ? fields[0] : nil;
    if ([subrole isEqual:@"AXFloatingWindow"] || [subrole isEqual:@"AXSystemFloatingWindow"] ||
        [subrole isEqual:@"AXSystemDialog"] || [subrole isEqual:@"AXDesktop"]) return nil;
    BOOL fullscreen = flag(fields[3]);
    NSInteger layer = [info[@"kCGWindowLayer"] integerValue];
    main |= flag(fields[7]);
    if (layer < 0 || (layer > 0 && !main && !fullscreen)) return nil;
    NSString *title = [fields[1] isKindOfClass:NSString.class] ? fields[1] : nil;
    if (!title.length) title = info[@"kCGWindowName"];
    CGRect frame = bounds(info);
    if (CGRectIsEmpty(frame)) {
        if (CFGetTypeID((__bridge CFTypeRef)fields[4]) == AXValueGetTypeID())
            AXValueGetValue((__bridge AXValueRef)fields[4], kAXValueCGSizeType, &frame.size);
        if (CFGetTypeID((__bridge CFTypeRef)fields[5]) == AXValueGetTypeID())
            AXValueGetValue((__bridge AXValueRef)fields[5], kAXValueCGPointType, &frame.origin);
    }
    BOOL root = [fields[6] isEqual:@"AXWindow"];
    if (![subrole isEqual:@"AXStandardWindow"] && !(root && (main || focused)) &&
        !(title.length && ([subrole isEqual:@"AXDialog"] || (root && frame.size.width >= 100 && frame.size.height >= 50)))) return nil;
    RTTarget *target = [RTTarget new];
    target->element = object;
    target->app = appName;
    target->title = title.length ? singleLine(title) : appName;
    target->wid = wid.unsignedIntValue;
    target->frame = frame;
    target->status = status | (flag(fields[2]) ? RT_MINIMIZED : 0) | (fullscreen ? RT_FULLSCREEN : 0);
    target->focused = focused;
    target->main = main;
    target->onscreen = [info[@"kCGWindowIsOnscreen"] boolValue];
    target->transparent = info[@"kCGWindowAlpha"] && [info[@"kCGWindowAlpha"] doubleValue] == 0;
    return target;
}

// Inspect direct native AXTabGroup children only. A browser's document
// tabs are not separate macOS windows. Never infer membership just because
// two live windows have identical titles or geometry.
static NSCountedSet *tabTitles(RTTarget *active, uint64_t end) {
    AXUIElementRef window = axElement(active->element);
    CFArrayRef children = NULL;
    if (AXUIElementCopyAttributeValues(window, kAXChildrenAttribute, 0, 64, &children) != kAXErrorSuccess) return nil;
    for (id child in CFBridgingRelease(children)) {
        if (now() >= end) break;
        AXUIElementRef group = axElement(child);
        if (![value(group, @"AXRole") isEqual:@"AXTabGroup"]) continue;
        NSCountedSet *titles = [NSCountedSet set];
        for (id button in value(group, @"AXChildren")) {
            if (now() >= end) break;
            NSArray *fields = values(axElement(button), @[@"AXSubrole", @"AXTitle"]);
            if (fields.count == 2 && [fields[0] isEqual:@"AXTabButton"] && [fields[1] isKindOfClass:NSString.class])
                [titles addObject:fields[1]];
        }
        [titles removeObject:active->title];
        return titles;
    }
    return nil;
}

static void linkTabs(NSArray<RTTarget *> *targets, RTSpaces *spaces) {
    if (!spaces->indexes.count || targets.count < 2) return;
    uint64_t end = now() + 15 * NSEC_PER_MSEC;
    for (RTTarget *active in targets) {
        if (active->tab || !(active->space || active->onscreen) || active->transparent) continue;
        NSCountedSet *titles = nil;
        BOOL read = NO;
        for (RTTarget *candidate in targets) {
            if (candidate->onscreen || candidate->tab || candidate->space || candidate->focused ||
                candidate->status & (RT_MINIMIZED | RT_FULLSCREEN)) continue;
            BOOL sameFrame = !CGRectIsEmpty(active->frame) && CGRectEqualToRect(active->frame, candidate->frame);
            if (!(active->status & RT_FULLSCREEN) && !read && now() < end) {
                titles = tabTitles(active, end);
                read = YES;
            }
            if (![titles containsObject:candidate->title] && !(sameFrame && !titles)) continue;
            [titles removeObject:candidate->title];
            candidate->tab = YES;
            candidate->frame = active->frame;
            candidate->status = active->status;
            candidate->space = active->space;
            candidate->visible = active->visible;
            candidate->onDisplay = active->onDisplay;
        }
    }
}

static void emit(void *context, RTTarget *target, pid_t pid, NSString *badge) {
    CGRect frame = target->frame;
    RTWindow record = {
        .item = { .pid = pid, .title = target->title.UTF8String, .status = target->status,
                  .badge = badge.UTF8String ?: "", .number = target->wid, .space = target->space,
                  .app = target->app.UTF8String, .x = frame.origin.x, .y = frame.origin.y,
                  .width = frame.size.width, .height = frame.size.height },
        .order = target->z, .focused = target->focused, .mainWindow = target->main,
        .element = (__bridge const void *)target,
    };
    rt_window(context, &record);
}

void rt_scan(void *context, uint8_t profile, int32_t front) {
    @autoreleasepool {
        NSInteger apps = RTOption(@"appsToShow", profile), spacesMode = RTOption(@"spacesToShow", profile);
        BOOL screen = RTOption(@"screensToShow", profile) == 1;
        BOOL separate = RTOption(@"showTabsAsWindows", profile) == 1;
        BOOL explicitApp = apps == 1 || apps == 4;
        uint8_t hide = 0, end = 0;
        NSArray *keys = @[@"showMinimizedWindows", @"showHiddenWindows", @"showFullscreenWindows", @"showWindowlessApps"];
        for (NSUInteger i = 0; i < keys.count; ++i) {
            NSInteger option = RTOption(keys[i], profile);
            if (option == 1) hide |= 1 << i;
            if (option == 2 && i != 2) end |= 1 << i;
        }
        rt_order(context, RTOption(@"windowOrder", profile), end, RTOption(@"showAppsOrWindows", profile) == 0);
        CGPoint cursor = apps >= 3 ? cursorPosition() : CGPointZero;
        NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListExcludeDesktopElements, kCGNullWindowID));
        pid_t only = apps == 1 ? front : 0;
        if (apps == 4) {
            for (NSDictionary *info in windows) {
                if ([info[@"kCGWindowOwnerPID"] intValue] == getpid() || [info[@"kCGWindowLayer"] intValue] || ![info[@"kCGWindowIsOnscreen"] boolValue] ||
                    (info[@"kCGWindowAlpha"] && [info[@"kCGWindowAlpha"] doubleValue] <= 0)) continue;
                if (CGRectContainsPoint(bounds(info), cursor)) { only = [info[@"kCGWindowOwnerPID"] intValue]; break; }
            }
        }
        if (explicitApp && (only <= 0 || only == getpid())) return;
        RTSpaces *spaces = [RTSpaces new];
        NSMutableDictionary *byPid = [NSMutableDictionary dictionary], *order = [NSMutableDictionary dictionary];
        uint32_t rank = 0;
        for (NSDictionary *info in windows) {
            NSNumber *pid = info[@"kCGWindowOwnerPID"], *wid = info[@"kCGWindowNumber"];
            if (pid.intValue == getpid() || (only && pid.intValue != only) || (apps == 2 && pid.intValue == front)) continue;
            if (!byPid[pid]) byPid[pid] = [NSMutableDictionary dictionary];
            byPid[pid][wid] = info;
            order[wid] = @(rank++);
        }
        for (NSNumber *wid in remoteHandles.allKeys) if (!order[wid]) [remoteHandles removeObjectForKey:wid];
        for (NSNumber *pid in probeOffsets.allKeys) if (!byPid[pid]) [probeOffsets removeObjectForKey:pid];
        NSArray *exceptions = [NSUserDefaults.standardUserDefaults arrayForKey:@"Exclusions"];
        NSMutableArray<RTAppRead *> *reads = [NSMutableArray array];
        for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications) { @autoreleasepool {
            pid_t pid = app.processIdentifier;
            if ((only && pid != only) || (apps == 2 && pid == front) || pid <= 0 || pid == getpid() || app.terminated || !app.finishedLaunching) continue;
            BOOL regular = app.activationPolicy == NSApplicationActivationPolicyRegular;
            NSDictionary *surfaces = byPid[@(pid)];
            if (!regular) {
                if (app.activationPolicy == NSApplicationActivationPolicyProhibited || [app.bundleIdentifier isEqual:@"com.apple.WindowManager"]) continue;
                BOOL candidate = NO;
                for (NSNumber *wid in surfaces) {
                    NSDictionary *info = surfaces[wid];
                    if (![info[@"kCGWindowLayer"] intValue] && bounds(info).size.height >= 50) { candidate = YES; break; }
                }
                if (!candidate) continue;
            }
            uint32_t status = app.hidden ? RT_HIDDEN : 0;
            if ((status & hide) || (apps == 3 && status)) continue;
            NSMutableArray *rules = nil;
            for (NSDictionary *rule in exceptions) if (applies(rule, app.bundleIdentifier)) {
                if (!rules) rules = [NSMutableArray array];
                [rules addObject:rule];
            }
            if (excluded(rules, nil, NO, explicitApp)) continue;
            RTAppRead *read = [RTAppRead new];
            read->application = app;
            read->status = status;
            read->rules = rules;
            read.qualityOfService = NSQualityOfServiceUserInitiated;
            read.queuePriority = NSOperationQueuePriorityHigh;
            [reads addObject:read];
        }}
        if (!reads.count) return;
        // Overlap the bounded Dock read with application IPC. A single-app
        // shortcut doesn't need a thread hop or a wait on the warmup queue.
        if (reads.count == 1) [reads.firstObject start];
        else [inventoryQueue() addOperations:reads waitUntilFinished:NO];
        NSDictionary *labels = RTInt(@"hideStatusIcons") ? nil : badges();
        NSArray *windowKeys = @[@"AXSubrole", @"AXTitle", @"AXMinimized", @"AXFullScreen", @"AXSize", @"AXPosition", @"AXRole", @"AXMain"];
        uint64_t deadline = 0;
        for (RTAppRead *read in reads) { @autoreleasepool {
            [read waitUntilFinished];
            NSRunningApplication *app = read->application;
            if (app.terminated) continue;
            pid_t pid = app.processIdentifier;
            BOOL regular = app.activationPolicy == NSApplicationActivationPolicyRegular;
            NSDictionary *surfaces = byPid[@(pid)];
            uint32_t status = read->status;
            NSArray *rules = read->rules, *attributes = read->attributes;
            if (!attributes) continue; // a timeout does not mean the app has no windows
            NSArray *items = [attributes[0] isKindOfClass:NSArray.class] ? attributes[0] : nil;
            NSMutableDictionary *roots = [NSMutableDictionary dictionaryWithCapacity:items.count];
            for (id object in items) {
                AXUIElementRef ax = axElement(object);
                uint32_t wid = ax ? number(ax) : 0;
                if (wid) roots[@(wid)] = object;
            }
            for (NSUInteger i = 1; i < 3; ++i) {
                AXUIElementRef ax = axElement(attributes[i]);
                if (!ax || [items containsObject:attributes[i]]) continue;
                uint32_t wid = number(ax);
                if (wid && !roots[@(wid)]) roots[@(wid)] = attributes[i];
            }
            NSMutableSet *missing = nil;
            BOOL offSpace = NO;
            for (NSNumber *wid in surfaces) {
                if (roots[wid]) continue;
                NSDictionary *info = surfaces[wid];
                if ([info[@"kCGWindowLayer"] intValue] || [info[@"kCGWindowIsOnscreen"] boolValue]) continue;
                CGRect frame = bounds(info);
                if (frame.size.height < 50 || frame.size.width < 100) continue;
                id ids = [spaces spacesFor:wid];
                BOOL remote = [ids isKindOfClass:NSNumber.class] && ![spaces->visible containsObject:ids];
                if (remote) offSpace = YES;
                if (remote ? (spacesMode == 1 || apps == 3) : (!separate || !roots.count || [ids isKindOfClass:NSNumber.class] || [ids count])) continue;
                if (!missing) missing = [NSMutableSet set];
                [missing addObject:wid];
            }
            recover(pid, missing, roots, &deadline);
            id current = axElement(attributes[1]) ? attributes[1] : attributes[2];
            NSString *appName = app.localizedName ?: app.bundleIdentifier ?: @"";
            NSString *badge = labels && app.bundleURL.path ? labels[app.bundleURL.path] : nil;
            NSMutableArray<RTTarget *> *targets = [NSMutableArray arrayWithCapacity:roots.count];
            BOOL timedOut = NO;
            // A stale handle must not suppress the app's remaining windows.
            // Only a transport timeout is evidence the entire app is stuck.
            for (NSNumber *wid in roots) {
                id object = roots[wid];
                AXError error;
                NSArray *fields = copyValues(axElement(object), windowKeys, &error);
                if (!fields) {
                    [remoteHandles removeObjectForKey:wid];
                    timedOut = YES;
                    if (error == kAXErrorCannotComplete) break;
                    continue;
                }
                RTTarget *target = readTarget(object, wid, surfaces[wid], fields, appName, status,
                                              [object isEqual:attributes[1]], pid == front && [object isEqual:current]);
                if (!target) continue;
                target->z = order[wid] ? [order[wid] unsignedIntValue] : UINT32_MAX;
                locate(target, spaces, [spaces spacesFor:wid]);
                [targets addObject:target];
            }
            if (separate) linkTabs(targets, spaces);
            BOOL hasWindow = offSpace || timedOut || !items;
            for (RTTarget *t in targets) {
                if (!t->tab && (t->transparent || (!t->onscreen && !t->space && spaces->indexes.count &&
                    !(t->status & (RT_HIDDEN | RT_MINIMIZED)) && !t->focused))) continue;
                hasWindow = YES;
                if ((t->status & hide) || (spacesMode == 1 && !t->visible) || (spacesMode == 2 && t->visible) ||
                    (screen && !t->onDisplay) || excluded(rules, t->title, NO, explicitApp)) continue;
                if (apps == 3 && ((t->status & RT_MINIMIZED) || !t->visible || !CGRectContainsPoint(t->frame, cursor))) continue;
                emit(context, t, pid, badge);
            }
            if (!hasWindow && regular && apps != 3 && !(hide & RT_WINDOWLESS) && !excluded(rules, appName, YES, explicitApp)) {
                RTTarget *placeholder = [RTTarget new];
                placeholder->app = placeholder->title = appName;
                placeholder->status = status | RT_WINDOWLESS;
                placeholder->z = UINT32_MAX;
                emit(context, placeholder, pid, badge);
            }
        }}
    }
}

// Mutations run on workers only. The Dock can hold the reply until the
// animation finishes, well beyond the short inventory-read timeout.
static AXError performAction(AXUIElementRef element, CFStringRef action) {
    AXUIElementSetMessagingTimeout(element, 1.0);
    return AXUIElementPerformAction(element, action);
}

static AXError setFlag(AXUIElementRef window, CFStringRef attribute, BOOL on) {
    AXUIElementSetMessagingTimeout(window, 1.0);
    return AXUIElementSetAttributeValue(window, attribute, on ? kCFBooleanTrue : kCFBooleanFalse);
}

static void beep(void) { dispatch_async(dispatch_get_main_queue(), ^{ NSBeep(); }); }

// Front only this window. macOS 14+ treats NSRunningApplication.activate as
// advisory. Resolve private entry points lazily and keep a public AX path.
typedef struct { uint32_t high, low; } RTPSN;
static BOOL frontWindow(pid_t pid, CGWindowID wid) {
    static int (*getPSN)(pid_t, RTPSN *);
    static int (*front)(RTPSN *, CGWindowID, uint32_t);
    static int (*post)(RTPSN *, uint8_t *);
    static int (*restore)(int, uint64_t, RTPSN);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        getPSN = dlsym(RTLD_DEFAULT, "GetProcessForPID");
        front = dlsym(RTLD_DEFAULT, "_SLPSSetFrontProcessWithOptions");
        post = dlsym(RTLD_DEFAULT, "SLPSPostEventRecordTo");
        restore = dlsym(RTLD_DEFAULT, "SLSSpaceSetFrontPSN");
    });
    RTPSN psn = {}, origin = {};
    if (!getPSN || !front || !_AXUIElementGetWindow || getPSN(pid, &psn)) return NO;
    int cid = CGSMainConnectionID ? CGSMainConnectionID() : 0;
    uint64_t previousSpace = 0;
    pid_t previous = rt_front();
    if (previous > 0 && previous != pid && restore && CGSCopyActiveMenuBarDisplayIdentifier &&
        CGSCopyManagedDisplaySpaces && CGSCopySpacesForWindows && !getPSN(previous, &origin)) {
        NSString *active = CFBridgingRelease(CGSCopyActiveMenuBarDisplayIdentifier(cid));
        NSArray *ids = CFBridgingRelease(CGSCopySpacesForWindows(cid, 7, (__bridge CFArrayRef)@[@(wid)]));
        if (ids.count) for (NSDictionary *display in CFBridgingRelease(CGSCopyManagedDisplaySpaces(cid))) {
            if (![display[@"Display Identifier"] isEqual:active]) continue;
            NSNumber *sid = display[@"Current Space"][@"id64"];
            if (sid && ![ids containsObject:sid]) previousSpace = sid.unsignedLongLongValue;
        }
    }
    if (front(&psn, wid, 0x200)) return NO;
    if (post) {
        // Both edges outside content: make key without clicking the client.
        uint8_t event[0x100] = {[4] = 0xf8, [0x3a] = 0x10};
        CGPoint outside = CGPointMake(300000, 300000);
        memcpy(event + 0x10, &outside, sizeof(outside));
        memcpy(event + 0x20, &outside, sizeof(outside));
        memcpy(event + 0x3c, &wid, sizeof(wid));
        event[8] = 1;
        post(&psn, event);
        event[8] = 2;
        post(&psn, event);
    }
    if (previousSpace) restore(cid, previousSpace, origin);
    return YES;
}

static BOOL followFocus(CGRect frame) {
    NSInteger preference = RTInt(@"cursorFollowFocus");
    if (!preference || CGRectIsEmpty(frame)) return NO;
    if (preference == 1) return YES;
    CGDirectDisplayID display;
    uint32_t count = 0;
    CGGetDisplaysWithPoint(CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame)), 1, &display, &count);
    if (!count) return NO;
    if (CGSCopyActiveMenuBarDisplayIdentifier && CGSMainConnectionID) {
        NSString *active = CFBridgingRelease(CGSCopyActiveMenuBarDisplayIdentifier(CGSMainConnectionID()));
        if (active.length && ![active isEqual:@"Main"]) return ![active isEqual:displayUUID(display)];
    }
    return !CGRectContainsPoint(CGDisplayBounds(display), cursorPosition());
}

static void closeOrMinimize(AXUIElementRef window, uint8_t action, BOOL minimized) {
    if (action == 1) {
        id button = value(window, @"AXCloseButton");
        AXUIElementRef ax = axElement(button);
        if (!ax || performAction(ax, kAXPressAction) != kAXErrorSuccess) beep();
    } else if (setFlag(window, kAXMinimizedAttribute, !minimized) != kAXErrorSuccess) beep();
}

void rt_perform(int32_t pid, const void *element, uint8_t action) {
    @autoreleasepool {
        // Input rejects key autorepeat. Only two consecutive, deliberate
        // quit commands for this exact process and window can escalate.
        static NSRunningApplication *pendingQuit;
        static CGWindowID pendingWindow;
        static uint64_t quitDeadline;
        uint64_t pressed = now();
        if (action != 4 || pendingQuit.processIdentifier != pid || pressed > quitDeadline) pendingQuit = nil;
        if (pid == getpid()) return;
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        if (!app || app.terminated) return;
        RTTarget *target = (__bridge RTTarget *)element;
        if (action == 4) {
            if ([app.bundleIdentifier isEqual:@"com.apple.finder"] &&
                ![[NSUserDefaults.standardUserDefaults persistentDomainForName:@"com.apple.finder"][@"QuitMenuItem"] boolValue]) { beep(); return; }
            BOOL force = [pendingQuit isEqual:app] && pendingWindow == target->wid;
            pendingQuit = nil;
            if (force) [app forceTerminate];
            else if ([app terminate]) {
                pendingQuit = app;
                pendingWindow = target->wid;
                quitDeadline = pressed + 750 * NSEC_PER_MSEC;
            }
            return;
        }
        if (action == 5) { if (app.hidden) [app unhide]; else [app hide]; return; }
        AXUIElementRef window = axElement(target->element);
        if (!window) {
            if (action != 0) { beep(); return; }
            if (app.bundleURL) {
                NSWorkspaceOpenConfiguration *config = [NSWorkspaceOpenConfiguration configuration];
                config.activates = YES;
                [NSWorkspace.sharedWorkspace openApplicationAtURL:app.bundleURL configuration:config
                    completionHandler:^(NSRunningApplication *opened, NSError *error) {
                        if (!opened) [app activateWithOptions:NSApplicationActivateAllWindows];
                    }];
            } else [app activateWithOptions:NSApplicationActivateAllWindows];
            return;
        }
        if (target->tab && (action == 2 || action == 3)) { beep(); return; }
        if (number(window) != target->wid) {
            NSArray *items = applicationWindows(pid).firstObject;
            window = NULL;
            if ([items isKindOfClass:NSArray.class]) for (id item in items) {
                AXUIElementRef ax = axElement(item);
                if (ax && number(ax) == target->wid) { target->element = item; window = ax; break; }
            }
            if (!window) { beep(); return; }
        }
        if (action == 0) {
            BOOL warp = followFocus(target->frame);
            if (app.hidden) [app unhide];
            if (target->status & RT_MINIMIZED) setFlag(window, kAXMinimizedAttribute, NO);
            BOOL fronted = frontWindow(pid, target->wid);
            if (!fronted) {
                setFlag(window, kAXMainAttribute, YES);
                [app activateWithOptions:NSApplicationActivateIgnoringOtherApps];
            }
            AXError raised = performAction(window, kAXRaiseAction);
            if (!fronted) setFlag(window, kAXFocusedAttribute, YES);
            if (warp && (fronted || raised == kAXErrorSuccess))
                CGWarpMouseCursorPosition(CGPointMake(CGRectGetMidX(target->frame), CGRectGetMidY(target->frame)));
            return;
        }
        NSArray *state = values(window, @[@"AXFullScreen", @"AXMinimized"]);
        if (state.count != 2) { beep(); return; }
        BOOL fullscreen = flag(state[0]);
        if (action == 3) {
            if (setFlag(window, CFSTR("AXFullScreen"), !fullscreen) != kAXErrorSuccess) beep();
        } else if (action == 1 || action == 2) {
            if (!fullscreen) { closeOrMinimize(window, action, flag(state[1])); return; }
            if (setFlag(window, CFSTR("AXFullScreen"), NO) != kAXErrorSuccess) { beep(); return; }
            // AX ignores both operations while macOS animates out of fullscreen.
            id retained = target->element;
            CGWindowID wid = target->wid;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                AXUIElementRef ax = axElement(retained);
                if (ax && number(ax) == wid) closeOrMinimize(ax, action, NO);
            });
        }
    }
}
