// SPDX-License-Identifier: GPL-3.0-or-later
// How the camera moved between two pictures, found on the graphics chip from their depth and motion alone: the title hands over no camera, only
// how wide it sees. One text for Metal and for the test on the CPU (camera-test.sh): RS_CODE makes a string of it or leaves it as it is.
//
// Six numbers are looked for, a turn and a step. Three still points give them, so many guesses are made from three points each and the one most
// points agree with is taken: what moves by itself (cars, people, one's own car ahead of the camera) may fill half of the picture. Then all points
// that agree settle it to a fraction of a pixel.
RS_CODE(
constant int RS_COLUMNS = 32;
constant int RS_ROWS = 27;
constant int RS_POINTS = 864;
constant int RS_GUESSES = 256;
constant int RS_ROUNDS = 6;
constant int RS_SUMS = 27;                   // the upper half of a 6 x 6 matrix, then the right side

// x, y: where it is, times the tangent of half the view; d: near / distance, scaled to about 1 (below 0: no point); X, Y: where it was, likewise.
struct RsPoint { float x; float y; float d; float X; float Y; };
// From the camera now to the camera before: r the turn, row by row, t the step in units of d's scale.
struct RsPose { float r[9]; float t[3]; };

static inline RsPose rs_rest()
{
    RsPose c;
    for (int i = 0; i < 9; i++) c.r[i] = i % 4 == 0 ? 1.0f : 0.0f;
    for (int i = 0; i < 3; i++) c.t[i] = 0;
    return c;
}

static inline void rs_seen(thread const RsPose &c, thread const RsPoint &p, thread float *q)
{
    for (int i = 0; i < 3; i++) q[i] = c.r[3 * i] * p.x + c.r[3 * i + 1] * p.y + c.r[3 * i + 2] + c.t[i] * p.d;
}

// How far from where it was c puts the point, in pixels squared. pixels: how many one unit has.
static inline float rs_off(thread const RsPose &c, thread const RsPoint &p, float pixels)
{
    float q[3];
    rs_seen(c, p, q);
    if (!(q[2] > 0.02f)) return 1e12f;
    const float e = (p.X - q[0] / q[2]) * pixels;
    const float f = (p.Y - q[1] / q[2]) * pixels;
    return e * e + f * f;
}

// The point's two equations for a small turn and step on top of c.
static inline void rs_add(thread float *s, thread const RsPose &c, thread const RsPoint &p, float weight)
{
    float q[3];
    rs_seen(c, p, q);
    if (!(q[2] > 0.02f)) return;
    const float k = 1 / q[2];
    const float a = q[0] * k;
    const float b = q[1] * k;
    const float d = p.d * k;
    float u[6];
    float v[6];
    u[0] = -a * b; u[1] = 1 + a * a; u[2] = -b; u[3] = d; u[4] = 0; u[5] = -a * d;
    v[0] = -1 - b * b; v[1] = a * b; v[2] = a; v[3] = 0; v[4] = d; v[5] = -b * d;
    const float e = p.X - a;
    const float f = p.Y - b;
    int n = 0;
    for (int i = 0; i < 6; i++)
        for (int j = i; j < 6; j++) s[n++] += weight * (u[i] * u[j] + v[i] * v[j]);
    for (int i = 0; i < 6; i++) s[n++] += weight * (u[i] * e + v[i] * f);
}

// Cholesky, held back a little: a wall or the sky alone leaves some of the six open, and those then stay as they are.
static inline bool rs_solve(thread const float *s, thread float *z)
{
    float l[6][6];
    float n[6];
    float most = 0;
    int k = 0;
    for (int i = 0; i < 6; i++)
        for (int j = i; j < 6; j++) { l[j][i] = s[k++]; if (i == j) most = max(most, l[i][i]); }
    if (!(most > 0) || !isfinite(most)) return false;
    const float hold = most * 1e-5f;
    for (int j = 0; j < 6; j++) {
        float p = l[j][j] + hold;
        for (int i = 0; i < j; i++) p -= l[j][i] * l[j][i];
        if (!(p > hold * 0.1f)) return false;
        n[j] = 1 / sqrt(p);
        for (int i = j + 1; i < 6; i++) {
            float q = l[i][j];
            for (int h = 0; h < j; h++) q -= l[i][h] * l[j][h];
            l[i][j] = q * n[j];
        }
        float r = s[21 + j];
        for (int h = 0; h < j; h++) r -= l[j][h] * z[h];
        z[j] = r * n[j];
    }
    float far = 0;
    for (int j = 5; j >= 0; j--) {
        float r = z[j];
        for (int h = j + 1; h < 6; h++) r -= l[h][j] * z[h];
        z[j] = r * n[j];
        far = max(far, abs(z[j]));
    }
    return far < 4;                          // false for NaN as well
}

static inline void rs_move(thread RsPose &c, thread const float *z)
{
    const float x = z[0] * 0.5f;
    const float y = z[1] * 0.5f;
    const float w = z[2] * 0.5f;
    const float k = 2 / (1 + x * x + y * y + w * w);
    float n[9];
    n[0] = 1 - k * (y * y + w * w); n[1] = k * (x * y - w); n[2] = k * (x * w + y);
    n[3] = k * (x * y + w); n[4] = 1 - k * (x * x + w * w); n[5] = k * (y * w - x);
    n[6] = k * (x * w - y); n[7] = k * (y * w + x); n[8] = 1 - k * (x * x + y * y);
    const RsPose o = c;
    for (int i = 0; i < 3; i++) {
        for (int j = 0; j < 3; j++) c.r[3 * i + j] = n[3 * i] * o.r[j] + n[3 * i + 1] * o.r[3 + j] + n[3 * i + 2] * o.r[6 + j];
        c.t[i] = n[3 * i] * o.t[0] + n[3 * i + 1] * o.t[1] + n[3 * i + 2] * o.t[2] + z[3 + i];
    }
}

// Which point a guess takes as its first, second and third.
static inline int rs_pick(int guess, int nth)
{
    uint h = uint(guess * 4 + nth + 1) * 2654435761u;
    h ^= h >> 15; h *= 2246822519u; h ^= h >> 13; h *= 3266489917u; h ^= h >> 16;
    return int(h % uint(RS_POINTS));
}

// The camera three points speak for. False: they do not say.
static inline bool rs_guess(thread const RsPoint *three, thread RsPose &c)
{
    c = rs_rest();
    for (int k = 0; k < 3; k++) if (three[k].d < 0) return false;
    for (int round = 0; round < 3; round++) {
        float s[27];
        float z[6];
        for (int i = 0; i < RS_SUMS; i++) s[i] = 0;
        for (int k = 0; k < 3; k++) rs_add(s, c, three[k], 1);
        if (!rs_solve(s, z)) return false;
        rs_move(c, z);
    }
    return true;
}

// How much a point agrees with a guess: 1 fully, 0.5 at two pixels.
static inline float rs_agrees(float off2) { return 4 / (4 + off2); }

// A point's weight when settling: what is further off than the reach counts for little, and the reach shrinks to half a pixel.
static inline float rs_weight(int round, float off2)
{
    const float reach = max(0.5f, 4.0f / float(1 << round));
    const float t = reach * reach / (reach * reach + off2);
    return t * t;
}

// The way back.
static inline RsPose rs_back(thread const RsPose &c)
{
    RsPose o;
    for (int i = 0; i < 3; i++) {
        for (int j = 0; j < 3; j++) o.r[3 * i + j] = c.r[3 * j + i];
        o.t[i] = -(c.r[i] * c.t[0] + c.r[3 + i] * c.t[1] + c.r[6 + i] * c.t[2]);
    }
    return o;
}

// c as a matrix for (x, y, near / distance, 1) with x and y from -1 to 1, one column after the other. from, to: the tangents of half the view.
static inline void rs_matrix(thread const RsPose &c, float scale, float fromX, float fromY, float toX, float toY, thread float *m)
{
    m[0] = c.r[0] * fromX / toX; m[1] = c.r[3] * fromX / toY; m[2] = 0; m[3] = c.r[6] * fromX;
    m[4] = c.r[1] * fromY / toX; m[5] = c.r[4] * fromY / toY; m[6] = 0; m[7] = c.r[7] * fromY;
    m[8] = c.t[0] * scale / toX; m[9] = c.t[1] * scale / toY; m[10] = 1; m[11] = c.t[2] * scale;
    m[12] = c.r[2] / toX; m[13] = c.r[5] / toY; m[14] = 0; m[15] = c.r[8];
}
)
