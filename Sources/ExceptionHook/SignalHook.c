#include "ExceptionHook.h"
#if !TARGET_OS_WATCH
#include <dispatch/dispatch.h>
#include <signal.h>
#include <sys/ucontext.h>
#include <unistd.h>

_Static_assert(ATOMIC_POINTER_LOCK_FREE == 2 && ATOMIC_INT_LOCK_FREE == 2 &&
               ATOMIC_BOOL_LOCK_FREE == 2, "Signal-safe atomics required");

_Atomic(pthread_t) DPCrashing;
_Atomic(thread_t) DPSuspendedTarget;
atomic_bool DPWritten, DPReading;
atomic_int DPSignalFD = -1;

// 0xff cannot occur in a UTF-8 exception name.
#define SIGNAL_MARKER "\xffSIG\0"
#define RECORD(sig, message) [sig] = { SIGNAL_MARKER #sig "\0" message, sizeof(SIGNAL_MARKER #sig "\0" message) }
static const struct { const char *data; size_t length; } records[NSIG] = {
    RECORD(SIGSEGV, "Invalid memory access"), RECORD(SIGBUS, "Invalid memory access"),
    RECORD(SIGILL, "Illegal instruction"), RECORD(SIGFPE, "Arithmetic exception"),
    RECORD(SIGTRAP, "Trace or breakpoint trap"), RECORD(SIGABRT, "Abort"),
    RECORD(SIGSYS, "Bad system call")
};
static atomic_bool chained;
static struct sigaction previous[NSIG];
static uintptr_t addresses[100];
static const DPImage *modules[50];
// F + address:index, M + base:uuid:arch:flag:name, each NUL terminated.
static char body[100 * 24 + 50 * 128 + 100 * 2049];
#if DEBUG
static atomic_bool fault;
void DPTestFaultStage(void) { atomic_store(&fault, true); }
#endif

static char *hex(char *p, uintptr_t value, unsigned digits) {
    while (digits) *p++ = "0123456789abcdef"[(value >> (4 * --digits)) & 15];
    return p;
}

static char *stack(char *p, pthread_t self, ucontext_t *context) {
    unsigned count = 0, used = 0;
    if (!context || !context->uc_mcontext) return p;
    const mcontext_t mc = context->uc_mcontext;
#if defined(__arm64__)
    addresses[count++] = __darwin_arm_thread_state64_get_pc(mc->__ss);
    addresses[count++] = __darwin_arm_thread_state64_get_lr(mc->__ss);
    uintptr_t fp = __darwin_arm_thread_state64_get_fp(mc->__ss);
#else
    addresses[count++] = mc->__ss.__rip;
    uintptr_t fp = mc->__ss.__rbp;
#endif
    uintptr_t top = (uintptr_t)pthread_get_stackaddr_np(self);
    uintptr_t low = top - pthread_get_stacksize_np(self);
#if defined(__arm64__)
    uintptr_t firstFP = fp;
#endif
    while (count < 100 && !(fp & 7) && fp >= low && fp < top && top - fp >= 16) {
        const uintptr_t *pair = (const uintptr_t *)fp;
        // Strip return-address authentication bits from saved arm64 pointers.
        uintptr_t address = pair[1] & 0x0000ffffffffffffULL;
#if defined(__arm64__)
        if (fp == firstFP && address == addresses[1]) --count;
#endif
        addresses[count++] = address;
        if (pair[0] <= fp) break;
        fp = pair[0];
    }
    for (unsigned i = 0; i < count; ++i) {
        const DPImage *image = DPImageAt(DPImageFind(addresses[i]));
        if (!image) continue;
        unsigned index = 0;
        while (index < used && modules[index] != image) ++index;
        if (index == 50) continue;
        if (index == used) modules[used++] = image;
        *p++ = 'F';
        p = hex(p, addresses[i], 16);
        *p++ = ':';
        p = hex(p, index, 2);
        *p++ = 0;
    }
    for (unsigned i = 0; i < used; ++i) {
        const DPImage *image = modules[i];
        *p++ = 'M';
        p = hex(p, image->base, 16);
        *p++ = ':';
        for (unsigned j = 0; j < 16; ++j) p = hex(p, image->uuid[j], 2);
        *p++ = ':';
        for (const char *s = image->arch; *s; ++s) *p++ = *s;
        *p++ = ':';
        *p++ = image->inApp ? '1' : '0';
        *p++ = ':';
        for (const char *s = image->name; *s; ++s) *p++ = *s;
        *p++ = 0;
    }
    return p;
}

static void handle(int sig, siginfo_t *info, void *uap) {
    thread_t target = atomic_exchange(&DPSuspendedTarget, MACH_PORT_NULL);
    if (target) thread_resume(target);
    pthread_t self = pthread_self(), owner = NULL;
    if (!atomic_compare_exchange_strong(&DPCrashing, &owner, self)) {
        if (owner != self) {
            sleep(1);
            sleep(1);
        }
    } else {
        atomic_store(&DPReading, true);
        int fd = atomic_load(&DPSignalFD);
        if (fd >= 0 && !atomic_load(&DPWritten)) {
            write(fd, records[sig].data, records[sig].length);
            fsync(fd);
#if DEBUG
            if (atomic_load(&fault)) *(volatile int *)(uintptr_t)8 = 1;
#endif
            char *end = stack(body, self, uap);
            end = DPSignalCrumbs(fd, end);
            write(fd, body, end - body);
            fsync(fd);
        }
        atomic_store(&DPReading, false);
    }
    DPSignalsStop();
    const struct sigaction *old = &previous[sig];
    if (old->sa_handler == SIG_DFL || old->sa_handler == SIG_IGN ||
        old->sa_sigaction == handle) return;
    // A later reporter may have saved us before a close and reopen.
    if (atomic_exchange(&chained, true)) {
        // Retrying a faulting instruction must not re-enter that reporter.
        struct sigaction action = { .sa_handler = SIG_DFL };
        sigaction(sig, &action, NULL);
        return;
    }
    if (old->sa_flags & SA_SIGINFO) old->sa_sigaction(sig, info, uap);
    else old->sa_handler(sig);
}

void DPSignalsStop(void) {
    for (int sig = 1; sig < NSIG; ++sig) {
        struct sigaction action;
        if (records[sig].data && !sigaction(sig, NULL, &action) &&
            action.sa_sigaction == handle) sigaction(sig, &previous[sig], NULL);
    }
}

void DPSignalsStart(void) {
    atomic_store(&chained, false);
    DPImagesStart();
#if !TARGET_OS_TV
    static char alternate[64 * 1024] __attribute__((aligned(16)));
    dispatch_async(dispatch_get_main_queue(), ^{
        stack_t stack = { .ss_sp = alternate, .ss_size = sizeof(alternate) };
        stack_t existing;
        if (!sigaltstack(NULL, &existing) && (existing.ss_flags & SS_DISABLE))
            sigaltstack(&stack, NULL);
    });
#endif
    struct sigaction action = { .sa_flags = SA_SIGINFO | SA_ONSTACK };
    action.sa_sigaction = handle;
    for (int sig = 1; sig < NSIG; ++sig) {
        if (records[sig].data) sigaction(sig, &action, &previous[sig]);
    }
}
#endif
