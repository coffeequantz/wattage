// Minimal AppleSMC client (Intel Macs). Reading works as any user; writing needs root.
#ifndef SMC_H
#define SMC_H
#include <IOKit/IOKitLib.h>
#include <stdbool.h>
#include <string.h>

typedef struct {
    UInt32 key;
    struct { UInt8 major, minor, build, reserved; UInt16 release; } vers;
    struct { UInt16 version, length; UInt32 cpu, gpu, mem; } limits;
    struct { UInt32 size, type; UInt8 attr; } info;
    UInt8 result, status, command;
    UInt32 data32;
    UInt8 bytes[32];
} SMCParam;
_Static_assert(sizeof(SMCParam) == 80, "layout must match the AppleSMC driver");

enum { SMC_READ = 5, SMC_WRITE = 6, SMC_KEYINFO = 9 };
static io_connect_t smc_conn;

static inline bool smc_open(void) {
    io_service_t s = IOServiceGetMatchingService(0, IOServiceMatching("AppleSMC"));
    if (!s) return false;
    kern_return_t r = IOServiceOpen(s, mach_task_self(), 0, &smc_conn);
    IOObjectRelease(s);
    return r == KERN_SUCCESS;
}

static inline bool smc_call(SMCParam *p) {
    SMCParam out = {0};
    size_t n = sizeof out;
    if (IOConnectCallStructMethod(smc_conn, 2, p, sizeof *p, &out, &n) != KERN_SUCCESS || out.result)
        return false;
    out.key = p->key;
    *p = out;
    return true;
}

static inline bool smc_info(const char *key, SMCParam *p) {
    *p = (SMCParam){ .command = SMC_KEYINFO,
        .key = (UInt32)key[0] << 24 | (UInt32)key[1] << 16 | (UInt32)key[2] << 8 | (UInt32)key[3] };
    return smc_call(p) && p->info.size <= sizeof p->bytes;
}

static inline bool smc_read(const char *key, double *out) {
    SMCParam i;
    if (!smc_info(key, &i)) return false;
    SMCParam p = { .key = i.key, .command = SMC_READ, .info.size = i.info.size };
    if (!smc_call(&p)) return false;
    float f;
    switch (i.info.type) {
        case 'flt ': memcpy(&f, p.bytes, 4); *out = f; return true;
        case 'sp78': *out = (SInt8)p.bytes[0] + p.bytes[1] / 256.0; return true;
        case 'ui8 ': *out = p.bytes[0]; return true;
    }
    return false;
}

static inline bool smc_write(const char *key, double v) {
    SMCParam i;
    if (!smc_info(key, &i)) return false;
    SMCParam p = { .key = i.key, .command = SMC_WRITE, .info.size = i.info.size };
    float f = (float)v;
    switch (i.info.type) {
        case 'flt ': memcpy(p.bytes, &f, 4); break;
        case 'ui8 ': p.bytes[0] = (UInt8)v; break;
        default: return false;
    }
    return smc_call(&p);
}
#endif
