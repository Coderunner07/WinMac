#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# How AMD Redstone's two networks do on this Mac's Neural Engine, without the graphics chip and without a title:
#   tools/macos/redstone/neural.sh REDSTONE [--size 2560x1440] [--seconds 180] [--fps 30] [--processor] [--again] [--json]
# REDSTONE is the folder install.sh makes out of AMD's file. neural.py writes the five models of that size to REDSTONE/neural/SIZE, macOS compiles them, and both networks run on
# made-up numbers as they would for a picture: first as fast as they go, then at the pace given, with the processor as busy as with a title: a chip that rests between two pictures gets slower. What the
# Neural Engine makes is held against what the processor makes of the same numbers. And it says up to how many frames a second a made picture is in time (tools/metal/bridge/redstone-spare.h).
# --again: macOS compiles the models anew, as it has to after an update of itself. --processor: everything on the processor, to compare. The graphics chip gets no work; Core ML
# only looks up its name. The third and the fourth model share their memory if the numbers are the same to the bit as with a memory for each; the title does as this test did (share in redstone.json). 0: it works here. 1: it does not, and the line says
# why: the numbers are too far off, macOS gives the models to the processor instead, or it all takes too long.
set -e
folder="$1"
[ -n "$folder" ] || { echo "usage: $0 REDSTONE [--size 2560x1440] [--seconds 180] [--fps 30] [--processor] [--again] [--json]" >&2; exit 2; }
shift
here="$(cd "$(dirname "$0")" && pwd)"
size=1920x1080; before=; again=
for a in "$@"; do [ "$before" != --size ] || size="$a"; [ "$a" != --again ] || again=1; before="$a"; done
work="$(mktemp -d)"
trap 'rm -r "$work"' EXIT
# Models that another state of neural.py wrote, or that somebody changed, are made again.
if ! /usr/bin/python3 -E -s -B "$here/neural.py" --check "$folder" "$size" > /dev/null; then
    said="$(/usr/bin/python3 -E -s -B "$here/neural.py" --make "$folder" "$size")" || { echo "$said"; exit 1; }
elif [ -n "$again" ]; then
    for part in "$folder/neural/$size/"*.mlmodelc; do [ ! -d "$part" ] || rm -r "$part"; done
fi
cat > "$work/neural.mm" <<'MM'
#include "redstone-neural.h"
#include <algorithm>
#include <atomic>
#include <cmath>
#include <ctime>
#include <mach/mach.h>
#include <memory>
#include <sys/resource.h>
#include <thread>
#include <unistd.h>
using namespace rsneural;
static double now() { return double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e6; }
static double processor() { rusage r; getrusage(RUSAGE_SELF, &r); return double(r.ru_utime.tv_sec + r.ru_stime.tv_sec) * 1e3 + double(r.ru_utime.tv_usec + r.ru_stime.tv_usec) / 1e3; }
static double held() { task_vm_info_data_t t; mach_msg_type_number_t n = TASK_VM_INFO_COUNT; return task_info(mach_task_self(), TASK_VM_INFO, task_info_t(&t), &n) ? 0 : double(t.phys_footprint) / 1e6; }
static bool as_json = false;
[[noreturn]] static void no(const std::string &why)
{
    if (as_json) printf("{\"ok\":false,\"why\":\"%s\"}\n", [[@(why.c_str()) stringByReplacingOccurrencesOfString:@"\"" withString:@"'"] UTF8String]);
    else printf("AMD Redstone's networks do not run on the Neural Engine here: %s\n", why.c_str());
    exit(1);
}
template <typename F> static void each(Field &f, bool write, F what)
{
    CVPixelBufferLockBaseAddress(f.pixels, write ? 0 : kCVPixelBufferLock_ReadOnly);
    auto *p = static_cast<uint8_t *>(CVPixelBufferGetBaseAddress(f.pixels));
    for (size_t y = 0; y < size_t(f.shape.channels) * f.shape.height; y++) what(reinterpret_cast<__fp16 *>(p + y * f.row()), y);
    CVPixelBufferUnlockBaseAddress(f.pixels, write ? 0 : kCVPixelBufferLock_ReadOnly);
}
// Soft hills between 0 and 1 with a little noise, others in every channel, the same on every Mac
static void fill(Field &f, uint32_t r = 1)
{
    each(f, true, [&](__fp16 *row, size_t y) {
        const unsigned c = unsigned(y / f.shape.height), at = unsigned(y % f.shape.height);
        for (unsigned x = 0; x < f.shape.width; x++) {
            r = r * 1664525 + 1013904223;
            row[x] = __fp16(0.5f + 0.4f * sinf(float(x) * 0.05f + float(c)) * cosf(float(at) * 0.04f - float(c)) + float(r >> 24) / 5120);
        }
    });
}
// Mean distance, in percent of the mean size of the numbers: of the whole field, and of the worst square of 16 points in it. A model that macOS translated wrongly was
// right in every second square.
struct Off { double all, square; };
static Off off(Field &a, Field &b)
{
    std::vector<__fp16> kept;
    each(b, false, [&](__fp16 *row, size_t) { kept.insert(kept.end(), row, row + b.shape.width); });
    double sum = 0, size = 0;
    const unsigned wide = (a.shape.width + 15) / 16, high = (a.shape.height + 15) / 16;
    std::vector<double> squares(size_t(wide) * high);
    each(a, false, [&](__fp16 *row, size_t y) {
        double *const line = &squares[y % a.shape.height / 16 * wide];
        for (unsigned x = 0; x < a.shape.width; x++) { const double v = kept[y * a.shape.width + x], d = fabs(double(row[x]) - v); sum += d; line[x / 16] += d; size += fabs(v); }
    });
    if (!(size > 0) || !std::isfinite(sum)) return { 1e9, 1e9 };
    size /= double(a.shape.channels) * a.shape.width * a.shape.height;
    double worst = 0;
    for (size_t i = 0; i < squares.size(); i++) {
        const unsigned w = std::min(16u, a.shape.width - unsigned(i % wide) * 16), h = std::min(16u, a.shape.height - unsigned(i / wide) * 16);
        worst = std::max(worst, squares[i] / (double(a.shape.channels) * w * h));
    }
    return { 100 * sum / (double(a.shape.channels) * a.shape.width * a.shape.height) / size, 100 * worst / size };
}
static std::vector<__fp16> numbers(Field &f) { std::vector<__fp16> v; each(f, false, [&](__fp16 *row, size_t) { v.insert(v.end(), row, row + f.shape.width); }); return v; }
// Two models in one memory: is everything that comes out the same, to the bit, as with a memory for each?
static bool same_shared(Networks &one, NSString *folder, unsigned w, unsigned h, bool on_processor)
{
    std::string why;
    auto two = std::make_unique<Networks>();
    if (!two->open(folder, w, h, why, on_processor, false)) no(why);
    for (int i = 0; i < 3; i++) {
        for (Networks *n : { &one, two.get() }) {
            fill(n->in(Look), uint32_t(i + 1));
            fill(n->in(Blend), uint32_t(i + 1));
            if (!n->first(why) || !n->second(why)) no(why);
        }
        for (const auto &[a, b] : { std::pair{ numbers(one.way()), numbers(two->way()) }, std::pair{ numbers(one.out(Blend)), numbers(two->out(Blend)) } })
            if (a.size() != b.size() || memcmp(a.data(), b.data(), a.size() * sizeof a[0])) return false;
    }
    return true;
}
struct Times {
    std::vector<double> all, part[2];
    static double at(std::vector<double> v, double where) { std::sort(v.begin(), v.end()); return v.empty() ? 0 : v[size_t(double(v.size() - 1) * where)]; }
    void picture(Networks &n)
    {
        std::string why;
        double sum = 0;
        for (int p = 0; p < 2; p++) {
            const double t = now();
            if (!(p ? n.second(why) : n.first(why))) no(why);
            part[p].push_back(now() - t);
            sum += part[p].back();
        }
        all.push_back(sum);
    }
};
int main(int argc, char **argv)
{
    @autoreleasepool {
        unsigned w = 1920, h = 1080;
        double seconds = 5, fps = 30;
        bool on_processor = false;
        for (int i = 2; i < argc; i++) {
            const std::string a = argv[i];
            if (a == "--json") as_json = true;
            else if (a == "--again") continue;
            else if (a == "--processor") on_processor = true;
            else if (i + 1 < argc && a == "--size") { if (sscanf(argv[++i], "%ux%u", &w, &h) != 2) no("what size is that?"); }
            else if (i + 1 < argc && a == "--seconds") seconds = atof(argv[++i]);
            else if (i + 1 < argc && a == "--fps") fps = std::max(1.0, atof(argv[++i]));
            else no("unknown: " + a);
        }
        NSString *folder = [NSString stringWithFormat:@"%s/neural/%ux%u", argv[1], w, h];
        std::string why;
        const double empty = held(), t0 = now();
        auto n = std::make_unique<Networks>();
        if (!n->open(folder, w, h, why, on_processor, true)) no(why);
        const double opened = now() - t0;
        double memory = held() - empty;
        const bool share = same_shared(*n, folder, w, h, on_processor);
        if (!share) {
            n = std::make_unique<Networks>();
            const double before = held();
            if (!n->open(folder, w, h, why, on_processor, false)) no(why);
            memory = held() - before;
        }
        fill(n->in(Look));
        fill(n->in(Blend));
        Times fast, paced;
        const double c0 = processor();
        for (int i = 0; i < 60; i++) fast.picture(*n);
        const double cost = (processor() - c0) / 60;
        double wrong = 0, square = 0;
        const char *most = "";
        if (!on_processor) {
            auto other = std::make_unique<Networks>();
            if (!other->open(folder, w, h, why, true)) no(why);
            // Each model by itself, on what the Neural Engine had: a small difference in the first one grows from model to model, on either side. Where two models share their memory, what the
            // first of them had is gone, so each runs once more here on what lies in its field now.
            for (int p = 0; p < PARTS; p++) {
                std::vector<__fp16> kept;
                each(n->in(p), false, [&](__fp16 *row, size_t) { kept.insert(kept.end(), row, row + n->in(p).shape.width); });
                each(other->in(p), true, [&](__fp16 *row, size_t y) { memcpy(row, &kept[y * other->in(p).shape.width], other->in(p).shape.width * sizeof *row); });
                if (!n->run(p, why) || !other->run(p, why)) no(why);
                for (int i = 0; i < 2 && told(p).out[i]; i++) {
                    const Off is = off(n->out(p, i), other->out(p, i));
                    wrong = std::max(wrong, is.all);
                    if (is.square > square) { square = is.square; most = told(p).name; }
                }
            }
        }
        // Without a title nothing keeps the processor awake, and it moves the pictures between the models: on some chips its part then takes far longer.
        std::atomic<bool> over{ false };
        std::thread busy[2];
        for (std::thread &t : busy) t = std::thread([&over] { for (volatile unsigned x = 0; !over; ) x = x + 1; });
        rs_deadline(3, 10);                         // as the thread that does it for the title has (fg-neural.h)
        const double begin = now();
        for (int i = 0; now() - begin < seconds * 1e3; i++) {
            const double next = begin + i * 1e3 / fps;
            if (next > now()) usleep(useconds_t((next - now()) * 1e3));
            paced.picture(*n);
            if (!as_json && (i + 1) % int(fps * 30) == 0) {
                std::vector<double> last(paced.all.end() - int(fps * 30), paced.all.end());
                printf("  after %3.0f s: %.2f ms for a picture, 99 of 100 within %.2f, the longest %.2f\n", (now() - begin) / 1e3, Times::at(last, .5), Times::at(last, .99), Times::at(last, 1));
                fflush(stdout);
            }
        }
        over = true;
        for (std::thread &t : busy) t.join();
        // Of three parts the best one: what else the Mac does for a moment is not the chip's, and this counts until the next update of macOS.
        double half = 1e9;
        for (size_t i = 0, n = paced.all.size(); i < 3; i++) if (n >= 3) half = std::min(half, Times::at({ paced.all.begin() + long(i * n / 3), paced.all.begin() + long((i + 1) * n / 3) }, .5));
        const std::string no_good = on_processor ? "" : refused(square, Times::at(fast.all, .5), cost, half);
        const bool good = no_good.empty();
        if (as_json) printf("{\"ok\":%s,\"ms\":%.2f,\"paced\":%.2f,\"worst\":%.2f,\"processor_ms\":%.2f,\"open_s\":%.2f,\"mb\":%.0f,\"off\":%.2f,\"share\":%s,\"why\":\"%s\"}\n", good ? "true" : "false", Times::at(fast.all, .5),
                            half, Times::at(paced.all, 1), cost, opened / 1e3, memory, square, share ? "true" : "false", no_good.c_str());
        else {
            printf("%ux%u, %s: opened in %.1f s, %.0f MB\n  one after the other: %.2f ms for a picture", w, h, on_processor ? "on the processor" : "on the Neural Engine", opened / 1e3, memory, Times::at(fast.all, .5));
            printf(", %.2f to find the way and %.2f to blend, %.2f ms of the processor for each", Times::at(fast.part[0], .5), Times::at(fast.part[1], .5), cost);
            printf("\n  %.0f in a second for %.0f s: %.2f ms, 99 of 100 within %.2f, the longest %.2f: in time for a title of up to %.0f frames a second\n", fps, seconds, half, Times::at(paced.all, .99), Times::at(paced.all, 1), rs_paces(half * 1e-3));
            if (!on_processor) printf("  %.2f %% off what the processor makes of the same numbers, %.2f %% in the worst square (%s): %s\n", wrong, square, most, good ? "good" : no_good.c_str());
        }
        return good ? 0 : 1;
    }
}
MM
/usr/bin/clang++ -arch arm64 -std=c++20 -mmacosx-version-min=15.0 -O2 -fobjc-arc -Wall -Wextra -I"$here/../../metal/bridge" "$work/neural.mm" -framework CoreML -framework CoreVideo -framework IOSurface -framework Foundation -o "$work/neural"
"$work/neural" "$folder" "$@"
