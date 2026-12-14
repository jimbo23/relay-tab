// SPDX-License-Identifier: GPL-3.0-only
// Adapted 2026-12-14 from AltTab 11.11.0, src/preferences/{Preferences,
// MacroPreferences,ExceptionEntry}.swift and src/preferences/settings-window/tabs/
// (GeneralTab, appearance, controls, ExceptionsTab, ExceptionEditorView).
// RelayTab uses AppKit controls, numeric defaults and physical key codes.
#import "Preferences.h"
#import <Carbon/Carbon.h>
#import <ServiceManagement/ServiceManagement.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

extern int32_t rt_rank(const char *query, const char *text, uint32_t *start, uint32_t *length);

// Match each word independently. Prefer localized, literal spans and accept
// fuzzy matches for words of three or more characters (SettingsSearch.swift).
static NSRange matchWord(NSString *word, NSString *text) {
    NSRange literal = [text localizedStandardRangeOfString:word];
    if (literal.location != NSNotFound || word.length < 3 || !text.length) return literal;
    uint32_t start, length;
    if (rt_rank(word.UTF8String, text.UTF8String, &start, &length) > 0) return NSMakeRange(start, length);
    return NSMakeRange(NSNotFound, 0);
}

typedef NS_ENUM(NSInteger, RTPage) { Appearance, Controls, Gesture, Actions, General, Exceptions, About };
static const NSInteger Global = -1, Trackpad = 9;
static const NSEventModifierFlags Modifiers = NSEventModifierFlagCommand | NSEventModifierFlagControl |
    NSEventModifierFlagOption | NSEventModifierFlagShift;

static void save(NSString *key, id value) {
    [NSUserDefaults.standardUserDefaults setObject:value forKey:key]; // nil removes an override
    rt_preferences_changed();
}

static NSDictionary *binding(unsigned short code, NSEventModifierFlags flags) {
    return @{@"key": @(code), @"flags": @(flags)};
}

static NSArray *localized(NSArray *titles) {
    NSMutableArray *result = [NSMutableArray arrayWithCapacity:titles.count];
    for (NSString *title in titles) [result addObject:RTL(title)];
    return result;
}

static NSString *shortcutName(NSInteger i) {
    return [NSString stringWithFormat:@"%@ %ld", RTL(@"Shortcut"), i + 1];
}

static NSImage *symbol(NSString *name) {
    return [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
}

static NSPopUpButton *menu(NSArray<NSString *> *titles, NSInteger selected) {
    NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    // Do not let NSPopUpButton merge distinct options whose translations coincide.
    for (NSInteger i = 0; i < (NSInteger)titles.count; i++) [popup addItemWithTitle:@(i).stringValue];
    for (NSInteger i = 0; i < (NSInteger)titles.count; i++) [popup itemAtIndex:i].title = titles[i];
    [popup selectItemAtIndex:selected];
    return popup;
}

static NSTextField *label(NSString *text, CGFloat size, NSFontWeight weight) {
    NSTextField *field = [NSTextField wrappingLabelWithString:text];
    field.font = [NSFont systemFontOfSize:size weight:weight];
    [field setContentHuggingPriority:100 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [field setContentCompressionResistancePriority:250 forOrientation:NSLayoutConstraintOrientationHorizontal];
    return field;
}

// A flipped document starts at its top even when there are only a few results.
@interface RTForm : NSStackView
- (void)append:(NSView *)child;
@end
@implementation RTForm
- (BOOL)isFlipped { return YES; }
- (instancetype)init {
    if ((self = [super initWithFrame:NSZeroRect])) {
        self.orientation = NSUserInterfaceLayoutOrientationVertical;
        self.distribution = NSStackViewDistributionFill;
        self.alignment = NSLayoutAttributeLeading;
        self.translatesAutoresizingMaskIntoConstraints = NO;
    }
    return self;
}
- (void)append:(NSView *)child {
    [self addArrangedSubview:child];
    [child.widthAnchor constraintEqualToAnchor:self.widthAnchor
                                     constant:-self.edgeInsets.left - self.edgeInsets.right].active = YES;
}
@end

@interface RTCard : RTForm
@end
@implementation RTCard
- (void)drawRect:(NSRect)dirtyRect {
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, .5, .5)
                                                        xRadius:10 yRadius:10];
    [[NSColor.controlBackgroundColor colorWithAlphaComponent:.45] setFill];
    [path fill];
    [NSColor.separatorColor setStroke];
    [path stroke];
}
@end

@interface RTSettingsWindow : NSWindow <NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate> {
    NSSearchField *_search;
    NSTableView *_sidebar;
    NSScrollView *_scroll;
    NSArray<NSString *> *_pages;
    NSInteger _profile;
    RTForm *_form;
    RTCard *_card;
    NSString *_pageTitle, *_groupTitle;
    NSArray<NSString *> *_words;
    __weak NSControl *_restoreFocus;
    __weak NSButton *_ruleSave;
    __weak NSSwitch *_login;
    __weak NSTextField *_delayText;
    NSButton *_recorder;
    NSEventModifierFlags _held;
    void *_hotKeyToken;
    id _monitor;
}
- (BOOL)recording;
@end

static RTSettingsWindow *settings;

void rt_settings(void) {
    if (!settings) settings = [RTSettingsWindow new];
    [NSApp activateIgnoringOtherApps:YES];
    [settings makeKeyAndOrderFront:nil];
}

BOOL rt_recording(void) { return settings.recording; }

@implementation RTSettingsWindow
- (instancetype)init {
    NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
        NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
    if (!(self = [super initWithContentRect:NSMakeRect(0, 0, 890, 632) styleMask:style
                                    backing:NSBackingStoreBuffered defer:NO])) return nil;
    self.releasedWhenClosed = NO;
    self.delegate = self;
    self.accessibilityIdentifier = @"settings";
    self.autorecalculatesKeyViewLoop = YES;
    self.title = [@"RelayTab — " stringByAppendingString:[RTL(@"Settings…") stringByReplacingOccurrencesOfString:@"…" withString:@""]];
    _pages = @[RTL(@"Appearance"), RTL(@"Controls"), RTL(@"Gesture"), RTL(@"Shortcuts when active"),
               RTL(@"General"), RTL(@"Exceptions"), [NSString stringWithFormat:RTL(@"About %@"), @"RelayTab"]];
    NSVisualEffectView *rail = [NSVisualEffectView new];
    rail.material = NSVisualEffectMaterialSidebar;
    rail.translatesAutoresizingMaskIntoConstraints = NO;
    _search = [NSSearchField new];
    _search.placeholderString = RTL(@"Search");
    _search.accessibilityIdentifier = @"settings.search";
    _search.accessibilityLabel = _search.placeholderString;
    _search.target = self;
    _search.action = @selector(search:);
    _search.translatesAutoresizingMaskIntoConstraints = NO;
    _sidebar = [NSTableView new];
    _sidebar.accessibilityIdentifier = @"settings.pages";
    _sidebar.style = NSTableViewStyleSourceList;
    _sidebar.headerView = nil;
    _sidebar.backgroundColor = NSColor.clearColor;
    _sidebar.rowHeight = 32;
    _sidebar.allowsEmptySelection = NO;
    _sidebar.columnAutoresizingStyle = NSTableViewLastColumnOnlyAutoresizingStyle;
    [_sidebar addTableColumn:[[NSTableColumn alloc] initWithIdentifier:@"page"]];
    _sidebar.dataSource = self;
    _sidebar.delegate = self;
    _sidebar.target = self;
    _sidebar.action = @selector(choosePage:);
    NSScrollView *list = [NSScrollView new];
    list.translatesAutoresizingMaskIntoConstraints = NO;
    list.drawsBackground = NO;
    list.hasVerticalScroller = YES;
    list.documentView = _sidebar;
    NSButton *quit = [NSButton buttonWithTitle:[NSString stringWithFormat:RTL(@"Quit %@"), @"RelayTab"]
                                        target:NSApp action:@selector(terminate:)];
    quit.translatesAutoresizingMaskIntoConstraints = NO;
    quit.accessibilityIdentifier = @"quit";
    CGFloat width = MAX(205, quit.fittingSize.width + 36);
    for (NSString *title in _pages)
        width = MAX(width, [title sizeWithAttributes:@{NSFontAttributeName:[NSFont systemFontOfSize:13]}].width + 66);
    [rail addSubview:_search];
    [rail addSubview:list];
    [rail addSubview:quit];
    _scroll = [NSScrollView new];
    _scroll.translatesAutoresizingMaskIntoConstraints = NO;
    _scroll.drawsBackground = NO;
    _scroll.hasVerticalScroller = YES;
    NSView *root = self.contentView;
    [root addSubview:rail];
    [root addSubview:_scroll];
    [NSLayoutConstraint activateConstraints:@[
        [rail.topAnchor constraintEqualToAnchor:root.topAnchor],
        [rail.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],
        [rail.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [rail.widthAnchor constraintEqualToConstant:ceil(width)],
        [_search.topAnchor constraintEqualToAnchor:rail.topAnchor constant:18],
        [_search.leadingAnchor constraintEqualToAnchor:rail.leadingAnchor constant:12],
        [_search.trailingAnchor constraintEqualToAnchor:rail.trailingAnchor constant:-12],
        [list.topAnchor constraintEqualToAnchor:_search.bottomAnchor constant:12],
        [list.bottomAnchor constraintEqualToAnchor:quit.topAnchor constant:-12],
        [list.leadingAnchor constraintEqualToAnchor:rail.leadingAnchor],
        [list.trailingAnchor constraintEqualToAnchor:rail.trailingAnchor],
        [quit.centerXAnchor constraintEqualToAnchor:rail.centerXAnchor],
        [quit.bottomAnchor constraintEqualToAnchor:rail.bottomAnchor constant:-18],
        [_scroll.topAnchor constraintEqualToAnchor:root.topAnchor],
        [_scroll.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],
        [_scroll.leadingAnchor constraintEqualToAnchor:rail.trailingAnchor],
        [_scroll.trailingAnchor constraintEqualToAnchor:root.trailingAnchor]
    ]];
    self.contentMinSize = NSMakeSize(ceil(width) + 548, 392);
    [self center];
    [self setFrameAutosaveName:@"RelayTabSettings"];
    [_sidebar selectRowIndexes:[NSIndexSet indexSetWithIndex:Appearance] byExtendingSelection:NO];
    if (!_form) [self rebuild:NO];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(imported:)
                                              name:@"RTSettingsChanged" object:nil];
    return self;
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)table { return _pages.count; }
- (NSView *)tableView:(NSTableView *)table viewForTableColumn:(NSTableColumn *)column row:(NSInteger)i {
    NSArray *icons = @[@"paintpalette", @"command", @"hand.draw", @"keyboard", @"gearshape", @"hand.raised", @"info.circle"];
    NSTableCellView *cell = [NSTableCellView new];
    NSImageView *icon = [NSImageView imageViewWithImage:symbol(icons[i])];
    icon.contentTintColor = NSColor.controlAccentColor;
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField *title = [NSTextField labelWithString:_pages[i]];
    NSArray *identifiers = @[@"appearance", @"controls", @"gesture", @"actions", @"general", @"exceptions", @"about"];
    title.accessibilityIdentifier = [@"settings.page." stringByAppendingString:identifiers[i]];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [cell addSubview:icon];
    [cell addSubview:title];
    cell.textField = title;
    cell.imageView = icon;
    [NSLayoutConstraint activateConstraints:@[
        [icon.widthAnchor constraintEqualToConstant:19], [icon.heightAnchor constraintEqualToConstant:19],
        [icon.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:4],
        [icon.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        [title.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        [title.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:8],
        [title.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor]
    ]];
    return cell;
}

- (void)tableViewSelectionDidChange:(NSNotification *)notification {
    if (_scroll && _sidebar.selectedRow >= 0) [self choosePage:_sidebar];
}
- (void)choosePage:(id)sender {
    if (_sidebar.selectedRow < 0) return;
    if (!_words.count && !_search.stringValue.length && [_pageTitle isEqual:_pages[_sidebar.selectedRow]]) return;
    _search.stringValue = @"";
    [self rebuild:NO];
}
- (void)search:(id)sender { [self rebuild:NO]; }
- (void)imported:(NSNotification *)note {
    _profile = MIN(_profile, RTInt(@"shortcutCount") - 1);
    [self rebuild:YES];
}
- (BOOL)performKeyEquivalent:(NSEvent *)event {
    if ((event.modifierFlags & Modifiers) == NSEventModifierFlagCommand) {
        NSString *key = event.charactersIgnoringModifiers;
        if ([key isEqual:@"f"]) { [self makeFirstResponder:_search]; [_search selectText:nil]; return YES; }
        if ([key isEqual:@"w"]) { [self performClose:nil]; return YES; }
        NSInteger n = key.integerValue;
        if (n >= 1 && n <= (NSInteger)_pages.count) {
            [_sidebar selectRowIndexes:[NSIndexSet indexSetWithIndex:n - 1] byExtendingSelection:NO];
            [self choosePage:_sidebar];
            return YES;
        }
    }
    return [super performKeyEquivalent:event];
}
- (void)cancelOperation:(id)sender {
    if (_recorder) [self stopRecording];
    else if (_search.stringValue.length) [self choosePage:sender];
    else [self performClose:sender];
}
- (BOOL)makeFirstResponder:(NSResponder *)responder {
    if (_recorder && _recorder != responder) [self stopRecording];
    return [super makeFirstResponder:responder];
}
- (void)windowDidBecomeKey:(NSNotification *)note { [self updateLogin]; }
- (void)windowDidResignKey:(NSNotification *)note { [self stopRecording]; }
- (void)windowWillClose:(NSNotification *)note {
    [self stopRecording];
    // Keep the receiver alive through -close. Release the whole form while idle.
    dispatch_async(dispatch_get_main_queue(), ^{ if (!self.visible && settings == self) settings = nil; });
}

#pragma mark - Form layout and search

- (void)rebuild:(BOOL)keepPosition {
    [self stopRecording];
    NSClipView *clip = _scroll.contentView;
    NSPoint position = keepPosition ? clip.bounds.origin : NSZeroPoint;
    NSControl *focused = [self.firstResponder isKindOfClass:NSControl.class] ? (NSControl *)self.firstResponder : nil;
    _restoreFocus = keepPosition && [focused isDescendantOf:_form] ? focused : nil;
    NSMutableArray *words = [NSMutableArray array];
    for (NSString *word in [_search.stringValue componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet])
        if (word.length) [words addObject:word];
    _words = words;
    _form = [RTForm new];
    _form.edgeInsets = NSEdgeInsetsMake(24, 28, 28, 28);
    _form.spacing = 10;
    _card = nil;
    for (RTPage page = Appearance; page <= About; page++) {
        if (!_words.count && _sidebar.selectedRow != page) continue;
        _pageTitle = _pages[page];
        if (!_words.count) [_form append:label(_pageTitle, 22, NSFontWeightBold)];
        switch (page) {
            case Appearance: [self appearancePage]; break;
            case Controls: [self profile:_profile]; break;
            case Gesture: [self profile:Trackpad]; break;
            case Actions: [self actions]; break;
            case General: [self general]; break;
            case Exceptions: [self exceptions]; break;
            case About: [self about]; break;
        }
    }
    if (!_form.arrangedSubviews.count) [_form append:label(RTL(@"No results"), 15, NSFontWeightMedium)];
    _scroll.documentView = _form;
    [NSLayoutConstraint activateConstraints:@[
        [_form.topAnchor constraintEqualToAnchor:clip.topAnchor],
        [_form.leadingAnchor constraintEqualToAnchor:clip.leadingAnchor],
        [_form.widthAnchor constraintEqualToAnchor:clip.widthAnchor]
    ]];
    if (_restoreFocus.window == self) [self makeFirstResponder:_restoreFocus];
    _restoreFocus = nil;
    [self.contentView layoutSubtreeIfNeeded];
    [clip scrollToPoint:position];
    [_scroll reflectScrolledClipView:clip];
}

- (void)group:(NSString *)title {
    _card = nil;
    _groupTitle = RTL(title);
}

- (BOOL)matches:(NSString *)title options:(NSArray *)options {
    if (!_words.count) return YES;
    NSString *text = [NSString stringWithFormat:@"%@ %@ %@ %@", _pageTitle, _groupTitle, title,
                      [options componentsJoinedByString:@" "] ?: @""];
    for (NSString *word in _words)
        if (matchWord(word, text).location == NSNotFound) return NO;
    return YES;
}

- (NSAttributedString *)highlighted:(NSAttributedString *)text {
    NSMutableAttributedString *marked = nil;
    for (NSString *word in _words) {
        NSRange range = matchWord(word, text.string);
        if (range.location == NSNotFound) continue;
        if (!marked) marked = [text mutableCopy];
        [marked addAttribute:NSBackgroundColorAttributeName
                       value:[NSColor.systemYellowColor colorWithAlphaComponent:.45] range:range];
    }
    return marked ?: text;
}

- (void)row:(NSString *)title controls:(NSArray<NSView *> *)controls {
    if (!_card) {
        NSString *heading = _groupTitle;
        if (_words.count) heading = heading.length ? [NSString stringWithFormat:@"%@  /  %@", _pageTitle, heading] : _pageTitle;
        if (heading.length) {
            NSTextField *header = label(heading, 13, NSFontWeightSemibold);
            if (_words.count) header.attributedStringValue = [self highlighted:header.attributedStringValue];
            [_form append:header];
        }
        _card = [RTCard new];
        _card.edgeInsets = NSEdgeInsetsMake(4, 14, 4, 14);
        _card.spacing = 0;
        [_form append:_card];
        [_form setCustomSpacing:20 afterView:_card];
    } else {
        NSBox *rule = [NSBox new];
        rule.boxType = NSBoxSeparator;
        [_card append:rule];
        [rule.heightAnchor constraintEqualToConstant:1].active = YES;
    }
    NSStackView *row = [NSStackView new];
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.distribution = NSStackViewDistributionFill;
    row.alignment = NSLayoutAttributeCenterY;
    row.edgeInsets = NSEdgeInsetsMake(9, 0, 9, 0);
    row.spacing = 10;
    NSTextField *text = label(title, 13, NSFontWeightRegular);
    if (_words.count && title.length) text.attributedStringValue = [self highlighted:text.attributedStringValue];
    [row addArrangedSubview:text];
    for (NSView *view in controls) {
        if (title.length && !view.accessibilityLabel.length) view.accessibilityLabel = title;
        if ([view isKindOfClass:NSControl.class]) {
            NSControl *control = (NSControl *)view;
            if (control.action && !control.accessibilityIdentifier.length)
                control.accessibilityIdentifier = control.identifier ?:
                    [NSStringFromSelector(control.action) stringByReplacingOccurrencesOfString:@":" withString:@""];
            if (_words.count && [control isKindOfClass:NSButton.class] && ![control isKindOfClass:NSPopUpButton.class]) {
                NSButton *button = (NSButton *)control;
                if (button.title.length) button.attributedTitle = [self highlighted:button.attributedTitle];
            }
        }
        [view setContentHuggingPriority:800 forOrientation:NSLayoutConstraintOrientationHorizontal];
        [row addArrangedSubview:view];
        if ([view isKindOfClass:NSPopUpButton.class])
            [view.widthAnchor constraintLessThanOrEqualToAnchor:row.widthAnchor multiplier:.68].active = YES;
        if (_restoreFocus && [view.identifier isEqual:_restoreFocus.identifier] &&
            [view isKindOfClass:NSControl.class] && [(NSControl *)view action] == _restoreFocus.action)
            _restoreFocus = (NSControl *)view;
    }
    [_card append:row];
}

- (NSButton *)icon:(NSString *)name label:(NSString *)title action:(SEL)action {
    NSButton *button = [NSButton buttonWithImage:symbol(name) target:self action:action];
    button.bordered = NO;
    button.toolTip = button.accessibilityLabel = RTL(title);
    return button;
}
- (void)button:(NSString *)text action:(SEL)action {
    if (![self matches:text options:nil]) return;
    [self row:@"" controls:@[[NSButton buttonWithTitle:text target:self action:action]]];
}
- (void)toggle:(NSString *)key title:(NSString *)title {
    NSString *text = RTL(title);
    if (![self matches:text options:nil]) return;
    NSSwitch *toggle = [NSSwitch new];
    toggle.identifier = key;
    toggle.target = self;
    toggle.action = @selector(toggled:);
    toggle.state = RTInt(key);
    if ([key isEqual:@"startAtLogin"]) { _login = toggle; [self updateLogin]; }
    [self row:text controls:@[toggle]];
}
- (void)updateLogin {
    if (_login) _login.state = SMAppService.mainAppService.status == SMAppServiceStatusEnabled;
}
- (void)toggled:(NSSwitch *)sender {
    NSString *key = sender.identifier;
    if (sender == _login) { rt_login(); [self updateLogin]; return; }
    BOOL navigation = [key isEqual:@"arrowKeysEnabled"] || [key isEqual:@"vimKeysEnabled"];
    if (navigation && sender.state && !rt_check_binding(key, @1, self)) { sender.state = NSControlStateValueOff; return; }
    save(key, @(sender.state));
    if (navigation || [key isEqual:@"previewFocusedWindow"]) [self rebuild:YES];
}

- (void)choice:(NSString *)key title:(NSString *)title options:(NSArray *)options {
    [self choice:key title:title options:options profile:Global];
}
- (void)choice:(NSString *)key title:(NSString *)title options:(NSArray *)options profile:(NSInteger)profile {
    NSString *text = RTL(title);
    NSArray *titles = [key isEqual:@"language"] ? options : localized(options);
    if (![self matches:text options:titles]) return;
    NSInteger selected = RTInt(key);
    if (profile != Global) {
        NSString *sync = [NSString stringWithFormat:@"%@ · %@", RTL(@"Sync with global value"), titles[selected]];
        titles = [@[sync] arrayByAddingObjectsFromArray:titles];
        NSString *override = RTKey([key stringByAppendingString:@"Override"], profile);
        selected = [NSUserDefaults.standardUserDefaults objectForKey:override] ? RTEffective(key, profile) + 1 : 0;
        key = override;
    }
    NSPopUpButton *popup = menu(titles, selected);
    popup.identifier = key;
    if (_words.count) {
        for (NSMenuItem *item in popup.itemArray) {
            NSAttributedString *name = [[NSAttributedString alloc] initWithString:item.title];
            NSAttributedString *highlight = [self highlighted:name];
            if (highlight != name) item.attributedTitle = highlight;
        }
    }
    popup.target = self;
    popup.action = @selector(changedChoice:);
    popup.cell.lineBreakMode = NSLineBreakByTruncatingTail;
    popup.toolTip = popup.titleOfSelectedItem;
    if ([key isEqual:@"menubarIcon"]) {
        NSArray *names = @[@"rectangle.on.rectangle", @"rectangle.on.rectangle.fill", @"rectangle.on.rectangle.fill",
                           @"macwindow.on.rectangle", @"square.stack.fill", @"square.stack.fill"];
        for (NSInteger i = 0; i < 6; i++) {
            NSImage *image = symbol(names[i]);
            if (i % 3 == 2) image = [image imageWithSymbolConfiguration:
                [NSImageSymbolConfiguration configurationWithPaletteColors:@[NSColor.systemBlueColor, NSColor.systemTealColor]]];
            [popup itemAtIndex:i].image = image;
        }
    }
    [self row:text controls:@[popup]];
}
- (void)changedChoice:(NSPopUpButton *)sender {
    BOOL override = [sender.identifier containsString:@"Override"];
    NSInteger value = sender.indexOfSelectedItem - override;
    save(sender.identifier, value < 0 ? nil : @(value));
    sender.toolTip = sender.titleOfSelectedItem;
    if (override || [self.appearanceKeys containsObject:sender.identifier]) [self rebuild:YES];
}

#pragma mark - Appearance

- (NSArray *)appearanceKeys {
    return @[@"appearanceStyle", @"appearanceSize", @"appearanceTheme", @"shortcutStyle", @"previewFocusedWindow"];
}
- (void)style:(NSInteger)i {
    [self choice:@"appearanceStyle" title:@"Styles" options:@[@"Thumbnails", @"App Icons", @"Titles"] profile:i];
    [self choice:@"appearanceSize" title:@"Size" options:@[@"Small", @"Medium", @"Large", @"Auto"] profile:i];
    [self choice:@"appearanceTheme" title:@"Theme" options:@[@"Light", @"Dark", @"System"] profile:i];
    [self choice:@"shortcutStyle" title:@"After keys are released" options:@[@"Focus", @"Hold", @"Search"] profile:i];
    if (i == Global) {
        [self toggle:@"previewFocusedWindow" title:@"Preview selected window"];
        NSMutableArray *overrides = [NSMutableArray array];
        NSArray *keys = self.appearanceKeys;
        NSInteger count = RTInt(@"shortcutCount");
        for (NSInteger p = 0; p <= Trackpad; p++) {
            if (p >= count && p != Trackpad) continue;
            for (NSString *key in keys) {
                if (RTEffective(key, p) == RTInt(key)) continue;
                [overrides addObject:p == Trackpad ? RTL(@"Gesture") : @(p + 1).stringValue];
                break;
            }
        }
        NSString *notice = RTL(@"Overridden in Shortcut:");
        if (overrides.count && [self matches:notice options:overrides])
            [self row:[notice stringByAppendingFormat:@" %@", [overrides componentsJoinedByString:@", "]] controls:@[]];
    } else {
        [self choice:@"previewFocusedWindow" title:@"Preview selected window" options:@[@"Off", @"On"] profile:i];
        NSString *sync = RTL(@"Sync with global value");
        if (![self matches:sync options:nil]) return;
        NSButton *reset = [NSButton buttonWithTitle:sync target:self action:@selector(sync:)];
        reset.tag = i;
        reset.accessibilityIdentifier = RTKey(@"syncAppearance", i);
        reset.enabled = NO;
        for (NSString *key in self.appearanceKeys)
            if ([NSUserDefaults.standardUserDefaults objectForKey:RTKey([key stringByAppendingString:@"Override"], i)]) reset.enabled = YES;
        [self row:@"" controls:@[reset]];
    }
}
- (void)sync:(NSButton *)sender {
    for (NSString *key in self.appearanceKeys)
        [NSUserDefaults.standardUserDefaults removeObjectForKey:RTKey([key stringByAppendingString:@"Override"], sender.tag)];
    rt_preferences_changed();
    [self rebuild:YES];
}
- (void)appearancePage {
    [self group:@""];
    [self style:Global];
    [self group:@"Titles"];
    [self choice:@"showTitles" title:@"Show titles" options:@[@"Window Title", @"Application Name", @"Application Name - Window Title"]];
    [self choice:@"titleTruncation" title:@"Title truncation" options:@[@"Start", @"Middle", @"End"]];
    [self toggle:@"hideStatusIcons" title:@"Hide status icons"];
    [self toggle:@"hideSpaceNumberLabels" title:@"Hide Space number labels"];
    [self toggle:@"hideColoredCircles" title:@"Hide colored circles on mouse hover"];
    [self toggle:@"showSearchHint" title:@"Show search hint"];
    [self group:@"Multiple screens"];
    [self choice:@"showOnScreen" title:@"Show on" options:@[@"Active screen", @"Screen including mouse", @"Screen including menu bar"]];
    [self group:@"Animations"];
    NSString *delay = RTL(@"Apparition delay of Switcher");
    if ([self matches:delay options:nil]) {
        NSInteger ms = RTInt(@"windowDisplayDelay");
        NSSlider *slider = [NSSlider sliderWithValue:ms minValue:0 maxValue:900 target:self action:@selector(delay:)];
        slider.identifier = @"windowDisplayDelay";
        slider.numberOfTickMarks = 19;
        slider.allowsTickMarkValuesOnly = YES;
        slider.continuous = NO;
        [slider.widthAnchor constraintEqualToConstant:180].active = YES;
        NSTextField *value = [NSTextField labelWithString:[NSString stringWithFormat:@"%ld ms", ms]];
        value.alignment = NSTextAlignmentRight;
        [value.widthAnchor constraintEqualToConstant:54].active = YES;
        _delayText = value;
        [self row:delay controls:@[slider, value]];
    }
    [self toggle:@"fadeOutAnimation" title:@"Fade out animation of Switcher"];
    [self toggle:@"previewFadeInAnimation" title:@"Fade in animation of Preview"];
}
- (void)delay:(NSSlider *)slider {
    _delayText.stringValue = [NSString stringWithFormat:@"%ld ms", slider.integerValue];
    save(@"windowDisplayDelay", @(slider.integerValue));
}

#pragma mark - Shortcut and gesture profiles

- (void)profile:(NSInteger)i {
    BOOL gesture = i == Trackpad;
    [self group:@"Trigger"];
    if (gesture) {
        [self choice:@"nextWindowGesture" title:@"Gesture" options:@[@"Disabled", @"3-finger Horizontal Swipe",
            @"3-finger Vertical Swipe", @"4-finger Horizontal Swipe", @"4-finger Vertical Swipe"]];
        NSString *warning = RTL(@"You may need to disable some conflicting system gestures");
        NSString *open = RTL(@"Open Trackpad Settings…");
        if ([self matches:warning options:@[open]])
            [self row:warning controls:@[[NSButton buttonWithTitle:open target:self action:@selector(trackpad:)]]];
    } else {
        NSMutableArray *names = [NSMutableArray array];
        NSInteger count = RTInt(@"shortcutCount");
        for (NSInteger p = 0; p < count; p++) {
            NSString *hold = rt_shortcut_label(RTKey(@"holdShortcut", p));
            NSString *press = rt_shortcut_label(RTKey(@"nextWindowShortcut", p));
            [names addObject:[NSString stringWithFormat:@"%@    %@  %@", shortcutName(p), hold, press]];
        }
        if ([self matches:RTL(@"Shortcut") options:names]) {
            NSPopUpButton *picker = menu(names, i);
            picker.identifier = @"shortcutProfile";
            picker.target = self;
            picker.action = @selector(changeProfile:);
            NSButton *add = [self icon:@"plus.circle" label:@"Add shortcut" action:@selector(addProfile:)];
            NSButton *remove = [self icon:@"minus.circle" label:@"Remove shortcut" action:@selector(removeProfile:)];
            add.enabled = count < 9;
            remove.enabled = count > 1;
            [self row:RTL(@"Shortcut") controls:@[picker, add, remove]];
        }
        [self shortcut:RTKey(@"holdShortcut", i) title:@"Hold"];
        [self shortcut:RTKey(@"nextWindowShortcut", i) title:@"Select next window"];
    }
    NSString *name = gesture ? RTL(@"Gesture") : shortcutName(i);
    [self group:[NSString stringWithFormat:@"%@ · %@", name, RTL(@"Filtering")]];
    [self choice:RTKey(@"appsToShow", i) title:@"Show windows from applications"
            options:@[@"All apps", @"Active app", @"Non-active apps", @"Windows under the cursor", @"App under the cursor"]];
    [self choice:RTKey(@"spacesToShow", i) title:@"Show windows from Spaces" options:@[@"All Spaces", @"Visible Spaces", @"Non-visible Spaces"]];
    [self choice:RTKey(@"screensToShow", i) title:@"Show windows from screens" options:@[@"All screens", @"Screen showing AltTab"]];
    NSArray *show = @[@"Show", @"Hide", @"Show at the end"];
    [self choice:RTKey(@"showMinimizedWindows", i) title:@"Show minimized windows" options:show];
    [self choice:RTKey(@"showHiddenWindows", i) title:@"Show hidden windows" options:show];
    [self choice:RTKey(@"showFullscreenWindows", i) title:@"Show fullscreen windows" options:show];
    [self choice:RTKey(@"showWindowlessApps", i) title:@"Show apps with no open window" options:show];
    [self group:[NSString stringWithFormat:@"%@ · %@", name, RTL(@"Ordering & Grouping")]];
    [self choice:RTKey(@"windowOrder", i) title:@"Order windows by"
            options:@[@"Recently Focused First", @"Recently Created First", @"Alphabetical Order", @"Space Order"]];
    [self choice:RTKey(@"showAppsOrWindows", i) title:@"Group apps" options:@[@"Show one window per app", @"Show all windows"]];
    [self choice:RTKey(@"showTabsAsWindows", i) title:@"Group tabs" options:@[@"Show single window for all tabs", @"Show separate window for each tab"]];
    [self group:[NSString stringWithFormat:@"%@ · %@", name, RTL(@"Appearance")]];
    [self style:i];
}
- (void)trackpad:(id)sender {
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.Trackpad-Settings.extension"]];
}
- (void)changeProfile:(NSPopUpButton *)picker {
    _profile = picker.indexOfSelectedItem;
    [self choosePageForProfile];
}
- (void)choosePageForProfile {
    if (_sidebar.selectedRow == Controls) {
        _search.stringValue = @"";
        [self rebuild:NO];
    } else {
        [_sidebar selectRowIndexes:[NSIndexSet indexSetWithIndex:Controls] byExtendingSelection:NO];
    }
}
- (NSArray *)profileKeys {
    NSMutableArray *keys = [@[@"holdShortcut", @"nextWindowShortcut", @"appsToShow", @"spacesToShow", @"screensToShow",
        @"showMinimizedWindows", @"showHiddenWindows", @"showFullscreenWindows", @"showWindowlessApps", @"windowOrder",
        @"showAppsOrWindows", @"showTabsAsWindows"] mutableCopy];
    for (NSString *key in self.appearanceKeys) [keys addObject:[key stringByAppendingString:@"Override"]];
    return keys;
}
- (void)addProfile:(id)sender {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    _profile = RTInt(@"shortcutCount");
    for (NSString *key in self.profileKeys) [defaults removeObjectForKey:RTKey(key, _profile)];
    [defaults setObject:@(NSEventModifierFlagOption) forKey:RTKey(@"holdShortcut", _profile)];
    [defaults setObject:binding(UINT16_MAX, 0) forKey:RTKey(@"nextWindowShortcut", _profile)];
    [defaults setObject:@0 forKey:RTKey(@"appsToShow", _profile)];
    save(@"shortcutCount", @(_profile + 1));
    [self choosePageForProfile];
}
- (void)removeProfile:(id)sender {
    [self confirm:[NSString stringWithFormat:@"%@ — %@", RTL(@"Remove shortcut"), shortcutName(_profile)] perform:^{
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        NSInteger last = RTInt(@"shortcutCount") - 1;
        // Copy resolved index-specific defaults, but preserve absent overrides as absent.
        for (NSString *key in self.profileKeys) {
            for (NSInteger p = self->_profile; p < last; p++)
                [defaults setObject:[defaults objectForKey:RTKey(key, p + 1)] forKey:RTKey(key, p)];
            [defaults removeObjectForKey:RTKey(key, last)];
        }
        self->_profile = MIN(self->_profile, last - 1);
        save(@"shortcutCount", @(last));
        [self choosePageForProfile];
    }];
}
- (void)actions {
    [self group:@""];
    [self shortcut:@"focusWindowShortcut" title:@"Focus selected window"];
    [self shortcut:@"previousWindowShortcut" title:@"Select previous window"];
    [self shortcut:@"cancelShortcut" title:@"Cancel"];
    [self shortcut:@"searchShortcut" title:@"Search"];
    [self shortcut:@"closeWindowShortcut" title:@"Close window"];
    [self shortcut:@"minDeminWindowShortcut" title:@"Minimize/Deminimize window"];
    [self shortcut:@"toggleFullscreenWindowShortcut" title:@"Fullscreen/Defullscreen window"];
    [self shortcut:@"quitAppShortcut" title:@"Quit app"];
    [self shortcut:@"hideShowAppShortcut" title:@"Hide/Show app"];
    [self group:@"Additional controls"];
    [self toggle:@"arrowKeysEnabled" title:@"Select windows using arrow keys"];
    [self toggle:@"vimKeysEnabled" title:@"Select windows using vim keys"];
    [self toggle:@"mouseHoverEnabled" title:@"Select windows on mouse hover"];
    [self choice:@"cursorFollowFocus" title:@"Cursor follows focus" options:@[@"Never", @"Always", @"Only on different screen"]];
    [self toggle:@"trackpadHapticFeedbackEnabled" title:@"Trackpad haptic feedback"];
}

#pragma mark - Scoped shortcut recording

- (void)shortcut:(NSString *)key title:(NSString *)title {
    NSString *text = RTL(title), *value = rt_shortcut_label(key);
    if (![self matches:text options:@[value]]) return;
    NSButton *record = [NSButton buttonWithTitle:value target:self action:@selector(record:)];
    [record.widthAnchor constraintGreaterThanOrEqualToConstant:120].active = YES;
    record.identifier = key;
    record.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", text, record.title];
    if ([key hasPrefix:@"holdShortcut"]) {
        record.toolTip = RTL(@"Press and release the modifier keys.");
        [self row:text controls:@[record]];
    } else {
        NSButton *clear = [self icon:@"xmark.circle" label:@"Disable shortcut" action:@selector(clearShortcut:)];
        clear.identifier = key;
        clear.accessibilityIdentifier = [@"disable." stringByAppendingString:key];
        [self row:text controls:@[record, clear]];
    }
}
- (BOOL)recording { return _recorder != nil; }
- (void)clearShortcut:(NSButton *)button { [self bind:button.identifier to:binding(UINT16_MAX, 0)]; }
- (void)bind:(NSString *)key to:(id)candidate {
    [self stopRecording];
    if (!rt_check_binding(key, candidate, self)) return;
    save(key, candidate);
    [self rebuild:YES];
}
- (void)stopRecording {
    if (!_recorder) return;
    if (_monitor) [NSEvent removeMonitor:_monitor];
    _monitor = nil;
    if (_hotKeyToken) PopSymbolicHotKeyMode(_hotKeyToken);
    _hotKeyToken = NULL;
    _held = 0;
    _recorder.title = rt_shortcut_label(_recorder.identifier);
    _recorder = nil;
}
- (void)record:(NSButton *)sender {
    if (_recorder) { [self stopRecording]; return; }
    [self makeFirstResponder:sender];
    _recorder = sender;
    sender.title = [sender.identifier hasPrefix:@"holdShortcut"] ? RTL(@"Hold modifiers…") : RTL(@"Press keys…");
    __weak RTSettingsWindow *window = self;
    _monitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown | NSEventMaskFlagsChanged |
        NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskOtherMouseDown handler:^NSEvent *(NSEvent *event) {
        return [window recordEvent:event] ? nil : event;
    }];
    if (!_monitor) { [self stopRecording]; return; }
    _hotKeyToken = PushSymbolicHotKeyMode(kHIHotKeyModeAllDisabled);
}
- (BOOL)recordEvent:(NSEvent *)event {
    if (event.type != NSEventTypeKeyDown && event.type != NSEventTypeFlagsChanged) {
        BOOL sameButton = event.window == self && event.type == NSEventTypeLeftMouseDown &&
            NSPointInRect([_recorder convertPoint:event.locationInWindow fromView:nil], _recorder.bounds);
        if (!sameButton) [self stopRecording];
        return NO;
    }
    if (!self.keyWindow || (event.window && event.window != self)) { [self stopRecording]; return NO; }
    NSString *key = _recorder.identifier;
    BOOL hold = [key hasPrefix:@"holdShortcut"];
    NSEventModifierFlags flags = event.modifierFlags & Modifiers;
    if (event.type == NSEventTypeFlagsChanged) {
        if (hold || [key isEqual:@"previousWindowShortcut"]) {
            if (!flags && _held) [self bind:key to:hold ? @(_held) : binding(UINT16_MAX, _held)];
            else if ((flags & _held) == _held) _held = flags;
        }
        return YES;
    }
    if (event.isARepeat) return YES;
    if (event.keyCode == kVK_Escape && !flags && ![key isEqual:@"cancelShortcut"]) {
        [self stopRecording];
    } else if (hold) {
        NSBeep();
        [self stopRecording];
    } else {
        if ([key hasPrefix:@"nextWindowShortcut"]) flags &= ~RTOption(@"holdShortcut", _profile);
        [self bind:key to:binding(event.keyCode, flags)];
    }
    return YES;
}

#pragma mark - General and support

- (void)general {
    [self group:@""];
    [self toggle:@"startAtLogin" title:@"Start at login"];
    [self toggle:@"menubarIconShown" title:@"Show menubar icon"];
    [self choice:@"menubarIcon" title:@"Menubar icon" options:@[@"Outlined", @"Filled", @"Colored", @"Classic outlined", @"Classic filled", @"Classic colored"]];
    [self choice:@"language" title:@"Language" options:rt_languages()];
    NSString *note = RTL(@"The application needs to restart to apply the language change.");
    if ([self matches:note options:nil]) [self row:note controls:@[]];
    [self group:@"Screen Recording"];
    [self toggle:@"captureWindowsInBackground" title:@"Capture windows in the background"];
    NSString *capture = RTL(@"When disabled, avoids the macOS purple screen-recording indicator, and avoids flickers when playing DRM video. Thumbnails will be less up-to-date.");
    if ([self matches:capture options:nil]) [self row:capture controls:@[]];
    [self button:RTL(@"Check permissions…") action:@selector(permissions:)];
    [self group:@"Updates policy"];
    [self choice:@"updatePolicy" title:@"Updates policy" options:@[@"Check manually", @"Check periodically", @"Install automatically"]];
    NSString *updates = RTL(@"RelayTab checks for updates and installs them only from the release folder you select.");
    if ([self matches:updates options:nil]) [self row:updates controls:@[]];
    [self button:RTL(@"Check for updates now…") action:@selector(checkUpdates:)];
    [self group:@"Crash reports policy"];
    [self choice:@"crashPolicy" title:@"Crash reports policy" options:@[@"Keep reports local", @"Ask before copying reports", @"Copy reports automatically"]];
    NSString *reports = RTL(@"Crash data stays on this Mac unless you choose a report folder. RelayTab copies reports only to that folder and never sends them to a reporting service.");
    if ([self matches:reports options:nil]) [self row:reports controls:@[]];
    [self group:@"Settings…"];
    [self button:RTL(@"Import settings…") action:@selector(importSettings:)];
    [self button:[NSString stringWithFormat:RTL(@"Import %@ settings…"), @"AltTab"] action:@selector(importPrevious:)];
    [self button:RTL(@"Export settings…") action:@selector(exportSettings:)];
    [self button:RTL(@"Reset settings…") action:@selector(reset:)];
}
- (void)about {
    [self group:@""];
    NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    if ([self matches:RTL(@"Version") options:nil])
        [self row:RTL(@"Version") controls:@[[NSTextField labelWithString:version ?: @""]]];
    [self button:RTL(@"Check for updates now…") action:@selector(checkUpdates:)];
    [self button:RTL(@"Debug Logs") action:@selector(diagnostics:)];
    [self button:RTL(@"Send feedback") action:@selector(feedback:)];
}
- (void)permissions:(id)sender { rt_permissions(); }
- (void)checkUpdates:(id)sender { rt_check_updates(); }
- (void)diagnostics:(id)sender { rt_diagnostics(); }
- (void)feedback:(id)sender { rt_feedback(); }
- (void)importSettings:(id)sender { rt_import_settings(self); }
- (void)exportSettings:(id)sender { rt_export_settings(self); }
- (void)importPrevious:(NSButton *)sender { [self confirm:sender.title perform:^{ rt_import_alt(); }]; }
- (void)reset:(id)sender { [self confirm:RTL(@"Reset settings") perform:^{ rt_reset_settings(); }]; }
- (void)confirm:(NSString *)action perform:(void (^)(void))perform {
    NSAlert *alert = [NSAlert new];
    alert.alertStyle = NSAlertStyleWarning;
    alert.messageText = action;
    alert.informativeText = RTL(@"You can’t undo this action.");
    [alert addButtonWithTitle:RTL(@"Cancel")].keyEquivalent = @"\e";
    NSButton *proceed = [alert addButtonWithTitle:action];
    proceed.hasDestructiveAction = YES;
    [alert beginSheetModalForWindow:self completionHandler:^(NSModalResponse response) {
        if (response == NSAlertSecondButtonReturn) perform();
    }];
}

#pragma mark - Exceptions

static NSArray *hideOptions(void) {
    return localized(@[@"Don't hide", @"Always", @"When no open window", @"Window title contains", @"Window title does not contain"]);
}
static NSArray *ignoreOptions(void) { return localized(@[@"Never", @"Always", @"When fullscreen"]); }
static NSInteger hideMode(NSDictionary *entry) {
    NSInteger hide = [entry[@"hide"] integerValue];
    return !hide && [entry[@"windowTitleDoesNotContain"] boolValue] ? 4 : hide;
}
static NSArray *patterns(NSDictionary *entry) {
    id values = entry[@"windowTitleContains"];
    return [values isKindOfClass:NSString.class] ? @[values] : values ?: @[];
}
- (NSArray *)rules { return [NSUserDefaults.standardUserDefaults arrayForKey:@"Exclusions"] ?: @[]; }
- (void)exceptions {
    [self group:@""];
    [self button:RTL(@"Add a running app") action:@selector(running:)];
    [self button:RTL(@"Add an app from disk") action:@selector(disk:)];
    [self button:RTL(@"Add a pattern") action:@selector(manual:)];
    [self group:@"Bundle ID"];
    NSArray *rules = self.rules, *hide = hideOptions(), *ignore = ignoreOptions();
    for (NSInteger i = 0; i < (NSInteger)rules.count; i++) {
        NSDictionary *entry = rules[i];
        NSInteger mode = hideMode(entry);
        NSString *summary = [NSString stringWithFormat:@"%@\n%@: %@%@   ·   %@: %@", entry[@"bundleIdentifier"],
            RTL(@"Hide windows"), hide[mode], mode >= 3 ? [@": " stringByAppendingString:[patterns(entry) componentsJoinedByString:@", "]] : @"",
            RTL(@"Ignore shortcuts"), ignore[[entry[@"ignore"] integerValue]]];
        if (![self matches:summary options:nil]) continue;
        NSButton *edit = [self icon:@"pencil" label:@"Edit" action:@selector(edit:)];
        NSButton *remove = [self icon:@"minus.circle" label:@"Remove" action:@selector(remove:)];
        edit.tag = remove.tag = i;
        edit.accessibilityIdentifier = [NSString stringWithFormat:@"editException.%ld", i];
        remove.accessibilityIdentifier = [NSString stringWithFormat:@"removeException.%ld", i];
        [self row:summary controls:@[edit, remove]];
    }
}
- (void)remove:(NSButton *)sender {
    NSInteger index = sender.tag;
    NSMutableArray *rules = [self.rules mutableCopy];
    [self confirm:[NSString stringWithFormat:@"%@ — %@", RTL(@"Remove"), rules[index][@"bundleIdentifier"]] perform:^{
        [rules removeObjectAtIndex:index];
        save(@"Exclusions", rules);
        [self rebuild:YES];
    }];
}
- (void)manual:(id)sender { [self editRule:-1 bundle:@""]; }
- (void)edit:(NSButton *)sender { [self editRule:sender.tag bundle:self.rules[sender.tag][@"bundleIdentifier"]]; }
- (void)disk:(id)sender {
    NSOpenPanel *panel = NSOpenPanel.openPanel;
    panel.directoryURL = [NSURL fileURLWithPath:@"/Applications" isDirectory:YES];
    panel.allowedContentTypes = @[UTTypeApplicationBundle];
    [panel beginSheetModalForWindow:self completionHandler:^(NSModalResponse result) {
        if (result != NSModalResponseOK) return;
        NSString *bundle = [NSBundle bundleWithURL:panel.URL].bundleIdentifier;
        if (bundle.length) [self editRule:-1 bundle:bundle];
        else NSBeep();
    }];
}
- (void)running:(NSButton *)sender {
    NSMenu *apps = [NSMenu new];
    NSMutableSet *seen = [NSMutableSet set];
    NSArray *running = [NSWorkspace.sharedWorkspace.runningApplications sortedArrayUsingDescriptors:
        @[[NSSortDescriptor sortDescriptorWithKey:@"localizedName" ascending:YES selector:@selector(localizedStandardCompare:)]]];
    for (NSRunningApplication *app in running) {
        NSString *bundle = app.bundleIdentifier;
        if (!bundle.length || app.activationPolicy != NSApplicationActivationPolicyRegular || [seen containsObject:bundle]) continue;
        [seen addObject:bundle];
        NSMenuItem *item = [apps addItemWithTitle:app.localizedName ?: bundle action:@selector(selectedApp:) keyEquivalent:@""];
        item.target = self;
        item.representedObject = bundle;
        item.toolTip = bundle;
        NSImage *icon = [app.icon copy];
        icon.size = NSMakeSize(16, 16);
        item.image = icon;
    }
    [apps popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, NSMaxY(sender.bounds)) inView:sender];
}
- (void)selectedApp:(NSMenuItem *)item { [self editRule:-1 bundle:item.representedObject]; }
- (void)controlTextDidChange:(NSNotification *)note {
    _ruleSave.enabled = [[note.object stringValue] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length > 0;
}
- (void)editRule:(NSInteger)index bundle:(NSString *)bundle {
    NSMutableArray *rules = [self.rules mutableCopy];
    if (index < 0 && bundle.length) {
        NSUInteger existing = [rules indexOfObjectPassingTest:^BOOL(NSDictionary *entry, NSUInteger idx, BOOL *stop) {
            return [entry[@"bundleIdentifier"] isEqual:bundle];
        }];
        if (existing != NSNotFound) index = existing;
    }
    NSDictionary *entry = index < 0 ? @{@"hide":@1, @"ignore":@0} : rules[index];
    NSAlert *alert = [NSAlert new];
    alert.messageText = RTL(@"Exceptions");
    alert.informativeText = RTL(@"The bundle ID matches a prefix. Enter one window title pattern per line.");
    _ruleSave = [alert addButtonWithTitle:RTL(@"OK")];
    _ruleSave.accessibilityIdentifier = @"saveException";
    _ruleSave.enabled = bundle.length > 0;
    [alert addButtonWithTitle:RTL(@"Cancel")].keyEquivalent = @"\e";
    NSTextField *identifier = [NSTextField textFieldWithString:bundle];
    identifier.placeholderString = RTL(@"e.g. com.example.app");
    identifier.usesSingleLineMode = YES;
    identifier.delegate = self;
    identifier.accessibilityLabel = RTL(@"Bundle ID");
    identifier.accessibilityIdentifier = @"bundleIdentifier";
    NSPopUpButton *hide = menu(hideOptions(), hideMode(entry));
    hide.accessibilityLabel = RTL(@"Hide windows");
    hide.accessibilityIdentifier = @"hide";
    NSPopUpButton *ignore = menu(ignoreOptions(), [entry[@"ignore"] integerValue]);
    ignore.accessibilityLabel = RTL(@"Ignore shortcuts");
    ignore.accessibilityIdentifier = @"ignore";
    NSScrollView *editor = NSTextView.scrollableTextView;
    editor.borderType = NSBezelBorder;
    editor.hasVerticalScroller = YES;
    NSTextView *titles = editor.documentView;
    titles.richText = NO;
    titles.automaticQuoteSubstitutionEnabled = NO;
    titles.automaticDashSubstitutionEnabled = NO;
    titles.automaticSpellingCorrectionEnabled = NO;
    titles.font = [NSFont systemFontOfSize:13];
    titles.accessibilityLabel = RTL(@"Window Title");
    titles.accessibilityIdentifier = @"windowTitleContains";
    titles.string = [patterns(entry) componentsJoinedByString:@"\n"];
    [editor.heightAnchor constraintEqualToConstant:92].active = YES;
    [editor.widthAnchor constraintGreaterThanOrEqualToConstant:275].active = YES;
    NSGridView *grid = [NSGridView gridViewWithViews:@[
        @[[NSTextField labelWithString:identifier.accessibilityLabel], identifier],
        @[[NSTextField labelWithString:hide.accessibilityLabel], hide],
        @[[NSTextField labelWithString:titles.accessibilityLabel], editor],
        @[[NSTextField labelWithString:ignore.accessibilityLabel], ignore]
    ]];
    grid.rowSpacing = 10;
    grid.yPlacement = NSGridCellPlacementCenter;
    [grid columnAtIndex:1].xPlacement = NSGridCellPlacementFill;
    [grid setFrameSize:grid.fittingSize];
    alert.accessoryView = grid;
    alert.window.initialFirstResponder = identifier;
    [alert beginSheetModalForWindow:self completionHandler:^(NSModalResponse response) {
        if (response != NSAlertFirstButtonReturn) return;
        NSCharacterSet *space = NSCharacterSet.whitespaceAndNewlineCharacterSet;
        NSString *prefix = [identifier.stringValue stringByTrimmingCharactersInSet:space];
        NSMutableDictionary *rule = [@{@"bundleIdentifier":prefix, @"hide":@(hide.indexOfSelectedItem),
                                       @"ignore":@(ignore.indexOfSelectedItem)} mutableCopy];
        NSMutableArray *values = [NSMutableArray array];
        [titles.string enumerateLinesUsingBlock:^(NSString *line, BOOL *stop) {
            NSString *pattern = [line stringByTrimmingCharactersInSet:space];
            if (pattern.length) [values addObject:pattern];
        }];
        if (values.count) rule[@"windowTitleContains"] = values;
        if (index < 0) [rules addObject:rule]; else rules[index] = rule;
        save(@"Exclusions", rules);
        [self rebuild:YES];
    }];
}
@end
