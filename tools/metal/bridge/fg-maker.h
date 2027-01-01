// SPDX-License-Identifier: GPL-3.0-or-later
// Who really makes the pictures in between just now, and why it is not the one the player chose, for the menu in the game (F10) and panel()'s op 3.
// The numbers are those of crates/winmac-gpu/src/live.rs (FrameMaker). Included by metal-bridge.sh ahead of panel().
#pragma once

enum {
    FG_BY_NOBODY,           // off
    FG_BY_METALFX,          // as chosen
    FG_BY_REDSTONE,         // on the GPU
    FG_BY_REDSTONE_NEURAL,  // its networks on the Neural Engine
    // From here on Redstone was chosen and MetalFX makes them:
    FG_REDSTONE_PREPARES, FG_REDSTONE_LACKS_SIZE, FG_REDSTONE_RESTS, FG_REDSTONE_GIVEN_UP, FG_REDSTONE_MISSING, FG_REDSTONE_CANNOT,
    FG_NOT_NOW,             // on, and nobody made one for a while: no world is drawn, or the title's upscaler brings no depth and motion
};
static _Atomic int rs_lacks_size;                   // the last refusal was for the size
static _Atomic int rs_by_neural;                    // the last picture's networks were on the Neural Engine

// On the presenting thread.
static u64 fg_maker(void)
{
    if (!mfx_fg_enabled || !mfx_fg_ok) return FG_BY_NOBODY;
    const int stands = rs_choice.wanted ? rs_stands(&rs_choice) : -1;
    if (stands == RS_IS_PREPARED) return FG_REDSTONE_PREPARES;
    if (stands == RS_IS_REFUSED) return atomic_load(&rs_lacks_size) ? FG_REDSTONE_LACKS_SIZE : FG_REDSTONE_CANNOT;
    if (stands == RS_IS_RESTING) return FG_REDSTONE_RESTS;
    if (stands == RS_IS_GIVEN_UP) return FG_REDSTONE_GIVEN_UP;
    const u64 last = fg_shown_head ? fg_shown_ts[(fg_shown_head - 1) & (FG_SHOWN_TS - 1)] : 0;
    if (!last || now_ns() - last > 2000000000ull) return FG_NOT_NOW;
    if (stands == RS_IS_AT_IT) return atomic_load(&rs_by_neural) ? FG_BY_REDSTONE_NEURAL : FG_BY_REDSTONE;
    return atomic_load(&rs_missing) ? FG_REDSTONE_MISSING : FG_BY_METALFX;
}
