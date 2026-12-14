#pragma once
#import <AppKit/AppKit.h>
#import "Panel.h"

// Keys and enum indices follow AltTab 11.11.0. Profiles 0–8 are shortcuts,
// 9 is the trackpad. A missing override inherits the global value.
static inline NSString *RTKey(NSString *base, NSUInteger profile) {
    return profile ? [base stringByAppendingFormat:@"%lu", (unsigned long)profile + 1] : base;
}
static inline NSInteger RTInt(NSString *key) {
    return [NSUserDefaults.standardUserDefaults integerForKey:key];
}
static inline NSInteger RTOption(NSString *key, NSUInteger profile) {
    return RTInt(RTKey(key, profile));
}
static inline NSInteger RTEffective(NSString *key, NSUInteger profile) {
    id override = [NSUserDefaults.standardUserDefaults objectForKey:RTKey([key stringByAppendingString:@"Override"], profile)];
    return override ? [override integerValue] : RTInt(key);
}

static inline NSString *RTL(NSString *key) {
    NSString *text = [NSBundle.mainBundle localizedStringForKey:key value:nil table:nil];
    return [key containsString:@"AltTab"] ? [text stringByReplacingOccurrencesOfString:@"AltTab" withString:@"RelayTab"] : text;
}

void rt_preferences_init(void);
void rt_preferences_changed(void);
void rt_import_alt(void);
void rt_import_settings(NSWindow *parent);
void rt_export_settings(NSWindow *parent);
void rt_reset_settings(void);
NSArray<NSString *> *rt_languages(void);
NSString *rt_shortcut_label(NSString *key);
BOOL rt_check_binding(NSString *key, id binding, NSWindow *parent);
NSScreen *rt_screen(void);
CGDirectDisplayID rt_display_id(void);
void rt_settings(void);
BOOL rt_recording(void);
void rt_login(void);
void rt_check_updates(void);
void rt_diagnostics(void);
void rt_feedback(void);
void rt_permissions(void);

// The image callback runs on the main queue. Window captures are optional.
void rt_thumbnail(uint32_t number, int32_t pid, NSSize size, void (^receive)(NSImage *image));
void rt_preview(const RTItem *item, NSWindow *switcher);
void rt_end_capture(void);
void rt_capture_settings(void);
void rt_background_capture(pid_t pid, uint32_t number);

void rt_gestures(BOOL enabled);
bool rt_gesture_begin(bool reverse);
void rt_gesture_move(int32_t x, int32_t y);
void rt_gesture_end(bool cancel);
bool rt_active(void);
BOOL rt_passthrough(void);
