#pragma once
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

typedef struct {
    int32_t pid;
    const char *title;
    uint32_t status;
    const char *badge; // UTF-8, empty when the Dock has no badge
    uint32_t number; // WindowServer ID; zero for apps without windows
    uint32_t space;  // 1-based; 0 unknown, UINT32_MAX all Spaces
    const char *app;
    double x, y, width, height; // Quartz screen coordinates
    uint32_t app_start, app_length, title_start, title_length; // UTF-16 match spans
} RTItem;

enum { RT_MINIMIZED = 1, RT_HIDDEN = 2, RT_FULLSCREEN = 4, RT_WINDOWLESS = 8 };
size_t rt_columns(void);
void rt_show(const RTItem *items, size_t count, size_t selected, uint8_t profile, bool searching);
void rt_hide(void);
void rt_choose(size_t index);
void rt_cancel(void);
void rt_select(size_t index);
void rt_tile_action(size_t index, uint8_t action);
void rt_navigate(int32_t x, int32_t y);
void rt_search(const char *query);
void rt_search_toggle(void);
bool rt_search_marked(void);
