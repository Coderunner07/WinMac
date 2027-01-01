#!/bin/bash
# WinMac by sahib453 and the WinMac contributors, https://github.com/sahib453/WinMac. GPL-3.0-or-later, credit required: see NOTICE.
# Draws the settings menu and the statistics panel as the bridge does (tools/metal/bridge/sheet.h) without a game, half
# over a dark and half over a bright ground: sheet.sh [<folder for the pictures>] (else target/sheets). Checks that the
# lists are read, that the corners are clear, that there is text, and where the sheets stand in windows of four sizes.
set -eu
cd "$(dirname "$0")/../../.."
mkdir -p "${1:-target/sheets}"
pictures=$(cd "${1:-target/sheets}" && pwd)
work=$(mktemp -d)
trap 'rm -rf "${work:?}"' EXIT
WINMAC_SHEET_OUT=$work cargo test -q -p winmac-gpu --lib panel_to_draw > /dev/null
WINMAC_SHEET_OUT=$work cargo test -q -p winmac-hle --lib sheets_to_draw > /dev/null
ls "$work"/*.sheet > /dev/null
cat > "$work/sheet.m" <<'M'
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <ImageIO/ImageIO.h>
#import <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <os/lock.h>
#include <stdatomic.h>
typedef uint64_t u64;
typedef int NTSTATUS;
// What the header takes from the bridge around it.
static id<MTLDevice> device;
static CAMetalLayer *layer;
static void *metal_view;
static _Atomic CGSize hud_window_points;
static id<MTLRenderPipelineState> sheet_pipeline;
enum { FG_SHOWN_TS = 4 };
static u64 fg_shown_ts[FG_SHOWN_TS];
static signed char fg_shown_more[FG_SHOWN_TS];
struct fps_hud_uniform { float rect[4], inv_target[4]; };
struct panel_args { u64 op, slot, width, height, pitch, pixels, place, inset, value, ok; };
static u64 now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static int hud_read_thermal_level(void) { return 0; }
static void make_resident(id<MTLAllocation> a) { (void)a; }
static void defer_unresident(id<MTLAllocation> a) { (void)a; }
#include "sheet.h"
#define CHECK(x) do { if (!(x)) { fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #x); exit(1); } } while (0)

static void picture(NSString *path, NSString *folder)
{
    NSData *list = [NSData dataWithContentsOfFile:path];
    float w, h;
    // menu-Speed.580x636.sheet
    NSArray<NSString *> *name = [path.lastPathComponent componentsSeparatedByString:@"."];
    CHECK(name.count == 3 && sscanf(name[1].UTF8String, "%fx%f", &w, &h) == 2);
    CHECK(sheet_sound(list.bytes, list.length) && !sheet_sound(list.bytes, list.length - 1));
    size_t wp = (size_t)(w * 2), hp = (size_t)(h * 2);
    uint8_t *px = sheet_paint(list.bytes, wp, hp, 2);
    CHECK(px);
    CHECK(px[3] == 0 && px[(wp * hp - 1) * 4 + 3] == 0); // the corners are cut
    size_t bright = 0;
    for (size_t k = 0; k < wp * hp; k++) bright += px[k * 4] > 200 && px[k * 4 + 1] > 200 && px[k * 4 + 2] > 200;
    CHECK(bright > 2000);
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef from = CGBitmapContextCreate(px, wp, hp, 8, wp * 4, space, (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGImageRef image = CGBitmapContextCreateImage(from);
    CGContextRef to = CGBitmapContextCreate(NULL, wp + 80, hp + 80, 8, 0, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGContextSetRGBFillColor(to, 0.07, 0.09, 0.17, 1);
    CGContextFillRect(to, CGRectMake(0, 0, wp + 80, hp + 80));
    CGContextSetRGBFillColor(to, 0.95, 0.97, 1, 1);
    CGContextFillRect(to, CGRectMake((wp + 80) / 2, 0, wp, hp + 80));
    CGContextDrawImage(to, CGRectMake(40, 40, wp, hp), image);
    CGImageRef done = CGBitmapContextCreateImage(to);
    NSURL *png = [NSURL fileURLWithPath:[folder stringByAppendingPathComponent:[name[0] stringByAppendingPathExtension:@"png"]]];
    CGImageDestinationRef file = CGImageDestinationCreateWithURL((__bridge CFURLRef)png, CFSTR("public.png"), 1, NULL);
    CHECK(file);
    CGImageDestinationAddImage(file, done, NULL);
    CHECK(CGImageDestinationFinalize(file));
    CFRelease(file);
    CGImageRelease(done);
    CGImageRelease(image);
    CGContextRelease(from);
    CGContextRelease(to);
    CGColorSpaceRelease(space);
    free(px);
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        CGSize windows[] = { { 1280, 800 }, { 1440, 900 }, { 2560, 1440 }, { 3440, 1440 } };
        for (int i = 0; i < 4; i++) {
            CGSize w = windows[i];
            CGRect menu = sheet_rect(0, w, 580, 636), stats = sheet_rect(1, w, 640, 560);
            CHECK(CGRectContainsRect(CGRectMake(0, 0, w.width, w.height), CGRectUnion(menu, stats)));
            CHECK(!CGRectIntersectsRect(menu, stats));
        }
        CHECK(sheet_rect(0, windows[3], 580, 636).origin.x > 400); // not in the far corner of an ultrawide screen
        atomic_store(&sheet_percent, 50);
        CHECK(fabs(sheet_rect(1, windows[1], 640, 560).size.width - 320) < 1);
        struct sheet_numbers n;
        sheet_count(&n);
        CHECK(n.cores > 0 && n.memory > 0 && n.memory_used > 0 && n.memory_used < n.memory && n.footprint > 0 && n.chip[0]);
        for (int i = 2; i < argc; i++) picture(@(argv[i]), @(argv[1]));
    }
    printf("sheets: %d drawn in %s\n", argc - 2, argv[1]);
    return 0;
}
M
clang -fobjc-arc -Wall -Wno-unused-function -Wno-unused-variable -I tools/metal/bridge "$work/sheet.m" -o "$work/sheet" \
    -framework AppKit -framework Metal -framework QuartzCore -framework CoreText -framework ImageIO -framework IOKit
"$work/sheet" "$pictures" "$work"/*.sheet
