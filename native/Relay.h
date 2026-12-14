#pragma once
#import "Panel.h"
#include <stdbool.h>

// AppKit calls the input functions only from the main run loop.
void rt_run(void);
bool rt_input(uint32_t type, uint16_t key, uint64_t modifiers, bool repeat);
bool rt_open(void);
void rt_options(uint8_t count, bool arrows, bool vim, uint32_t delay);
void rt_bind(uint8_t slot, uint16_t key, uint64_t flags, uint64_t hold, uint8_t release);
bool rt_searching(void);
void rt_refresh(void);
void rt_session_start(void);
void rt_flush_text(void);
void rt_warm_inventory(void);
void rt_present(void *frame);
void rt_dispatch_frame(void *frame);
void rt_record(int32_t pid, uint32_t number);

// The serial Rust worker owns retained window handles, never AppKit views.
typedef struct {
    RTItem item;
    uint32_t order;
    bool focused;
    bool mainWindow;
    const void *element;
} RTWindow;
void rt_scan(void *context, uint8_t profile, int32_t front);
void rt_order(void *context, uint8_t sort, uint8_t at_end, bool one_per_app);
void rt_window(void *context, const RTWindow *window);
void rt_perform(int32_t pid, const void *element, uint8_t action);
int32_t rt_front(void);
