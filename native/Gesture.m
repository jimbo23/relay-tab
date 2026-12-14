// SPDX-License-Identifier: GPL-3.0-only
// Adapted 2026-12-14 from AltTab 11.11.0, src/events/GestureTriggerKernel.swift,
// src/events/TrackpadEvents.swift and src/events/ScrollwheelEvents.swift.
// Objective-C port: share contact storage between detectors and run both taps on main.
#import "Preferences.h"

// An identity is unique only until lift. Keep one record per finger, not per event.
typedef struct {
    NSPoint point;
    BOOL valid;
} Origin;

enum { Swipe, Other };
@interface RTGestureFinger : NSObject {
@public
    id identity;
    BOOL down, moving, began, readable;
    NSPoint position;
    Origin start[2]; // summon/navigation and competing system gesture
}
@end
@implementation RTGestureFinger
@end

static NSMutableArray<RTGestureFinger *> *fingers;
static NSInteger required, peak;
static BOOL horizontal, rejected;
static const CGFloat triggerDistance = 0.015;

static void resetTracking(void) {
    [fingers removeAllObjects];
    peak = 0;
    rejected = NO;
}

static void clearSwipe(void) {
    for (RTGestureFinger *finger in fingers) finger->start[Swipe].valid = NO;
}

// A new or recycled contact rebases the whole moving group. Stationary contacts
// keep their positions; a thumb resting on the pad must not count as a swipe.
static BOOL newGesture(int tracker) {
    for (RTGestureFinger *finger in fingers) {
        if (!finger->moving || (!finger->began && finger->start[tracker].valid)) continue;
        for (RTGestureFinger *other in fingers) {
            if (other->moving && other->readable)
                other->start[tracker] = (Origin){other->position, YES};
        }
        return YES;
    }
    return NO;
}

static BOOL triggered(NSInteger moving) {
    if (rejected) return NO;
    // More travelling fingers than requested claim the gesture until lift.
    // Fewer must not: fingers can land one by one, or join a two-finger scroll.
    if (!newGesture(Other) && moving > required) {
        for (RTGestureFinger *finger in fingers) {
            if (!finger->moving || !finger->readable) continue;
            NSPoint from = finger->start[Other].point;
            if (fabs(finger->position.x - from.x) >= triggerDistance ||
                fabs(finger->position.y - from.y) >= triggerDistance) {
                rejected = YES;
                return NO;
            }
        }
    }
    if (moving != required) {
        clearSwipe();
        return NO;
    }
    if (newGesture(Swipe)) return NO;
    peak = MAX(peak, (NSInteger)fingers.count);
    BOOL measured = NO;
    for (RTGestureFinger *finger in fingers) {
        if (!finger->moving || !finger->readable) continue;
        NSPoint from = finger->start[Swipe].point;
        CGFloat x = fabs(finger->position.x - from.x), y = fabs(finger->position.y - from.y);
        if ((horizontal ? y : x) >= 0.1) {
            rejected = YES;
            return NO;
        }
        if ((horizontal ? x : y) < triggerDistance) return NO;
        measured = YES;
    }
    if (measured) clearSwipe();
    return measured;
}

static NSPoint navigationStep(void) {
    if (newGesture(Swipe)) return NSZeroPoint;
    CGFloat x = 0, y = 0;
    NSInteger count = 0;
    for (RTGestureFinger *finger in fingers) {
        if (!finger->moving || !finger->readable) continue;
        x += finger->position.x - finger->start[Swipe].point.x;
        y += finger->position.y - finger->start[Swipe].point.y;
        ++count;
    }
    if (MAX(fabs(x), fabs(y)) <= 0.03 * count) return NSZeroPoint;
    BOOL across = fabs(x) >= fabs(y);
    for (RTGestureFinger *finger in fingers) {
        if (!finger->moving || !finger->readable) continue;
        if (across) finger->start[Swipe].point.x = finger->position.x;
        else finger->start[Swipe].point.y = finger->position.y;
    }
    // Trackpad Y increases upwards, switcher rows increase downwards.
    return across ? NSMakePoint(x < 0 ? -1 : 1, 0) : NSMakePoint(0, y < 0 ? 1 : -1);
}

#ifndef RT_GESTURE_TEST
static CFMachPortRef detector, absorber;
static BOOL armed, held, navigating, haptics;

static void arm(BOOL enable) {
    if (enable == armed) return;
    armed = enable;
    CGEventTapEnable(absorber, enable);
}

static void finish(BOOL cancel) {
    BOOL release = held;
    held = navigating = NO;
    resetTracking();
    if (release) rt_gesture_end(cancel);
}

static void feedback(void) {
    if (haptics) [NSHapticFeedbackManager.defaultPerformer performFeedbackPattern:NSHapticFeedbackPatternGeneric
            performanceTime:NSHapticFeedbackPerformanceTimeDefault];
}

static NSInteger updateFingers(NSSet<NSTouch *> *touches) {
    for (RTGestureFinger *finger in fingers) finger->down = NO;
    NSInteger moving = 0;
    for (NSTouch *touch in touches) {
        if (touch.type != NSTouchTypeIndirect || !(touch.phase & NSTouchPhaseTouching)) continue;
        id identity = touch.identity;
        RTGestureFinger *finger = nil;
        for (RTGestureFinger *existing in fingers) {
            if ([existing->identity isEqual:identity]) { finger = existing; break; }
        }
        if (!finger) {
            finger = [RTGestureFinger new];
            finger->identity = identity;
            [fingers addObject:finger];
        }
        finger->down = YES;
        finger->began = touch.phase == NSTouchPhaseBegan;
        finger->moving = touch.phase != NSTouchPhaseStationary && !touch.isResting;
        if (!finger->moving) continue;
        ++moving;
        // Universal Control can forward an indirect touch without a position (#5499).
        @try {
            finger->position = touch.normalizedPosition;
            finger->readable = YES;
        } @catch (NSException *exception) {
            finger->readable = NO;
        }
    }
    for (NSInteger i = (NSInteger)fingers.count - 1; i >= 0; --i)
        if (!fingers[i]->down) [fingers removeObjectAtIndex:i];
    return moving;
}

static BOOL handleTouches(NSSet<NSTouch *> *touches) {
    NSInteger down = 0;
    BOOL indirect = NO, cancelled = NO;
    for (NSTouch *touch in touches) {
        if (touch.type != NSTouchTypeIndirect) continue;
        indirect = YES;
        if (touch.phase & NSTouchPhaseTouching) ++down;
        if (touch.phase == NSTouchPhaseCancelled) cancelled = YES;
    }
    if (!indirect) return NO; // macOS interleaves empty frames with real ones
    if ((held || navigating) && !rt_active()) {
        // Escape, a click, or another external dismissal. Don't reopen on the same swipe.
        held = navigating = NO;
        rejected = YES;
    }
    if (cancelled || (held && down <= peak - required)) {
        BOOL consumed = held || navigating;
        finish(cancelled);
        arm(NO);
        return consumed;
    }
    if (!held && down <= 1) {
        BOOL consumed = navigating;
        if (armed || rejected || fingers.count) finish(NO);
        arm(NO);
        return consumed;
    }
    if (rejected) {
        arm(NO);
        return NO;
    }
    BOOL active = held || navigating || rt_active();
    arm(active || down >= required);
    if (!active && down < required && !fingers.count) return NO;
    NSInteger moving = updateFingers(touches);
    if (active) {
        if (moving > 1) {
            if (!held && !navigating) clearSwipe();
            navigating = YES;
            NSPoint step = navigationStep();
            if (step.x || step.y) {
                feedback();
                rt_gesture_move((int32_t)step.x, (int32_t)step.y);
            }
        }
        return held || navigating;
    }
    if (!triggered(moving)) return NO;
    // AltTab always summons with the default selection, independent of swipe sign.
    held = rt_gesture_begin(false);
    if (held) feedback();
    else rejected = YES;
    return held;
}

// Only the passive HID tap sees ordinary pointing and scrolling. Hand off to the
// active tap at touchdown, before travel can trigger. Decide and swallow on that
// same callback, so an earlier frame's verdict can never suppress another event.
static CGEventRef intercept(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *context) {
    BOOL passive = context == &detector;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        finish(YES);
        arm(NO);
        if (passive && detector) CGEventTapEnable(detector, true);
        return event;
    }
    if (passive == armed) return event;
    if (type == kCGEventScrollWheel) {
        if ((held || navigating) && rt_active() && CGEventGetIntegerValueField(event, kCGScrollWheelEventIsContinuous))
            return NULL;
        return event;
    }
    if ((NSUInteger)type != NSEventTypeGesture) return event;
    @autoreleasepool {
        NSSet<NSTouch *> *touches = [NSEvent eventWithCGEvent:event].allTouches;
        if (touches.count && handleTouches(touches)) return NULL;
    }
    return event;
}

static void removeTap(CFMachPortRef *tap) {
    if (!*tap) return;
    CFMachPortInvalidate(*tap);
    CFRelease(*tap);
    *tap = NULL;
}

void rt_gestures(BOOL enabled) {
    NSInteger mode = enabled ? RTInt(@"nextWindowGesture") : 0;
    haptics = [NSUserDefaults.standardUserDefaults boolForKey:@"trackpadHapticFeedbackEnabled"];
    if (mode < 1 || mode > 4) {
        finish(YES);
        armed = NO;
        removeTap(&detector);
        removeTap(&absorber);
        fingers = nil;
        return;
    }
    NSInteger count = mode <= 2 ? 3 : 4;
    BOOL across = mode == 1 || mode == 3;
    if (count != required || horizontal != across) {
        finish(YES);
        arm(NO);
        required = count;
        horizontal = across;
    }
    if (detector) return;
    absorber = CGEventTapCreate(kCGHIDEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault,
        NSEventMaskGesture | NSEventMaskScrollWheel, intercept, &absorber);
    if (!absorber) return;
    CGEventTapEnable(absorber, false);
    detector = CGEventTapCreate(kCGHIDEventTap, kCGHeadInsertEventTap, kCGEventTapOptionListenOnly,
        NSEventMaskGesture, intercept, &detector);
    if (!detector) { removeTap(&absorber); return; }
    fingers = [NSMutableArray arrayWithCapacity:5];
    CFMachPortRef taps[] = { absorber, detector };
    for (int i = 0; i < 2; ++i) {
        CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(NULL, taps[i], 0);
        CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
        CFRelease(source);
    }
}
#else
// Isolated value tests. No event taps, AppKit windows, defaults or callbacks.
#include <assert.h>
static BOOL frame(NSInteger moving, CGFloat x, CGFloat y) {
    NSInteger i = 0;
    for (RTGestureFinger *finger in fingers) {
        finger->moving = i++ < moving;
        finger->position = NSMakePoint(x, y);
    }
    return triggered(moving);
}

static void land(NSInteger count) {
    resetTracking();
    for (NSInteger i = 0; i < count; ++i) {
        RTGestureFinger *finger = [RTGestureFinger new];
        finger->readable = YES;
        [fingers addObject:finger];
    }
}

int main(void) {
    @autoreleasepool {
        fingers = [NSMutableArray array];
        for (required = 3; required <= 4; ++required) {
            for (int axis = 0; axis <= 1; ++axis) {
                horizontal = axis;
                land(required + 1);
                assert(!frame(required, 0, 0));
                assert(!frame(required, .005, .005));
                assert(frame(required, horizontal ? -.02 : 0, horizontal ? 0 : .02));
                assert(peak - required == 1);
                assert(NSEqualPoints(navigationStep(), NSZeroPoint));
                for (RTGestureFinger *finger in fingers) finger->position.x += .04;
                assert(NSEqualPoints(navigationStep(), NSMakePoint(1, 0)));
                assert(NSEqualPoints(navigationStep(), NSZeroPoint));
                for (RTGestureFinger *finger in fingers) finger->position.y -= .05;
                assert(NSEqualPoints(navigationStep(), NSMakePoint(0, 1)));
                land(required);
                assert(!frame(required, 0, 0));
                assert(!frame(required, .2, .2));
                assert(!frame(required - 1, 0, 0));
                assert(!frame(required, 0, 0));
                assert(!frame(required, .02, .02));
                land(required + 1);
                assert(!frame(required + 1, 0, 0));
                assert(!frame(required + 1, .02, .02));
                assert(!frame(required, .04, .04));
                assert(!frame(required, .06, .06));
                land(required);
                assert(!frame(required, 0, 0));
                assert(frame(required, .02, .02));
            }
        }
    }
}
#endif
