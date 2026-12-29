#!/bin/bash
# patches-wine12/wine-ntdll-macos-longjmp-keeps-masks.patch: a fault in a system call is left with the function the patch
# names, as handle_syscall_fault does it, and another thread keeps its blocked signals. No Wine and no game.
# Needs an Apple Silicon Mac and the Xcode command line tools. Any Apple family: no GPU is used.
set -euo pipefail
[ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ] || { echo "skipped: needs an Apple Silicon Mac"; exit 0; }
root="$(cd "$(dirname "$0")/../../.." && pwd)"
patch="$root/tools/macos/patches-wine12/wine-ntdll-macos-longjmp-keeps-masks.patch"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# What the patch jumps with on macOS: the assignment between its #ifdef __APPLE__ and #else.
leave="$(sed -n '/^+#ifdef __APPLE__/,/^+#else/s/^+.*PC_sig(context) *= (ULONG_PTR)\([A-Za-z_]*\);.*/\1/p' "$patch")"
[ -n "$leave" ] || { echo "the patch names no function for macOS"; exit 1; }

cat > "$tmp/masks.c" <<'C'
#define _XOPEN_SOURCE 700
#define _DARWIN_C_SOURCE
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/ucontext.h>
#include <unistd.h>

static jmp_buf buf;
static atomic_int blocked, done;
static int kept;

static int is_blocked(int sig)
{
    sigset_t s;
    pthread_sigmask(SIG_BLOCK, NULL, &s);
    return sigismember(&s, sig);
}

// A thread inside a server call: its signals are blocked until the reply is there.
static void *caller(void *arg)
{
    sigset_t s;
    sigemptyset(&s);
    sigaddset(&s, SIGUSR1);
    pthread_sigmask(SIG_BLOCK, &s, NULL);
    atomic_store_explicit(&blocked, 1, memory_order_release);
    while (!atomic_load_explicit(&done, memory_order_acquire)) usleep(1000);
    kept = is_blocked(SIGUSR1);
    return arg;
}

// As handle_syscall_fault: the interrupted thread goes on in LEAVE(buf, 1).
static void fault(int sig, siginfo_t *info, void *context)
{
    ucontext_t *uc = context;
    (void)sig; (void)info;
    uc->uc_mcontext->__ss.__x[0] = (uintptr_t)buf;
    uc->uc_mcontext->__ss.__x[1] = 1;
    uc->uc_mcontext->__ss.__pc = (uintptr_t)LEAVE;
}

int main(void)
{
    struct sigaction sa = { .sa_sigaction = fault, .sa_flags = SA_SIGINFO };
    pthread_t thread;
    sigset_t open;
    int returned;

    // Wine's own handlers block these while they run.
    sigemptyset(&sa.sa_mask);
    sigaddset(&sa.sa_mask, SIGUSR1);
    sigaction(SIGSEGV, &sa, NULL);
    sigaction(SIGBUS, &sa, NULL);
    // Open at the start, whatever the shell that runs this had blocked.
    sigemptyset(&open);
    sigaddset(&open, SIGUSR1);
    sigaddset(&open, SIGSEGV);
    sigaddset(&open, SIGBUS);
    pthread_sigmask(SIG_UNBLOCK, &open, NULL);
    if (pthread_create(&thread, NULL, caller, NULL)) {
        fprintf(stderr, "no second thread\n");
        return 1;
    }
    while (!atomic_load_explicit(&blocked, memory_order_acquire)) usleep(1000);
    if (!(returned = setjmp(buf))) *(volatile int *)16 = 0;
    atomic_store_explicit(&done, 1, memory_order_release);
    pthread_join(thread, NULL);
    printf("returned %d, own signals open %d, other thread still blocked %d\n",
           returned, !is_blocked(SIGUSR1) && !is_blocked(SIGSEGV), kept);
    return !(returned == 1 && !is_blocked(SIGUSR1) && !is_blocked(SIGSEGV) && kept);
}
C
build() { xcrun clang -Wall -Wno-deprecated-declarations -O1 -DLEAVE="$1" -o "$tmp/$1" "$tmp/masks.c"; }
build "$leave"
build longjmp
"$tmp/$leave" || { echo "a fault left with $leave does not come back right, or opens another thread's signals"; exit 1; }
# The test sees the fault it is for.
if "$tmp/longjmp" > /dev/null; then echo "longjmp keeps the other thread's signals on this macOS: the patch may no longer be needed"; fi
echo "wine longjmp masks ok"
