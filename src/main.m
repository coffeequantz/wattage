// Wattage: menu bar app. Shows power draw, switches graphics mode, and can hold average draw down.
//
// Graphics mode needs root, so a sudoers rule (installed once, with a password) allows exactly
// two commands: pmset -a gpuswitch 0 and pmset -a gpuswitch 2. This app never runs as root.
//
// The average limit is SOFT. macOS offers no CPU power cap on Intel Macs, so while the one-minute
// average is over the limit, this slows the busiest app by lowering its throughput tier.
#import <Cocoa/Cocoa.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <ServiceManagement/ServiceManagement.h>
#import <libproc.h>
#import "smc.h"

static const CGFloat W = 270, PAD = 16;
enum { LIMIT_MIN = 10, LIMIT_OFF = 41, SAMPLES = 12, SAMPLE_S = 5, SETTLE_S = 30 };

static double watts(const char *key) { double v; return smc_read(key, &v) ? v : 0; }

static int graphicsPolicy(void) { // 0 = Intel only, 2 = automatic, -1 = unknown
    io_service_t s = IOServiceGetMatchingService(0, IOServiceMatching("AppleMuxControl"));
    if (!s) return -1;
    id v = CFBridgingRelease(IORegistryEntryCreateCFProperty(s, CFSTR("policy"), NULL, 0));
    IOObjectRelease(s);
    return [v isKindOfClass:NSNumber.class] ? [v intValue] : -1;
}
static NSString *activeGraphics(void) {
    io_service_t s = IOServiceGetMatchingService(0, IOServiceMatching("AppleMuxControl"));
    if (!s) return @"–";
    id v = CFBridgingRelease(IORegistryEntryCreateCFProperty(s, CFSTR("ActiveGPU"), NULL, 0));
    IOObjectRelease(s);
    return [v isEqual:@"GFX0"] ? @"AMD" : [v isEqual:@"IGPU"] ? @"Intel" : @"–";
}
static BOOL onBattery(void) {
    id info = CFBridgingRelease(IOPSCopyPowerSourcesInfo());
    return info && [(__bridge NSString *)IOPSGetProvidingPowerSourceType((__bridge CFTypeRef)info) isEqual:@kIOPMBatteryPowerKey];
}
static BOOL externalDisplay(void) {
    CGDirectDisplayID ids[16];
    uint32_t n = 0;
    CGGetOnlineDisplayList(16, ids, &n);
    for (uint32_t i = 0; i < n; i++) if (!CGDisplayIsBuiltin(ids[i])) return YES;
    return NO;
}

@interface App : NSObject <NSApplicationDelegate, NSMenuDelegate>
@end

@implementation App {
    NSStatusItem *_item;
    NSMenu *_menu, *_never;
    NSMenuItem *_intel, *_automatic, *_battery, *_front, *_login;
    NSTextField *_now, *_avg, *_cpu, *_amd, *_rest, *_screen, *_limitText, *_status;
    NSSlider *_slider;
    NSTimer *_timer;
    BOOL _menuOpen;
    double _samples[SAMPLES];
    int _count;
    NSTimeInterval _lastSample, _lastChange;
    dispatch_queue_t _queue;                                  // runs taskpolicy, in order
    NSMutableArray<NSString *> *_order;                       // slowed apps (bundle paths), oldest first
    NSMutableDictionary<NSString *, NSMutableSet *> *_slowed; // bundle path -> slowed pids
    NSDictionary<NSString *, NSNumber *> *_cpuTime;           // bundle path -> CPU seconds at last scan
    dispatch_source_t _term;
}

static NSUserDefaults *prefs(void) { return NSUserDefaults.standardUserDefaults; }

- (void)applicationDidFinishLaunching:(NSNotification *)n {
    double v;
    if (!smc_open() || !smc_read("PSTR", &v)) {
        [self alert:@"No power sensors found" text:@"Wattage can’t read this Mac’s power sensors."];
        [NSApp terminate:nil];
        return;
    }
    [prefs() registerDefaults:@{ @"limit": @(LIMIT_OFF), @"batteryOnly": @YES, @"includeFront": @NO }];
    _queue = dispatch_queue_create("local.wattage.policy", DISPATCH_QUEUE_SERIAL);
    _order = [NSMutableArray new];
    _slowed = [NSMutableDictionary new];
    [self setTier:0 pids:[prefs() arrayForKey:@"slowedPids"]]; // left over from a crash
    [prefs() removeObjectForKey:@"slowedPids"];

    _item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    _item.button.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    NSImage *img = [NSImage imageWithSystemSymbolName:@"bolt" accessibilityDescription:@"Power draw"];
    img.template = YES;
    _item.button.image = img;
    _item.button.imagePosition = NSImageLeft;
    [self buildMenu];
    _item.menu = _menu;
    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(appActivated)
                                                           name:NSWorkspaceDidActivateApplicationNotification object:nil];
    signal(SIGTERM, SIG_IGN); // quit cleanly, so no app stays slowed
    _term = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(_term, ^{ [NSApp terminate:nil]; });
    dispatch_resume(_term);
    [self startTimer];
    [self tick];
}
- (void)applicationWillTerminate:(NSNotification *)n {
    if (!_queue) return;
    [self releaseAll];
    dispatch_sync(_queue, ^{});
}

#pragma mark Menu

- (NSTextField *)label:(NSString *)s in:(NSView *)v y:(CGFloat)y right:(BOOL)right {
    NSTextField *l = [NSTextField labelWithString:s];
    l.font = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightRegular];
    l.textColor = right ? NSColor.secondaryLabelColor : NSColor.labelColor;
    l.alignment = right ? NSTextAlignmentRight : NSTextAlignmentLeft;
    l.frame = NSMakeRect(right ? W / 2 : PAD, y, W / 2 - PAD, 18);
    [v addSubview:l];
    return l;
}
- (NSMenuItem *)add:(NSString *)title action:(SEL)a to:(NSMenu *)m {
    NSMenuItem *i = [m addItemWithTitle:title action:a keyEquivalent:@""];
    i.target = self;
    return i;
}
- (void)addView:(NSView *)v {
    NSMenuItem *i = [NSMenuItem new];
    i.view = v;
    [_menu addItem:i];
}

- (void)buildMenu {
    _menu = [NSMenu new];
    _menu.delegate = self;
    BOOL twoGPUs = graphicsPolicy() >= 0; // without a graphics switcher there is nothing to switch
    NSArray *names = @[ @"Now", @"1-minute average", @"CPU", @"Everything else", @"AMD GPU", @"Screen runs on" ];
    if (!twoGPUs) names = [names subarrayWithRange:NSMakeRange(0, 4)];
    CGFloat h = names.count * 21 + 8;
    NSView *stats = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, W, h)];
    NSMutableArray<NSTextField *> *f = [NSMutableArray new];
    for (NSUInteger i = 0; i < names.count; i++) {
        CGFloat y = h - 4 - 21 * (CGFloat)(i + 1) + 1;
        [self label:names[i] in:stats y:y right:NO];
        [f addObject:[self label:@"–" in:stats y:y right:YES]];
    }
    _now = f[0]; _avg = f[1]; _cpu = f[2]; _rest = f[3];
    if (twoGPUs) { _amd = f[4]; _screen = f[5]; }
    [self addView:stats];
    [_menu addItem:NSMenuItem.separatorItem];

    if (twoGPUs) {
        [_menu addItem:[NSMenuItem sectionHeaderWithTitle:@"Graphics"]];
        _intel = [self add:@"Intel Only" action:@selector(pickIntel) to:_menu];
        _automatic = [self add:@"Automatic" action:@selector(pickAutomatic) to:_menu];
        [_menu addItem:NSMenuItem.separatorItem];
    }

    NSView *box = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, W, 76)];
    [self label:@"Average limit" in:box y:53 right:NO];
    _limitText = [self label:@"" in:box y:53 right:YES];
    _slider = [NSSlider sliderWithValue:[prefs() integerForKey:@"limit"] minValue:LIMIT_MIN maxValue:LIMIT_OFF
                                 target:self action:@selector(slid)];
    _slider.frame = NSMakeRect(PAD, 27, W - 2 * PAD, 22);
    _slider.accessibilityLabel = @"Average power limit";
    [box addSubview:_slider];
    _status = [self label:@"" in:box y:5 right:NO];
    _status.frame = NSMakeRect(PAD, 5, W - 2 * PAD, 16);
    _status.font = [NSFont systemFontOfSize:11];
    _status.textColor = NSColor.secondaryLabelColor;
    _status.lineBreakMode = NSLineBreakByTruncatingTail;
    [self addView:box];
    _battery = [self add:@"Limit Only on Battery" action:@selector(toggleBattery) to:_menu];
    _front = [self add:@"Also Slow the App in Use" action:@selector(toggleFront) to:_menu];
    _never = [NSMenu new];
    [_menu addItemWithTitle:@"Never Slow" action:nil keyEquivalent:@""].submenu = _never;
    [_menu addItem:NSMenuItem.separatorItem];

    _login = [self add:@"Open at Login" action:@selector(toggleLogin) to:_menu];
    [_menu addItemWithTitle:@"Quit Wattage" action:@selector(terminate:) keyEquivalent:@"q"];
}

- (void)menuWillOpen:(NSMenu *)m {
    _menuOpen = YES;
    [_never removeAllItems];
    NSArray *apps = [[self regularApps] sortedArrayUsingDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"localizedName" ascending:YES] ]];
    for (NSRunningApplication *a in apps) {
        if (!a.bundleIdentifier) continue;
        NSMenuItem *i = [self add:a.localizedName ?: a.bundleIdentifier action:@selector(toggleNever:) to:_never];
        i.representedObject = a.bundleIdentifier;
        i.state = [[prefs() arrayForKey:@"neverSlow"] containsObject:a.bundleIdentifier];
    }
    [self startTimer];
    [self refresh];
}
- (void)menuDidClose:(NSMenu *)m {
    _menuOpen = NO;
    [self startTimer];
}

#pragma mark Display

- (void)startTimer {
    [_timer invalidate];
    NSTimeInterval every = _menuOpen ? 1 : SAMPLE_S;
    _timer = [NSTimer timerWithTimeInterval:every target:self selector:@selector(tick) userInfo:nil repeats:YES];
    _timer.tolerance = every / 10;
    [NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];
}

- (double)averageOf:(int)n {
    n = MIN(n, MIN(_count, SAMPLES));
    double sum = 0;
    for (int i = 1; i <= n; i++) sum += _samples[(_count - i) % SAMPLES];
    return n ? sum / n : 0;
}

- (void)tick {
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (now - _lastSample >= SAMPLE_S * 0.8) {
        if (now - _lastSample > SAMPLE_S * 4) _count = 0; // woke from sleep: old samples mean nothing
        _lastSample = now;
        _samples[_count++ % SAMPLES] = watts("PSTR");
        NSString *title = [NSString stringWithFormat:@" %ld W", lround([self averageOf:3])];
        if (![_item.button.title isEqualToString:title]) _item.button.title = title;
        [self limitTick:now];
    }
    if (_menuOpen) [self refresh];
}

- (void)refresh {
    double total = watts("PSTR"), cpu = watts("PC0R"), amd = watts("PG0R");
    _now.stringValue = [NSString stringWithFormat:@"%.1f W", total];
    _avg.stringValue = [NSString stringWithFormat:@"%.1f W", [self averageOf:SAMPLES]];
    _cpu.stringValue = [NSString stringWithFormat:@"%.1f W", cpu];
    _amd.stringValue = [NSString stringWithFormat:@"%.1f W", amd];
    _rest.stringValue = [NSString stringWithFormat:@"%.1f W", MAX(0, total - cpu - amd)];
    _screen.stringValue = activeGraphics();
    int policy = graphicsPolicy();
    _intel.state = policy == 0;
    _automatic.state = policy == 2;
    _battery.state = [prefs() boolForKey:@"batteryOnly"];
    _front.state = [prefs() boolForKey:@"includeFront"];
    _login.state = SMAppService.mainAppService.status == SMAppServiceStatusEnabled;

    NSInteger limit = [prefs() integerForKey:@"limit"];
    _limitText.stringValue = limit >= LIMIT_OFF ? @"Off" : [NSString stringWithFormat:@"%ld W", limit];
    NSMutableArray *names = [NSMutableArray new];
    for (NSString *p in _order) [names addObject:p.lastPathComponent.stringByDeletingPathExtension];
    _status.stringValue = limit >= LIMIT_OFF ? @"Drag left to hold average draw down."
        : ![self limiting] ? @"Paused while plugged in."
        : names.count ? [@"Slowing " stringByAppendingString:[names componentsJoinedByString:@", "]]
        : [self averageOf:SAMPLES] > limit ? @"Over the limit, looking for an app to slow." : @"Under the limit.";
}

#pragma mark Average limit

- (BOOL)limiting {
    return [prefs() integerForKey:@"limit"] < LIMIT_OFF && (![prefs() boolForKey:@"batteryOnly"] || onBattery());
}
- (NSArray<NSRunningApplication *> *)regularApps {
    return [NSWorkspace.sharedWorkspace.runningApplications filteredArrayUsingPredicate:
        [NSPredicate predicateWithBlock:^BOOL(NSRunningApplication *a, NSDictionary *b) {
            return a.activationPolicy == NSApplicationActivationPolicyRegular && a.bundleURL.path &&
                   ![a.bundleIdentifier isEqual:@"com.apple.finder"];
        }]];
}

// Processes keeping the Mac or its screen awake: calls, video, music.
- (NSSet<NSNumber *> *)busyPids {
    CFDictionaryRef d = NULL;
    NSMutableSet *out = [NSMutableSet new];
    if (IOPMCopyAssertionsByProcess(&d) != kIOReturnSuccess || !d) return out;
    NSDictionary<NSNumber *, NSArray *> *all = CFBridgingRelease(d);
    for (NSNumber *pid in all)
        for (NSDictionary *a in all[pid])
            if ([@[ @"PreventUserIdleSystemSleep", @"PreventUserIdleDisplaySleep", @"NoIdleSleepAssertion", @"NoDisplaySleepAssertion" ]
                    containsObject:a[@"AssertionTrueType"] ?: a[@"AssertType"] ?: @""]) [out addObject:pid];
    return out;
}

- (void)limitTick:(NSTimeInterval)now {
    if (![self limiting]) { [self releaseAll]; _cpuTime = nil; return; }
    NSInteger limit = [prefs() integerForKey:@"limit"];
    double avg = [self averageOf:SAMPLES];
    if (avg <= limit && !_order.count) { _cpuTime = nil; return; } // nothing to do, so don't scan

    // Group processes by app.
    NSArray *apps = [self regularApps];
    NSMutableDictionary<NSString *, NSMutableSet *> *pids = [NSMutableDictionary new];
    NSMutableDictionary<NSString *, NSNumber *> *cpu = [NSMutableDictionary new];
    for (NSRunningApplication *a in apps) pids[a.bundleURL.path] = [NSMutableSet new];
    pid_t list[8192];
    int n = proc_listallpids(list, sizeof list);
    for (int i = 0; i < n; i++) {
        char path[PROC_PIDPATHINFO_MAXSIZE];
        struct rusage_info_v2 r;
        if (proc_pidpath(list[i], path, sizeof path) <= 0) continue;
        NSString *p = @(path);
        for (NSString *app in pids) {
            if (!p || ![p hasPrefix:[app stringByAppendingString:@"/"]]) continue;
            if (proc_pid_rusage(list[i], RUSAGE_INFO_V2, (rusage_info_t *)&r) == 0) { // fails for other users' processes
                [pids[app] addObject:@(list[i])];
                cpu[app] = @(cpu[app].doubleValue + (double)(r.ri_user_time + r.ri_system_time) / 1e9);
            }
            break;
        }
    }

    // Which apps may be slowed at all?
    NSSet *busy = [self busyPids];
    NSMutableSet<NSString *> *allowed = [NSMutableSet new];
    for (NSRunningApplication *a in apps) {
        NSString *app = a.bundleURL.path;
        if (a.active && ![prefs() boolForKey:@"includeFront"]) continue;
        if ([[prefs() arrayForKey:@"neverSlow"] containsObject:a.bundleIdentifier ?: @""]) continue;
        if ([pids[app] intersectsSet:busy]) continue;
        [allowed addObject:app];
    }
    for (NSString *app in _order.copy) {
        if (![allowed containsObject:app]) { [self release:app]; continue; }
        NSMutableSet *fresh = [pids[app] mutableCopy]; // helpers started since
        [fresh minusSet:_slowed[app]];
        if (fresh.count) [self slow:app pids:fresh];
    }

    NSDictionary<NSString *, NSNumber *> *before = _cpuTime;
    _cpuTime = cpu;
    if (_count < SAMPLES / 2 || now - _lastChange < SETTLE_S) return;
    if (avg > limit && before) {
        NSString *pick = nil;
        double most = 0.05 * SAMPLE_S; // ignore apps under 5% of a core
        for (NSString *app in allowed) {
            double used = cpu[app].doubleValue - before[app].doubleValue;
            if (before[app] && !_slowed[app] && used > most) { most = used; pick = app; }
        }
        if (pick) { [self slow:pick pids:pids[pick]]; _lastChange = now; }
    } else if (avg < limit - 2 && _order.count) {
        [self release:_order.lastObject];
        _lastChange = now;
    }
}

- (void)appActivated {
    if ([prefs() boolForKey:@"includeFront"]) return;
    for (NSRunningApplication *a in [self regularApps])
        if (a.active && _slowed[a.bundleURL.path]) [self release:a.bundleURL.path];
}

- (void)slow:(NSString *)app pids:(NSSet *)pids {
    if (!_slowed[app]) { _slowed[app] = [NSMutableSet new]; [_order addObject:app]; NSLog(@"slowing %@", app); }
    [_slowed[app] unionSet:pids];
    [self setTier:5 pids:pids.allObjects];
    [self saveSlowed];
}
- (void)release:(NSString *)app {
    NSLog(@"releasing %@", app);
    [self setTier:0 pids:_slowed[app].allObjects];
    [_slowed removeObjectForKey:app];
    [_order removeObject:app];
    [self saveSlowed];
}
- (void)releaseAll { for (NSString *app in _order.copy) [self release:app]; }
- (void)saveSlowed {
    NSMutableArray *all = [NSMutableArray new];
    for (NSSet *s in _slowed.allValues) [all addObjectsFromArray:s.allObjects];
    if (all.count) [prefs() setObject:all forKey:@"slowedPids"];
    else [prefs() removeObjectForKey:@"slowedPids"];
}

// Tier 5 runs a process as economically as macOS allows; tier 0 is full speed.
- (void)setTier:(int)tier pids:(NSArray *)pids {
    if (!pids.count) return;
    NSMutableArray *args = [@[ @"-c", @"t=$1; shift; for p; do /usr/sbin/taskpolicy -t $t -l $t -p $p; done", @"sh",
                              [NSString stringWithFormat:@"%d", tier] ] mutableCopy];
    for (NSNumber *p in pids) [args addObject:[NSString stringWithFormat:@"%d", [p intValue]]];
    dispatch_async(_queue, ^{ [App run:@"/bin/sh" args:args]; });
}

+ (int)run:(NSString *)path args:(NSArray *)args {
    NSTask *t = [NSTask new];
    t.executableURL = [NSURL fileURLWithPath:path];
    t.arguments = args;
    t.standardInput = t.standardOutput = t.standardError = NSFileHandle.fileHandleWithNullDevice;
    if (![t launchAndReturnError:nil]) return -1;
    [t waitUntilExit];
    return t.terminationStatus;
}

#pragma mark Graphics

- (void)pickIntel { dispatch_async(dispatch_get_main_queue(), ^{ [self setGraphics:0]; }); }
- (void)pickAutomatic { dispatch_async(dispatch_get_main_queue(), ^{ [self setGraphics:2]; }); }

- (void)setGraphics:(int)mode {
    if (graphicsPolicy() == mode) return;
    if (mode == 0 && externalDisplay()) {
        NSAlert *a = [NSAlert new];
        a.messageText = @"Use Intel graphics only?";
        a.informativeText = @"External displays need the AMD GPU and may go dark.";
        [a addButtonWithTitle:@"Cancel"];
        [a addButtonWithTitle:@"Use Intel Only"];
        [NSApp activateIgnoringOtherApps:YES];
        if ([a runModal] != NSAlertSecondButtonReturn) return;
    }
    NSArray *cmd = @[ @"-n", @"/usr/bin/pmset", @"-a", @"gpuswitch", [NSString stringWithFormat:@"%d", mode] ];
    if ([App run:@"/usr/bin/sudo" args:cmd] == 0) return;
    if ([self installRule] && [App run:@"/usr/bin/sudo" args:cmd] != 0)
        [self alert:@"Couldn’t change graphics mode" text:@"macOS didn’t accept the change."];
}

// The rule is checked under a name sudo ignores (it contains a dot) before it goes live.
- (BOOL)installRule {
    [NSApp activateIgnoringOtherApps:YES];
    NSString *src = [NSString stringWithFormat:
        @"do shell script \"t=/etc/sudoers.d/wattage.new; /bin/mkdir -p /etc/sudoers.d && "
        @"echo '#%d ALL=(root) NOPASSWD: /usr/bin/pmset -a gpuswitch 0, /usr/bin/pmset -a gpuswitch 2' > $t && "
        @"/usr/sbin/chown root:wheel $t && /bin/chmod 0440 $t && /usr/sbin/visudo -cf $t && "
        @"/bin/mv -f $t /etc/sudoers.d/wattage || { /bin/rm -f $t; exit 1; }\" "
        @"with prompt \"Wattage needs permission once to switch graphics.\" with administrator privileges", getuid()];
    NSDictionary *err;
    if ([[[NSAppleScript alloc] initWithSource:src] executeAndReturnError:&err]) return YES;
    if ([err[NSAppleScriptErrorNumber] intValue] != -128) // -128 = cancelled
        [self alert:@"Couldn’t set up graphics switching" text:err[NSAppleScriptErrorMessage]];
    return NO;
}

#pragma mark Actions

- (void)slid {
    NSInteger v = lround(_slider.doubleValue);
    if (v != [prefs() integerForKey:@"limit"]) [prefs() setInteger:v forKey:@"limit"];
    [self refresh];
}
- (void)flip:(NSString *)key { [prefs() setBool:![prefs() boolForKey:key] forKey:key]; }
- (void)toggleBattery { [self flip:@"batteryOnly"]; }
- (void)toggleFront { [self flip:@"includeFront"]; }
- (void)toggleNever:(NSMenuItem *)i {
    NSMutableArray *list = [[prefs() arrayForKey:@"neverSlow"] mutableCopy] ?: [NSMutableArray new];
    if ([list containsObject:i.representedObject]) [list removeObject:i.representedObject];
    else [list addObject:i.representedObject];
    [prefs() setObject:list forKey:@"neverSlow"];
}
- (void)toggleLogin {
    SMAppService *s = SMAppService.mainAppService;
    NSError *e;
    BOOL ok = s.status == SMAppServiceStatusEnabled ? [s unregisterAndReturnError:&e] : [s registerAndReturnError:&e];
    if (!ok) [self alert:@"Couldn’t change Open at Login" text:e.localizedDescription];
}
- (void)alert:(NSString *)title text:(NSString *)text {
    [NSApp activateIgnoringOtherApps:YES];
    NSAlert *a = [NSAlert new];
    a.messageText = title;
    a.informativeText = text ?: @"";
    [a runModal];
}
@end

int main(void) {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        App *delegate = [App new];
        app.delegate = delegate;
        app.activationPolicy = NSApplicationActivationPolicyAccessory;
        [app run];
    }
}
