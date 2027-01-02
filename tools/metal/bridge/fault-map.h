// SPDX-License-Identifier: GPL-3.0-or-later
// WINMAC_GPU_FAULT_MAP=1 (off unless set, for whoever looks for a page fault of the GPU): what lies at the address. Metal only says that an order failed, and macOS' own report of it (gpuEvent-*.ips) only names an
// address. Some seconds after a failure these reports are read here, and each address is looked for among all that the bridge holds in its residency set, and among the last FM_GONE things it took out of there, with
// the time that was. So the log says whether it was ours, still held, taken out too early, or nothing the bridge ever had. Nothing is sent anywhere, and nothing is changed for the GPU.
// What MetalFX makes for itself and the window's own pictures are in residency sets of theirs: those are looked through as well (fm_theirs), and named as such.
// The addresses of textures and heaps come from methods Metal does not document: they are asked for only if they are there, and only here.
#pragma once
#include <dirent.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <sys/stat.h>

enum { FM_GONE = 8192, FM_FILES = 48, FM_LINES = 200 };
#define FM_WAIT 4.0                                 // s until macOS has written its report
struct fm_place { u64 at, size; char what[56]; const char *whose; };     // whose: nil for our own
static struct fm_gone { struct fm_place p; double when; } fm_gone[FM_GONE];      // under fm_lock
static unsigned fm_gone_n;
static os_unfair_lock fm_lock = OS_UNFAIR_LOCK_INIT;
static _Atomic int fm_asked;                        // a look is on its way

static int fm_on(void)
{
    static int on = -1;
    if (on < 0) { const char *e = getenv("WINMAC_GPU_FAULT_MAP"); on = e && !strcmp(e, "1"); }
    return on;
}
static double fm_now(void) { return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9; }
// Where it lies for the GPU. 0: nobody knows.
static int fm_where(id a, struct fm_place *p)
{
    memset(p, 0, sizeof *p);
    if (![a respondsToSelector:@selector(gpuAddress)]) return 0;
    p->at = ((u64 (*)(id, SEL))objc_msgSend)(a, @selector(gpuAddress));
    p->size = [(id<MTLAllocation>)a allocatedSize];
    NSString *label = [a respondsToSelector:@selector(label)] ? [a label] : nil;
    if ([a conformsToProtocol:@protocol(MTLTexture)]) {
        id<MTLTexture> t = a;
        snprintf(p->what, sizeof p->what, "texture %lux%lu format %lu %.20s", (unsigned long)t.width, (unsigned long)t.height, (unsigned long)t.pixelFormat, label.UTF8String ?: "");
    } else snprintf(p->what, sizeof p->what, "%s %.30s", [a conformsToProtocol:@protocol(MTLHeap)] ? "heap" : [a conformsToProtocol:@protocol(MTLBuffer)] ? "buffer" : object_getClassName(a), label.UTF8String ?: "");
    return p->at != 0;
}
// It leaves the residency set, or is asked to: from unresident().
static void fm_leaves(id a)
{
    if (!fm_on() || !a) return;
    struct fm_gone g = { .when = fm_now() };
    if (!fm_where(a, &g.p)) return;
    os_unfair_lock_lock(&fm_lock);
    fm_gone[fm_gone_n++ % FM_GONE] = g;
    os_unfair_lock_unlock(&fm_lock);
}
// The address in one of macOS' reports, 0: there is none in it. `read`: whether it was read from and not written to.
static u64 fm_address(const char *report, int *read)
{
    const char *fault = strstr(report, "\"bif0_fault\"");
    const char *end = fault ? strchr(fault, '}') : NULL, *at = fault ? strstr(fault, "\"address\"") : NULL, *is = fault ? strstr(fault, "\"is_read\"") : NULL;
    if (!end || !at || at > end || !(at = strchr(at, ':'))) return 0;
    *read = is && is < end && (is = strchr(is, ':')) && !strncmp(is + 1 + strspn(is + 1, " "), "true", 4);
    return strtoull(at + 1, NULL, 10);
}
// One address against all of that: a line for each thing it lies in. Returns how many.
static int fm_look(u64 address, const struct fm_place *held, int n, double now, char *line, size_t room)
{
    int found = 0;
    size_t at = 0;
    line[0] = 0;
    for (int i = 0; i < n; i++) if (address >= held[i].at && address - held[i].at < held[i].size) {
        if (at < room) at += (size_t)snprintf(line + at, room - at, "%s in %s at %llx + %llx of %llx, which is in %s%s", found ? ";" : "", held[i].what, held[i].at, address - held[i].at, held[i].size,
                                                       held[i].whose ? "the set of " : "the residency set", held[i].whose ?: "");
        found++;
    }
    os_unfair_lock_lock(&fm_lock);
    const unsigned all = fm_gone_n < FM_GONE ? fm_gone_n : FM_GONE;
    int told = 0;
    for (unsigned i = 1; i <= all; i++) {           // the last one first
        const struct fm_gone *g = &fm_gone[(fm_gone_n - i) % FM_GONE];
        if (address < g->p.at || address - g->p.at >= g->p.size) continue;
        if (told++ < 3 && at < room) at += (size_t)snprintf(line + at, room - at, "%s in %s at %llx + %llx of %llx, which was taken out of it %.2f s before this look", found ? ";" : "", g->p.what, g->p.at, address - g->p.at, g->p.size, now - g->when);
        found++;
    }
    os_unfair_lock_unlock(&fm_lock);
    if (!found) snprintf(line, room, " in nothing the bridge holds or has taken out of its residency set lately");
    return found;
}
// On a queue of its own. `since`: reports older than that are of no interest.
static void fm_reads(const char *folder, time_t since, const struct fm_place *held, int n)
{
    static char seen[FM_FILES][80];                 // one look at a time (fm_asked)
    static int seen_n, lines;
    DIR *d = opendir(folder);
    if (!d) { fprintf(stderr, "winmac_metal: GPU fault map: %s cannot be read\n", folder); return; }
    int reports = 0;
    for (struct dirent *f; (f = readdir(d)) && lines < FM_LINES;) {
        if (strncmp(f->d_name, "gpuEvent-", 9)) continue;
        int known = 0;
        for (int i = 0; i < FM_FILES && i < seen_n; i++) known |= !strncmp(seen[i], f->d_name, sizeof seen[i] - 1);
        char path[1024], *text = NULL;
        struct stat s;
        snprintf(path, sizeof path, "%s/%s", folder, f->d_name);
        if (known || stat(path, &s) || s.st_mtime < since || s.st_size > 1 << 20) continue;
        FILE *in = fopen(path, "r");
        if (!in) continue;
        text = calloc(1, (size_t)s.st_size + 1);
        if (text) fread(text, 1, (size_t)s.st_size, in);
        fclose(in);
        snprintf(seen[seen_n++ % FM_FILES], sizeof seen[0], "%s", f->d_name);
        int read = 0;
        const u64 address = text ? fm_address(text, &read) : 0;
        free(text);
        reports++;
        char line[900];
        if (address) fm_look(address, held, n, fm_now(), line, sizeof line);
        fprintf(stderr, "winmac_metal: GPU fault map: %s: %s%llx,%s\n", f->d_name, address ? read ? "read from " : "written to " : "no address ", address, address ? line : "");
        lines++;
    }
    closedir(d);
    if (!reports) fprintf(stderr, "winmac_metal: GPU fault map: macOS has written no new report in %s\n", folder);
}
// The residency sets that somebody else keeps: `of` is one, or a thing of MetalFX's that has one in it. Its variables are only looked at, and only those that hold an object.
static void fm_theirs(id of, const char *whose, NSMutableArray *things, NSMutableArray *names)
{
    if (!of) return;
    NSString *const name = [NSString stringWithUTF8String:whose];
    void (^adds)(id<MTLResidencySet>) = ^(id<MTLResidencySet> set) { for (id a in set.allAllocations) { [things addObject:a]; [names addObject:name]; } };
    if ([of conformsToProtocol:@protocol(MTLResidencySet)]) { adds(of); return; }
    for (Class c = object_getClass(of); c && c != NSObject.class; c = class_getSuperclass(c)) {
        unsigned n = 0;
        Ivar *const all = class_copyIvarList(c, &n);
        for (unsigned i = 0; i < n; i++) {
            const char *const type = ivar_getTypeEncoding(all[i]);
            id const x = type && type[0] == '@' ? object_getIvar(of, all[i]) : nil;
            if ([x conformsToProtocol:@protocol(MTLResidencySet)]) adds(x);
        }
        free(all);
    }
}
static void (*fm_others)(NSMutableArray *things, NSMutableArray *names);        // mtl4-fx.h: whose those are. On any thread, seconds after a failure
static void fm_failed(id<MTLResidencySet> set, os_unfair_lock *lock)
{
    if (!fm_on() || atomic_exchange(&fm_asked, 1)) return;
    const time_t since = time(NULL) - 2;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(FM_WAIT * 1e9)), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            atomic_store(&fm_asked, 0);             // what fails from here on asks for a look of its own
            static os_unfair_lock one = OS_UNFAIR_LOCK_INIT;
            os_unfair_lock_lock(lock);
            NSArray *const all = set.allAllocations;
            os_unfair_lock_unlock(lock);
            NSMutableArray *const things = [NSMutableArray new], *const names = [NSMutableArray new];
            if (fm_others) fm_others(things, names);
            struct fm_place *const held = calloc(all.count + things.count + 1, sizeof *held);
            int n = 0;
            for (id a in all) n += held && fm_where(a, &held[n]);
            const int ours = n;
            for (NSUInteger i = 0; held && i < things.count; i++) if (fm_where(things[i], &held[n])) held[n++].whose = [names[i] UTF8String];
            fprintf(stderr, "winmac_metal: GPU fault map: %d of the %lu things in the residency set tell where they lie, and %d of %lu of MetalFX and the window\n", ours, (unsigned long)all.count, n - ours, (unsigned long)things.count);
            os_unfair_lock_lock(&one);
            fm_reads("/Library/Logs/DiagnosticReports", since, held, n);
            os_unfair_lock_unlock(&one);
            free(held);
        }
    });
}
