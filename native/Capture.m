// Adapted 2026-12-14 for RelayTab from AltTab 11.11.0 (GPL-3.0):
// src/events/WindowCaptureEvents.swift, src/switcher/state/WindowThumbnails.swift,
// src/switcher/PreviewPanel.swift, src/macos/api-wrappers/SkyLight.framework.swift.
#import "Preferences.h"
#import <QuartzCore/QuartzCore.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <dlfcn.h>
#import <stdatomic.h>

// One serial worker bounds both WindowServer memory and outstanding replayd calls.
// Only the worker touches the session's SCWindow index. No class here owns an RTItem.
@interface RTDiscovery : NSObject {
@public
    NSDictionary<NSNumber *, SCWindow *> *windows;
    CFTimeInterval lastScan;
}
@end
@implementation RTDiscovery @end

@interface RTShot : NSOperation {
@public
    NSNumber *key;
    NSSize limit;
    RTDiscovery *discovery;
    BOOL preview;
    // Main queue only. Drop the callbacks and index before caching a thumbnail.
    NSMutableArray<void (^)(NSImage *)> *receivers;
    id pixels;
    CFTimeInterval timestamp;
}
@end

static NSOperationQueue *worker;
static RTDiscovery *session;
static NSMutableDictionary<NSNumber *, RTShot *> *pending, *cache;
static RTShot *selection;
static NSPanel *overlay;
static BOOL thumbnails, previews;
static atomic_bool background;
static const double focusInterval = 0.8;

static NSNumber *windowKey(pid_t pid, CGWindowID number) {
    if (pid <= 0 || !number || number == UINT32_MAX) return nil;
    return @(((uint64_t)pid << 32) | number);
}

static NSSize fitted(NSSize size, NSSize limit) {
    CGFloat scale = MIN(1, MIN(limit.width / size.width, limit.height / size.height));
    return NSMakeSize(MAX(1, round(scale * size.width)), MAX(1, round(scale * size.height)));
}

static id boundedImage(id image, NSSize limit) {
    if (!image) return nil;
    CGImageRef source = (__bridge CGImageRef)image;
    NSSize size = NSMakeSize(CGImageGetWidth(source), CGImageGetHeight(source));
    if (size.width < 2 || size.height < 2) return nil;
    NSSize target = fitted(size, limit);
    if (NSEqualSizes(target, size)) return image;
    CGColorSpaceRef rgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(NULL, target.width, target.height, 8, 0, rgb,
        kCGBitmapByteOrder32Host | kCGImageAlphaPremultipliedFirst);
    CGColorSpaceRelease(rgb);
    if (!context) return nil;
    CGContextSetBlendMode(context, kCGBlendModeCopy);
    CGContextDrawImage(context, (CGRect){CGPointZero, target}, source);
    id result = CFBridgingRelease(CGBitmapContextCreateImage(context));
    CGContextRelease(context);
    return result;
}

extern int CGSMainConnectionID(void) __attribute__((weak_import));
extern CFArrayRef CGSHWCaptureWindowList(int, CGWindowID *, uint32_t, uint32_t) __attribute__((weak_import));

static id legacyImage(RTShot *shot) {
    CGWindowID number = shot->key.unsignedIntValue;
    NSArray *list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, number));
    NSDictionary *window = list.firstObject;
    if ([window[(__bridge NSString *)kCGWindowOwnerPID] intValue] != (pid_t)(shot->key.unsignedLongLongValue >> 32) ||
        [window[(__bridge NSString *)kCGWindowSharingState] intValue] == kCGWindowSharingNone || shot.cancelled) return nil;

    // Quartz cannot capture minimized windows and its image API is unavailable on macOS 15.
    // Resolve by name so newer SDKs can still target Ventura and Sonoma.
    // Avoid the pre-26 ScreenCaptureKit stream teardown bugs on Sequoia.
    if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion < 15 &&
        [window[(__bridge NSString *)kCGWindowIsOnscreen] boolValue]) {
        static CGImageRef (*capture)(CGRect, CGWindowListOption, CGWindowID, CGWindowImageOption);
        static dispatch_once_t once;
        dispatch_once(&once, ^{ capture = dlsym(RTLD_DEFAULT, "CGWindowListCreateImage"); });
        if (capture) {
            CGWindowImageOption resolution = shot->preview ? kCGWindowImageBestResolution : kCGWindowImageNominalResolution;
            return CFBridgingRelease(capture(CGRectNull, kCGWindowListOptionIncludingWindow, number,
                                             kCGWindowImageBoundsIgnoreFraming | resolution));
        }
    }
    if (!CGSMainConnectionID || !CGSHWCaptureWindowList) return nil;
    // Ignore global clipping; use the full, untransformed Stage Manager surface.
    uint32_t options = (1u << 11) | (1u << 19) | (shot->preview ? 1u << 8 : 0);
    NSArray *images = CFBridgingRelease(CGSHWCaptureWindowList(CGSMainConnectionID(), &number, 1, options));
    return images.firstObject;
}

// These public APIs postdate the 13.3 SDK. Keep the runtime checks and declarations local.
@protocol RTScreenshotConfiguration <NSObject>
@property size_t width, height;
@property BOOL showsCursor, ignoreShadows;
@end
@protocol RTScreenshotOutput <NSObject>
@property (readonly) CGImageRef sdrImage;
@end
@protocol RTScreenshotManager <NSObject>
+ (void)captureScreenshotWithFilter:(SCContentFilter *)filter configuration:(id)configuration
                  completionHandler:(void (^)(id<RTScreenshotOutput>, NSError *))completion;
+ (void)captureImageWithFilter:(SCContentFilter *)filter configuration:(SCStreamConfiguration *)configuration
             completionHandler:(void (^)(CGImageRef, NSError *))completion;
@end

// Wait only on the serial worker. A lost callback cannot wedge the next switcher session.
static id oneShot(void (^start)(void (^done)(id))) {
    dispatch_semaphore_t ready = dispatch_semaphore_create(0);
    __block id result;
    start(^(id value) {
        result = value;
        dispatch_semaphore_signal(ready);
    });
    return dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) ? nil : result;
}

static id modernImage(RTShot *shot) {
    RTDiscovery *index = shot->discovery;
    SCWindow *window = index->windows[shot->key];
    if (!window && CACurrentMediaTime() - index->lastScan > focusInterval) {
        SCShareableContent *content = oneShot(^(void (^done)(id)) {
            [SCShareableContent getShareableContentExcludingDesktopWindows:YES onScreenWindowsOnly:NO
                completionHandler:^(SCShareableContent *snapshot, NSError *error) { done(error ? nil : snapshot); }];
        });
        if (shot.cancelled) return nil;
        NSMutableDictionary *windows = [NSMutableDictionary dictionaryWithCapacity:content.windows.count];
        for (SCWindow *candidate in content.windows) {
            NSNumber *key = windowKey(candidate.owningApplication.processID, candidate.windowID);
            if (key) windows[key] = candidate;
        }
        index->windows = windows;
        index->lastScan = CACurrentMediaTime();
        window = windows[shot->key];
    }
    if (!window || NSIsEmptyRect(window.frame) || shot.cancelled || !CGPreflightScreenCaptureAccess()) return nil;
    NSSize size = fitted(NSMakeSize(window.frame.size.width * 2, window.frame.size.height * 2), shot->limit);
    SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:window];
    Class<RTScreenshotManager> manager = NSClassFromString(@"SCScreenshotManager");
    id<RTScreenshotConfiguration> config = [NSClassFromString(@"SCScreenshotConfiguration") new];
    if (config && [manager respondsToSelector:@selector(captureScreenshotWithFilter:configuration:completionHandler:)]) {
        config.width = size.width;
        config.height = size.height;
        config.showsCursor = NO;
        config.ignoreShadows = YES;
        id result = oneShot(^(void (^done)(id)) {
            [manager captureScreenshotWithFilter:filter configuration:config
                completionHandler:^(id<RTScreenshotOutput> output, NSError *error) {
                    done(error ?: (__bridge id)output.sdrImage);
                }];
        });
        if (![result isKindOfClass:NSError.class]) return result;
        // The non-streaming API fails for fullscreen windows on inactive Spaces.
        if (window.isOnScreen || [result code] != SCStreamErrorInternalError) return nil;
    }
    if (shot.cancelled || !CGPreflightScreenCaptureAccess() ||
        ![manager respondsToSelector:@selector(captureImageWithFilter:configuration:completionHandler:)]) return nil;
    SCStreamConfiguration *stream = [SCStreamConfiguration new];
    stream.width = size.width;
    stream.height = size.height;
    stream.showsCursor = NO;
    return oneShot(^(void (^done)(id)) {
        [manager captureImageWithFilter:filter configuration:stream completionHandler:^(CGImageRef image, NSError *error) {
            done(error ? nil : (__bridge id)image);
        }];
    });
}

@interface RTPreviewPanel : NSPanel @end
@implementation RTPreviewPanel
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
- (NSRect)constrainFrameRect:(NSRect)rect toScreen:(NSScreen *)screen { return rect; }
@end

static void displayPreview(id image) {
    CALayer *layer = overlay.contentView.layer;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    layer.contents = image;
    if (!overlay.visible) {
        if ([NSUserDefaults.standardUserDefaults boolForKey:@"previewFadeInAnimation"] &&
            !NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion) {
            CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
            fade.fromValue = @0;
            fade.toValue = @1;
            fade.duration = 0.3;
            [layer addAnimation:fade forKey:@"fadeIn"];
        }
        [overlay orderFrontRegardless];
    }
    [CATransaction commit];
}

static NSImage *thumbnailImage(id pixels) {
    CGImageRef image = (__bridge CGImageRef)pixels;
    CGFloat scale = NSScreen.mainScreen.backingScaleFactor ?: 1;
    return [[NSImage alloc] initWithCGImage:image size:NSMakeSize(CGImageGetWidth(image) / scale, CGImageGetHeight(image) / scale)];
}

static void deliver(RTShot *shot, id image) {
    if (shot.cancelled) return;
    shot->discovery = nil;
    if (shot->preview) {
        if (selection == shot && image) displayPreview(image);
        return;
    }
    // A finished NSOperation can ignore cancel while this delivery is queued.
    if (pending[shot->key] != shot) return;
    [pending removeObjectForKey:shot->key];
    if (!image) return;
    if (cache.count >= 16 && !cache[shot->key]) {
        RTShot *oldest = nil;
        for (NSNumber *key in cache) {
            RTShot *entry = cache[key];
            if (!oldest || entry->timestamp < oldest->timestamp) oldest = entry;
        }
        [cache removeObjectForKey:oldest->key];
    }
    shot->pixels = image;
    shot->timestamp = CACurrentMediaTime();
    cache[shot->key] = shot;
    if (selection && [selection->key isEqual:shot->key] && !overlay.visible) displayPreview(image);
    if (shot->receivers.count) {
        NSImage *thumbnail = thumbnailImage(image);
        for (void (^receive)(NSImage *) in shot->receivers) receive(thumbnail);
        shot->receivers = nil;
    }
}

@implementation RTShot
- (void)main {
    @autoreleasepool {
        if (!CGPreflightScreenCaptureAccess()) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self.cancelled) return;
                rt_capture_settings();
                deliver(self, nil);
            });
            return;
        }
        if (self.cancelled) return;
        id source;
        if (@available(macOS 26, *)) source = modernImage(self);
        else source = legacyImage(self);
        if (self.cancelled) return;
        id image = boundedImage(source, limit);
        dispatch_async(dispatch_get_main_queue(), ^{ deliver(self, image); });
    }
}
@end

static RTShot *request(NSNumber *key, NSSize limit, NSOperationQueuePriority priority) {
    RTShot *shot = [RTShot new];
    shot->key = key;
    shot->limit = limit;
    shot->preview = priority == NSOperationQueuePriorityHigh;
    shot.queuePriority = priority;
    if (@available(macOS 26, *)) {
        if (priority == NSOperationQueuePriorityLow) shot->discovery = [RTDiscovery new];
        else {
            if (!session) session = [RTDiscovery new];
            shot->discovery = session;
        }
    }
    [worker addOperation:shot];
    return shot;
}

void rt_thumbnail(uint32_t number, int32_t pid, NSSize size, void (^receive)(NSImage *)) {
    if (!thumbnails || !receive || size.width <= 0 || size.height <= 0) return;
    NSNumber *key = windowKey(pid, number);
    if (!key) return;
    RTShot *stored = cache[key];
    if (stored && CACurrentMediaTime() - stored->timestamp < focusInterval) {
        receive(thumbnailImage(stored->pixels));
        return;
    }
    RTShot *shot = pending[key];
    if (!shot) {
        if (pending.count >= 256) return;
        CGFloat scale = NSScreen.mainScreen.backingScaleFactor ?: 1;
        NSSize limit = NSMakeSize(MIN(size.width * scale, 768), MIN(size.height * scale, 512));
        pending[key] = shot = request(key, limit, NSOperationQueuePriorityNormal);
    }
    if (!shot->receivers) shot->receivers = [NSMutableArray array];
    [shot->receivers addObject:receive];
}

void rt_preview(const RTItem *item, NSWindow *switcher) {
    NSNumber *key = previews && item && switcher && !(item->status & RT_WINDOWLESS) && item->width > 0 && item->height > 0
        ? windowKey(item->pid, item->number) : nil;
    if (!key && !selection) return;
    NSRect frame = NSZeroRect;
    if (key) {
        frame = NSMakeRect(item->x, NSMaxY(NSScreen.screens.firstObject.frame) - item->y - item->height,
                           item->width, item->height);
        if (selection && [selection->key isEqual:key] && NSEqualRects(frame, overlay.frame)) return;
    }
    [selection cancel];
    selection = nil;
    [overlay orderOut:nil];
    [overlay.contentView.layer removeAllAnimations];
    overlay.contentView.layer.contents = nil;
    if (!key) return;
    if (!overlay) {
        overlay = [[RTPreviewPanel alloc] initWithContentRect:frame styleMask:NSWindowStyleMaskNonactivatingPanel
                                                      backing:NSBackingStoreBuffered defer:NO];
        overlay.releasedWhenClosed = NO;
        overlay.opaque = NO;
        overlay.backgroundColor = NSColor.clearColor;
        overlay.ignoresMouseEvents = YES;
        overlay.hidesOnDeactivate = NO;
        overlay.animationBehavior = NSWindowAnimationBehaviorNone;
        overlay.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary |
                                     NSWindowCollectionBehaviorIgnoresCycle;
        overlay.sharingType = NSWindowSharingNone;
        overlay.contentView.wantsLayer = YES;
        overlay.contentView.layer.borderWidth = 5;
        overlay.contentView.layer.cornerRadius = 5;
    }
    overlay.level = switcher.level - 1;
    overlay.contentView.layer.borderColor = [NSColor.controlAccentColor colorWithAlphaComponent:0.5].CGColor;
    [overlay setFrame:frame display:NO];
    CGFloat scale = overlay.backingScaleFactor ?: 1;
    NSSize limit = NSMakeSize(MIN(item->width * scale, 4096), MIN(item->height * scale, 2560));
    selection = request(key, limit, NSOperationQueuePriorityHigh);
    RTShot *stored = cache[key];
    if (stored) displayPreview(stored->pixels);
}

void rt_end_capture(void) {
    rt_preview(NULL, nil);
    [overlay close];
    overlay = nil;
    for (NSNumber *key in pending) [pending[key] cancel];
    [pending removeAllObjects];
    session = nil;
    if (!background) [cache removeAllObjects];
}

void rt_capture_settings(void) {
    BOOL tiles = NO, preview = NO;
    NSInteger count = RTInt(@"shortcutCount");
    BOOL gesture = RTInt(@"nextWindowGesture") != 0;
    for (NSInteger i = 0; i <= 9; i++) {
        if (i == 9 ? !gesture : i >= count) continue;
        tiles |= RTEffective(@"appearanceStyle", i) == 0;
        preview |= RTEffective(@"previewFocusedWindow", i) != 0;
    }
    if ((tiles || preview) && !CGPreflightScreenCaptureAccess()) tiles = preview = NO;
    BOOL keep = (tiles || preview) && [NSUserDefaults.standardUserDefaults boolForKey:@"captureWindowsInBackground"];
    if (thumbnails == tiles && previews == preview && background == keep) return;
    background = NO;
    rt_end_capture();
    thumbnails = tiles;
    previews = preview;
    if ((tiles || preview) && !worker) {
        worker = [NSOperationQueue new];
        worker.maxConcurrentOperationCount = 1;
        worker.qualityOfService = NSQualityOfServiceUserInitiated;
        pending = [NSMutableDictionary dictionary];
        cache = [NSMutableDictionary dictionary];
    }
    background = keep;
}

void rt_background_capture(pid_t pid, uint32_t number) {
    if (!background) return;
    NSNumber *key = windowKey(pid, number);
    if (!key) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!background || rt_active() || pending[key] || pending.count >= 4) return;
        RTShot *stored = cache[key];
        if (stored && CACurrentMediaTime() - stored->timestamp < focusInterval) return;
        pending[key] = request(key, NSMakeSize(512, 320), NSOperationQueuePriorityLow);
    });
}
