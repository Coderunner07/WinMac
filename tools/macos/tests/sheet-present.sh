#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# The settings menu and the statistics panel over a picture (tools/metal/bridge/sheet.h), with the whole bridge in one file and no game: a list
# goes in through entry 18 as the PE side sends it, the Metal 3 and the Metal 4 presenter's own functions lay it over a picture, and the pixels are
# read back, in SDR and in HDR10 (where a screen shows HDR now). The mouse: the statistics are dragged to another place and by their corner to another
# size, never out of the picture, and that is told once; a redraw meanwhile changes neither; a click beside the sheets is left to the game. The shaders are compiled here as at a game's start, which the bridge's build does not do.
set -eu
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/winmac-sheet-present.XXXXXX")
trap 'rm -rf "${TMP:?}"' EXIT
sh "$ROOT/tools/macos/tests/redstone-stub.sh" > "$TMP/redstone-stub.h"   # the networks' library, which is built apart
sed -n '/^cat > "\$out\/winmac-family.h" <<.HEADER.$/,/^HEADER$/p' "$ROOT/tools/macos/metal-bridge.sh" | sed '1d;$d' > "$TMP/winmac-family.h"
{
    sed -n '/^#import <AppKit\/AppKit.h>/,/^OBJC$/p' "$ROOT/tools/macos/metal-bridge.sh" | sed '$d'
    cat <<'OBJC'
#include "redstone-stub.h"
uint32_t wm_dualsense_call(void *args) { (void)args; return 0; }
#define CHECK(x, ...) do { if (!(x)) { printf("sheet-present: line %d, %s: ", __LINE__, #x); printf("" __VA_ARGS__); printf("\n"); fflush(NULL); _exit(1); } } while (0)
extern const void *__wine_unix_call_funcs[];
static void call(int n, void *a) { ((NTSTATUS (*)(void *))__wine_unix_call_funcs[n])(a); }
enum { W = 1440, H = 900 };
static NSWindow *window;

// One sheet of one colour and a word in it, as the PE side writes it.
static void show_at(int slot, float w, float h, uint32_t colour, int percent, u64 across, u64 down)
{
    struct { struct sheet_list list; struct sheet_item items[2]; char tail[4]; } s = { { 2, 4 },
        { { SH_FILL, colour, 0, 0, w, h, 0, 0, 0, 0 }, { SH_TEXT, 0xffffffffu, w / 2, h / 2, 0, 0, 20, SH_BOLD, 0, 3 } }, "60\xb0" };
    s.tail[2] = '0';
    struct panel_args a = { .op = 4, .slot = (u64)slot, .width = (u64)w, .height = (u64)h, .pixels = (u64)(uintptr_t)&s, .pitch = sizeof s, .value = (u64)percent, .place = across, .inset = down };
    id<MTLTexture> was = sheets[slot].shown;
    call(18, &a);
    CHECK(a.ok);
    for (int i = 0; i < 400; i++) {
        os_unfair_lock_lock(&sheet_lock);
        id<MTLTexture> now = sheets[slot].shown;
        os_unfair_lock_unlock(&sheet_lock);
        if (now && now != was) return;
        usleep(5000);
    }
    CHECK(0, "the sheet was not drawn");
}
static void show(int slot, float w, float h, uint32_t colour, int percent) { show_at(slot, w, h, colour, percent, 0, 0); }

static id<MTLTexture> target;
static id<MTLBuffer> back;
static id<MTLCommandQueue> reads;
// The pixel at a point of the window, as three numbers of 0 to 1.
static void pixel(double x, double y, double out[3])
{
    id<MTLCommandBuffer> cb = [reads commandBuffer];
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    [b copyFromTexture:target sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake((NSUInteger)x, (NSUInteger)y, 0) sourceSize:MTLSizeMake(1, 1, 1)
              toBuffer:back destinationOffset:0 destinationBytesPerRow:256 destinationBytesPerImage:256];
    [b endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    uint32_t v = *(uint32_t *)back.contents;
    if (hdr_on()) { out[0] = (v >> 20 & 1023) / 1023.0; out[1] = (v >> 10 & 1023) / 1023.0; out[2] = (v & 1023) / 1023.0; }
    else { out[0] = (v >> 16 & 255) / 255.0; out[1] = (v >> 8 & 255) / 255.0; out[2] = (v & 255) / 255.0; }
}

// Draws what is shown over a blue picture.
static void draw(BOOL four)
{
    MTLViewport view = { 0, 0, W, H, 0, 1 };
    if (!four) {
        MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
        p.colorAttachments[0].texture = target;
        p.colorAttachments[0].loadAction = MTLLoadActionClear;
        p.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1);
        id<MTLCommandBuffer> cb = [reads commandBuffer];
        id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:p];
        [e setViewport:view];
        sheet_draw(e, view, target);
        [e endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        CHECK(cb.status == MTLCommandBufferStatusCompleted, "%s", cb.error.localizedDescription.UTF8String ?: "");
        return;
    }
#if WINMAC_HAVE_MTL4FX
    if (@available(macOS 26.0, *)) {
        NSError *bad = nil;
        id<MTL4CommandQueue> queue = [device newMTL4CommandQueue];
        id<MTL4CommandAllocator> memory = [device newCommandAllocator];
        id<MTL4CommandBuffer> cb = [device newCommandBuffer];
        MTL4ArgumentTableDescriptor *td = [MTL4ArgumentTableDescriptor new];
        td.maxBufferBindCount = 4;
        td.maxTextureBindCount = 4;
        id<MTL4ArgumentTable> v = [device newArgumentTableWithDescriptor:td error:&bad], f = [device newArgumentTableWithDescriptor:td error:&bad];
        id<MTLBuffer> numbers = [device newBufferWithLength:4096 options:MTLResourceStorageModeShared];
        MTLResidencySetDescriptor *rd = [MTLResidencySetDescriptor new];
        id<MTLResidencySet> set = [device newResidencySetWithDescriptor:rd error:&bad];
        CHECK(queue && memory && cb && v && f && numbers && set, "%s", bad.localizedDescription.UTF8String ?: "");
        [set addAllocation:target];
        [set addAllocation:numbers];
        for (int i = 0; i < SHEETS; i++) if (sheets[i].shown) [set addAllocation:sheets[i].shown];
        [set commit];
        [queue addResidencySet:set];
        [cb beginCommandBufferWithAllocator:memory];
        MTL4RenderPassDescriptor *p = [MTL4RenderPassDescriptor new];
        p.colorAttachments[0].texture = target;
        p.colorAttachments[0].loadAction = MTLLoadActionClear;
        p.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1);
        id<MTL4RenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:p];
        [e setViewport:view];
        [e setArgumentTable:v atStages:MTLRenderStageVertex];
        [e setArgumentTable:f atStages:MTLRenderStageFragment];
        size_t used = 0;
        NSMutableArray *keep = [NSMutableArray new], *later = nil;
        mtl4_sheet_draw(e, v, f, numbers, &used, view, target, keep, &later);
        CHECK(used > 0, "nothing was drawn");
        [e endEncoding];
        [cb endCommandBuffer];
        id<MTLSharedEvent> done = [device newSharedEvent];
        [queue commit:&cb count:1];
        [queue signalEvent:done value:1];
        CHECK([done waitUntilSignaledValue:1 timeoutMS:5000], "the GPU did not finish");
    }
#endif
}

static NSEvent *mouse(NSEventType type, double x, double y)
{
    // Points from the window's lower left corner.
    return [NSEvent mouseEventWithType:type location:NSMakePoint(x, H - y) modifierFlags:0 timestamp:0 windowNumber:window.windowNumber context:nil eventNumber:0 clickCount:1 pressure:1];
}

#define MOUSE(type, x, y) sheet_mouse(mouse(NSEventType##type, x, y), window)
static CGRect at(void) { draw(NO); return sheets[1].at; }
static struct panel_args told(void) { struct panel_args a = { .op = 6 }; call(18, &a); return a; }
static BOOL inside(CGRect r, CGRect all) { return CGRectContainsRect(CGRectInset(all, SHEET_EDGE - 1, SHEET_EDGE - 1), r); }

static void with_the_mouse(void)
{
    const CGRect all = CGRectMake(0, 0, W, H), usual = at();
    double left = usual.origin.x, low = CGRectGetMaxY(usual), right = CGRectGetMaxX(usual);

    // Beside the sheets everything is the game's.
    CHECK(!MOUSE(MouseMoved, 700, 800) && !MOUSE(LeftMouseDown, 700, 800) && !MOUSE(LeftMouseDragged, left + 100, 300) && !MOUSE(LeftMouseUp, left + 100, 300), "a click into the game was taken");
    CHECK(CGRectEqualToRect(at(), usual) && !told().ok);
    // A click on the statistics is not the game's, and no drag. On the menu too.
    CHECK(MOUSE(MouseMoved, left + 200, 200) && MOUSE(LeftMouseDown, left + 200, 200) && MOUSE(LeftMouseDragged, left + 201, 201) && MOUSE(LeftMouseUp, left + 201, 201), "a click on the statistics went into the game");
    CHECK(CGRectEqualToRect(at(), usual) && !told().ok);
    CHECK(MOUSE(LeftMouseDown, 100, 300) && MOUSE(LeftMouseDragged, 200, 400) && MOUSE(LeftMouseUp, 200, 400) && CGRectEqualToRect(at(), usual), "the menu");

    // To another place: it goes with the mouse, and a redraw with the values from before changes nothing.
    CHECK(MOUSE(LeftMouseDown, left + 200, 200) && MOUSE(LeftMouseDragged, left - 100, 350));
    CGRect r = at();
    CHECK(fabs(r.origin.x - (left - 300)) < 1 && fabs(r.origin.y - (usual.origin.y + 150)) < 1 && fabs(r.size.width - 640) < 1, "%.1f %.1f", r.origin.x, r.origin.y);
    show(1, 640, 560, 0x800064c8u, 100);
    CHECK(CGRectEqualToRect(at(), r), "a redraw brought the old place back");
    CHECK(!told().ok, "told before the button was let go");
    CHECK(MOUSE(LeftMouseUp, left - 100, 350));
    show(1, 640, 560, 0x800064c8u, 100);
    CHECK(CGRectEqualToRect(at(), r), "the old place came back before the new one was told");
    struct panel_args a = told();
    CHECK(a.ok && a.value == 100 && a.place > 1 && a.inset > 1 && !told().ok, "%llu %llu %llu", a.value, a.place, a.inset);
    show_at(1, 640, 560, 0x800064c8u, 100, a.place, a.inset);
    CHECK(CGRectEqualToRect(at(), r), "it jumped when its place came back in whole percent");
    // The same place from the file, at the next start.
    atomic_store(&sheet_across, -1);
    atomic_store(&sheet_down, -1);
    show_at(1, 640, 560, 0x800064c8u, 100, a.place, a.inset);
    CHECK(fabs(at().origin.x - r.origin.x) < 5 && fabs(at().origin.y - r.origin.y) < 5);

    // Out of the picture on every side; without the menu, which lies over the statistics and takes the mouse there.
    { struct panel_args off = { .op = 5, .slot = 0 }; call(18, &off); }
    const double far[4][2] = { { -3000, -3000 }, { 3000, -3000 }, { -3000, 3000 }, { 3000, 3000 } };
    for (int i = 0; i < 4; i++) {
        r = at();
        CHECK(MOUSE(LeftMouseDown, r.origin.x + 200, r.origin.y + 100) && MOUSE(LeftMouseDragged, far[i][0], far[i][1]) && MOUSE(LeftMouseUp, far[i][0], far[i][1]));
        r = at();
        CHECK(inside(r, all) && (far[i][0] < 0 ? r.origin.x < 10 : CGRectGetMaxX(r) > W - 10) && (far[i][1] < 0 ? r.origin.y < 10 : CGRectGetMaxY(r) > H - 10), "%.0f %.0f", r.origin.x, r.origin.y);
        CHECK(told().ok);
    }

    // Another size at another place: the upper right corner stays, and the picture is the limit.
    show_at(1, 640, 560, 0x800064c8u, 100, 51, 31);
    r = at();
    CHECK(MOUSE(LeftMouseDown, r.origin.x + 8, CGRectGetMaxY(r) - 8) && MOUSE(LeftMouseDragged, r.origin.x + 640 * 0.28, 300));
    CGRect small = at();
    CHECK(atomic_load(&sheet_percent) == 70 && fabs(small.size.width - 448) < 1, "%d percent", atomic_load(&sheet_percent));
    CHECK(fabs(CGRectGetMaxX(small) - CGRectGetMaxX(r)) < 1 && fabs(small.origin.y - r.origin.y) < 1, "the upper right corner went from %.0f %.0f to %.0f %.0f", CGRectGetMaxX(r), r.origin.y, CGRectGetMaxX(small), small.origin.y);
    CHECK(MOUSE(LeftMouseDragged, -3000, 300));
    r = at();
    CHECK(inside(r, all) && atomic_load(&sheet_percent) > 100 && atomic_load(&sheet_percent) % 5 == 0, "%d percent: %.0f %.0f %.0f %.0f", atomic_load(&sheet_percent), r.origin.x, r.origin.y, r.size.width, r.size.height);
    CHECK(MOUSE(LeftMouseUp, -3000, 300) && told().ok);

    // At its usual place the size alone changes, in steps of 5 and not below half.
    show(1, 640, 560, 0x800064c8u, 100);
    CHECK(fabs(at().origin.x - usual.origin.x) < 1 && fabs(at().origin.y - usual.origin.y) < 1, "no way back to the usual place");
    CHECK(MOUSE(LeftMouseDown, left + 8, low - 8) && MOUSE(LeftMouseDragged, left + 2000, low) && atomic_load(&sheet_percent) == 50);
    CHECK(fabs(CGRectGetMaxX(at()) - right) < 1);
    CHECK(MOUSE(LeftMouseUp, left + 2000, low));
    a = told();
    CHECK(a.ok && a.value == 50 && !a.place && !a.inset);

    // F6 or another window in the middle of a drag: it ends there, and the game has the mouse again.
    show(1, 640, 560, 0x800064c8u, 100);
    at();
    CHECK(MOUSE(LeftMouseDown, left + 200, 200) && MOUSE(LeftMouseDragged, left, 300));
    sheet_let_go();
    CHECK(told().ok && !MOUSE(LeftMouseDragged, left - 200, 300) && !MOUSE(LeftMouseUp, left - 200, 300));
    // A panel hidden in the middle of one: the rest of the drag is not the game's either.
    r = at();
    CHECK(MOUSE(LeftMouseDown, r.origin.x + 200, r.origin.y + 100));
    for (int i = 0; i < SHEETS; i++) { struct panel_args off = { .op = 5, .slot = (u64)i }; call(18, &off); }
    CHECK(MOUSE(LeftMouseDragged, 700, 300) && MOUSE(LeftMouseUp, 700, 300) && !MOUSE(LeftMouseDown, 700, 300) && !MOUSE(LeftMouseUp, 700, 300));
    told();

    // Every place in windows of other sizes and shapes, and beside black bars.
    show(0, 580, 600, 0xff0064c8u, 0);
    const struct { double w, h; MTLViewport view; } windows[] = { { 1280, 800, { 0, 0, 1280, 800, 0, 1 } }, { 900, 560, { 0, 0, 900, 560, 0, 1 } },
        { 3440, 1440, { 0, 0, 3440, 1440, 0, 1 } }, { 1512, 982, { 0, 66, 1512, 850, 0, 1 } }, { 2560, 1080, { 320, 0, 1920, 1080, 0, 1 } } };
    for (int i = 0; i < 5; i++) for (u64 across = 0; across <= 101; across += 101 / 4) for (u64 down = 0; down <= 101; down += 101 / 4) for (int size = 50; size <= 150; size += 50) {
        struct sheet_place out[SHEETS];
        show_at(1, 640, 560, 0x800064c8u, size, across, down);
        hud_window_points = CGSizeMake(windows[i].w, windows[i].h);
        CHECK(sheet_places(windows[i].view, (NSUInteger)windows[i].w, (NSUInteger)windows[i].h, out) == 2);
        CGRect in = CGRectMake(windows[i].view.originX, windows[i].view.originY, windows[i].view.width, windows[i].view.height);
        CHECK(inside(sheets[1].at, in), "window %d, %llu %llu, %d percent: %.0f %.0f %.0f %.0f", i, across, down, size, sheets[1].at.origin.x, sheets[1].at.origin.y, sheets[1].at.size.width, sheets[1].at.size.height);
        hud_window_points = CGSizeMake(W, H);
    }
    puts("sheet-present: the statistics move and change their size with the mouse, inside the picture; the game keeps the rest");
}

int main(void)
{
    @autoreleasepool {
        static _Atomic u64 done, errors, gpu;
        static struct init_args ia;
        ia.abi = ABI; ia.completion = (u64)(uintptr_t)&done; ia.errors = (u64)(uintptr_t)&errors; ia.gpu_ns = (u64)(uintptr_t)&gpu;
        call(0, &ia);
        CHECK(ia.ok, "%s", ia.err);
        if (getenv("WINMAC_HDR") && !hdr_on()) { puts("sheet-present: no screen shows HDR now: HDR10 SKIPPED"); return 0; }
        layer = [CAMetalLayer new];
        layer.device = device;
        layer.pixelFormat = hdr_present_format();
        layer.drawableSize = CGSizeMake(W, H);
        hud_window_points = CGSizeMake(W, H);
        CHECK(make_present_pipeline(0) && sheet_pipeline && panel_pipeline && fps_hud_pipeline, "the present shaders do not compile");
        reads = [device newCommandQueue];
        back = [device newBufferWithLength:256 options:MTLResourceStorageModeShared];
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:hdr_present_format() width:W height:H mipmapped:NO];
        d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        d.storageMode = MTLStorageModePrivate;
        target = [device newTextureWithDescriptor:d];

        // The menu solid at the left, the statistics half clear at the right: red 200, green 100, blue 0.
        show(0, 580, 600, 0xff0064c8u, 0);
        show(1, 640, 560, 0x800064c8u, 100);
        for (int four = 0; four < 2; four++) {
            if (four && !(mtl4_cmd_active() && mtl4_fx_enabled())) { puts("sheet-present: no Metal 4 presenter on this Mac: SKIPPED"); continue; }
            draw(four);
            double menu[3], stats[3], beside[3];
            pixel(100, 100, menu);
            pixel(W - 100, 100, stats);
            pixel(700, 800, beside);
            CHECK(beside[0] == 0 && beside[1] == 0 && beside[2] == 1, "the picture beside the sheets is touched");
            CHECK(menu[0] > menu[1] && menu[1] > 0.1 && menu[2] < menu[1], "%.3f %.3f %.3f", menu[0], menu[1], menu[2]);
            if (!hdr_on()) {
                CHECK(fabs(menu[0] - 200 / 255.0) < 0.01 && fabs(menu[1] - 100 / 255.0) < 0.01 && menu[2] < 0.01, "%.3f %.3f %.3f", menu[0], menu[1], menu[2]);
                CHECK(fabs(stats[0] - 100 / 255.0) < 0.02 && fabs(stats[1] - 50 / 255.0) < 0.02 && fabs(stats[2] - 0.5) < 0.02, "%.3f %.3f %.3f", stats[0], stats[1], stats[2]);
            } else CHECK(stats[0] > 0.2 && stats[0] < menu[0] && stats[2] > 0.4 && stats[2] < 1, "%.3f %.3f %.3f", stats[0], stats[1], stats[2]);
            printf("sheet-present: %s, %s: over the picture\n", four ? "Metal 4" : "Metal 3", hdr_on() ? "HDR10" : "SDR");
        }

        // The mouse, with the cursor free.
        [NSApplication sharedApplication];
        window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, W, H) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        metal_view = (__bridge void *)window.contentView;
        if (window.windowNumber > 0 && mouse(NSEventTypeLeftMouseDown, 5, 5).window == window) {
            with_the_mouse();
        } else puts("sheet-present: no window in this session: the mouse SKIPPED");

        for (int i = 0; i < SHEETS; i++) { struct panel_args a = { .op = 5, .slot = (u64)i }; call(18, &a); CHECK(a.ok); }
        CHECK(atomic_load(&sheets_shown) == 0);
        draw(NO);
        double gone[3];
        pixel(100, 100, gone);
        CHECK(gone[0] == 0 && gone[2] == 1, "a hidden sheet is still there");
        struct sheet_numbers n;
        struct panel_args a = { .op = 7, .pixels = (u64)(uintptr_t)&n, .pitch = sizeof n };
        call(18, &a);
        CHECK(a.ok && sizeof n == 184 && n.gpu_cores > 0 && n.window == ((u64)W << 32 | H), "%zu bytes", sizeof n);
        CHECK(atomic_load(&errors) == 0);
    }
    fflush(NULL);
    _exit(0);
}
OBJC
} > "$TMP/test.m"
/usr/bin/clang -include "$TMP/winmac-family.h" -arch arm64 -mmacosx-version-min=15.0 -O1 -g -fobjc-arc -Wall -Wno-unused-function -Wno-unguarded-availability-new -Wno-gnu-variable-sized-type-not-at-end \
    -iquote "$ROOT/tools/metal/frame-replay" -iquote "$ROOT/tools/metal/bridge" -iquote "$TMP" -I"$ROOT" \
    -x objective-c "$TMP/test.m" -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit \
    -framework CoreAudio -framework GameController -framework CoreHaptics -framework IOKit -o "$TMP/test"
for hdr in 0 1; do
    if [ $hdr = 1 ]; then export WINMAC_HDR=1; fi
    WINMAC_METAL4_CMD=1 WINMAC_MTL4_FX=1 MTL_DEBUG_LAYER=1 "$TMP/test" > "$TMP/out" 2> "$TMP/log" || { cat "$TMP/out"; tail -5 "$TMP/log"; exit 1; }
    cat "$TMP/out"
    if grep -i 'validation.*error\|failed assertion' "$TMP/log"; then exit 1; fi
done
