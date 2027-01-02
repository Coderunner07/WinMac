#!/bin/sh
# ntdll-free-space-no-wait.patch: takes get_free_bytes_for_important_data out of it and lets macOS's answer (made up here)
# come late. Checks that a caller waits for about 250 ms at most, that a quick answer is used, that a late one is kept for
# the next caller of that volume and no other, that one question is open at a time, and that a caller gets its own answer
# when another volume's comes right behind it. Without WINMAC_FREE_SPACE_FIX=1 a caller waits until the answer is
# there, and play-main-mac.sh sets it for the native ARM64 Wine only.
# Takes about 6 s. Needs no Wine, GPU or title.
set -eu

ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
PATCH="$ROOT/tools/macos/patches-wine12/ntdll-free-space-no-wait.patch"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/free-space-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

sed -n '/^[+ ]static LONGLONG get_free_bytes_for_important_data( int fd, dev_t dev )$/,/^[+ ]}$/s/^[+ ]//p' "$PATCH" > "$TMP/ask.h"
grep -q dispatch_semaphore_wait "$TMP/ask.h" || { echo "FAIL: no get_free_bytes_for_important_data in $PATCH" >&2; exit 1; }

cat > "$TMP/test.c" <<'C'
#include <dispatch/dispatch.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/param.h>
#include <time.h>
#include <unistd.h>

typedef long long LONGLONG;
typedef int BOOL;
#define TRUE 1
#define FALSE 0

static atomic_int asked, answer_ms;
static _Atomic LONGLONG answer;

static LONGLONG query_free_bytes_for_important_data( const char *path )
{
    LONGLONG space = answer;

    atomic_fetch_add( &asked, 1 );
    usleep( answer_ms * 1000 );
    return *path == '/' ? space : -2;
}

/* With cross set, another caller asks about another volume between a caller's answer and its return. */
static BOOL cross;
static LONGLONG get_free_bytes_for_important_data( int fd, dev_t dev );

static intptr_t wait_and_cross( dispatch_semaphore_t semaphore, dispatch_time_t timeout )
{
    intptr_t late = dispatch_semaphore_wait( semaphore, timeout );

    if (cross)
    {
        cross = FALSE;
        answer = 666;
        get_free_bytes_for_important_data( open( "/", O_RDONLY ), 2 );
    }
    return late;
}
#define dispatch_semaphore_wait wait_and_cross

#include "ask.h"

static int failed;

static void check( const char *what, int fd, dev_t dev, LONGLONG expected, int least_ms, int most_ms, int questions )
{
    unsigned long long start = clock_gettime_nsec_np( CLOCK_UPTIME_RAW );
    LONGLONG space = get_free_bytes_for_important_data( fd, dev );
    int ms = (clock_gettime_nsec_np( CLOCK_UPTIME_RAW ) - start) / 1000000;
    int ok = space == expected && ms >= least_ms && ms <= most_ms && asked == questions;

    printf( "%s: %s: %lld after %d ms, %d asked\n", ok ? "ok" : "FAIL", what, space, ms, asked );
    failed |= !ok;
}

int main(void)
{
    int fd = open( "/", O_RDONLY );
    const char *fix = getenv( "WINMAC_FREE_SPACE_FIX" );

    if (!fix || strcmp( fix, "1" ))
    {
        answer = 555; answer_ms = 800;
        check( "with the fix off a late answer is waited for", fd, 1, 555, 800, 1400, 1 );
        return failed;
    }

    answer = 111; answer_ms = 5;
    check( "a quick answer is used", fd, 1, 111, 0, 200, 1 );
    answer = 222; answer_ms = 1500;
    check( "a late one is not waited for, the last one is used", fd, 1, 111, 240, 700, 2 );
    check( "no second question while one is open", fd, 1, 111, 0, 100, 2 );
    check( "nothing is made up for another volume", fd, 2, -1, 0, 100, 2 );
    usleep( 1700 * 1000 );
    answer = 333;
    check( "the late answer is there for the next caller", fd, 1, 222, 240, 700, 3 );
    usleep( 1700 * 1000 );
    check( "no path, no question", -1, 1, -1, 0, 100, 3 );
    answer = 444; answer_ms = 5; cross = TRUE;
    check( "a caller gets its own answer", fd, 1, 444, 0, 400, 5 );
    return failed;
}
C
clang -std=gnu2x -Wall -Werror -o "$TMP/test" "$TMP/test.c"
WINMAC_FREE_SPACE_FIX=1 "$TMP/test" 2> "$TMP/err" || { echo "FAIL" >&2; exit 1; }
[ "$(grep -c 'macOS has not said' "$TMP/err")" = 2 ] || { echo "FAIL: a late answer is not in the log" >&2; exit 1; }
WINMAC_FREE_SPACE_FIX=0 "$TMP/test" || { echo "FAIL" >&2; exit 1; }
env -u WINMAC_FREE_SPACE_FIX "$TMP/test" || { echo "FAIL" >&2; exit 1; }

mkdir -p "$TMP/tools/macos"
cp "$ROOT/tools/macos/play-main-mac.sh" "$TMP/tools/macos/"
printf '#!/bin/sh\necho "${WINMAC_FREE_SPACE_FIX:-unset}"\n' > "$TMP/tools/macos/winmac.sh"
chmod +x "$TMP/tools/macos/winmac.sh"
play() { env -i PATH="$PATH" WINMAC_GPU=metal RAYS=0 "$@" sh "$TMP/tools/macos/play-main-mac.sh" test.exe 2>/dev/null; }
[ "$(play WINMAC_WINE_ARM64=1)" = 1 ] || { echo "FAIL: not on for the ARM64 Wine" >&2; exit 1; }
[ "$(play WINMAC_WINE_ARM64=1 WINMAC_FREE_SPACE_FIX=0)" = 0 ] || { echo "FAIL: 0 does not win" >&2; exit 1; }
[ "$(play)" = unset ] || { echo "FAIL: set for Rosetta too" >&2; exit 1; }
echo "free-space-no-wait: passed"
