// clang -fobjc-arc -framework AppKit tools/measure.m -o /tmp/measure && /tmp/measure PID
// Run with only the target switcher capturing Command-Tab. Leave the keyboard idle.
#import <AppKit/AppKit.h>
#import <libproc.h>
#import <sys/resource.h>
#import <mach/mach_time.h>
#import <unistd.h>

static pid_t target;
static const CGEventFlags cmd = kCGEventFlagMaskCommand;
static void key(CGKeyCode code, bool down, CGEventFlags flags) {
    CGEventRef event = CGEventCreateKeyboardEvent(NULL, code, down);
    CGEventSetFlags(event, flags);
    CGEventPost(kCGHIDEventTap, event);
    CFRelease(event);
    usleep(15000);
}
static void press(CGKeyCode code) { key(code, true, cmd); key(code, false, cmd); }
static void dismiss(void) { press(53); key(55, false, 0); }
static BOOL panel(void) {
    @autoreleasepool {
        NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, 0));
        for (NSDictionary *w in windows) {
            if ([w[@"kCGWindowOwnerPID"] intValue] != target || [w[@"kCGWindowLayer"] intValue] < 20) continue;
            NSDictionary *bounds = w[@"kCGWindowBounds"];
            if ([bounds[@"Height"] intValue] > 70 && [bounds[@"Width"] intValue] > 100) return YES;
        }
        return NO;
    }
}
static int compare(const void *a, const void *b) {
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return (x > y) - (x < y);
}
static BOOL sample(const char *phase, int n) {
    uint64_t footprint[n], resident[n];
    for (int i=0; i<n; ++i) {
        struct rusage_info_v4 info = {0};
        if (proc_pid_rusage(target, RUSAGE_INFO_V4, (rusage_info_t *)&info)) { perror("proc_pid_rusage"); return NO; }
        footprint[i] = info.ri_phys_footprint;
        resident[i] = info.ri_resident_size;
        usleep(30000);
    }
    qsort(footprint, n, sizeof(uint64_t), compare);
    qsort(resident, n, sizeof(uint64_t), compare);
    int median = n / 2;
    printf("%-13s n=%d median_footprint_MiB=%.2f max_footprint_MiB=%.2f median_RSS_MiB=%.2f\n",
        phase, n, footprint[median]/1048576., footprint[n-1]/1048576., resident[median]/1048576.);
    return YES;
}

static BOOL cpu(uint64_t *ticks) {
    struct rusage_info_v4 info = {0};
    if (proc_pid_rusage(target, RUSAGE_INFO_V4, (rusage_info_t *)&info)) { perror("proc_pid_rusage"); return NO; }
    *ticks = info.ri_user_time + info.ri_system_time;
    return YES;
}
int main(int argc, char **argv) { @autoreleasepool {
    if (argc != 2 || (target = atoi(argv[1])) <= 0 || !CGPreflightPostEventAccess()) return 2;
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:target];
    if (![@[@"dev.relaytab.switcher", @"com.lwouis.alt-tab-macos"] containsObject:app.bundleIdentifier]) return 2;
    printf("%s pid=%d, 12 open/navigate/cancel cycles, 30 ms sampling\n", app.localizedName.UTF8String, target);
    if (panel() || !sample("initial", 11)) return 1;
    mach_timebase_info_data_t clock;
    mach_timebase_info(&clock);
    uint64_t start, end;
    if (!cpu(&start)) return 1;
    for (int i=0; i<12; ++i) {
        key(55, true, cmd); press(48);
        usleep(235000);
        // Cold AX discovery can outlast the configured display delay. Count
        // its CPU cost, but never publish a cycle that didn't show its panel.
        BOOL shown = panel();
        for (int attempt=0; !shown && attempt<36; ++attempt) {
            usleep(25000);
            shown = panel();
        }
        if (shown) {
            press(48);
            if (i == 1 || i == 11) shown = sample(i == 1 ? "held" : "held_final", 15) && panel();
        }
        dismiss();
        usleep(130000);
        if (!shown || panel()) {
            fprintf(stderr, "Cycle %d failed: switcher did not appear and dismiss. Discard this run.\n", i+1);
            return 1;
        }
        if (i == 0 && !sample("warm_idle", 11)) return 1;
    }
    if (!cpu(&end)) return 1;
    double total = (end - start) * (double)clock.numer / clock.denom / 1e6;
    printf("cpu_total_ms=%.2f cpu_ms_per_cycle=%.2f\n",total,total/12);
    usleep(500000);
    if (!sample("final_idle", 11)) return 1;
    usleep(2400000);
    return sample("settled_idle", 11) ? 0 : 1;
}}
