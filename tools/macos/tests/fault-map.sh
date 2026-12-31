#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# WINMAC_GPU_FAULT_MAP (tools/metal/bridge/fault-map.h): the address in a report of macOS' form, and what lies there. The reports are made up. Nothing is given to the GPU, but a few things are made on it, to see that
# this Mac tells where they lie.
set -eu
REPO="$(cd "$(dirname "$0")/../../.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/winmac-fault-map.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
mkdir "$TMP/reports"
cat > "$TMP/test.m" <<'OBJC'
#import <Metal/Metal.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <time.h>
typedef unsigned long long u64;
#include "fault-map.h"
#define IS(x, ...) do { if (!(x)) { printf("fault-map: not so (line %d, %s) ", __LINE__, #x); printf("" __VA_ARGS__); printf("\n"); return 1; } } while (0)
// As a scaler of MetalFX's has its set: in a variable nobody but itself names
@interface Scaler : NSObject { int size; id<MTLResidencySet> theirs; NSString *other; } @end
@implementation Scaler
- (instancetype)initWith:(id<MTLResidencySet>)s { if ((self = [super init])) { size = 1; theirs = s; other = @"x"; } return self; }
@end
@interface Larger : Scaler @end
@implementation Larger @end
static void report(const char *folder, const char *name, u64 address, int read)
{
    char path[1024];
    snprintf(path, sizeof path, "%s/%s", folder, name);
    FILE *f = fopen(path, "w");
    if (address) fprintf(f, "{\"bug_type\":\"284\"}\n{ \"analysis\" : {\"guilty_dm\":3,\"bif0_fault\":{\"pm_protect\":false,\"is_read\":%s,\"level\":0,\"address\":%llu},\"address\":1} }\n", read ? "true" : "false", address);
    else fprintf(f, "{ \"analysis\" : {\"address\":77} }\n");
    fclose(f);
}
int main(int argc, char **argv)
{
    @autoreleasepool {
        (void)argc;
        int read = 7;
        IS(fm_address("{\"bif0_fault\":{\"is_read\":true,\"address\":1109768626752},\"x\":2}", &read) == 0x102635d6240 && read == 1);
        IS(fm_address("{\"bif0_fault\": {\"address\": 256, \"is_read\": false}}", &read) == 256 && !read);
        IS(!fm_address("{\"address\":5}", &read) && !fm_address("{\"bif0_fault\":{\"level\":0},\"address\":5}", &read));
        id<MTLDevice> gpu = MTLCreateSystemDefaultDevice();
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGR10A2Unorm width:640 height:360 mipmapped:NO];
        d.storageMode = MTLStorageModePrivate;
        id<MTLTexture> picture = [gpu newTextureWithDescriptor:d];
        id<MTLBuffer> buffer = [gpu newBufferWithLength:4096 options:0], early = [gpu newBufferWithLength:1664 options:0];
        early.label = @"too early";
        struct fm_place held[2];
        IS(fm_where(picture, &held[0]) && fm_where(buffer, &held[1]), "this Mac does not tell where things lie");
        IS(held[1].at == buffer.gpuAddress && held[0].size >= 640 * 360 * 4 && strstr(held[0].what, "640x360 format 94"));
        char line[900];
        // Held; taken out, and that twice; nothing of ours. The first byte behind a thing is not in it.
        IS(fm_look(held[0].at + 100, held, 2, 0, line, sizeof line) == 1 && strstr(line, "+ 64 of") && strstr(line, "which is in the residency set"), "%s", line);
        fm_leaves(early);
        struct fm_place gone;
        IS(fm_where(early, &gone) && fm_look(gone.at + 1663, held, 2, fm_now(), line, sizeof line) == 1 && strstr(line, "buffer too early") && strstr(line, "which was taken out of it 0."), "%s", line);
        IS(!fm_look(gone.at + gone.size + (1ull << 40), held, 2, 0, line, sizeof line) && strstr(line, "in nothing the bridge holds"));
        for (int i = 0; i < FM_GONE; i++) fm_leaves(buffer);            // so many later it is forgotten
        IS(!fm_look(gone.at, held, 0, 0, line, sizeof line), "%s", line);
        IS(fm_look(held[1].at + 4095, &held[1], 1, 0, line, sizeof line) > 1 && !fm_look(held[1].at + 4096, &held[1], 1, 0, line, sizeof line), "%s", line);
        // What is in a set of somebody else's: through a thing that has one, in a class above its own, and the set itself
        id<MTLResidencySet> set = [gpu newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil];
        [set addAllocation:picture];
        [set commit];
        for (int i = 0; i < 2; i++) {
            NSMutableArray *things = [NSMutableArray new], *names = [NSMutableArray new];
            fm_theirs(i ? (id)set : [[Larger alloc] initWith:set], "a scaler", things, names);
            fm_theirs(nil, "nobody", things, names);
            IS(things.count == 1 && things[0] == picture && [names[0] isEqual:@"a scaler"]);
            struct fm_place its;
            IS(fm_where(things[0], &its));
            its.whose = [names[0] UTF8String];
            IS(fm_look(its.at + 1, &its, 1, 0, line, sizeof line) == 1 && strstr(line, "which is in the set of a scaler"), "%s", line);
        }
        // The reports: a new one of each kind, each told once, and one that is none of these
        report(argv[1], "gpuEvent-a.ips", held[0].at + 16, 0);
        report(argv[1], "gpuEvent-b.ips", 0x7000000000000, 1);
        report(argv[1], "gpuEvent-c.ips", 0, 0);
        report(argv[1], "other-d.ips", held[0].at, 0);
        for (int i = 0; i < 2; i++) fm_reads(argv[1], time(NULL) - 60, held, 2);
        report(argv[1], "gpuEvent-e.ips", held[1].at, 1);
        fm_reads(argv[1], time(NULL) + 60, held, 2);                    // too old for that look
        puts("fault-map: PASS");
        return 0;
    }
}
OBJC
/usr/bin/clang -O1 -fobjc-arc -Wall -Wno-unused-function -Werror -I"$REPO/tools/metal/bridge" "$TMP/test.m" -framework Foundation -framework Metal -o "$TMP/test"
WINMAC_GPU_FAULT_MAP=1 "$TMP/test" "$TMP/reports" 2> "$TMP/log" || { cat "$TMP/log"; exit 1; }
says() { [ "$(grep -c "$1" "$TMP/log")" = "$2" ] || { echo "fault-map: \"$1\" is not there $2 times:"; cat "$TMP/log"; exit 1; }; }
says 'gpuEvent-a.ips: written to .* in texture 640x360 .* in the residency set' 1
says 'gpuEvent-b.ips: read from 7000000000000, in nothing the bridge holds' 1
says 'gpuEvent-c.ips: no address' 1
says 'other-d\|gpuEvent-e' 0
says 'macOS has written no new report' 2
