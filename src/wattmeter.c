// wattmeter: shows how many watts this Mac draws, and which parts and apps draw them.
//
// Component watts are measured (SMC power sensors, sampled once a second). Per-app watts
// are ESTIMATED: the CPU rail, split by each app's share of all CPU time used. macOS does not
// say which app uses how much GPU power without root, but the graphics switcher does say
// which apps are requesting the AMD GPU, and that is the costly part.
//
// Read-only and needs no root.
#include "smc.h"
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach.h>
#include <math.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

// ---- power sensors ----
enum { SYS, CPU, GPU, RAILS };
static const char *rail_key[RAILS] = { "PSTR", "PC0R", "PG0R" };

// ---- apps: cumulative CPU seconds per process, deltas summed per app ----
#define MAXP 4096
typedef struct { int pid; double cpu; char app[48]; } Proc;
typedef struct { char app[48]; double cpu; } App;
static Proc prev[MAXP], cur[MAXP];
static int nprev, ncur;
static App step[MAXP], total[MAXP];
static int nstep, ntotal;

static volatile sig_atomic_t stop;
static void on_signal(int s) { (void)s; stop = 1; }

// "/Applications/Brave Browser.app/.../Helper" -> "Brave Browser"; "/usr/sbin/foo" -> "foo"
static void app_name(const char *path, char out[48]) {
    const char *dot = path[0] == '/' ? strstr(path, ".app/") : NULL;
    if (dot) {
        const char *b = dot;
        while (b > path && b[-1] != '/') b--;
        snprintf(out, 48, "%.*s", (int)(dot - b), b);
    } else {
        const char *b = path[0] == '/' ? strrchr(path, '/') + 1 : path;
        snprintf(out, 48, "%s", b);
    }
}

// ps is setuid root, so unlike libproc it can see system processes' CPU time too.
static int read_procs(Proc *p) {
    FILE *f = popen("/bin/ps -Axo pid=,time=,comm=", "r");
    if (!f) return 0;
    char line[2048];
    int n = 0;
    while (n < MAXP && fgets(line, sizeof line, f)) {
        char t[32];
        int pid, off = 0;
        line[strcspn(line, "\n")] = 0;
        if (sscanf(line, "%d %31s %n", &pid, t, &off) < 2 || !off) continue;
        double s = 0;
        for (char *tok = strtok(t, ":"); tok; tok = strtok(NULL, ":")) s = s * 60 + atof(tok);
        p[n].pid = pid;
        p[n].cpu = s;
        app_name(line + off, p[n].app);
        n++;
    }
    pclose(f);
    return n;
}

static void add(App *a, int *n, const char *app, double cpu) {
    for (int i = 0; i < *n; i++)
        if (!strcmp(a[i].app, app)) { a[i].cpu += cpu; return; }
    if (*n >= MAXP) return;
    snprintf(a[*n].app, sizeof a->app, "%s", app);
    a[(*n)++].cpu = cpu;
}

static int by_pid(const void *a, const void *b) { return ((const Proc *)a)->pid - ((const Proc *)b)->pid; }
static int by_cpu(const void *a, const void *b) {
    double d = ((const App *)b)->cpu - ((const App *)a)->cpu;
    return (d > 0) - (d < 0);
}

static void diff_procs(void) {
    nstep = 0;
    qsort(cur, (size_t)ncur, sizeof *cur, by_pid);
    for (int i = 0; i < ncur; i++) {
        Proc *o = bsearch(&cur[i], prev, (size_t)nprev, sizeof *prev, by_pid);
        // A process started during this interval spent all its time in it.
        double d = cur[i].cpu - (o && o->cpu <= cur[i].cpu ? o->cpu : 0);
        if (d > 0) add(step, &nstep, cur[i].app, d);
    }
    memcpy(prev, cur, sizeof(Proc) * (size_t)ncur);
    nprev = ncur;
}

// All busy CPU seconds since boot, summed over cores.
static double busy_seconds(void) {
    host_cpu_load_info_data_t h;
    mach_msg_type_number_t n = HOST_CPU_LOAD_INFO_COUNT;
    if (host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, (host_info_t)&h, &n)) return 0;
    return ((double)h.cpu_ticks[CPU_STATE_USER] + h.cpu_ticks[CPU_STATE_SYSTEM] + h.cpu_ticks[CPU_STATE_NICE])
           / sysconf(_SC_CLK_TCK);
}

// ---- graphics switcher ----
// Fills `who` with the apps requesting the AMD GPU. Returns 1 if it drives the screen, 0 if not, -1 unknown.
static int read_mux(char *who, size_t len) {
    who[0] = 0;
    io_service_t s = IOServiceGetMatchingService(0, IOServiceMatching("AppleMuxControl"));
    if (!s) return -1;
    int discrete = -1;
    CFTypeRef g = IORegistryEntryCreateCFProperty(s, CFSTR("ActiveGPU"), NULL, 0);
    if (g && CFGetTypeID(g) == CFStringGetTypeID()) discrete = CFEqual(g, CFSTR("GFX0"));
    if (g) CFRelease(g);
    CFTypeRef l = IORegistryEntryCreateCFProperty(s, CFSTR("task-list"), NULL, 0);
    if (l && CFGetTypeID(l) == CFArrayGetTypeID()) {
        for (CFIndex i = 0; i < CFArrayGetCount(l); i++) {
            CFTypeRef v = CFArrayGetValueAtIndex(l, i);
            int pid = 0;
            if (CFGetTypeID(v) != CFNumberGetTypeID() || !CFNumberGetValue(v, kCFNumberIntType, &pid)) continue;
            const char *name = "?";
            for (int j = 0; j < ncur; j++) if (cur[j].pid == pid) name = cur[j].app;
            size_t n = strlen(who);
            snprintf(who + n, len - n, "%s%s (pid %d)", n ? ", " : "", name, pid);
        }
    }
    if (l) CFRelease(l);
    IOObjectRelease(s);
    return discrete;
}

static void print_apps(App *a, int n, int top, double cpu_w, double busy) {
    qsort(a, (size_t)n, sizeof *a, by_cpu);
    double listed = 0;
    for (int i = 0; i < n; i++) listed += a[i].cpu;
    if (busy < listed) busy = listed;
    if (busy <= 0) return;
    for (int i = 0; i < n && i < top; i++)
        printf("  %6.2f W  %5.1f%%  %s\n", cpu_w * a[i].cpu / busy, 100 * a[i].cpu / busy, a[i].app);
    double rest = busy - listed;
    for (int i = top; i < n; i++) rest += a[i].cpu;
    printf("  %6.2f W  %5.1f%%  (everything else, incl. kernel)\n", cpu_w * rest / busy, 100 * rest / busy);
}

static void print_rails(const double w[RAILS]) {
    printf("  TOTAL    %6.1f W\n", w[SYS]);
    printf("  CPU      %6.1f W\n", w[CPU]);
    printf("  AMD GPU  %6.1f W\n", w[GPU]);
    printf("  Rest     %6.1f W   (screen, fans, SSD, memory, Wi-Fi, losses)\n", w[SYS] - w[CPU] - w[GPU]);
}

int main(int argc, char **argv) {
    int every = 5, count = 0, top = 12, c;
    const char *csv = NULL;
    while ((c = getopt(argc, argv, "i:n:t:o:h")) != -1) {
        if (c == 'i') every = atoi(optarg);
        else if (c == 'n') count = atoi(optarg);
        else if (c == 't') top = atoi(optarg);
        else if (c == 'o') csv = optarg;
        else {
            printf("usage: wattmeter [-i seconds] [-n updates] [-t apps] [-o log.csv]\n"
                   "Runs until Ctrl-C (or -n updates), then prints the average of the whole run.\n");
            return c == 'h' ? 0 : 2;
        }
    }
    if (every < 1) every = 1;
    double x;
    if (!smc_open() || !smc_read(rail_key[SYS], &x)) { fprintf(stderr, "can't read the SMC power sensors\n"); return 1; }

    FILE *log = NULL;
    if (csv) {
        if (!(log = fopen(csv, "a"))) { perror(csv); return 1; }
        fseek(log, 0, SEEK_END);
        if (!ftell(log)) fprintf(log, "time,total_w,cpu_w,amd_gpu_w,amd_on,amd_requested_by,cpu_temp_c,fan_rpm,cpu_cap_ghz,top_app\n");
    }
    struct sigaction sa = { .sa_handler = on_signal };
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);
    bool tty = isatty(STDOUT_FILENO);

    ncur = read_procs(cur);
    diff_procs();
    double busy0 = busy_seconds(), busy_total = 0, sum[RAILS] = {0}, lo = INFINITY, hi = 0;
    int updates = 0;

    while (!stop && (!count || updates < count)) {
        double w[RAILS] = {0};
        int n = 0;
        for (; n < every && !stop; n++) {
            sleep(1);
            for (int r = 0; r < RAILS; r++) if (smc_read(rail_key[r], &x)) w[r] += x;
        }
        if (n < every) break; // interrupted mid-interval
        for (int r = 0; r < RAILS; r++) { w[r] /= n; sum[r] += w[r]; }
        lo = fmin(lo, w[SYS]);
        hi = fmax(hi, w[SYS]);
        updates++;

        ncur = read_procs(cur);
        diff_procs();
        double busy1 = busy_seconds(), busy = busy1 - busy0;
        busy0 = busy1;
        busy_total += busy;
        for (int i = 0; i < nstep; i++) add(total, &ntotal, step[i].app, step[i].cpu);

        char who[256];
        int amd = read_mux(who, sizeof who), cap = 0;
        size_t sz = sizeof cap;
        sysctlbyname("machdep.xcpm.hard_plimit_max_100mhz_ratio", &cap, &sz, NULL, 0);
        double temp = NAN, f0 = NAN, f1 = NAN;
        smc_read("TCXC", &temp);
        smc_read("F0Ac", &f0);
        smc_read("F1Ac", &f1);
        char now[32];
        time_t t = time(NULL);
        strftime(now, sizeof now, "%F %T", localtime(&t));

        if (tty) printf("\033[H\033[2J");
        printf("%s   average of the last %d s\n\n", now, every);
        print_rails(w);
        printf("\n  Screen driven by: %s%s%s\n", amd == 1 ? "AMD GPU" : amd == 0 ? "Intel graphics" : "unknown",
               !who[0] ? "" : amd == 0 ? "; AMD GPU requested but not active, by " : ", forced on by ", who);
        printf("  CPU %.0f C, capped at %.1f GHz; fans %.0f / %.0f rpm\n\n", temp, cap / 10.0, f0, f1);
        printf("  CPU power by app (estimate)\n");
        print_apps(step, nstep, top, w[CPU], busy);
        printf("\n");
        fflush(stdout);
        if (log) {
            fprintf(log, "%s,%.2f,%.2f,%.2f,%d,\"%s\",%.1f,%.0f,%.1f,\"%s\"\n", now, w[SYS], w[CPU], w[GPU],
                    amd, who, temp, f0, cap / 10.0, nstep ? step[0].app : "");
            fflush(log);
        }
    }
    if (updates) {
        for (int r = 0; r < RAILS; r++) sum[r] /= updates;
        printf("\n==== Average over %d s (total ranged %.1f to %.1f W) ====\n\n", updates * every, lo, hi);
        print_rails(sum);
        printf("\n  CPU power by app (estimate)\n");
        print_apps(total, ntotal, top, sum[CPU], busy_total);
    }
    if (log) fclose(log);
    return 0;
}
