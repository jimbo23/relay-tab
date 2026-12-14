#import "Preferences.h"
#import <ServiceManagement/ServiceManagement.h>
#import <Security/Security.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

// A private deployment needs no vendor account. The owner can select a
// local or shared release folder. Only same-signer releases install in place.
#define Prefs NSUserDefaults.standardUserDefaults
static NSTimer *updateTimer;
static BOOL checking;
static NSURL *latestCrash;

static NSAlert *notice(NSString *title, NSString *text) {
    NSAlert *a = [NSAlert new];
    a.messageText = title;
    a.informativeText = text;
    return a;
}
static NSURL *chooseDirectory(NSString *key, NSString *message) {
    NSOpenPanel *p = [NSOpenPanel openPanel];
    p.message = message;
    p.canChooseDirectories = YES;
    p.canCreateDirectories = YES;
    p.canChooseFiles = NO;
    p.directoryURL = [Prefs URLForKey:key];
    if ([p runModal] != NSModalResponseOK) return nil;
    [Prefs setURL:p.URL forKey:key];
    return p.URL;
}
static BOOL trustedBuild(NSURL *app) {
    SecCodeRef running = NULL;
    SecRequirementRef requirement = NULL;
    SecStaticCodeRef candidate = NULL;
    CFDictionaryRef info = NULL;
    BOOL valid = SecCodeCopySelf(kSecCSDefaultFlags,&running) == errSecSuccess &&
        SecCodeCopySigningInformation(running,kSecCSSigningInformation,&info) == errSecSuccess &&
        CFDictionaryContainsKey(info,kSecCodeInfoTeamIdentifier) &&
        SecCodeCopyDesignatedRequirement(running,kSecCSDefaultFlags,&requirement) == errSecSuccess &&
        SecStaticCodeCreateWithPath((__bridge CFURLRef)app,kSecCSDefaultFlags,&candidate) == errSecSuccess &&
        SecStaticCodeCheckValidity(candidate,kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode,requirement) == errSecSuccess;
    if (candidate) CFRelease(candidate);
    if (requirement) CFRelease(requirement);
    if (info) CFRelease(info);
    if (running) CFRelease(running);
    return valid;
}
static void install(NSURL *candidate) {
    NSURL *current = NSBundle.mainBundle.bundleURL;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSError *error = nil;
    NSURL *folder = [fm URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask appropriateForURL:current create:YES error:&error];
    NSURL *staged = [folder URLByAppendingPathComponent:@"RelayTab.app"];
    if (staged && [fm copyItemAtURL:candidate toURL:staged error:&error]) {
        // Check the staged bytes, not just the selected source directory.
        if (!trustedBuild(staged)) {
            [notice(@"Update not installed", @"The staged application does not match this build’s signing identity.") runModal];
        } else if ([fm replaceItemAtURL:current withItemAtURL:staged backupItemName:nil options:0 resultingItemURL:NULL error:&error]) {
            NSWorkspaceOpenConfiguration *options = NSWorkspaceOpenConfiguration.configuration;
            options.createsNewApplicationInstance = YES;
            [NSWorkspace.sharedWorkspace openApplicationAtURL:current configuration:options completionHandler:^(NSRunningApplication *app, NSError *launchError) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (app) [NSApp terminate:nil];
                    else if (launchError) [[NSAlert alertWithError:launchError] runModal];
                });
            }];
        }
    }
    if (folder) [fm removeItemAtURL:folder error:NULL];
    if (error) [[NSAlert alertWithError:error] runModal];
}
static void check(BOOL manual) {
    if (checking) return;
    NSURL *directory = [Prefs URLForKey:@"ReleaseFolder"];
    if (manual) directory = chooseDirectory(@"ReleaseFolder", @"Choose the release folder containing RelayTab.app. Periodic checks use this folder.");
    if (!directory) return;
    checking = YES;
    NSURL *candidate = [directory URLByAppendingPathComponent:@"RelayTab.app"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0), ^{
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:[candidate URLByAppendingPathComponent:@"Contents/Info.plist"] error:NULL];
        NSString *version = info[@"CFBundleVersion"];
        BOOL valid = [info[@"CFBundleIdentifier"] isEqual:NSBundle.mainBundle.bundleIdentifier] && [version isKindOfClass:NSString.class];
        BOOL newer = valid && [version compare:NSBundle.mainBundle.infoDictionary[@"CFBundleVersion"] options:NSNumericSearch] == NSOrderedDescending;
        BOOL signedUpdate = newer && trustedBuild(candidate);
        dispatch_async(dispatch_get_main_queue(), ^{
            checking = NO;
            if (!manual && (!RTInt(@"updatePolicy") || ![[Prefs URLForKey:@"ReleaseFolder"] isEqual:directory])) return;
            if (!newer) {
                if (manual) [notice(@"RelayTab",valid ? @"This folder has no newer build." : @"No RelayTab.app was found in the selected folder.") runModal];
                return;
            }
            if (!manual && signedUpdate && RTInt(@"updatePolicy")==2) { install(candidate); return; }
            NSString *message = signedUpdate ? @"The signature matches this installation. RelayTab will restart." :
                @"This build cannot be installed automatically. Check its source and signature. Replacing a locally signed app can require new Accessibility approval.";
            NSAlert *a=notice([NSString stringWithFormat:@"RelayTab build %@ is available",version],message);
            [a addButtonWithTitle:RTL(@"Later")];
            [a addButtonWithTitle:signedUpdate ? RTL(@"Update now") : @"Show in Finder"];
            if ([a runModal]!=NSAlertSecondButtonReturn) return;
            if (signedUpdate) install(candidate);
            else [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[candidate]];
        });
    });
}
void rt_check_updates(void) { check(YES); }
void rt_update_policy(void) {
    if (!RTInt(@"updatePolicy")) { [updateTimer invalidate]; updateTimer=nil; return; }
    if (updateTimer) return;
    updateTimer = [NSTimer scheduledTimerWithTimeInterval:86400 repeats:YES block:^(NSTimer *timer){check(NO);}];
    updateTimer.tolerance = 900;
}

static NSString *profile(void) {
    return [NSString stringWithFormat:@"RelayTab %@ (%@)\n%@\nAccessibility: %@  ·  Screen Recording: %@\nLaunch at login: %@  ·  Displays: %lu\nShortcuts: %ld  ·  Exceptions: %lu\nStyle: %ld  ·  Size: %ld  ·  Display delay: %ld ms",
        NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"],NSBundle.mainBundle.infoDictionary[@"CFBundleVersion"],
        NSProcessInfo.processInfo.operatingSystemVersionString,AXIsProcessTrusted()?@"yes":@"no",CGPreflightScreenCaptureAccess()?@"yes":@"no",
        SMAppService.mainAppService.status==SMAppServiceStatusEnabled?@"yes":@"no",(unsigned long)NSScreen.screens.count,
        (long)RTInt(@"shortcutCount"),(unsigned long)[Prefs arrayForKey:@"Exclusions"].count,(long)RTInt(@"appearanceStyle"),
        (long)RTInt(@"appearanceSize"),(long)RTInt(@"windowDisplayDelay")];
}
void rt_diagnostics(void) {
    NSString *folder=[Prefs URLForKey:@"ReportFolder"].path ?: @"Not selected";
    NSAlert *a=notice(RTL(@"Debug Logs"),[NSString stringWithFormat:@"%@\nReport folder: %@",profile(),folder]);
    [a addButtonWithTitle:RTL(@"Done")];
    [a addButtonWithTitle:@"Choose Report Folder…"];
    if (latestCrash) [a addButtonWithTitle:@"Show Crash Report"];
    NSModalResponse response=[a runModal];
    if (response==NSAlertSecondButtonReturn) chooseDirectory(@"ReportFolder",@"Reports can contain paths and other private details. Choose a folder you trust.");
    else if (response==NSAlertThirdButtonReturn) [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[latestCrash]];
}
void rt_feedback(void) {
    NSAlert *a=notice(RTL(@"Send feedback"),@"Save a report to share with the maintainer. It includes the diagnostic summary, not your window titles or screenshots.");
    NSStackView *form=[NSStackView new];
    form.orientation=NSUserInterfaceLayoutOrientationVertical;
    NSPopUpButton *kind=[NSPopUpButton new];
    [kind addItemsWithTitles:@[RTL(@"Report a bug"),RTL(@"Suggest a change")]];
    [form addArrangedSubview:kind];
    NSScrollView *scroll=[NSTextView scrollableTextView];
    [scroll.widthAnchor constraintEqualToConstant:420].active=YES;
    [scroll.heightAnchor constraintEqualToConstant:148].active=YES;
    NSTextView *text=(NSTextView *)scroll.documentView;
    text.richText=NO;
    text.font=[NSFont systemFontOfSize:13];
    text.accessibilityLabel=RTL(@"What happened, and what did you expect?");
    [form addArrangedSubview:scroll];
    form.frame=(NSRect){NSZeroPoint,form.fittingSize};
    a.accessoryView=form;
    a.window.initialFirstResponder=text;
    [a addButtonWithTitle:@"Save Report…"];
    [a addButtonWithTitle:RTL(@"Cancel")];
    while ([a runModal]==NSAlertFirstButtonReturn) {
        if (![text.string stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length) {a.informativeText=RTL(@"Please fill in the form");continue;}
        NSSavePanel *panel=[NSSavePanel savePanel];
        panel.nameFieldStringValue=@"RelayTab Feedback.txt";
        panel.allowedContentTypes=@[UTTypePlainText];
        panel.directoryURL=[Prefs URLForKey:@"ReportFolder"];
        if ([panel runModal]!=NSModalResponseOK) continue;
        NSError *error=nil;
        NSString *report=[NSString stringWithFormat:@"%@\n%@\n\n%@\n",kind.titleOfSelectedItem,text.string,profile()];
        if ([report writeToURL:panel.URL atomically:YES encoding:NSUTF8StringEncoding error:&error]) {
            [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[panel.URL]]; return;
        }
        [[NSAlert alertWithError:error] runModal];
    }
}

static void inspectCrashes(void) {
    NSURL *logs=[NSURL fileURLWithPath:[@"~/Library/Logs/DiagnosticReports" stringByExpandingTildeInPath]];
    NSFileManager *fm=NSFileManager.defaultManager;
    for (NSURL *file in [fm contentsOfDirectoryAtURL:logs includingPropertiesForKeys:nil options:NSDirectoryEnumerationSkipsHiddenFiles error:NULL]) {
        if (![file.lastPathComponent hasPrefix:@"RelayTab-"] || ![file.pathExtension isEqual:@"ips"]) continue;
        if (!latestCrash || [file.lastPathComponent compare:latestCrash.lastPathComponent]==NSOrderedDescending) latestCrash=file;
    }
    if (!latestCrash || [[Prefs stringForKey:@"LastCrash"] isEqual:latestCrash.lastPathComponent]) return;
    [Prefs setObject:latestCrash.lastPathComponent forKey:@"LastCrash"];
    if (!RTInt(@"crashPolicy")) return;
    NSURL *destination=[Prefs URLForKey:@"ReportFolder"];
    if (RTInt(@"crashPolicy")==1 || !destination) {
        NSAlert *alert=notice(RTL(@"Send a crash report?"),@"Copy the latest RelayTab crash report to a folder you choose? The macOS report may contain personal information.");
        [alert addButtonWithTitle:RTL(@"Don't send")];
        [alert addButtonWithTitle:@"Choose Folder…"];
        if ([alert runModal]!=NSAlertSecondButtonReturn) return;
        destination=chooseDirectory(@"ReportFolder",@"Choose a trusted folder for RelayTab crash reports.");
    }
    if (!destination) return;
    NSError *error=nil;
    if (![fm copyItemAtURL:latestCrash toURL:[destination URLByAppendingPathComponent:latestCrash.lastPathComponent] error:&error]) [[NSAlert alertWithError:error] runModal];
}
void rt_support_start(void) {
    rt_update_policy();
    if (updateTimer) check(NO);
    dispatch_async(dispatch_get_main_queue(), ^{inspectCrashes();});
}
