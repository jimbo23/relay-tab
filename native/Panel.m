// Rendering, sizing and interaction adapted for RelayTab on 2026-12-14 from AltTab 11.11.0
// (GPL-3.0), src/switcher/{Appearance,AppearanceTestable}.swift and
// src/switcher/main-window/{TilesPanel,TilesView,TileGridLayout,TileView,TileOverView}.swift.
#import "Preferences.h"
#import <QuartzCore/QuartzCore.h>
#include <string.h>

enum { Thumbnails, Icons, Titles };
static const CGFloat Margin = 15;
static const struct {
    uint32_t flag;
    NSString *symbol, *label;
} States[] = {
    {RT_MINIMIZED, @"minus", @"Window is minimized"},
    {RT_HIDDEN, @"eye.slash.fill", @"App is hidden"},
    {RT_FULLSCREEN, @"arrow.up.left.and.arrow.down.right", @"Window is fullscreen"},
    {RT_WINDOWLESS, @"rectangle.dashed", @"App is running but has no open window"},
};
static NSString *const Actions[] = {nil, @"Close window", @"Minimize/Deminimize window",
    @"Fullscreen/Defullscreen window", @"Quit app", @"Hide/Show app"};

typedef struct {
    size_t columns, rows;
    CGFloat width, height, icon, font;
} Grid;

// Rust navigates by column count, so use uniform cells and aspect-fit each capture inside its cell.
static Grid layout(NSInteger style, NSInteger size, NSSize limit, size_t count, CGFloat aspect) {
    Grid grid;
    for (NSInteger s = MAX(0, MIN(size, 2)); ; --s) {
        grid.font = (CGFloat[]){13, 14, 16}[s];
        if (style == Icons) {
            grid.icon = (CGFloat[]){70, 114, 150}[s];
            grid.width = grid.icon + 28;
            grid.height = grid.icon + 51;
            if (s == 1) grid.font = 13;
        } else if (style == Titles) {
            grid.icon = (CGFloat[]){18, 24, 30}[s];
            NSString *sample = @"abcdefghijklmnopqrstuvwxyz-abcdefghijklmnopqrstuvwxyz-abcdefghijklmnopqrstuvwxyz";
            NSFont *font = [NSFont systemFontOfSize:grid.font weight:NSFontWeightMedium];
            CGFloat readable = [sample sizeWithAttributes:@{NSFontAttributeName: font}].width + grid.icon + 12;
            grid.width = floor(MIN(limit.width, readable - 2 * Margin) * 0.9);
            grid.height = grid.icon + 16;
        } else {
            grid.icon = (CGFloat[]){16, 26, 28}[s];
            NSInteger rows = (limit.width >= limit.height ? 5 : 8) - s;
            grid.height = MAX(100, floor(limit.height / rows));
            // Use the widest fitted source so keyboard rows stay uniform. With no
            // recording access the source is a square app icon, not a wide window.
            CGFloat ratio = limit.width / limit.height;
            CGFloat minWidth = limit.width * MAX(0.09, ratio >= 1 ? 0.7 / (ratio * rows) : 1.3 / rows);
            CGFloat maxWidth = limit.width * MIN(0.30, ratio >= 1 ? 1.5 / (ratio * rows) : 2.1 / rows);
            CGFloat fitted = (grid.height - grid.icon - 26) * aspect + 24;
            grid.width = round(MAX(152, MAX(minWidth, MIN(maxWidth, fitted))));
        }
        grid.width = MIN(grid.width, limit.width);
        grid.columns = style == Titles ? 1 : MAX(1, MIN(count, (size_t)floor(limit.width / grid.width)));
        grid.rows = (count + grid.columns - 1) / grid.columns;
        if (size != 3 || s == 0 || grid.rows * grid.height <= limit.height) return grid;
    }
}

@interface RTGrid : NSView
@end
@implementation RTGrid
- (BOOL)isFlipped { return YES; }
@end

@interface RTScroll : NSScrollView
@end
@implementation RTScroll
+ (BOOL)isCompatibleWithResponsiveScrolling { return YES; }
- (void)scrollWheel:(NSEvent *)event {
    // Shift is also a switcher modifier. AppKit maps Shift-wheel onto the horizontal axis.
    if ((event.modifierFlags & NSEventModifierFlagShift) && !event.scrollingDeltaY && event.scrollingDeltaX) {
        NSClipView *clip = self.contentView;
        NSPoint origin = clip.bounds.origin;
        origin.y -= event.scrollingDeltaX * (event.hasPreciseScrollingDeltas ? 1 : self.verticalLineScroll);
        [clip scrollToPoint:[clip constrainBoundsRect:(NSRect){origin, clip.bounds.size}].origin];
        [self reflectScrolledClipView:clip];
    } else [super scrollWheel:event];
}
@end

@interface RTTile : NSButton {
@public
    int32_t pid;
    uint32_t number, status, space;
    NSString *app, *caption, *badge;
    NSRange appMatch, titleMatch;
    NSImage *appIcon, *thumbnail;
    NSUInteger capture;
    BOOL requested, hovered;
}
- (void)releaseThumbnail;
- (void)loadImageFrom:(NSDictionary<NSNumber *, NSImage *> *)previous;
- (BOOL)bind:(const RTItem *)item reconfigure:(BOOL)reconfigure;
@end

@interface RTPanel : NSPanel <NSSearchFieldDelegate> {
@public
    NSInteger profile, style, size, titles;
    BOOL preview, hoverSelects, showControls, showStatus, showSpaces, fade, searching, layingOut;
    Grid grid;
    NSRect area;
    CGDirectDisplayID display;
    BOOL configurationDirty;
    BOOL canCapture;
    CGFloat thumbnailAspect;
    CGFloat maxWidth, searchHeight;
    size_t selected;
    int32_t protectedFinder;
    NSRange visible;
    NSMutableArray<RTTile *> *tiles;
    NSMutableDictionary<NSNumber *, NSImage *> *icons, *spareIcons;
    NSDictionary *labelAttributes, *selectedAttributes, *badgeAttributes;
    RTScroll *scroll;
    RTGrid *document;
    NSSearchField *field;
    NSButton *hint;
    NSTextField *empty;
    RTTile *hover;
    NSArray<NSButton *> *lights;
    NSString *query;
}
- (void)configure:(uint8_t)index;
- (void)updateImages:(BOOL)refresh;
- (void)setHover:(RTTile *)tile;
- (void)leaveSearch;
- (void)park;
@end

// Main queue only. A dismissal ticket protects a re-summoned panel from both
// its old animation completion and its idle expiry, even when the object is reused.
static RTPanel *panel, *warm;
static NSUInteger dismissal;

static void fill(NSRect rect, CGFloat radius, NSColor *color) {
    [color setFill];
    [[NSBezierPath bezierPathWithRoundedRect:rect xRadius:radius yRadius:radius] fill];
}

static NSImage *stateSymbol(size_t index) {
    static NSImage *symbols[sizeof(States) / sizeof(*States)];
    if (!symbols[index]) {
        NSImageSymbolConfiguration *config = [[NSImageSymbolConfiguration
            configurationWithPointSize:12 weight:NSFontWeightSemibold]
            configurationByApplyingConfiguration:[NSImageSymbolConfiguration configurationWithPaletteColors:@[NSColor.whiteColor]]];
        symbols[index] = [[NSImage imageWithSystemSymbolName:States[index].symbol accessibilityDescription:nil]
                          imageWithSymbolConfiguration:config];
    }
    return symbols[index];
}

@implementation RTTile
- (BOOL)isFlipped { return NO; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (BOOL)acceptsFirstResponder { return NO; }

- (void)releaseThumbnail {
    ++capture;
    thumbnail = nil;
    requested = NO;
}

- (void)loadImageFrom:(NSDictionary<NSNumber *, NSImage *> *)previous {
    RTPanel *p = (RTPanel *)self.window;
    NSNumber *key = @(pid);
    if (!appIcon) {
        NSImage *image = p->icons[key] ?: previous[key];
        if (!image) {
            NSRunningApplication *process = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
            image = process.icon;
            if (!image && process.executableURL) image = [NSWorkspace.sharedWorkspace iconForFile:process.executableURL.path];
            if (!image) image = [NSImage imageNamed:NSImageNameApplicationIcon];
            if (!image) image = [NSImage imageWithSystemSymbolName:@"macwindow" accessibilityDescription:nil];
            if ([process.bundleIdentifier isEqualToString:@"com.apple.finder"] &&
                ![[[NSUserDefaults alloc] initWithSuiteName:@"com.apple.finder"] boolForKey:@"QuitMenuItem"])
                p->protectedFinder = pid;
        }
        // Keep the icon independent of NSButtonCell's state and alternate image.
        appIcon = image;
        self.needsDisplay = YES;
    }
    p->icons[key] = appIcon;
    if (p->style != Thumbnails || !number || requested) return;
    requested = YES;
    NSUInteger token = ++capture;
    __weak RTTile *weakTile = self;
    NSSize box = NSMakeSize(p->grid.width - 24, p->grid.height - p->grid.icon - 26);
    rt_thumbnail(number, pid, box, ^(NSImage *image) {
        RTTile *tile = weakTile;
        if (!tile || !panel || tile.window != panel || tile->capture != token || !image) return;
        tile->thumbnail = image;
        tile.needsDisplay = YES;
    });
}

- (BOOL)bind:(const RTItem *)item reconfigure:(BOOL)reconfigure {
    RTPanel *p = (RTPanel *)self.window;
    BOOL changed = pid != item->pid || number != item->number;
    NSRange am = NSMakeRange(item->app_start, item->app_length);
    NSRange tm = NSMakeRange(item->title_start, item->title_length);
    const char *name = item->app ?: "", *text = item->title ?: "", *mark = item->badge ?: "";
    if (!reconfigure && !changed && status == item->status && space == item->space &&
        NSEqualRanges(am, appMatch) && NSEqualRanges(tm, titleMatch) &&
        !strcmp(app.UTF8String, name) && !strcmp(caption.UTF8String, text) && !strcmp(badge.UTF8String, mark)) return NO;
    if (pid != item->pid) appIcon = nil;
    if (changed || reconfigure) [self releaseThumbnail];
    pid = item->pid;
    number = item->number;
    status = item->status;
    space = item->space;
    app = [NSString stringWithUTF8String:name];
    caption = [NSString stringWithUTF8String:text];
    badge = [NSString stringWithUTF8String:mark];
    appMatch = am;
    titleMatch = tm;
    BOOL both = p->titles == 2 && app.length && caption.length && ![app isEqualToString:caption];
    self.title = both ? [NSString stringWithFormat:@"%@ - %@", app, caption] :
        ((p->titles == 1 && app.length) || !caption.length ? app : caption);
    NSMutableString *label = [self.title mutableCopy];
    if (app.length && !both && ![self.title isEqualToString:app]) [label appendFormat:@", %@", app];
    for (size_t i = 0; i < sizeof(States) / sizeof(*States); ++i)
        if (status & States[i].flag) [label appendFormat:@", %@", RTL(States[i].label)];
    if (p->showSpaces && space && !(status & RT_WINDOWLESS))
        [label appendFormat:@", %@", space == UINT32_MAX ? RTL(@"Window is on every Space") :
            [NSString stringWithFormat:RTL(@"Window is on Space %d"), (int)space]];
    if (badge.length) [label appendFormat:@", %@", badge.integerValue ?
        [NSString stringWithFormat:RTL(@"Red badge with number %@"), badge] : RTL(@"Red badge")];
    self.accessibilityLabel = label;
    self.toolTip = label;
    self.needsDisplay = YES;
    return YES;
}

- (void)drawTitle:(NSRect)rect attributes:(NSDictionary *)attributes {
    if (rect.size.width <= 0) return;
    NSString *title = self.title;
    if (!appMatch.length && !titleMatch.length) {
        [title drawInRect:rect withAttributes:attributes];
        return;
    }
    NSMutableAttributedString *line = [[NSMutableAttributedString alloc] initWithString:title attributes:attributes];
    BOOL combined = title.length > MAX(app.length, caption.length);
    NSRange spans[] = {appMatch, titleMatch};
    if (combined) spans[1].location += app.length + 3; // UTF-16 length of the joined prefix
    else {
        if (![title isEqualToString:app]) spans[0].length = 0;
        if (![title isEqualToString:caption]) spans[1].length = 0;
    }
    for (int i = 0; i < 2; ++i) {
        NSRange match = spans[i];
        if (!match.length || NSMaxRange(match) > title.length) continue;
        [line addAttribute:NSBackgroundColorAttributeName value:NSColor.systemYellowColor range:match];
        [line addAttribute:NSForegroundColorAttributeName value:NSColor.blackColor range:match];
    }
    [line drawInRect:rect];
}

- (void)drawRect:(NSRect)dirtyRect {
    RTPanel *p = (RTPanel *)self.window;
    Grid g = p->grid;
    BOOL iconsOnly = p->style == Icons, current = self.state == NSControlStateValueOn;
    if (current || hovered) {
        NSRect rect = NSInsetRect(self.bounds, 2, 2);
        if (current && iconsOnly) fill(rect, 14, NSColor.selectedContentBackgroundColor);
        else {
            NSColor *accent = NSColor.controlAccentColor;
            NSBezierPath *edge = [NSBezierPath bezierPathWithRoundedRect:rect xRadius:10 yRadius:10];
            [[accent colorWithAlphaComponent:current ? 0.2 : 0.1] setFill];
            [edge fill];
            [[accent colorWithAlphaComponent:current ? 1 : 0.7] setStroke];
            edge.lineWidth = p->style == Titles ? 2 : 3;
            [edge stroke];
        }
    }
    NSRect icon = iconsOnly ? NSMakeRect(14, 39, g.icon, g.icon) : NSMakeRect(10, g.height - g.icon - 8, g.icon, g.icon);
    NSImage *application = appIcon ?: p->icons[@(pid)] ?: [NSImage imageNamed:NSImageNameApplicationIcon];
    if (p->style == Thumbnails) {
        NSRect box = NSMakeRect(12, 10, g.width - 24, g.height - g.icon - 26);
        NSImage *image = thumbnail ?: application;
        NSSize sz = image.size;
        if (sz.width > 0 && sz.height > 0) {
            CGFloat ratio = MIN(box.size.width / sz.width, box.size.height / sz.height);
            if (thumbnail) ratio = MIN(ratio, 1);
            CGFloat w = round(sz.width * ratio), h = round(sz.height * ratio);
            [image drawInRect:NSMakeRect(round(NSMidX(box) - w / 2), round(NSMidY(box) - h / 2), w, h)];
        }
    }
    [application drawInRect:icon];
    CGFloat right = g.width - 9;
    CGFloat center = iconsOnly ? NSMinY(icon) + 11 : NSMidY(icon);
    if (badge.length) {
        CGFloat h = iconsOnly ? 26 : 18;
        CGFloat w = MIN(iconsOnly ? g.icon * 0.75 : g.width * 0.22, MAX(h, ceil([badge sizeWithAttributes:p->badgeAttributes].width) + 12));
        NSRect rect = NSMakeRect((iconsOnly ? NSMaxX(icon) : right) - w, iconsOnly ? NSMaxY(icon) - h + 1 : center - h / 2, w, h);
        fill(rect, h / 2, NSColor.systemRedColor);
        [badge drawInRect:NSInsetRect(rect, 3, iconsOnly ? 4 : 2) withAttributes:p->badgeAttributes];
        if (!iconsOnly) right -= w + 4;
    }
    uint32_t flags = p->showStatus ? status : (status & RT_WINDOWLESS);
    BOOL showSpace = p->showSpaces && space && !(status & RT_WINDOWLESS);
    CGFloat diameter = iconsOnly ? MIN(22, floor(g.icon / 4) - 1) : 18;
    CGFloat x = iconsOnly ? NSMinX(icon) : right - diameter;
    for (size_t i = 0; i <= sizeof(States) / sizeof(*States); ++i) {
        BOOL isSpace = i == sizeof(States) / sizeof(*States);
        if (isSpace ? !showSpace : !(flags & States[i].flag)) continue;
        NSRect disk = NSMakeRect(x, center - diameter / 2, diameter, diameter);
        fill(disk, diameter / 2, [NSColor colorWithWhite:0.18 alpha:0.95]);
        if (isSpace) {
            NSString *value = space == UINT32_MAX ? @"∞" : @(space).stringValue;
            [value drawInRect:NSMakeRect(x - 2, center - 7, diameter + 4, 14) withAttributes:p->badgeAttributes];
        } else {
            NSImage *symbol = stateSymbol(i);
            [symbol drawAtPoint:NSMakePoint(round(NSMidX(disk) - symbol.size.width / 2), round(center - symbol.size.height / 2))
                       fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1];
        }
        x += (iconsOnly ? 1 : -1) * (diameter + 2);
    }
    NSRect label = iconsOnly ? NSMakeRect(8, 13, g.width - 16, 18) :
        NSMakeRect(NSMaxX(icon) + 6, floor(center - (g.font + 4) / 2), x + diameter - NSMaxX(icon) - 9, g.font + 4);
    [self drawTitle:label attributes:current ? p->selectedAttributes : p->labelAttributes];
}

- (void)menuCommand:(NSMenuItem *)entry {
    if (panel && self.window == panel && [entry.representedObject unsignedIntegerValue] == capture)
        rt_tile_action(self.tag, (uint8_t)entry.tag);
}

- (NSMenu *)menuForEvent:(NSEvent *)event {
    if (!panel || self.window != panel) return nil;
    NSMenu *menu = [NSMenu new];
    for (NSInteger action = 1; action <= 5; ++action) {
        if ((action < 4 && (status & RT_WINDOWLESS)) || (action == 4 && pid == panel->protectedFinder)) continue;
        NSMenuItem *entry = [menu addItemWithTitle:RTL(Actions[action]) action:@selector(menuCommand:) keyEquivalent:@""];
        entry.target = self;
        entry.tag = action;
        entry.representedObject = @(capture);
    }
    return menu;
}
@end

@implementation RTPanel
- (BOOL)canBecomeKeyWindow { return searching; }
- (BOOL)canBecomeMainWindow { return NO; }
- (void)choose:(RTTile *)tile { if (self == panel && tile.window == self) rt_choose(tile.tag); }
- (void)cancelOperation:(id)sender { if (self == panel) rt_cancel(); }
- (void)mouseDown:(NSEvent *)event { [self cancelOperation:nil]; }
- (void)rightMouseDown:(NSEvent *)event { [self cancelOperation:nil]; }
- (void)toggleSearch:(id)sender { if (self == panel) rt_search_toggle(); }

- (BOOL)performKeyEquivalent:(NSEvent *)event {
    // This menu-bar app has no Edit menu to dispatch the field editor's shortcuts.
    NSText *editor = field.currentEditor;
    if (searching && editor && (event.modifierFlags & NSEventModifierFlagCommand)) {
        NSString *key = event.charactersIgnoringModifiers.lowercaseString;
        if ([key isEqualToString:@"a"]) [editor selectAll:nil];
        else if ([key isEqualToString:@"c"]) [editor copy:nil];
        else if ([key isEqualToString:@"v"]) [editor paste:nil];
        else if ([key isEqualToString:@"x"]) [editor cut:nil];
        else return [super performKeyEquivalent:event];
        return YES;
    }
    return [super performKeyEquivalent:event];
}

- (void)searchChanged:(id)sender {
    if (self != panel || !searching || [query isEqualToString:field.stringValue]) return;
    query = [field.stringValue copy];
    rt_search(query.UTF8String);
}
- (void)controlTextDidChange:(NSNotification *)note { [self searchChanged:field]; }
- (void)leaveSearch {
    searching = NO;
    [field abortEditing];
    field.stringValue = @"";
    query = nil;
    searchHeight = 0;
    // Release the nonactivating panel's keyboard grab, not just its field editor.
    if (self.keyWindow) [self orderOut:nil];
}

- (void)park {
    [self orderOut:nil];
    [self.contentView.layer removeAnimationForKey:@"dismiss"];
    [self setHover:nil];
    if (selected < tiles.count) {
        tiles[selected].state = NSControlStateValueOff;
        tiles[selected].accessibilitySelected = NO;
    }
    selected = NSNotFound;
    if (style == Thumbnails) {
        // The image references were dropped at dismissal. Discard the composited
        // pixels too, before the next session can show an uncaptured window.
        for (size_t i = visible.location; i < MIN(tiles.count, NSMaxRange(visible)); ++i) {
            tiles[i].layer.contents = nil;
            tiles[i].needsDisplay = YES;
        }
    }
    if (!NSEqualPoints(scroll.contentView.bounds.origin, NSZeroPoint)) {
        [scroll.contentView scrollToPoint:NSZeroPoint];
        [scroll reflectScrolledClipView:scroll.contentView];
    }
}

- (void)invalidateConfiguration:(NSNotification *)note { configurationDirty = YES; }

- (void)configure:(uint8_t)index {
    profile = index;
    configurationDirty = NO;
    style = RTEffective(@"appearanceStyle", index);
    canCapture = style == Thumbnails && CGPreflightScreenCaptureAccess();
    size = RTEffective(@"appearanceSize", index);
    NSInteger theme = RTEffective(@"appearanceTheme", index);
    self.appearance = theme == 2 ? nil : [NSAppearance appearanceNamed:theme ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
    preview = RTEffective(@"previewFocusedWindow", index);
    titles = RTInt(@"showTitles");
    showStatus = !RTInt(@"hideStatusIcons");
    showSpaces = !RTInt(@"hideSpaceNumberLabels") && !(RTOption(@"spacesToShow", index) == 1 &&
        (NSScreen.screens.count < 2 || RTOption(@"screensToShow", index) == 1));
    hoverSelects = RTInt(@"mouseHoverEnabled");
    showControls = style == Thumbnails && !RTInt(@"hideColoredCircles");
    fade = RTInt(@"fadeOutAnimation");
    NSScreen *screen = rt_screen();
    area = screen.visibleFrame;
    display = [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
    CGFloat mm = CGDisplayScreenSize(display).width;
    CGFloat fraction = style == Icons ? 0.6 : (mm > 0 ? MIN(0.9, MAX(0.45, 600 / mm)) : 0.9);
    maxWidth = floor(area.size.width * fraction) - Margin * 2;
    [hint removeFromSuperview];
    hint = nil;
    if (RTInt(@"showSearchHint")) {
        NSString *shortcut = rt_shortcut_label(@"searchShortcut");
        NSString *title = shortcut.length ? [NSString stringWithFormat:@"%@  %@", RTL(@"Search"), shortcut] : RTL(@"Search");
        hint = [NSButton buttonWithTitle:title target:self action:@selector(toggleSearch:)];
        hint.bordered = NO;
        hint.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
        hint.image = [NSImage imageWithSystemSymbolName:@"magnifyingglass" accessibilityDescription:nil];
        hint.imagePosition = NSImageLeft;
        hint.toolTip = RTL(@"Find a window by typing");
        [self.contentView addSubview:hint];
    }
}

- (void)updateImages:(BOOL)refresh {
    if (layingOut || self != panel) return;
    if (!tiles.count) {
        visible = NSMakeRange(0, 0);
        [icons removeAllObjects];
        return;
    }
    // A one-page grid does not depend on the clip view's previous bounds.
    size_t start = 0, end = tiles.count;
    if (NSHeight(document.frame) > NSHeight(scroll.frame)) {
        NSRect viewport = scroll.contentView.bounds;
        start = MIN(tiles.count, (size_t)floor(MAX(0, NSMinY(viewport)) / grid.height) * grid.columns);
        end = MIN(tiles.count, (size_t)ceil(NSMaxY(viewport) / grid.height) * grid.columns);
    }
    if (!refresh && visible.location == start && NSMaxRange(visible) == end) return;
    for (size_t i = visible.location; i < MIN(tiles.count, NSMaxRange(visible)); ++i) {
        if (i >= start && i < end) continue;
        RTTile *tile = tiles[i];
        [tile releaseThumbnail];
        tile->appIcon = nil;
        tile.layer.contents = nil;
    }
    visible = NSMakeRange(start, end - start);
    // Keep the old PID lookup through a reorder, then retain only visible icons.
    NSMutableDictionary *previous = icons;
    icons = spareIcons;
    for (size_t i = start; i < end; ++i) [tiles[i] loadImageFrom:previous];
    [previous removeAllObjects];
    spareIcons = previous;
}

- (void)scrolled:(NSNotification *)note {
    if (layingOut || !tiles.count) return;
    [self setHover:nil];
    [self updateImages:NO];
}

- (void)light:(NSButton *)button {
    if (self == panel && hover && !button.hidden) rt_tile_action(hover.tag, (uint8_t)button.tag);
}

- (void)setHover:(RTTile *)tile {
    if (hover == tile) return;
    if (hover) {
        hover->hovered = NO;
        hover.needsDisplay = YES;
        for (NSButton *light in lights) light.hidden = YES;
    }
    hover = tile;
    if (!tile) return;
    tile->hovered = YES;
    tile.needsDisplay = YES;
    if (showControls) {
        if (!lights) {
            NSMutableArray *buttons = [NSMutableArray new];
            NSArray *colors = @[NSColor.systemRedColor, NSColor.systemYellowColor, NSColor.systemGreenColor, NSColor.systemOrangeColor];
            NSArray *symbols = @[@"xmark", @"minus", @"arrow.up.left.and.arrow.down.right", @"power"];
            for (NSInteger i = 0; i < 4; ++i) {
                NSInteger action = i ? i : 4;
                NSImage *icon = [NSImage imageWithSystemSymbolName:symbols[action - 1] accessibilityDescription:RTL(Actions[action])];
                NSButton *button = [NSButton buttonWithImage:icon target:self action:@selector(light:)];
                button.tag = action;
                button.toolTip = button.accessibilityLabel = RTL(Actions[action]);
                button.bordered = NO;
                button.wantsLayer = YES;
                button.layer.cornerRadius = 9;
                button.layer.backgroundColor = [colors[action - 1] CGColor];
                button.contentTintColor = NSColor.blackColor;
                [buttons addObject:button];
                [document addSubview:button];
            }
            lights = buttons;
        }
        CGFloat x = NSMinX(tile.frame) + 13;
        for (NSButton *light in lights) {
            light.hidden = light.tag == 4 ? tile->pid == protectedFinder : (tile->status & RT_WINDOWLESS) != 0;
            if (light.hidden) continue;
            light.frame = NSMakeRect(x, NSMinY(tile.frame) + grid.icon + 17, 18, 18);
            x += 24;
        }
    }
    if (hoverSelects && (size_t)tile.tag != selected) rt_select(tile.tag);
}

- (void)mouseMoved:(NSEvent *)event {
    if (self != panel || layingOut || rt_search_marked()) return;
    NSPoint point = [document convertPoint:event.locationInWindow fromView:nil];
    for (size_t i = visible.location; i < NSMaxRange(visible); ++i) {
        RTTile *tile = tiles[i];
        if (NSPointInRect(point, tile.frame)) { [self setHover:tile]; return; }
    }
    [self setHover:nil];
}
- (void)mouseExited:(NSEvent *)event { [self setHover:nil]; }
@end

static RTPanel *newPanel(void) {
    RTPanel *p = [[RTPanel alloc] initWithContentRect:NSMakeRect(0, 0, 1, 1)
        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
        backing:NSBackingStoreBuffered defer:NO];
    p.releasedWhenClosed = NO;
    p.hidesOnDeactivate = NO;
    p.animationBehavior = NSWindowAnimationBehaviorNone;
    p.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary
                         | NSWindowCollectionBehaviorTransient | NSWindowCollectionBehaviorIgnoresCycle;
    p.level = NSPopUpMenuWindowLevel;
    p.opaque = NO;
    p.backgroundColor = NSColor.clearColor;
    p.hasShadow = YES;
    p.title = p.accessibilityLabel = @"RelayTab";
    p.acceptsMouseMovedEvents = YES;
    NSVisualEffectView *surface = [[NSVisualEffectView alloc] initWithFrame:p.contentView.bounds];
    surface.material = NSVisualEffectMaterialPopover;
    surface.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    surface.state = NSVisualEffectStateActive;
    surface.wantsLayer = YES;
    surface.layer.cornerRadius = 21;
    surface.layer.masksToBounds = YES;
    p.contentView = surface;
    p->profile = -1;
    p->selected = NSNotFound;
    p->icons = [NSMutableDictionary new];
    p->spareIcons = [NSMutableDictionary new];
    p->tiles = [NSMutableArray new];
    p->scroll = [[RTScroll alloc] initWithFrame:surface.bounds];
    p->scroll.drawsBackground = NO;
    p->scroll.hasVerticalScroller = YES;
    p->scroll.autohidesScrollers = YES;
    p->scroll.scrollerStyle = NSScrollerStyleOverlay;
    p->scroll.verticalScrollElasticity = NSScrollElasticityNone;
    p->scroll.horizontalScrollElasticity = NSScrollElasticityNone;
    p->document = [[RTGrid alloc] initWithFrame:surface.bounds];
    p->scroll.documentView = p->document;
    [surface addSubview:p->scroll];
    [p->document addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect options:NSTrackingActiveAlways |
        NSTrackingInVisibleRect | NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited owner:p userInfo:nil]];
    p->scroll.contentView.postsBoundsChangedNotifications = YES;
    [NSNotificationCenter.defaultCenter addObserver:p selector:@selector(scrolled:) name:NSViewBoundsDidChangeNotification
                                           object:p->scroll.contentView];
    [NSNotificationCenter.defaultCenter addObserver:p selector:@selector(invalidateConfiguration:)
                                             name:@"RTConfiguration" object:nil];
    [NSNotificationCenter.defaultCenter addObserver:p selector:@selector(invalidateConfiguration:)
                                             name:NSApplicationDidChangeScreenParametersNotification object:nil];
    return p;
}

static void resize(RTPanel *p, size_t count) {
    CGFloat top = p->searching ? 40 : 0, bottom = !top && p->hint ? 26 : 0;
    NSSize limit = NSMakeSize(p->maxWidth, floor(p->area.size.height * 0.8) - 2 * Margin - top - bottom);
    Grid g = layout(p->style, p->size, limit, count, p->thumbnailAspect);
    p->grid = g;
    CGFloat docWidth = g.width * g.columns, docHeight = g.height * g.rows;
    CGFloat body = count ? MIN(docHeight, MAX(1, floor(limit.height / g.height)) * g.height) : 36;
    CGFloat width = count ? docWidth : 0;
    if (top) width = MAX(width, MIN(320, limit.width));
    CGFloat hintWidth = bottom ? MIN(ceil(p->hint.fittingSize.width) + 4, limit.width) : 0;
    width = MAX(width, hintWidth);
    width += 2 * Margin;
    CGFloat height = body + 2 * Margin + top + bottom;
    p->searchHeight = MAX(p->searchHeight, height);
    NSRect frame = NSMakeRect(round(NSMidX(p->area) - width / 2), round(NSMidY(p->area) + p->searchHeight / 2 - height), width, height);
    if (!NSEqualRects(p.frame, frame)) [p setFrame:frame display:NO];
    p->scroll.hidden = !count;
    p->scroll.frame = NSMakeRect(floor((width - docWidth) / 2), Margin + bottom, docWidth, body);
    p->scroll.verticalLineScroll = g.height / 3;
    p->document.frame = NSMakeRect(0, 0, docWidth, docHeight);
    p->hint.hidden = p->searching;
    if (bottom) p->hint.frame = NSMakeRect(floor((width - hintWidth) / 2), Margin - 2, hintWidth, 24);
    if (top) {
        if (!p->field) {
            p->field = [[NSSearchField alloc] initWithFrame:NSZeroRect];
            p->field.placeholderString = p->field.accessibilityLabel = RTL(@"Search");
            p->field.delegate = p;
            p->field.target = p;
            p->field.action = @selector(searchChanged:);
            p->field.sendsSearchStringImmediately = YES;
            p->field.maximumRecents = 0;
            p->field.usesSingleLineMode = YES;
            [p.contentView addSubview:p->field];
        }
        CGFloat w = MIN(320, width - 2 * Margin);
        p->field.frame = NSMakeRect(floor((width - w) / 2), height - Margin - 30, w, 30);
    }
    p->field.hidden = !top;
    if (!count && !p->empty) {
        p->empty = [NSTextField labelWithString:RTL(@"No Window")];
        p->empty.alignment = NSTextAlignmentCenter;
        [p.contentView addSubview:p->empty];
    }
    p->empty.hidden = count != 0;
    if (!count) p->empty.frame = NSMakeRect(Margin, Margin + 8, width - 2 * Margin, 20);
    NSMutableParagraphStyle *paragraph = [NSMutableParagraphStyle new];
    paragraph.alignment = p->style == Icons ? NSTextAlignmentCenter : NSTextAlignmentNatural;
    NSInteger truncation = RTInt(@"titleTruncation");
    paragraph.lineBreakMode = truncation == 0 ? NSLineBreakByTruncatingHead :
                              truncation == 1 ? NSLineBreakByTruncatingMiddle : NSLineBreakByTruncatingTail;
    NSFont *font = [NSFont systemFontOfSize:g.font weight:NSFontWeightMedium];
    p->labelAttributes = @{ NSParagraphStyleAttributeName: paragraph, NSFontAttributeName: font,
                            NSForegroundColorAttributeName: NSColor.labelColor };
    p->selectedAttributes = p->style != Icons ? p->labelAttributes :
        @{ NSParagraphStyleAttributeName: paragraph, NSFontAttributeName: font,
           NSForegroundColorAttributeName: NSColor.alternateSelectedControlTextColor };
    NSMutableParagraphStyle *center = [NSMutableParagraphStyle new];
    center.alignment = NSTextAlignmentCenter;
    center.lineBreakMode = NSLineBreakByTruncatingTail;
    p->badgeAttributes = @{ NSParagraphStyleAttributeName: center, NSForegroundColorAttributeName: NSColor.whiteColor,
        NSFontAttributeName: [NSFont systemFontOfSize:p->style == Icons ? 14 : 11 weight:NSFontWeightSemibold] };
}

size_t rt_columns(void) { return panel ? panel->grid.columns : 1; }
bool rt_search_marked(void) { return panel && panel->searching && [(NSTextView *)panel->field.currentEditor hasMarkedText]; }

void rt_show(const RTItem *items, size_t count, size_t selected, uint8_t profile, bool searching) {
    if ((!count && !searching) || (count && selected >= count)) { rt_hide(); return; }
    NSUInteger ticket = dismissal;
    BOOL opening = !panel;
    if (opening) {
        RTPanel *cached = warm;
        warm = nil;
        if (cached.visible || [cached.contentView.layer animationForKey:@"dismiss"]) [cached park];
        panel = cached ?: newPanel();
        if (cached) panel.ignoresMouseEvents = NO;
    }
    RTPanel *p = panel;
    BOOL switchProfile = profile != p->profile;
    BOOL changed = switchProfile || p->configurationDirty || (opening &&
        (p->display != rt_display_id() || !NSEqualRects(p->area, rt_screen().visibleFrame)));
    BOOL relayout = changed || count != p->tiles.count || searching != p->searching;
    p->layingOut = YES;
    Grid previous = p->grid;
    if (changed) [p configure:profile];
    if (p->style == Thumbnails) {
        CGFloat aspect = 0;
        if (p->canCapture) {
            for (size_t i = 0; i < count; ++i) {
                const RTItem *item = &items[i];
                if (!item->number || item->height <= 0) aspect = MAX(aspect, 1);
                else if (item->width > aspect * item->height) aspect = item->width / item->height;
            }
        }
        if (!aspect) aspect = 1;
        relayout |= p->thumbnailAspect != aspect;
        p->thumbnailAspect = aspect;
    }
    if (relayout) {
        [p setHover:nil];
        if ((!searching || switchProfile) && p->searching) [p leaveSearch];
        if (switchProfile && !opening) [p->scroll.contentView scrollToPoint:NSZeroPoint];
        if (!p->searching || changed) p->searchHeight = 0;
        p->searching = searching;
        resize(p, count);
        while (p->tiles.count > count) {
            [p->tiles.lastObject removeFromSuperview];
            [p->tiles removeLastObject];
        }
    }
    Grid g = p->grid;
    BOOL update = relayout || (opening && p->style == Thumbnails);
    for (size_t i = 0; i < count; ++i) {
        if (i == p->tiles.count) {
            RTTile *tile = [[RTTile alloc] initWithFrame:NSZeroRect];
            tile.bordered = NO;
            tile.target = p;
            tile.tag = i;
            tile.action = @selector(choose:);
            [tile sendActionOn:NSEventMaskLeftMouseDown];
            [p->tiles addObject:tile];
            [p->document addSubview:tile positioned:NSWindowBelow relativeTo:nil];
        }
        RTTile *tile = p->tiles[i];
        if (relayout) {
            size_t row = i / g.columns, n = MIN(count - row * g.columns, g.columns);
            size_t column = NSApp.userInterfaceLayoutDirection == NSUserInterfaceLayoutDirectionRightToLeft ? n - 1 - i % g.columns : i % g.columns;
            NSRect rect = NSMakeRect(floor(((g.columns - n) / 2.0 + column) * g.width), row * g.height, g.width, g.height);
            if (!NSEqualRects(tile.frame, rect)) tile.frame = rect;
        }
        if ([tile bind:&items[i] reconfigure:changed || previous.width != g.width || previous.height != g.height]) {
            if (tile == p->hover) [p setHover:nil];
            update = YES;
        }
        if ((i == selected || i == p->selected) && tile.state != (i == selected)) {
            tile.state = i == selected;
            tile.accessibilitySelected = i == selected;
        }
    }
    if (relayout) [p->scroll layoutSubtreeIfNeeded];
    if (count && (update || p->selected != selected)) {
        if (p->hover && (size_t)p->hover.tag != selected) [p setHover:nil];
        [p->document scrollRectToVisible:p->tiles[selected].frame];
    }
    p->layingOut = NO;
    if (update || p->selected != selected) [p updateImages:update];
    p->selected = selected;
    if (p != panel || ticket != dismissal) return;
    if (!p.visible) [p orderFrontRegardless];
    if (searching && p == panel && ticket == dismissal) {
        if (!p.keyWindow) [p makeKeyAndOrderFront:nil];
        if (p == panel && ticket == dismissal && !p->field.currentEditor) [p makeFirstResponder:p->field];
    }
    if (p == panel && ticket == dismissal) rt_preview(count && p->preview ? &items[selected] : NULL, p);
}

void rt_hide(void) {
    RTPanel *p = panel;
    if (!p) return;
    panel = nil;
    NSUInteger ticket = ++dismissal;
    rt_end_capture();
    for (size_t i = p->visible.location; i < MIN(p->tiles.count, NSMaxRange(p->visible)); ++i)
        [p->tiles[i] releaseThumbnail];
    p.ignoresMouseEvents = YES;
    BOOL animate = p->fade && p.visible && !NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion;
    if (p->searching) {
        [p leaveSearch];
        p->profile = -1; // discard the search geometry even if the next profile is the same
    }
    warm = p;
    if (!animate) [p park];
    else {
        if (!p.visible) [p orderFrontRegardless];
        // A named layer animation can be removed immediately on a fast re-summon.
        // Never animate the window's model alpha: a late write would hide the next session.
        CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
        fade.fromValue = @1;
        fade.toValue = @0;
        fade.duration = 0.12;
        fade.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        fade.fillMode = kCAFillModeForwards;
        fade.removedOnCompletion = NO;
        [CATransaction begin];
        [CATransaction setCompletionBlock:^{ if (ticket == dismissal) [warm park]; }];
        [p.contentView.layer addAnimation:fade forKey:@"dismiss"];
        [CATransaction commit];
    }
    // Capture only the ticket, not the panel. No timer or image cache survives idle.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (ticket != dismissal || !warm) return;
        RTPanel *expired = warm;
        warm = nil;
        [expired close];
    });
}
