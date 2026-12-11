// Wattage: menu bar app. Shows power draw, and keeps separate settings for battery and power adapter.
//
// Graphics mode and Low Power Mode are macOS settings, stored by macOS for each power source.
// Changing them needs root, so a sudoers rule (installed once, with a password) allows exactly
// the eight pmset commands in kRule. This app never runs as root.
//
// The average limit is SOFT. macOS offers no CPU power cap on Intel Macs, so while the one-minute
// average is over the limit, this slows the busiest app by running it in background mode.
#import <Cocoa/Cocoa.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <ServiceManagement/ServiceManagement.h>
#import <libproc.h>
#import "smc.h"

static const CGFloat W = 270, PAD = 16;
enum { LIMIT_MIN = 10, LIMIT_OFF = 41, SAMPLES = 12, SAMPLE_S = 5, SETTLE_S = 30 };

static double watts(const char *key) { double v; return smc_read(key, &v) ? v : 0; }

static BOOL twoGPUs(void) {
    io_service_t s = IOServiceGetMatchingService(0, IOServiceMatching("AppleMuxControl"));
    if (s) IOObjectRelease(s);
    return s != 0;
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
// The two power sources. Also the suffix of each one's preference keys.
static NSString *const kBattery = @"battery", *const kAdapter = @"adapter";
static NSString *powerSource(void) { return onBattery() ? kBattery : kAdapter; }

// macOS's own battery estimate, "3h 10min". It has none for a minute or two after unplugging.
static NSString *timeText(CFTimeInterval s) {
    if (s < 0) return @"Estimating…";
    long min = lround(s / 60);
    return min < 60 ? [NSString stringWithFormat:@"%ldmin", min] : [NSString stringWithFormat:@"%ldh %ldmin", min / 60, min % 60];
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
    NSMenuItem *_login;
    NSSegmentedControl *_source;           // whose settings the menu shows
    NSButton *_intel, *_lowPower, *_front; // _intel and _lowPower are nil if this Mac lacks the setting
    NSDictionary<NSString *, NSDictionary *> *_pm; // power source -> macOS's power settings
    NSString *_lastSource;
    NSTextField *_power, *_timeLeft, *_now, *_avg, *_cpu, *_amd, *_rest, *_screen, *_limitText, *_status;
    NSSlider *_slider;
    NSTimer *_timer;
    BOOL _menuOpen, _asking;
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
    [prefs() registerDefaults:@{ @"limit.battery": @(LIMIT_OFF), @"limit.adapter": @(LIMIT_OFF) }];
    _queue = dispatch_queue_create("local.wattage.policy", DISPATCH_QUEUE_SERIAL);
    _order = [NSMutableArray new];
    _slowed = [NSMutableDictionary new];
    [self setSlow:NO pids:[prefs() arrayForKey:@"slowedPids"]]; // left over from a crash
    [prefs() removeObjectForKey:@"slowedPids"];

    _item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    _item.button.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    NSImage *img = [NSImage imageWithSystemSymbolName:@"bolt" accessibilityDescription:@"Power draw"];
    img.template = YES;
    _item.button.image = img;
    _item.button.imagePosition = NSImageLeft;
    _pm = [App powerSettings];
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
- (NSButton *)check:(NSString *)title action:(SEL)a in:(NSView *)v y:(CGFloat)y {
    NSButton *b = [NSButton checkboxWithTitle:title target:self action:a];
    b.frame = NSMakeRect(PAD - 2, y, W - 2 * PAD, 20);
    [v addSubview:b];
    return b;
}
- (void)addView:(NSView *)v {
    NSMenuItem *i = [NSMenuItem new];
    i.view = v;
    [_menu addItem:i];
}

- (void)buildMenu {
    _menu = [NSMenu new];
    _menu.delegate = self;
    BOOL gpus = twoGPUs();
    NSArray *names = gpus ? @[ @"", @"Now", @"1-minute average", @"CPU", @"AMD GPU", @"Everything else", @"Screen runs on" ]
                          : @[ @"", @"Now", @"1-minute average", @"CPU", @"Everything else" ];
    CGFloat h = names.count * 21 + 8;
    NSView *stats = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, W, h)];
    NSMutableArray<NSTextField *> *f = [NSMutableArray new];
    for (NSUInteger i = 0; i < names.count; i++) {
        CGFloat y = h - 4 - 21 * (CGFloat)(i + 1) + 1;
        NSTextField *l = [self label:names[i] in:stats y:y right:NO];
        if (i == 0) { _power = l; l.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold]; }
        [f addObject:[self label:@"–" in:stats y:y right:YES]];
    }
    _timeLeft = f[0]; _now = f[1]; _avg = f[2]; _cpu = f[3]; _rest = f[gpus ? 5 : 4];
    if (gpus) { _amd = f[4]; _screen = f[6]; }
    [self addView:stats];
    [_menu addItem:NSMenuItem.separatorItem];

    BOOL lowPower = _pm[kAdapter][@"lowpowermode"] != nil;
    CGFloat y = 124 + 24 * (1 + gpus + lowPower);
    NSView *box = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, W, y)];
    _source = [NSSegmentedControl segmentedControlWithLabels:@[ @"Battery", @"Power Adapter" ]
                                                trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(refresh)];
    _source.segmentDistribution = NSSegmentDistributionFillEqually;
    _source.frame = NSMakeRect(PAD, y -= 32, W - 2 * PAD, 24);
    _source.accessibilityLabel = @"Settings for";
    [box addSubview:_source];
    [self label:@"Average limit" in:box y:y -= 28 right:NO];
    _limitText = [self label:@"" in:box y:y right:YES];
    _slider = [NSSlider sliderWithValue:LIMIT_OFF minValue:LIMIT_MIN maxValue:LIMIT_OFF target:self action:@selector(slid)];
    _slider.frame = NSMakeRect(PAD, y -= 26, W - 2 * PAD, 22);
    _slider.accessibilityLabel = @"Average power limit";
    [box addSubview:_slider];
    _status = [self label:@"" in:box y:y -= 22 right:NO];
    _status.frame = NSMakeRect(PAD, y, W - 2 * PAD, 16);
    _status.font = [NSFont systemFontOfSize:11];
    _status.textColor = NSColor.secondaryLabelColor;
    _status.lineBreakMode = NSLineBreakByTruncatingTail;
    y -= 6;
    _front = [self check:@"Also slow the app in use" action:@selector(toggleFront) in:box y:y -= 24];
    if (lowPower) _lowPower = [self check:@"Low Power Mode" action:@selector(toggleLowPower) in:box y:y -= 24];
    if (gpus) _intel = [self check:@"Intel graphics only" action:@selector(toggleIntel) in:box y:y -= 24];
    [self addView:box];
    [_menu addItem:NSMenuItem.separatorItem];

    _never = [NSMenu new];
    [_menu addItemWithTitle:@"Never Slow" action:nil keyEquivalent:@""].submenu = _never;
    [_menu addItem:NSMenuItem.separatorItem];

    if (@available(macOS 13.0, *)) _login = [self add:@"Open at Login" action:@selector(toggleLogin) to:_menu];
    [_menu addItemWithTitle:@"Quit Wattage" action:@selector(terminate:) keyEquivalent:@"q"];
}

- (void)menuWillOpen:(NSMenu *)m {
    _menuOpen = YES;
    _pm = [App powerSettings];
    _source.selectedSegment = onBattery() ? 0 : 1;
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
    BOOL battery = onBattery();
    _power.stringValue = battery ? @"Battery" : @"Power Adapter";
    _timeLeft.stringValue = battery ? timeText(IOPSGetTimeRemainingEstimate()) : @"";
    _now.stringValue = [NSString stringWithFormat:@"%.1f W", total];
    _avg.stringValue = [NSString stringWithFormat:@"%.1f W", [self averageOf:SAMPLES]];
    _cpu.stringValue = [NSString stringWithFormat:@"%.1f W", cpu];
    _amd.stringValue = [NSString stringWithFormat:@"%.1f W", amd];
    _rest.stringValue = [NSString stringWithFormat:@"%.1f W", MAX(0, total - cpu - amd)];
    _screen.stringValue = activeGraphics();
    if (@available(macOS 13.0, *)) _login.state = SMAppService.mainAppService.status == SMAppServiceStatusEnabled;

    NSString *src = [self editing];
    _front.state = [self slowsFront:src];
    _lowPower.state = [_pm[src][@"lowpowermode"] isEqual:@"1"];
    _intel.state = [_pm[src][@"gpuswitch"] isEqual:@"0"];
    NSInteger limit = [self limit:src];
    if (_slider.integerValue != limit) _slider.integerValue = limit;
    _limitText.stringValue = limit >= LIMIT_OFF ? @"Off" : [NSString stringWithFormat:@"%ld W", limit];
    NSMutableArray *names = [NSMutableArray new];
    for (NSString *p in _order) [names addObject:p.lastPathComponent.stringByDeletingPathExtension];
    _status.stringValue = limit >= LIMIT_OFF ? @"Drag left to hold average draw down."
        : ![src isEqual:powerSource()] ? ([src isEqual:kBattery] ? @"Used on battery." : @"Used when plugged in.")
        : names.count ? [@"Slowing " stringByAppendingString:[names componentsJoinedByString:@", "]]
        : [self averageOf:SAMPLES] > limit ? @"Over the limit, looking for an app to slow." : @"Under the limit.";
}

#pragma mark Average limit

- (NSString *)editing { return _source.selectedSegment == 0 ? kBattery : kAdapter; }
- (NSInteger)limit:(NSString *)src { return [prefs() integerForKey:[@"limit." stringByAppendingString:src]]; }
- (BOOL)slowsFront:(NSString *)src { return [prefs() boolForKey:[@"front." stringByAppendingString:src]]; }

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
    NSString *src = powerSource();
    NSInteger limit = [self limit:src];
    if (![src isEqual:_lastSource]) { // plugged in or unplugged: start over
        [self releaseAll];
        _cpuTime = nil;
        _lastSource = src;
    }
    if (limit >= LIMIT_OFF) { [self releaseAll]; _cpuTime = nil; return; }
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
        if (a.active && ![self slowsFront:src]) continue;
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
    if ([self slowsFront:powerSource()]) return;
    for (NSRunningApplication *a in [self regularApps])
        if (a.active && _slowed[a.bundleURL.path]) [self release:a.bundleURL.path];
}

- (void)slow:(NSString *)app pids:(NSSet *)pids {
    if (!_slowed[app]) { _slowed[app] = [NSMutableSet new]; [_order addObject:app]; NSLog(@"slowing %@", app); }
    [_slowed[app] unionSet:pids];
    [self setSlow:YES pids:pids.allObjects];
    [self saveSlowed];
}
- (void)release:(NSString *)app {
    NSLog(@"releasing %@", app);
    [self setSlow:NO pids:_slowed[app].allObjects];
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

// Slowed processes run in macOS's background mode, at its most economical tier. How much that slows
// them is up to macOS: 30 to 70% in testing. It lowers their speed, not always their CPU percentage.
- (void)setSlow:(BOOL)slow pids:(NSArray *)pids {
    if (!pids.count) return;
    NSMutableArray *args = [@[ @"-c", @"f=$1; t=$2; shift 2; for p; do /usr/sbin/taskpolicy $f -t $t -l $t -p $p; done", @"sh",
                              slow ? @"-b" : @"-B", slow ? @"5" : @"0" ] mutableCopy];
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

#pragma mark macOS power settings

// pmset -g custom, as power source -> setting -> value
+ (NSDictionary *)powerSettings {
    NSTask *t = [NSTask new];
    NSPipe *pipe = [NSPipe pipe];
    t.executableURL = [NSURL fileURLWithPath:@"/usr/bin/pmset"];
    t.arguments = @[ @"-g", @"custom" ];
    t.standardOutput = pipe;
    t.standardError = NSFileHandle.fileHandleWithNullDevice;
    if (![t launchAndReturnError:nil]) return @{};
    NSData *data = [pipe.fileHandleForReading readDataToEndOfFile];
    [t waitUntilExit];
    NSMutableDictionary *out = [NSMutableDictionary new], *section = nil;
    for (NSString *line in [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] componentsSeparatedByString:@"\n"]) {
        NSString *src = [line hasPrefix:@"Battery Power"] ? kBattery : [line hasPrefix:@"AC Power"] ? kAdapter : nil;
        if (src) { out[src] = section = [NSMutableDictionary new]; continue; }
        NSArray *w = [[line componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet]
                        filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]];
        if (w.count >= 2) section[w[0]] = w[1];
    }
    return out;
}

- (void)setPower:(NSString *)key to:(int)value {
    NSString *flag = [[self editing] isEqual:kBattery] ? @"-b" : @"-c";
    NSArray *cmd = @[ @"-n", @"/usr/bin/pmset", flag, key, [NSString stringWithFormat:@"%d", value] ];
    if ([App run:@"/usr/bin/sudo" args:cmd] == 0) {
        _pm = [App powerSettings];
        [self refresh];
        return;
    }
    [self afterMenu:^{
        [self installRule:^{
            if ([App run:@"/usr/bin/sudo" args:cmd] != 0)
                [self alert:@"Couldn’t change the setting" text:@"macOS didn’t accept the change."];
            self->_pm = [App powerSettings];
            [self refresh];
        }];
    }];
}

// An open menu holds on to the keyboard, so dialogs must wait until it's really gone. The main
// queue isn't enough: it also runs while a menu is open. The default run loop mode doesn't.
- (void)afterMenu:(dispatch_block_t)block {
    [_menu cancelTracking];
    [self performSelector:@selector(runBlock:) withObject:[block copy] afterDelay:0.3 inModes:@[ NSDefaultRunLoopMode ]];
}
- (void)runBlock:(dispatch_block_t)block { block(); }

- (void)toggleLowPower { [self setPower:@"lowpowermode" to:_lowPower.state == NSControlStateValueOn]; }
- (void)toggleIntel {
    if (_intel.state != NSControlStateValueOn) { [self setPower:@"gpuswitch" to:2]; return; }
    if (!externalDisplay()) { [self setPower:@"gpuswitch" to:0]; return; }
    NSInteger segment = _source.selectedSegment;
    [self afterMenu:^{
        NSAlert *a = [NSAlert new];
        a.messageText = @"Use Intel graphics only?";
        a.informativeText = @"External displays need the AMD GPU and may go dark.";
        [a addButtonWithTitle:@"Cancel"];
        [a addButtonWithTitle:@"Use Intel Only"];
        [NSApp activateIgnoringOtherApps:YES];
        if ([a runModal] != NSAlertSecondButtonReturn) return;
        self->_source.selectedSegment = segment;
        [self setPower:@"gpuswitch" to:0];
    }];
}

static NSString *const kRule = @"NOPASSWD: "
    @"/usr/bin/pmset -b gpuswitch 0, /usr/bin/pmset -b gpuswitch 2, /usr/bin/pmset -c gpuswitch 0, /usr/bin/pmset -c gpuswitch 2, "
    @"/usr/bin/pmset -b lowpowermode 0, /usr/bin/pmset -b lowpowermode 1, /usr/bin/pmset -c lowpowermode 0, /usr/bin/pmset -c lowpowermode 1";

// The rule is checked under a name sudo ignores (it contains a dot) before it goes live.
// osascript asks for the password, so this app stays responsive and doesn't compete for the keyboard.
- (void)installRule:(dispatch_block_t)done {
    if (_asking) return;
    NSString *src = [NSString stringWithFormat:
        @"do shell script \"t=/etc/sudoers.d/wattage.new; /bin/mkdir -p /etc/sudoers.d && "
        @"echo '#%d ALL=(root) %@' > $t && "
        @"/usr/sbin/chown root:wheel $t && /bin/chmod 0440 $t && /usr/sbin/visudo -cf $t && "
        @"/bin/mv -f $t /etc/sudoers.d/wattage || { /bin/rm -f $t; exit 1; }\" "
        @"with prompt \"Wattage needs permission once to change power settings.\" with administrator privileges", getuid(), kRule];
    NSTask *t = [NSTask new];
    NSPipe *err = [NSPipe pipe];
    t.executableURL = [NSURL fileURLWithPath:@"/usr/bin/osascript"];
    t.arguments = @[ @"-e", src ];
    t.standardOutput = NSFileHandle.fileHandleWithNullDevice;
    t.standardError = err;
    t.terminationHandler = ^(NSTask *task) {
        NSString *text = [[NSString alloc] initWithData:[err.fileHandleForReading readDataToEndOfFile] encoding:NSUTF8StringEncoding];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_asking = NO;
            if (task.terminationStatus == 0) done();
            else if (![text containsString:@"-128"]) [self alert:@"Couldn’t set up power settings" text:text]; // -128 = cancelled
        });
    };
    _asking = [t launchAndReturnError:nil];
}

#pragma mark Actions

- (void)slid {
    [prefs() setInteger:lround(_slider.doubleValue) forKey:[@"limit." stringByAppendingString:[self editing]]];
    [self refresh];
}
- (void)toggleFront { [prefs() setBool:_front.state == NSControlStateValueOn forKey:[@"front." stringByAppendingString:[self editing]]]; }
- (void)toggleNever:(NSMenuItem *)i {
    NSMutableArray *list = [[prefs() arrayForKey:@"neverSlow"] mutableCopy] ?: [NSMutableArray new];
    if ([list containsObject:i.representedObject]) [list removeObject:i.representedObject];
    else [list addObject:i.representedObject];
    [prefs() setObject:list forKey:@"neverSlow"];
}
- (void)toggleLogin {
    if (@available(macOS 13.0, *)) {
        SMAppService *s = SMAppService.mainAppService;
        NSError *e;
        BOOL ok = s.status == SMAppServiceStatusEnabled ? [s unregisterAndReturnError:&e] : [s registerAndReturnError:&e];
        if (!ok) [self alert:@"Couldn’t change Open at Login" text:e.localizedDescription];
    }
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
