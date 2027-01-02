// SPDX-License-Identifier: GPL-3.0-or-later
// A bridge without AMD Redstone: every function of redstone.h says that it is not there. Not a header: tools/macos/metal-bridge.sh compiles this one file as Objective-C
// where redstone-glue.h cannot be built, and for the library of the native shader preparation, which shows no pictures.
#include "redstone.h"
#include <stdio.h>

static void none(char *why, size_t room) { if (why && room) snprintf(why, room, "this bridge was built without AMD Redstone"); }

int redstone_asked(void) { const char *e = getenv("WINMAC_REDSTONE_FG"); return e && e[0] && strcmp(e, "0") != 0; }
int redstone_there(id<MTLDevice> device, char *why, size_t room) { (void)device; none(why, room); return 0; }
id<MTLComputePipelineState> redstone_take_program(int depth_is_r32f) { (void)depth_is_r32f; return nil; }
struct redstone_take redstone_take_args(uint32_t w, uint32_t h, float mv_sx, float mv_sy, float near_plane, float far_plane, int reversed)
{
    (void)near_plane; (void)far_plane; (void)reversed;
    return (struct redstone_take){ w, h, mv_sx, mv_sy, 0, 0 };
}
int redstone_has_size(uint64_t w, uint64_t h, uint64_t in_w, uint64_t in_h) { (void)w; (void)h; (void)in_w; (void)in_h; return 1; }
int redstone_ready(MTLPixelFormat format, uint64_t w, uint64_t h, uint64_t in_w, uint64_t in_h, char *why, size_t room)
{
    (void)format; (void)w; (void)h; (void)in_w; (void)in_h; none(why, room);
    return -1;
}
int redstone_make(id<MTLCommandBuffer> commands, const struct redstone_picture *picture, char *why, size_t room) { (void)commands; (void)picture; none(why, room); return -1; }
int redstone_neural(void) { return 0; }
double redstone_neural_takes(void) { return 0; }
int redstone_ahead(id<MTLCommandBuffer> commands, const struct redstone_picture *picture, struct redstone_ahead **ahead, char *why, size_t room)
{
    (void)commands; (void)picture; *ahead = NULL; none(why, room);
    return -1;
}
int redstone_act(struct redstone_ahead *ahead, int act, id<MTLCommandBuffer> commands, id<MTLFence> fence, char *why, size_t room)
{
    (void)ahead; (void)act; (void)commands; (void)fence; none(why, room);
    return 0;
}
int redstone_network(struct redstone_ahead *ahead, int which, char *why, size_t room) { (void)ahead; (void)which; none(why, room); return 0; }
void redstone_let_go(struct redstone_ahead *ahead) { (void)ahead; }
int redstone_times_ready(MTLPixelFormat format, uint64_t w, uint64_t h) { (void)format; (void)w; (void)h; return -1; }
int redstone_times(id<MTLCommandBuffer> commands, struct redstone_ahead *ahead, float t, id<MTLTexture> before, id<MTLTexture> now, id<MTLTexture> middle, id<MTLTexture> out, id<MTLFence> fence,
                   char *why, size_t room)
{
    (void)commands; (void)ahead; (void)t; (void)before; (void)now; (void)middle; (void)out; (void)fence; none(why, room);
    return 0;
}
float redstone_camera_share(void) { return 0; }
const char *redstone_way(void) { return ""; }
