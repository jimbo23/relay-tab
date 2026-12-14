// SPDX-License-Identifier: GPL-3.0-only
// Preference names, enum order and exception defaults adapted from AltTab
// 11.11.0, src/preferences/{Preferences,MacroPreferences}.swift, 2026-12-14.
#import "Preferences.h"
#import "Relay.h"
#import <Carbon/Carbon.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#define Prefs NSUserDefaults.standardUserDefaults
static NSString *const AltDomain = @"com.lwouis.alt-tab-macos";
static const NSUInteger Modifiers = NSEventModifierFlagCommand | NSEventModifierFlagOption |
                                    NSEventModifierFlagControl | NSEventModifierFlagShift;
static NSDictionary *defaults, *limits, *overrides;
static NSArray<NSString *> *actions;
static NSString *domain(void) { return NSBundle.mainBundle.bundleIdentifier; }
static NSDictionary *binding(NSUInteger key, NSUInteger flags) {
    return @{@"key":@(key), @"flags":@(flags & Modifiers)};
}

// Decode only the two numeric fields. Never construct classes specified by
// an imported settings file or depend on ShortcutRecorder being installed.
@interface RTImportedKey : NSObject<NSSecureCoding>
@property NSInteger code, flags;
@end
@implementation RTImportedKey
+ (BOOL)supportsSecureCoding { return YES; }
- (instancetype)initWithCoder:(NSCoder *)decoder {
    if ((self = [super init])) {
        NSNumber *key = [decoder decodeObjectOfClass:NSNumber.class forKey:@"keyCode"];
        NSNumber *flags = [decoder decodeObjectOfClass:NSNumber.class forKey:@"modifierFlags"];
        if (!key || !flags) return nil;
        _code = key.unsignedShortValue;
        _flags = flags.integerValue;
    }
    return self;
}
- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:@(_code) forKey:@"keyCode"];
    [coder encodeObject:@(_flags) forKey:@"modifierFlags"];
}
@end

static NSString *keyName(UInt16 key) {
    switch (key) {
        case UINT16_MAX: return @"";
        case 36: return @"↩"; case 48: return @"⇥"; case 49: return @"Space";
        case 51: return @"⌫"; case 53: return @"⎋"; case 76: return @"⌤";
        case 115: return @"↖"; case 116: return @"⇞"; case 117: return @"⌦";
        case 119: return @"↘"; case 121: return @"⇟"; case 123: return @"←";
        case 124: return @"→"; case 125: return @"↓"; case 126: return @"↑";
    }
    static const UInt16 fn[] = {122,120,99,118,96,97,98,100,101,109,103,111,105,107,113,106,64,79,80,90};
    for (size_t i=0; i<sizeof(fn)/sizeof(*fn); i++) if (fn[i]==key) return [NSString stringWithFormat:@"F%zu",i+1];
    TISInputSourceRef source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource();
    CFDataRef layout = source ? TISGetInputSourceProperty(source,kTISPropertyUnicodeKeyLayoutData) : NULL;
    UInt32 dead = 0; UniChar chars[8]; UniCharCount length = 0;
    if (layout) UCKeyTranslate((const UCKeyboardLayout *)CFDataGetBytePtr(layout),key,kUCKeyActionDisplay,
        0,LMGetKbdType(),kUCKeyTranslateNoDeadKeysMask,&dead,8,&length,chars);
    if (source) CFRelease(source);
    return length ? [NSString stringWithCharacters:chars length:length].uppercaseString : [NSString stringWithFormat:@"Key %u",key];
}

static NSString *display(NSUInteger code, NSUInteger flags) {
    NSMutableString *text = [NSMutableString string];
    if (flags & NSEventModifierFlagControl) [text appendString:@"⌃"];
    if (flags & NSEventModifierFlagOption) [text appendString:@"⌥"];
    if (flags & NSEventModifierFlagShift) [text appendString:@"⇧"];
    if (flags & NSEventModifierFlagCommand) [text appendString:@"⌘"];
    [text appendString:keyName(code)];
    return text.length ? text : RTL(@"Disabled");
}
NSString *rt_shortcut_label(NSString *key) {
    id value = [Prefs objectForKey:key];
    return [value isKindOfClass:NSDictionary.class] ? display([value[@"key"] unsignedIntValue],[value[@"flags"] unsignedIntValue]) : display(UINT16_MAX,[value integerValue]);
}

static NSDictionary *decodedBinding(id value) {
    if ([value isKindOfClass:NSDictionary.class]) {
        NSNumber *code = value[@"key"], *flags = value[@"flags"];
        if ([code isKindOfClass:NSNumber.class] && [flags isKindOfClass:NSNumber.class] &&
            (code.unsignedIntegerValue < 128 || code.unsignedIntegerValue == UINT16_MAX))
            return binding(code.unsignedIntegerValue,flags.unsignedIntegerValue);
        NSData *archive = value[@"secureData"];
        if ([archive isKindOfClass:NSData.class]) {
            NSKeyedUnarchiver *decoder = [[NSKeyedUnarchiver alloc] initForReadingFromData:archive error:NULL];
            decoder.requiresSecureCoding = YES;
            decoder.decodingFailurePolicy = NSDecodingFailurePolicySetErrorAndReturn;
            [decoder setClass:RTImportedKey.class forClassName:@"SRShortcut"];
            RTImportedKey *key = [decoder decodeObjectOfClass:RTImportedKey.class forKey:NSKeyedArchiveRootObjectKey];
            [decoder finishDecoding];
            if (key && (key.code < 128 || key.code == UINT16_MAX)) return binding(key.code,key.flags);
        }
        value = value[@"string"];
    }
    if (![value isKindOfClass:NSString.class]) return nil;
    NSUInteger mods = 0;
    for (NSString *symbol in @[@"⌃",@"⌥",@"⇧",@"⌘"]) {
        if (![value containsString:symbol]) continue;
        mods |= [@{@"⌃":@(NSEventModifierFlagControl),@"⌥":@(NSEventModifierFlagOption),
            @"⇧":@(NSEventModifierFlagShift),@"⌘":@(NSEventModifierFlagCommand)}[symbol] unsignedIntegerValue];
        value = [value stringByReplacingOccurrencesOfString:symbol withString:@""];
    }
    if (![value length]) return binding(UINT16_MAX,mods);
    for (int i=0;i<128;i++) if ([value caseInsensitiveCompare:keyName(i)]==NSOrderedSame) return binding(i,mods);
    return nil;
}

static NSArray *rulesFrom(id raw) {
    if ([raw isKindOfClass:NSString.class]) raw = [NSJSONSerialization JSONObjectWithData:[raw dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
    if (![raw isKindOfClass:NSArray.class]) return nil;
    NSMutableArray *rules = [NSMutableArray array];
    for (NSDictionary *v in raw) {
        if (![v isKindOfClass:NSDictionary.class] || ![v[@"bundleIdentifier"] isKindOfClass:NSString.class] ||
            ![v[@"hide"] respondsToSelector:@selector(integerValue)] || ![v[@"ignore"] respondsToSelector:@selector(integerValue)]) return nil;
        NSInteger hide=[v[@"hide"] integerValue], ignore=[v[@"ignore"] integerValue];
        if ([v[@"windowTitleDoesNotContain"] isEqual:@YES] && hide==0) hide=4;
        if (hide<0 || hide>4 || ignore<0 || ignore>2) return nil;
        id patterns=v[@"windowTitleContains"] ?: @[];
        if ([patterns isKindOfClass:NSString.class]) patterns=@[patterns];
        if (![patterns isKindOfClass:NSArray.class]) return nil;
        for (id term in patterns) if (![term isKindOfClass:NSString.class]) return nil;
        [rules addObject:@{@"bundleIdentifier":v[@"bundleIdentifier"],@"hide":@(hide),@"ignore":@(ignore),@"windowTitleContains":patterns}];
    }
    return rules;
}

// Reject malformed known values before changing anything. Ignore unrelated
// domains, analytics, app paths, update URLs and all trial/licensing data.
static NSDictionary *importValues(NSDictionary *source) {
    if (![source isKindOfClass:NSDictionary.class]) return nil;
    NSMutableDictionary *out=[NSMutableDictionary dictionary];
    for (NSString *key in source) {
        if (!defaults[key] && !overrides[key]) continue;
        id value=source[key];
        if ([key isEqual:@"Exclusions"]) value=rulesFrom(value);
        else if ([key hasPrefix:@"holdShortcut"]) {
            if (![value isKindOfClass:NSNumber.class]) value=decodedBinding(value)[@"flags"];
            if (value) value=@([value unsignedIntegerValue] & Modifiers);
        } else if ([defaults[key] isKindOfClass:NSDictionary.class]) value=decodedBinding(value);
        else {
            if (![value isKindOfClass:NSNumber.class] && ![value isKindOfClass:NSString.class]) return nil;
            NSInteger max=limits[overrides[key] ?: key] ? [limits[overrides[key] ?: key] integerValue] : 1;
            if ([value isKindOfClass:NSString.class] && ([@[@"true",@"false",@"yes",@"no"] containsObject:[value lowercaseString]])) value=@([value boolValue]);
            if ([value isKindOfClass:NSString.class] && ![[NSString stringWithFormat:@"%ld",(long)[value integerValue]] isEqual:value]) return nil;
            NSInteger n=[value integerValue];
            if (n<0 || n>max || ([key isEqual:@"shortcutCount"] && n==0)) return nil;
            value=@(n);
        }
        if (!value) return nil;
        out[key]=value;
    }
    id raw=source[@"exceptions"] ?: source[@"blacklist"];
    if (raw) {
        NSArray *rules=rulesFrom(raw);
        if (!rules) return nil;
        out[@"Exclusions"]=rules;
    }
    if ([source[@"hideThumbnails"] respondsToSelector:@selector(boolValue)] && [source[@"hideThumbnails"] boolValue] && [out[@"appearanceStyle"] intValue]==0) out[@"appearanceStyle"]=@1;
    return out.count ? out : nil;
}

static NSArray *languageCodes(void) {
    return @[@"",@"id",@"de",@"en",@"es",@"fr",@"it",@"nl",@"pl",@"pt-BR",@"sv",@"vi",@"tr",@"ru",@"he",@"ar",@"th",@"ja",@"zh-CN",@"zh-TW",@"zh-HK",@"ko"];
}
NSArray<NSString *> *rt_languages(void) {
    NSMutableArray *names = [NSMutableArray array];
    for (NSString *code in languageCodes()) {
        NSLocale *locale = [NSLocale localeWithLocaleIdentifier:code];
        [names addObject:code.length ? [locale localizedStringForLocaleIdentifier:code] ?: code : RTL(@"System Default")];
    }
    return names;
}

void rt_preferences_changed(void) {
    rt_cancel();
    NSInteger count=MAX(1,MIN(9,RTInt(@"shortcutCount")));
    rt_options(count,RTInt(@"arrowKeysEnabled"),RTInt(@"vimKeysEnabled"),RTInt(@"windowDisplayDelay"));
    for (NSUInteger i=0;i<=9;i++) {
        NSDictionary *key=i<9 ? [Prefs dictionaryForKey:RTKey(@"nextWindowShortcut",i)] : nil;
        rt_bind(i, key ? [key[@"key"] unsignedShortValue] : UINT16_MAX, [key[@"flags"] unsignedLongLongValue],
            i<9 ? RTOption(@"holdShortcut",i) : 0, RTEffective(@"shortcutStyle",i));
    }
    for (NSUInteger i=0;i<actions.count;i++) {
        NSDictionary *key=[Prefs dictionaryForKey:actions[i]];
        rt_bind(10+i,[key[@"key"] unsignedShortValue],[key[@"flags"] unsignedLongLongValue],0,0);
    }
    NSUInteger index=RTInt(@"language");
    if (index && index<languageCodes().count) [Prefs setObject:@[languageCodes()[index]] forKey:@"AppleLanguages"];
    else [Prefs removeObjectForKey:@"AppleLanguages"];
    rt_capture_settings();
    [NSNotificationCenter.defaultCenter postNotificationName:@"RTConfiguration" object:nil];
}

static void apply(NSDictionary *values) {
    if (!values) {
        NSAlert *alert=[NSAlert new]; alert.messageText=RTL(@"Failed to import settings");
        alert.informativeText=@"Select a valid RelayTab or AltTab property list. Your settings have not changed.";
        [alert runModal]; return;
    }
    NSMutableDictionary *stored=[[Prefs persistentDomainForName:domain()] mutableCopy] ?: [NSMutableDictionary dictionary];
    [stored removeObjectsForKeys:defaults.allKeys];
    [stored removeObjectsForKeys:overrides.allKeys];
    [stored addEntriesFromDictionary:values];
    stored[@"SettingsVersion"]=@2;
    [Prefs setPersistentDomain:stored forName:domain()];
    rt_preferences_changed();
    [NSNotificationCenter.defaultCenter postNotificationName:@"RTSettingsChanged" object:nil];
}

void rt_import_alt(void) { apply(importValues([Prefs persistentDomainForName:AltDomain])); }
void rt_reset_settings(void) { apply(@{}); }
void rt_import_settings(NSWindow *parent) {
    NSOpenPanel *panel=[NSOpenPanel openPanel];
    panel.allowedContentTypes=@[UTTypePropertyList];
    [panel beginSheetModalForWindow:parent completionHandler:^(NSModalResponse result) {
        if (result==NSModalResponseOK) dispatch_async(dispatch_get_main_queue(), ^{
            apply(importValues([NSDictionary dictionaryWithContentsOfURL:panel.URL error:NULL]));
        });
    }];
}
void rt_export_settings(NSWindow *parent) {
    NSSavePanel *panel=[NSSavePanel savePanel];
    panel.nameFieldStringValue=@"RelayTab.plist";
    panel.allowedContentTypes=@[UTTypePropertyList];
    [panel beginSheetModalForWindow:parent completionHandler:^(NSModalResponse result) {
        if (result!=NSModalResponseOK) return;
        NSMutableDictionary *out=[NSMutableDictionary dictionary];
        for (NSString *key in defaults) out[key]=[Prefs objectForKey:key];
        for (NSString *key in overrides) out[key]=[Prefs objectForKey:key];
        NSError *error=nil;
        if (![out writeToURL:panel.URL error:&error]) [[NSAlert alertWithError:error] runModal];
    }];
}

void rt_preferences_init(void) {
    actions=@[@"focusWindowShortcut",@"previousWindowShortcut",@"cancelShortcut",@"closeWindowShortcut",@"minDeminWindowShortcut",@"toggleFullscreenWindowShortcut",@"quitAppShortcut",@"hideShowAppShortcut",@"searchShortcut"];
    NSMutableDictionary *base=[@{@"shortcutCount":@2,@"nextWindowGesture":@0,@"arrowKeysEnabled":@YES,@"vimKeysEnabled":@NO,
        @"mouseHoverEnabled":@NO,@"cursorFollowFocus":@0,@"hideColoredCircles":@NO,@"windowDisplayDelay":@100,
        @"appearanceStyle":@1,@"appearanceSize":@1,@"appearanceTheme":@2,@"showOnScreen":@0,@"titleTruncation":@1,
        @"showTitles":@0,@"fadeOutAnimation":@NO,@"previewFadeInAnimation":@YES,@"menubarIcon":@0,@"menubarIconShown":@YES,
        @"language":@0,@"updatePolicy":@0,@"crashPolicy":@1,@"hideSpaceNumberLabels":@YES,@"hideStatusIcons":@NO,
        @"previewFocusedWindow":@NO,@"captureWindowsInBackground":@NO,@"trackpadHapticFeedbackEnabled":@YES,
        @"showSearchHint":@YES,@"shortcutStyle":@0} mutableCopy];
    NSMutableDictionary *range=[@{@"shortcutCount":@9,@"nextWindowGesture":@4,@"cursorFollowFocus":@2,@"windowDisplayDelay":@900,
        @"appearanceStyle":@2,@"appearanceSize":@3,@"appearanceTheme":@2,@"showOnScreen":@2,@"titleTruncation":@2,
        @"showTitles":@2,@"menubarIcon":@5,@"language":@21,@"updatePolicy":@2,@"crashPolicy":@2,@"shortcutStyle":@2} mutableCopy];
    const UInt16 keys[]={36,UINT16_MAX,53,13,46,3,12,4,1};
    for (NSUInteger i=0;i<actions.count;i++) base[actions[i]]=binding(keys[i],i==1 ? NSEventModifierFlagShift : 0);
    NSMutableDictionary *inherit=[NSMutableDictionary dictionary];
    NSDictionary *modes=@{@"appsToShow":@4,@"spacesToShow":@2,@"screensToShow":@1,@"showMinimizedWindows":@2,@"showHiddenWindows":@2,
        @"showFullscreenWindows":@2,@"showWindowlessApps":@2,@"windowOrder":@3,@"showAppsOrWindows":@1,@"showTabsAsWindows":@1};
    for (NSUInteger i=0;i<=9;i++) {
        if (i<9) {
            base[RTKey(@"holdShortcut",i)]=@(i ? NSEventModifierFlagOption : NSEventModifierFlagCommand);
            base[RTKey(@"nextWindowShortcut",i)]=binding(i==0 ? 48 : i==1 ? 50 : UINT16_MAX,0);
        }
        for (NSString *key in modes) {base[RTKey(key,i)]=@0; range[RTKey(key,i)]=modes[key];}
        base[RTKey(@"appsToShow",i)]=@(i==1 ? 1 : i==2 ? 2 : 0);
        base[RTKey(@"showWindowlessApps",i)]=@2;
        base[RTKey(@"showAppsOrWindows",i)]=@1;
        for (NSString *key in @[@"appearanceStyle",@"appearanceSize",@"appearanceTheme",@"shortcutStyle",@"previewFocusedWindow"])
            inherit[RTKey([key stringByAppendingString:@"Override"],i)]=key;
    }
    NSMutableArray *exceptions=[NSMutableArray arrayWithArray:@[@{@"bundleIdentifier":@"com.apple.finder",@"hide":@2,@"ignore":@0},@{@"bundleIdentifier":@"com.McAfee.McAfeeSafariHost",@"hide":@1,@"ignore":@0}]];
    for (NSString *bundle in @[@"com.apple.ScreenSharing",@"com.microsoft.rdc.macos",@"com.teamviewer.TeamViewer",@"org.virtualbox.app.VirtualBoxVM",@"com.parallels.",@"com.citrix.XenAppViewer",@"com.citrix.receiver.icaviewer.mac",@"com.nicesoftware.dcvviewer",@"com.vmware.fusion",@"com.utmapp.UTM"])
        [exceptions addObject:@{@"bundleIdentifier":bundle,@"hide":@0,@"ignore":@2}];
    base[@"Exclusions"]=exceptions;
    defaults=base; limits=range; overrides=inherit;
    [Prefs registerDefaults:base];
    if (RTInt(@"SettingsVersion")<2) {
        NSDictionary *existing=[Prefs persistentDomainForName:domain()];
        NSMutableDictionary *settings=[importValues([Prefs persistentDomainForName:AltDomain]) mutableCopy] ?: [NSMutableDictionary dictionary];
        if (existing[@"Exclusions"]) settings[@"Exclusions"]=rulesFrom(existing[@"Exclusions"]);
        // A previous app's permissions are not consent to capture in RelayTab.
        [settings removeObjectsForKeys:@[@"captureWindowsInBackground",@"updatePolicy",@"crashPolicy"]];
        apply(settings);
    } else rt_preferences_changed();
}

static BOOL conflict(NSString *message, NSArray<NSString *> *unbind) {
    NSAlert *alert = [NSAlert new];
    alert.messageText = RTL(@"Conflicting shortcut");
    alert.informativeText = message;
    if (!unbind.count) { [alert runModal]; return NO; }
    [alert addButtonWithTitle:RTL(@"Cancel")];
    [alert addButtonWithTitle:RTL(@"Unassign existing shortcut and continue")];
    if ([alert runModal] != NSAlertSecondButtonReturn) return NO;
    for (NSString *name in unbind) {
        if ([name hasSuffix:@"KeysEnabled"]) [Prefs setBool:NO forKey:name];
        else [Prefs setObject:binding(UINT16_MAX,0) forKey:name];
    }
    return YES;
}

BOOL rt_check_binding(NSString *key, id value, NSWindow *parent) {
    BOOL navigation = [key hasSuffix:@"KeysEnabled"];
    BOOL trigger = [key hasPrefix:@"nextWindowShortcut"] || [key hasPrefix:@"holdShortcut"];
    NSMutableArray *conflicts = [NSMutableArray array];
    NSMutableArray *labels = [NSMutableArray array];
    NSUInteger keyCode = UINT16_MAX, flags = 0;
    if (trigger) {
        NSInteger n = [[key stringByTrimmingCharactersInSet:NSCharacterSet.letterCharacterSet] integerValue];
        NSInteger index = MAX(n - 1, 0);
        BOOL hold = [key hasPrefix:@"holdShortcut"];
        NSUInteger mask = hold ? [value unsignedIntegerValue] : RTOption(@"holdShortcut",index);
        NSDictionary *next = hold ? [Prefs dictionaryForKey:RTKey(@"nextWindowShortcut",index)] : value;
        keyCode = [next[@"key"] unsignedIntegerValue];
        flags = mask | [next[@"flags"] unsignedIntegerValue];
        if (keyCode == UINT16_MAX) return YES;
        if (!mask) return conflict(@"Select a hold modifier before assigning a trigger.", nil);
        for (NSInteger i=0;i<RTInt(@"shortcutCount");i++) {
            if (i==index) continue;
            NSString *other=RTKey(@"nextWindowShortcut",i);
            NSDictionary *b=[Prefs dictionaryForKey:other];
            if ([b[@"key"] unsignedIntegerValue]==keyCode && ([b[@"flags"] unsignedIntegerValue]|RTOption(@"holdShortcut",i))==flags) {
                [conflicts addObject:other];
                [labels addObject:[NSString stringWithFormat:@"%@ %ld",RTL(@"Shortcut"),(long)i+1]];
            }
        }
    } else {
        NSSet *arrows = [NSSet setWithArray:@[@123,@124,@125,@126]];
        NSSet *vim = [NSSet setWithArray:@[@4,@38,@40,@37]];
        if (!navigation) {
            keyCode=[value[@"key"] unsignedIntegerValue]; flags=[value[@"flags"] unsignedIntegerValue];
            if (!flags && keyCode==UINT16_MAX) return YES;
            if (!flags && [arrows containsObject:@(keyCode)] && RTInt(@"arrowKeysEnabled")) {
                [conflicts addObject:@"arrowKeysEnabled"]; [labels addObject:RTL(@"Arrow keys")];
            }
            if (!flags && [vim containsObject:@(keyCode)] && RTInt(@"vimKeysEnabled")) {
                [conflicts addObject:@"vimKeysEnabled"]; [labels addObject:RTL(@"Vim keys")];
            }
        }
        NSArray *names=@[@"Focus selected window",@"Select previous window",@"Cancel",@"Close window",@"Minimize/Deminimize window",@"Fullscreen/Defullscreen window",@"Quit app",@"Hide/Show app",@"Search"];
        for (NSUInteger i=0;i<actions.count;i++) {
            NSDictionary *other=[Prefs dictionaryForKey:actions[i]];
            if ([key isEqual:actions[i]]) continue;
            BOOL matches=navigation ? [value boolValue] && ![other[@"flags"] unsignedIntegerValue] &&
                [([key hasPrefix:@"vim"] ? vim : arrows) containsObject:other[@"key"]] : [other isEqual:value];
            if (matches) { [conflicts addObject:actions[i]]; [labels addObject:RTL(names[i])]; }
        }
    }
    // A bare action is also available with the profile's hold modifiers.
    // Reject collisions across the two sections, not just within a section.
    if (trigger) {
        for (NSString *name in actions) {
            NSDictionary *action = [Prefs dictionaryForKey:name];
            if ([action[@"key"] unsignedIntegerValue] != keyCode) continue;
            NSInteger n = [[key stringByTrimmingCharactersInSet:NSCharacterSet.letterCharacterSet] integerValue];
            NSUInteger hold = [key hasPrefix:@"holdShortcut"] ? [value unsignedIntegerValue] : RTOption(@"holdShortcut", MAX(n-1,0));
            NSUInteger mods = [action[@"flags"] unsignedIntegerValue];
            if (flags == mods || flags == (mods | hold)) {
                [conflicts addObject:name];
                [labels addObject:rt_shortcut_label(name)];
            }
        }
    } else if (!navigation && keyCode != UINT16_MAX) {
        for (NSInteger i=0; i<RTInt(@"shortcutCount"); ++i) {
            NSString *name = RTKey(@"nextWindowShortcut",i);
            NSDictionary *b = [Prefs dictionaryForKey:name];
            NSUInteger hold = RTOption(@"holdShortcut",i);
            NSUInteger combined = [b[@"flags"] unsignedIntegerValue] | hold;
            if (keyCode == 53 && ((flags | hold) & (NSEventModifierFlagOption | NSEventModifierFlagCommand)) ==
                (NSEventModifierFlagOption | NSEventModifierFlagCommand)) return conflict(@"macOS reserves this combination for Force Quit.",nil);
            if ([b[@"key"] unsignedIntegerValue]==keyCode && (flags==combined || (flags|hold)==combined)) {
                [conflicts addObject:name];
                [labels addObject:[NSString stringWithFormat:@"%@ %ld",RTL(@"Shortcut"),(long)i+1]];
            }
        }
    }
    const NSUInteger forceQuit = NSEventModifierFlagOption | NSEventModifierFlagCommand;
    if (keyCode==53 && (flags & forceQuit)==forceQuit) return conflict(@"macOS reserves this shortcut for Force Quit.",nil);
    if (!conflicts.count) return YES;
    return conflict([NSString stringWithFormat:RTL(@"Shortcut already assigned to: %@"),[labels componentsJoinedByString:@", "]],conflicts);
}
