// The layer's drawn sheets: the settings menu (F10) and the full statistics panel (crates/winmac-gpu/src/overlay/sheet.rs).
// The PE side says what stands where, in points; here Core Graphics and Core Text draw it into a picture, on a queue of its
// own, and the present lays that over the game's picture with its alpha. So text is the Mac's own font and sharp at every
// window size, and the presenting thread only hands the list over.
// The panel of the performance advisor is still a finished picture of the PE side's (`panel` in tools/macos/metal-bridge.sh).
// Included once, ahead of `panel`, whose ops from 4 on are sheet_op's:
//   op 4: sheet `slot` (0 the menu, 1 the statistics) is the list at `pixels`, `pitch` bytes, `width` x `height` points large;
//         `value`: its size in percent; `place` and `inset`: how far across and down it stands, in percent of the room there
//         is beside it, and one more; 0: its usual place. These three for the statistics only.
//   op 5: sheet `slot` shows nothing.
//   op 6: what the player did to the statistics with the mouse, once: `ok` 1, and `value`, `place` and `inset` as in op 4.
//   op 7: struct sheet_numbers at `pixels` is filled in.
#pragma once
#import <CoreText/CoreText.h>
#include <libproc.h>
#include <sys/resource.h>
#include <sys/sysctl.h>

enum { SHEETS = 2, SHEET_RING = 4 };
enum { SH_FILL = 1, SH_STROKE = 2, SH_TEXT = 3, SH_RING = 4, SH_GRAPH = 5, SH_CLIP = 6, SH_LINE = 7, SH_EDGE = 8 };
enum { SH_CENTRE = 1, SH_RIGHT = 2, SH_BOLD = 4, SH_HEAVY = 8, SH_WRAP = 16 };
// The same in overlay/sheet.rs. `at` and `len`: the text's bytes or the graph's floats, after the last entry.
struct sheet_item { uint32_t kind, colour; float x, y, w, h, r; uint32_t style, at, len; };
struct sheet_list { uint32_t count, tail; struct sheet_item items[]; };

struct sheet_state {
    id<MTLTexture> ring[SHEET_RING]; // a changed picture takes the next one: a present on its way keeps the one before
    unsigned next;
    id<MTLTexture> shown;
    float w, h;             // points
    float full;             // points wide it stands in the window at 100 percent
    _Atomic u64 asked;      // the newest picture wanted, or hidden; an older one still being drawn is thrown away
    CGRect at;              // where it was last laid, in the window's points from its top left corner
    CGRect in;              // the picture it was laid on, in the same points
};
static struct sheet_state sheets[SHEETS];
static os_unfair_lock sheet_lock = OS_UNFAIR_LOCK_INIT;
static _Atomic int sheets_shown;
static _Atomic CGSize sheet_picture;      // the game's picture in the window, in points, as last shown; the presenting thread's
static _Atomic int sheet_percent = 100;   // the statistics' size
// Where they stand in the room beside them, 0 (left, top) to 1 (right, bottom); below 0: the usual place. As a part of the
// room and not in points the place is inside the picture in every window and at every size.
static _Atomic float sheet_across = -1, sheet_down = -1;
// What holds the three above: nobody, the mouse, or op 6, which has not told yet what the mouse did. Until then the PE side
// has the values from before the drag, and op 4, which comes twice a second, must not bring them back.
enum { SHEET_FREE, SHEET_HELD, SHEET_TO_TELL };
static _Atomic int sheet_hand = SHEET_FREE;
static _Atomic u64 sheet_in, sheet_out;   // the upscaler's sizes, width << 32 | height
static void sheet_scaler(u64 in_w, u64 in_h, u64 out_w, u64 out_h)
{
    atomic_store_explicit(&sheet_in, in_w << 32 | in_h, memory_order_relaxed);
    atomic_store_explicit(&sheet_out, out_w << 32 | out_h, memory_order_relaxed);
}

static const float SHEET_TOP = 60.0f, SHEET_SIDE = 20.0f, SHEET_EDGE = 8.0f, SHEET_LEAST = 50.0f, SHEET_MOST = 150.0f;

// Points of the window for a point of the sheet: as designed on a window up to 900 points high, larger with it from there,
// smaller where it would not fit.
static float sheet_fit(CGSize window, float w, float h, float percent)
{
    float k = fmaxf(1.0f, (float)window.height / 900.0f) * percent / 100.0f;
    k = fminf(k, ((float)window.width - 2 * SHEET_SIDE) / w);
    return fmaxf(0.2f, fminf(k, ((float)window.height - SHEET_TOP - 12.0f) / h));
}

// In from the window's sides: on an ultrawide screen the sheets stay in the 16:9 middle.
static float sheet_side(CGSize window)
{
    return fmaxf(SHEET_SIDE, ((float)window.width - (float)window.height * 16.0f / 9.0f) * 0.5f + SHEET_SIDE);
}

static CGRect sheet_rect(int slot, CGSize window, float w, float h)
{
    float k = sheet_fit(window, w, h, slot == 1 ? (float)atomic_load(&sheet_percent) : 100.0f), side = sheet_side(window);
    side = fmaxf(SHEET_SIDE, fminf(side, (float)window.width - w * k - SHEET_SIDE));
    CGRect r = CGRectMake(slot == 1 ? window.width - side - w * k : side, SHEET_TOP, w * k, h * k);
    float across = atomic_load(&sheet_across), down = atomic_load(&sheet_down);
    if (slot == 1 && across >= 0) r.origin.x = SHEET_EDGE + fminf(across, 1) * fmax(0, window.width - r.size.width - 2 * SHEET_EDGE);
    if (slot == 1 && down >= 0) r.origin.y = SHEET_EDGE + fminf(down, 1) * fmax(0, window.height - r.size.height - 2 * SHEET_EDGE);
    return r;
}

// The part of the room beside something `size` long in `all` that puts it at `at`.
static float sheet_part(double at, double size, double all)
{
    double room = all - size - 2 * SHEET_EDGE;
    return room > 0 ? (float)fmin(fmax((at - SHEET_EDGE) / room, 0), 1) : 0;
}

// A place as the PE side has it, in whole percent and one more; 0: the usual one.
static u64 sheet_place_out(float part) { return part < 0 ? 0 : (u64)lroundf(part * 100) + 1; }
static void sheet_place_in(_Atomic float *part, u64 given)
{
    // The mouse is finer than a percent: what it made stays as it is where it comes back rounded.
    if (sheet_place_out(atomic_load(part)) != given) atomic_store(part, given ? (float)(given - 1) / 100.0f : -1.0f);
}

// MARK: drawing

static NSFont *sheet_font(float size, uint32_t style)
{
    NSFontWeight weight = style & SH_HEAVY ? NSFontWeightBold : style & SH_BOLD ? NSFontWeightSemibold : NSFontWeightRegular;
    return [NSFont monospacedDigitSystemFontOfSize:size weight:weight];
}

static void sheet_colour(CGContextRef c, uint32_t v, int stroke)
{
    CGFloat r = (v & 255) / 255.0, g = (v >> 8 & 255) / 255.0, b = (v >> 16 & 255) / 255.0, a = (v >> 24) / 255.0;
    if (stroke) CGContextSetRGBStrokeColor(c, r, g, b, a); else CGContextSetRGBFillColor(c, r, g, b, a);
}

static void sheet_round(CGContextRef c, const struct sheet_item *i)
{
    CGRect box = CGRectMake(i->x, i->y, i->w, i->h);
    CGFloat r = fmin(i->r, fmin(i->w, i->h) * 0.5);
    CGPathRef path = CGPathCreateWithRoundedRect(box, r > 0 ? r : 0, r > 0 ? r : 0, NULL);
    CGContextAddPath(c, path);
    CGPathRelease(path);
}

// Draws a line of text where the context's text position is. With an edge (SH_EDGE: its colour and how far it reaches) the
// letters stand on a dark outline of their own, for a sheet whose ground lets a bright picture through.
static void sheet_letters(CGContextRef c, CTLineRef line, const struct sheet_item *edge)
{
    if (edge) {
        CGPoint at = CGContextGetTextPosition(c);
        CGContextSaveGState(c);
        sheet_colour(c, edge->colour, 1);
        CGContextSetLineWidth(c, 2 * edge->r);
        CGContextSetLineJoin(c, kCGLineJoinRound);
        NSArray *runs = (__bridge NSArray *)CTLineGetGlyphRuns(line);
        for (id one in runs) {
            CTRunRef run = (__bridge CTRunRef)one;
            CTFontRef font = (CTFontRef)CFDictionaryGetValue(CTRunGetAttributes(run), kCTFontAttributeName);
            CFIndex n = CTRunGetGlyphCount(run);
            for (CFIndex k = 0; k < n && font; k++) {
                CGGlyph glyph;
                CGPoint p;
                CTRunGetGlyphs(run, CFRangeMake(k, 1), &glyph);
                CTRunGetPositions(run, CFRangeMake(k, 1), &p);
                CGAffineTransform t = CGAffineTransformMake(1, 0, 0, -1, at.x + p.x, at.y - p.y);
                CGPathRef path = CTFontCreatePathForGlyph(font, glyph, &t);
                if (path) { CGContextAddPath(c, path); CGPathRelease(path); }
            }
        }
        CGContextStrokePath(c);
        CGContextRestoreGState(c);
        CGContextSetTextPosition(c, at.x, at.y);
    }
    CTLineDraw(line, c);
}

// A line of text with its capitals' middle at `y`, cut with an ellipsis past `w`. Wrapped, `y` is the first line's top and
// the line count is in the style's high half.
static void sheet_text(CGContextRef c, const struct sheet_item *i, const char *tail, const struct sheet_item *edge)
{
    NSString *s = [[NSString alloc] initWithBytes:tail + i->at length:i->len encoding:NSUTF8StringEncoding];
    if (!s.length) return;
    NSFont *font = sheet_font(i->r, i->style);
    NSColor *ink = [NSColor colorWithSRGBRed:(i->colour & 255) / 255.0 green:(i->colour >> 8 & 255) / 255.0
                                        blue:(i->colour >> 16 & 255) / 255.0 alpha:(i->colour >> 24) / 255.0];
    NSAttributedString *text = [[NSAttributedString alloc] initWithString:s
        attributes:@{ (id)kCTFontAttributeName: font, (id)kCTForegroundColorAttributeName: (id)ink.CGColor }];
    if (i->style & SH_WRAP) {
        CTTypesetterRef setter = CTTypesetterCreateWithAttributedString((CFAttributedStringRef)text);
        CFIndex from = 0, end = (CFIndex)text.length;
        int most = (int)(i->style >> 16);
        for (int line = 0; from < end && line < most; line++) {
            CFIndex n = line == most - 1 ? end - from : CTTypesetterSuggestLineBreak(setter, from, i->w);
            if (n <= 0) break;
            CTLineRef one = CTTypesetterCreateLine(setter, CFRangeMake(from, n));
            CGContextSetTextPosition(c, i->x, i->y + i->r * (0.95 + 1.35 * line));
            sheet_letters(c, one, edge);
            CFRelease(one);
            from += n;
        }
        CFRelease(setter);
        return;
    }
    CTLineRef one = CTLineCreateWithAttributedString((CFAttributedStringRef)text);
    double wide = CTLineGetTypographicBounds(one, NULL, NULL, NULL);
    if (i->w > 0 && wide > i->w) {
        NSAttributedString *dots = [[NSAttributedString alloc] initWithString:@"…" attributes:[text attributesAtIndex:0 effectiveRange:NULL]];
        CTLineRef mark = CTLineCreateWithAttributedString((CFAttributedStringRef)dots);
        CTLineRef cut = CTLineCreateTruncatedLine(one, i->w, kCTLineTruncationEnd, mark);
        CFRelease(mark);
        if (cut) { CFRelease(one); one = cut; wide = CTLineGetTypographicBounds(one, NULL, NULL, NULL); }
    }
    // Without a width `x` is the edge itself the text is set against.
    double x = i->style & SH_RIGHT ? i->x + i->w - wide : i->style & SH_CENTRE ? i->x + (i->w - wide) * 0.5 : i->x;
    CGContextSetTextPosition(c, x, i->y + font.capHeight * 0.5);
    sheet_letters(c, one, edge);
    CFRelease(one);
}

static void sheet_graph(CGContextRef c, const struct sheet_item *i, const char *tail)
{
    if (i->len < 2 || i->w <= 0) return;
    const char *from = tail + i->at;
    for (int fill = 1; fill >= 0; fill--) {
        for (uint32_t n = 0; n < i->len; n++) {
            float v;
            memcpy(&v, from + 4 * n, 4);
            v = isfinite(v) ? fminf(fmaxf(v, 0), 1) : 0;
            CGFloat x = i->x + i->w * n / (i->len - 1), y = i->y + i->h * (1 - v);
            if (!n) CGContextMoveToPoint(c, x, y); else CGContextAddLineToPoint(c, x, y);
        }
        if (fill) {
            CGContextAddLineToPoint(c, i->x + i->w, i->y + i->h);
            CGContextAddLineToPoint(c, i->x, i->y + i->h);
            CGContextClosePath(c);
            sheet_colour(c, (i->colour & 0xffffff) | 0x26000000u, 0);
            CGContextFillPath(c);
        } else {
            sheet_colour(c, i->colour, 1);
            CGContextSetLineWidth(c, i->r);
            CGContextSetLineJoin(c, kCGLineJoinRound);
            CGContextStrokePath(c);
        }
    }
}

// Whether every entry of the list lies in its bytes.
static int sheet_sound(const struct sheet_list *l, size_t bytes)
{
    if (bytes < sizeof *l || l->count > 4096 || sizeof *l + (size_t)l->count * sizeof l->items[0] + l->tail != bytes) return 0;
    for (uint32_t n = 0; n < l->count; n++) {
        const struct sheet_item *i = &l->items[n];
        size_t size = i->kind == SH_GRAPH ? 4 : i->kind == SH_TEXT ? 1 : 0;
        if (size && (size_t)i->at + (size_t)i->len * size > l->tail) return 0;
    }
    return 1;
}

// The list as premultiplied BGRA8, `scale` pixels for a point, top row first; free() it.
static void *sheet_paint(const struct sheet_list *l, size_t wide, size_t high, float scale)
{
    void *pixels = calloc(high, wide * 4);
    if (!pixels) return NULL;
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(pixels, wide, high, 8, wide * 4, space,
                                           (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(space);
    if (!c) { free(pixels); return NULL; }
    CGContextTranslateCTM(c, 0, (CGFloat)high);
    CGContextScaleCTM(c, scale, -scale);
    CGContextSetTextMatrix(c, CGAffineTransformMakeScale(1, -1));
    CGContextSetShouldSmoothFonts(c, false); // no colour fringes: the picture is laid over another
    const char *tail = (const char *)&l->items[l->count];
    const struct sheet_item *edge = NULL;
    for (uint32_t n = 0; n < l->count; n++) {
        const struct sheet_item *i = &l->items[n];
        switch (i->kind) {
        case SH_FILL: sheet_colour(c, i->colour, 0); sheet_round(c, i); CGContextFillPath(c); break;
        case SH_STROKE: sheet_colour(c, i->colour, 1); CGContextSetLineWidth(c, i->style / 16.0); sheet_round(c, i); CGContextStrokePath(c); break;
        case SH_CLIP: sheet_round(c, i); CGContextClip(c); break;
        case SH_TEXT: sheet_text(c, i, tail, edge); break;
        case SH_EDGE: edge = i->r > 0 ? i : NULL; break; // for the text from here on
        case SH_GRAPH: sheet_graph(c, i, tail); break;
        case SH_RING: // the middle, the radius, the width of the line, the part of the circle from the top on
            sheet_colour(c, i->colour, 1);
            CGContextSetLineWidth(c, i->h);
            CGContextSetLineCap(c, i->r < 1 ? kCGLineCapRound : kCGLineCapButt);
            CGContextAddArc(c, i->x, i->y, i->w, -M_PI_2, -M_PI_2 + 2 * M_PI * i->r, 0);
            CGContextStrokePath(c);
            break;
        case SH_LINE:
            sheet_colour(c, i->colour, 1);
            CGContextSetLineWidth(c, i->r);
            CGContextSetLineCap(c, kCGLineCapRound);
            CGContextMoveToPoint(c, i->x, i->y);
            CGContextAddLineToPoint(c, i->w, i->h);
            CGContextStrokePath(c);
            break;
        }
    }
    CGContextRelease(c);
    return pixels;
}

static void sheet_make(int slot, const struct sheet_list *l, float w, float h, float scale, u64 ticket)
{
    struct sheet_state *s = &sheets[slot];
    if (atomic_load(&s->asked) != ticket) return;
    NSUInteger wide = (NSUInteger)ceilf(w * scale), high = (NSUInteger)ceilf(h * scale);
    if (!wide || !high || wide > 8192 || high > 8192) return;
    void *pixels = sheet_paint(l, wide, high, scale);
    if (!pixels) return;
    // Only this queue touches the ring.
    id<MTLTexture> t = s->ring[s->next % SHEET_RING];
    if (!t || t.width != wide || t.height != high) {
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:wide height:high mipmapped:NO];
        d.usage = MTLTextureUsageShaderRead;
        d.storageMode = MTLStorageModeShared;
        id<MTLTexture> made = [device newTextureWithDescriptor:d];
        if (!made) { free(pixels); return; }
        make_resident(made);
        if (t) defer_unresident(t);
        t = s->ring[s->next % SHEET_RING] = made;
    }
    s->next++;
    [t replaceRegion:MTLRegionMake2D(0, 0, wide, high) mipmapLevel:0 withBytes:pixels bytesPerRow:wide * 4];
    free(pixels);
    os_unfair_lock_lock(&sheet_lock);
    if (atomic_load(&s->asked) == ticket) {
        if (!s->shown) atomic_fetch_add(&sheets_shown, 1);
        s->shown = t;
        s->w = w;
        s->h = h;
    }
    os_unfair_lock_unlock(&sheet_lock);
}

// MARK: numbers for the statistics

// The same in crates/winmac-gpu/src/stats.rs.
struct sheet_numbers {
    double shown;                       // pictures shown in the last second beside the title's own (fewer: below 0); -1e9: frame generation makes none
    double cpu_all, cpu_game;           // percent of every core; below 0: not known yet
    u64 cores, gpu_cores, footprint, memory, memory_used, swap, pressure;
    int64_t heat;
    u64 scaler_in, scaler_out, window;  // width << 32 | height
    u64 fsr4;                           // upscales FSR 4 has done
    char chip[64];
};

static u64 sheet_sysctl(const char *name)
{
    u64 v = 0;
    size_t n = sizeof v;
    return sysctlbyname(name, &v, &n, NULL, 0) == 0 ? n == 4 ? (u64)(uint32_t)v : v : 0;
}

static u64 sheet_gpu_cores(void)
{
    u64 cores = 0;
    io_iterator_t all = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"), &all) != KERN_SUCCESS) return 0;
    for (io_object_t one; !cores && (one = IOIteratorNext(all)); IOObjectRelease(one)) {
        NSNumber *n = CFBridgingRelease(IORegistryEntryCreateCFProperty(one, CFSTR("gpu-core-count"), kCFAllocatorDefault, 0));
        if ([n isKindOfClass:[NSNumber class]]) cores = n.unsignedLongLongValue;
    }
    IOObjectRelease(all);
    return cores;
}

// On the presenting thread (the shown pictures are counted there), about twice a second.
static void sheet_count(struct sheet_numbers *n)
{
    static u64 before, cores, gpu_cores, memory, seen_active, seen_total;
    static double seen_game;
    static char chip[64];
    const u64 now = now_ns();
    if (!cores) {
        cores = sheet_sysctl("hw.logicalcpu") ?: 1;
        memory = sheet_sysctl("hw.memsize");
        gpu_cores = sheet_gpu_cores();
        size_t size = sizeof chip - 1;
        if (sysctlbyname("machdep.cpu.brand_string", chip, &size, NULL, 0) != 0) snprintf(chip, sizeof chip, "Mac");
    }
    memset(n, 0, sizeof *n);
    n->shown = -1e9;
    n->cpu_all = n->cpu_game = -1;
    n->cores = cores;
    n->gpu_cores = gpu_cores;
    n->memory = memory;
    memcpy(n->chip, chip, sizeof chip);

    host_cpu_load_info_data_t cpu;
    mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
    static mach_port_t host;
    if (!host) host = mach_host_self();
    if (host_statistics(host, HOST_CPU_LOAD_INFO, (host_info_t)&cpu, &count) == KERN_SUCCESS) {
        u64 active = (u64)cpu.cpu_ticks[CPU_STATE_USER] + cpu.cpu_ticks[CPU_STATE_SYSTEM] + cpu.cpu_ticks[CPU_STATE_NICE];
        u64 total = active + cpu.cpu_ticks[CPU_STATE_IDLE];
        if (seen_total && total > seen_total) n->cpu_all = 100.0 * (double)(active - seen_active) / (double)(total - seen_total);
        seen_active = active;
        seen_total = total;
    }
    struct rusage own;
    if (getrusage(RUSAGE_SELF, &own) == 0) {
        double spent = own.ru_utime.tv_sec + own.ru_stime.tv_sec + (own.ru_utime.tv_usec + own.ru_stime.tv_usec) * 1e-6;
        if (before && now > before) n->cpu_game = 100.0 * (spent - seen_game) / ((double)(now - before) * 1e-9 * (double)cores);
        seen_game = spent;
    }
    before = now;

    task_vm_info_data_t vm;
    count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &count) == KERN_SUCCESS) n->footprint = vm.phys_footprint;
    // As Activity Monitor counts "memory used": the apps' own, wired, and what the compressor holds.
    vm_statistics64_data_t all;
    count = HOST_VM_INFO64_COUNT;
    if (host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&all, &count) == KERN_SUCCESS) {
        u64 apps = all.internal_page_count > all.purgeable_count ? all.internal_page_count - all.purgeable_count : 0;
        n->memory_used = (apps + all.wire_count + all.compressor_page_count) * (u64)vm_kernel_page_size;
    }
    struct xsw_usage swap = { 0 };
    size_t size = sizeof swap;
    if (sysctlbyname("vm.swapusage", &swap, &size, NULL, 0) == 0) n->swap = swap.xsu_used;
    n->pressure = sheet_sysctl("kern.memorystatus_vm_pressure_level");
    n->heat = hud_read_thermal_level();
    n->scaler_in = atomic_load(&sheet_in);
    n->scaler_out = atomic_load(&sheet_out);
    CGSize pixels = layer.drawableSize;
    n->window = (u64)pixels.width << 32 | (u64)pixels.height;
#ifdef WINMAC_HAVE_FSR4
    n->fsr4 = atomic_load(&fsr4_encoded);
#endif
    // The pictures beside the title's own in the last second; the PE side adds the title's.
    int more = 0, noted = 0;
    for (int i = 0; i < FG_SHOWN_TS; i++) if (fg_shown_ts[i] + 1000000000ull > now && fg_shown_ts[i] <= now) { noted++; more += fg_shown_more[i]; }
    if (noted) n->shown = more;
}

// MARK: from the PE side

static NTSTATUS sheet_op(struct panel_args *a)
{
    static dispatch_queue_t queue;
    if (!queue) queue = dispatch_queue_create("winmac.sheets", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    if (a->op == 6) {
        int told = SHEET_TO_TELL;
        if (!atomic_compare_exchange_strong(&sheet_hand, &told, SHEET_FREE)) return 0;
        a->value = (u64)atomic_load(&sheet_percent);
        a->place = sheet_place_out(atomic_load(&sheet_across));
        a->inset = sheet_place_out(atomic_load(&sheet_down));
        a->ok = 1;
        return 0;
    }
    if (a->op == 7) {
        if (!a->pixels || a->pitch != sizeof(struct sheet_numbers)) return 0;
        sheet_count((struct sheet_numbers *)(uintptr_t)a->pixels);
        a->ok = 1;
        return 0;
    }
    if (a->slot >= SHEETS) return 0;
    struct sheet_state *s = &sheets[a->slot];
    if (a->op == 5) {
        os_unfair_lock_lock(&sheet_lock);
        atomic_fetch_add(&s->asked, 1);
        if (s->shown) atomic_fetch_sub(&sheets_shown, 1);
        s->shown = nil;
        s->at = CGRectZero;
        os_unfair_lock_unlock(&sheet_lock);
        a->ok = 1;
        return 0;
    }
    CGSize window = hud_window_points, pixels = layer.drawableSize, picture = sheet_picture;
    if (picture.width < 1 || picture.width > window.width || picture.height > window.height) picture = window;
    if (a->op != 4 || !device || !a->pixels || !a->width || !a->height || window.width < 1 || pixels.width < 1) return 0;
    const struct sheet_list *given = (const struct sheet_list *)(uintptr_t)a->pixels;
    if (!sheet_sound(given, a->pitch)) {
        fprintf(stderr, "winmac_metal: a sheet's list is not sound (%llu bytes)\n", a->pitch);
        a->ok = 1; // asking again would not mend it
        return 0;
    }
    if (a->slot == 1 && a->value && atomic_load(&sheet_hand) == SHEET_FREE) {
        atomic_store(&sheet_percent, (int)fminf(fmaxf((float)a->value, SHEET_LEAST), SHEET_MOST));
        sheet_place_in(&sheet_across, a->place);
        sheet_place_in(&sheet_down, a->inset);
    }
    struct sheet_list *own = malloc(a->pitch);
    if (!own) return 0;
    memcpy(own, given, a->pitch);
    float w = (float)a->width, h = (float)a->height;
    int slot = (int)a->slot;
    float scale = (float)(sheet_rect(slot, picture, w, h).size.width / w * pixels.width / window.width);
    u64 ticket = atomic_fetch_add(&s->asked, 1) + 1;
    dispatch_async(queue, ^{
        @autoreleasepool { sheet_make(slot, own, w, h, scale, ticket); }
        free(own);
    });
    a->ok = 1;
    return 0;
}

// MARK: over the picture

struct sheet_place { __unsafe_unretained id<MTLTexture> texture; struct fps_hud_uniform where; };

// What is to be laid over a picture shown in `viewport` of a `wide` x `high` target, the statistics first.
// The textures live in the ring.
static int sheet_places(MTLViewport viewport, NSUInteger wide, NSUInteger high, struct sheet_place out[SHEETS])
{
    if (!sheet_pipeline || !atomic_load_explicit(&sheets_shown, memory_order_acquire)) return 0;
    CGSize window = hud_window_points;
    if (window.width < 1 || window.height < 1 || viewport.width < 1 || viewport.height < 1) return 0;
    const double sx = wide / window.width, sy = high / window.height;
    // In the picture, not in the black bars beside it: the viewport is all there is to draw in.
    CGSize picture = CGSizeMake(viewport.width / sx, viewport.height / sy);
    sheet_picture = picture;
    int n = 0;
    os_unfair_lock_lock(&sheet_lock);
    for (int slot = SHEETS - 1; slot >= 0; slot--) {
        struct sheet_state *s = &sheets[slot];
        if (!s->shown) continue;
        CGRect r = sheet_rect(slot, picture, s->w, s->h);
        s->full = sheet_fit(picture, s->w, s->h, 100) * s->w;
        s->at = CGRectOffset(r, viewport.originX / sx, viewport.originY / sy);
        s->in = CGRectMake(viewport.originX / sx, viewport.originY / sy, picture.width, picture.height);
        struct fps_hud_uniform *u = &out[n].where;
        memset(u, 0, sizeof *u);
        // Where it is drawn as large as it was painted, its pixels are the window's.
        float w = (float)(r.size.width * sx), h = (float)(r.size.height * sy);
        if (fabsf(w - (float)s->shown.width) < 2) { w = s->shown.width; h = s->shown.height; }
        u->rect[0] = floorf((float)(r.origin.x * sx));
        u->rect[1] = floorf((float)(r.origin.y * sy));
        u->rect[2] = w;
        u->rect[3] = h;
        u->inv_target[0] = 1.0f / (float)viewport.width;
        u->inv_target[1] = 1.0f / (float)viewport.height;
        out[n++].texture = s->shown;
    }
    os_unfair_lock_unlock(&sheet_lock);
    return n;
}

static void sheet_draw(id<MTLRenderCommandEncoder> encoder, MTLViewport viewport, id<MTLTexture> target)
{
    struct sheet_place at[SHEETS];
    int n = sheet_places(viewport, target.width, target.height, at);
    for (int i = 0; i < n; i++) {
        [encoder setRenderPipelineState:sheet_pipeline];
        [encoder setVertexBytes:&at[i].where length:sizeof at[i].where atIndex:0];
        [encoder setFragmentBytes:&at[i].where length:sizeof at[i].where atIndex:0];
        [encoder setFragmentTexture:at[i].texture atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
    }
}

// MARK: the mouse

enum { SHEET_NOT, SHEET_MOVE, SHEET_SIZE };
static struct {
    int does;               // what the button that is down does
    BOOL ours;              // the press was on a sheet: its release is not the game's either
    BOOL moved;
    NSPoint from, grip;     // where it went down; and how far into the statistics
    CGRect was;             // the statistics then
    int cursor;             // the cursor that is set
} sheet_grab;

static void sheet_cursor(int does, BOOL held)
{
    int want = does == SHEET_NOT ? 0 : does == SHEET_SIZE ? 1 : held ? 2 : 3;
    // Over the statistics it is set again at each move: Wine sets its own when it likes.
    if (!want && !sheet_grab.cursor) return;
    sheet_grab.cursor = want;
    NSCursor *c = want == 0 ? NSCursor.arrowCursor : want == 2 ? NSCursor.closedHandCursor : NSCursor.openHandCursor;
    if (want == 1) {
        c = NSCursor.crosshairCursor;
        if (@available(macOS 15.0, *)) c = [NSCursor frameResizeCursorFromPosition:NSCursorFrameResizePositionBottomLeft inDirections:NSCursorFrameResizeDirectionsAll];
    }
    [c set];
}

// The button is up, or the cursor is not free any more (F6, another window): what was dragged stays where it is.
static void sheet_let_go(void)
{
    if (sheet_grab.does != SHEET_NOT) atomic_store(&sheet_hand, sheet_grab.moved ? SHEET_TO_TELL : SHEET_FREE);
    sheet_grab.does = SHEET_NOT;
    sheet_grab.ours = sheet_grab.moved = NO;
}

// On the main thread, for a mouse event while the cursor is free (F6): the statistics are dragged to another place, and by
// their lower left corner to another size, in which their upper right corner stays. YES: the event was for a sheet, and
// neither the game nor the mouse look gets it.
static BOOL sheet_mouse(NSEvent *event, NSWindow *window)
{
    NSEventType type = event.type;
    if (type == NSEventTypeLeftMouseUp) {
        BOOL ours = sheet_grab.ours;
        if (sheet_grab.does != SHEET_NOT) sheet_cursor(sheet_grab.does, NO);
        sheet_let_go();
        return ours;
    }
    if (type != NSEventTypeLeftMouseDown && type != NSEventTypeLeftMouseDragged && type != NSEventTypeMouseMoved) return NO;
    NSView *view = (__bridge NSView *)metal_view;
    if (!atomic_load(&sheets_shown) || !window || event.window != window || ![view isKindOfClass:[NSView class]]) {
        BOOL ours = sheet_grab.ours && type == NSEventTypeLeftMouseDragged;
        if (sheet_grab.does != SHEET_NOT) sheet_let_go();
        sheet_grab.ours = ours; // the rest of a drag whose sheet was hidden
        sheet_cursor(SHEET_NOT, NO);
        return ours;
    }
    NSPoint p = [view convertPoint:event.locationInWindow fromView:nil];
    if (!view.isFlipped) p.y = view.bounds.size.height - p.y;
    os_unfair_lock_lock(&sheet_lock);
    CGRect stats = sheets[1].shown ? sheets[1].at : CGRectZero, menu = sheets[0].shown ? sheets[0].at : CGRectZero, in = sheets[1].in;
    float full = sheets[1].full, w = sheets[1].w, h = sheets[1].h;
    os_unfair_lock_unlock(&sheet_lock);

    if (type != NSEventTypeLeftMouseDragged) {
        // The menu lies over the statistics. The corner reaches a little past its mark.
        CGRect corner = CGRectMake(stats.origin.x - 10, CGRectGetMaxY(stats) - 30, 40, 40);
        BOOL on_menu = CGRectContainsPoint(menu, p);
        int does = on_menu || stats.size.width <= 0 ? SHEET_NOT : CGRectContainsPoint(corner, p) ? SHEET_SIZE
            : CGRectContainsPoint(stats, p) ? SHEET_MOVE : SHEET_NOT;
        if (type == NSEventTypeMouseMoved) {
            sheet_cursor(does, NO);
            return does != SHEET_NOT;
        }
        sheet_let_go(); // a release that never came
        sheet_grab.does = does;
        sheet_grab.ours = does != SHEET_NOT || on_menu;
        sheet_grab.from = p;
        sheet_grab.grip = NSMakePoint(p.x - stats.origin.x, p.y - stats.origin.y);
        sheet_grab.was = stats;
        if (does != SHEET_NOT) atomic_store(&sheet_hand, SHEET_HELD);
        sheet_cursor(does, YES);
        return sheet_grab.ours;
    }
    if (sheet_grab.does == SHEET_NOT || full <= 0) return sheet_grab.ours;
    sheet_cursor(sheet_grab.does, YES);
    // A click is not a drag.
    if (!sheet_grab.moved && hypot(p.x - sheet_grab.from.x, p.y - sheet_grab.from.y) < 3) return YES;
    sheet_grab.moved = YES;
    if (sheet_grab.does == SHEET_MOVE) {
        atomic_store(&sheet_across, sheet_part(p.x - sheet_grab.grip.x - in.origin.x, stats.size.width, in.size.width));
        atomic_store(&sheet_down, sheet_part(p.y - sheet_grab.grip.y - in.origin.y, stats.size.height, in.size.height));
        return YES;
    }
    // In steps of 5, which are the option's choices in the menu and in settings.ini.
    double right = CGRectGetMaxX(sheet_grab.was), top = sheet_grab.was.origin.y;
    BOOL across = atomic_load(&sheet_across) >= 0, down = atomic_load(&sheet_down) >= 0;
    double most = SHEET_MOST;
    if (across) most = fmin(most, (right - in.origin.x - SHEET_EDGE) / full * 100);
    if (down) most = fmin(most, (CGRectGetMaxY(in) - SHEET_EDGE - top) / (full * h / w) * 100);
    double percent = fmin(round((right - p.x) / full * 20) * 5, floor(most / 5 + 0.01) * 5);
    percent = fmax(percent, SHEET_LEAST);
    atomic_store(&sheet_percent, (int)percent);
    CGSize now = sheet_rect(1, in.size, w, h).size;
    if (across) atomic_store(&sheet_across, sheet_part(right - now.width - in.origin.x, now.width, in.size.width));
    if (down) atomic_store(&sheet_down, sheet_part(top - in.origin.y, now.height, in.size.height));
    return YES;
}
