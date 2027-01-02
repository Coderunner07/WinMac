// WINMAC_GRID_CORNER_LAYERS: the grid that lamps are sorted into is worked out by all cores of the GPU, not by one or two.
//
// To light a picture the title first notes which lamps reach which cell of a coarse grid, a pixel for 32x32 of the picture. It draws what
// each lamp reaches into a pass without a target, and the pixel program writes the lamp into memory. An Apple GPU gives one tile to one
// core, and such a grid is a tile or two (32x32): however many cores there are, one or two do all of it, also what is drawn again at the
// four corners of a cell (WINMAC_GRID_CORNERS, crates/winmac-gpu/src/grid_corners.rs).
//
// Here every drawing of such a pass goes to a layer of its own. There is no target, so a layer holds nothing and costs nothing, but each
// has tiles of its own, and so all cores take part. The title's programs stay as they are: the layer comes from the view mapping of vertex
// amplification with a count of 1. Metal follows it only in a pipeline that may amplify (maxVertexAmplificationCount 2). In another one
// everything stays on the first layer, as before.
//
// Where something is drawn, which cells it covers and what the program writes stay the same. Only which of two drawings writes first is no
// longer the same, and that was never given. The kind flag GRID_APART says which pipelines are meant: those that sort into cells, hold no
// locks and do not choose a layer themselves. A pass that has layers already (WINMAC_CONSERVATIVE_GRID) keeps its own.
//
// WINMAC_GRID_CORNER_LAYERS=N: so many layers, 2 to 64, and the drawings take them in turn. 0 or not set: one, as the title has it. On the
// Metal 4 queue only; the Metal 3 one draws them all on one layer, into the same cells.
#ifndef WINMAC_GRID_CORNERS_H
#define WINMAC_GRID_CORNERS_H
#define GRID_APART (1ull << 37)                     // crates/winmac-gpu/src/metal/bridge.rs has the same
enum { GC_MOST = 64, GC_TILES = 32 };               // with more tiles than that all cores have work as it is

static int gc_set(void)
{
    static int n = -1;
    if (n < 0) {
        const char *e = getenv("WINMAC_GRID_CORNER_LAYERS");
        int v = e ? atoi(e) : 0;
        n = v < 2 ? 0 : v > GC_MOST ? GC_MOST : v;
    }
    return n;
}

// Whether the drawings of a pipeline may be sent to other layers: a vertex program's (kind 1).
static int gc_may(int apart, unsigned long long kind) { return apart && kind == 1 && gc_set(); }

// How many layers the pass of K_PASS's words `o` gets, 0: it stays as it is.
static int gc_layers(const unsigned long long *o)
{
    if (!gc_set() || o[50] > 1 || o[51] > 1 || !o[48] || !o[49] || o[40] || o[44]) return 0;
    for (int i = 0; i < 8; i++) if (o[5 * i]) return 0;
    return (o[48] + 31) / 32 * ((o[49] + 31) / 32) <= GC_TILES ? gc_set() : 0;
}
#endif // WINMAC_GRID_CORNERS_H
