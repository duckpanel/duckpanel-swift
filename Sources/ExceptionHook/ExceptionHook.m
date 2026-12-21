#import "ExceptionHook.h"
#import <Foundation/Foundation.h>
#include <stdatomic.h>
#include <unistd.h>
#include <pthread.h>

// Only normal client queues wait. The exception callback makes one nonblocking
// attempt to claim the pre-opened descriptor and its pre-encoded breadcrumb ring.
struct DPWriter {
    int fd;
    struct DPWriter *previous;
    unsigned next, count;
    char crumbs[100][2048];
    size_t lengths[100];
};
static DPWriter *current;
static _Atomic(NSUncaughtExceptionHandler *) chained;
static pthread_mutex_t clients = PTHREAD_MUTEX_INITIALIZER;
static atomic_flag busy = ATOMIC_FLAG_INIT;
static char buffer[1024 + 8192 + 100 * 2048 + 102 + 100 * 2049];

static void enter(void) {
    while (atomic_flag_test_and_set(&busy)) sched_yield();
}

// NUL-separated UTF-8 strings, then newline-separated JSON crumbs.
static char *field(char *out, NSString *value, CFIndex limit) {
    CFIndex used = 0;
    if (value) {
        CFStringGetBytes((__bridge CFStringRef)value, CFRangeMake(0, value.length),
                         kCFStringEncodingUTF8, '?', false, (UInt8 *)out, limit, &used);
    }
    for (CFIndex i = 0; i < used; ++i) if (!out[i]) out[i] = '?';
    out[used] = 0;
    return out + used + 1;
}

static void capture(NSException *exception) {
    NSUncaughtExceptionHandler *next = atomic_load(&chained);
    NSArray<NSString *> *symbols = exception.callStackSymbols;
    if (!atomic_flag_test_and_set(&busy)) {
        DPWriter *w = current;
        if (w) {
            char *p = field(buffer, exception.name, 1024);
            p = field(p, exception.reason, 8192);
            for (NSUInteger i = 0; i < MIN(symbols.count, 100); ++i)
                p = field(p, symbols[i], 2048);
            for (unsigned i = 0; i < w->count; ++i) {
                unsigned slot = (w->next + 100 - w->count + i) % 100;
                memcpy(p, w->crumbs[slot], w->lengths[slot]);
                p += w->lengths[slot];
                *p++ = '\n';
            }
            write(w->fd, buffer, p - buffer);
        }
        atomic_flag_clear(&busy);
    }
    if (next) next(exception);
}

DPWriter *DPInstall(int fd) {
    DPWriter *w = calloc(1, sizeof(*w));
    if (!w) return NULL;
    w->fd = fd;
    pthread_mutex_lock(&clients);
    enter();
    w->previous = current;
    current = w;
    atomic_flag_clear(&busy);
    if (!w->previous) {
        atomic_store(&chained, NSGetUncaughtExceptionHandler());
        NSSetUncaughtExceptionHandler(capture);
    }
    pthread_mutex_unlock(&clients);
    return w;
}

void DPRemove(DPWriter *w) {
    pthread_mutex_lock(&clients);
    enter();
    DPWriter **link = &current;
    while (*link != w) link = &(*link)->previous;
    *link = w->previous;
    atomic_flag_clear(&busy);
    if (!current && NSGetUncaughtExceptionHandler() == capture)
        NSSetUncaughtExceptionHandler(atomic_load(&chained));
    pthread_mutex_unlock(&clients);
    close(w->fd);
    free(w);
}

void DPAppend(DPWriter *w, const void *bytes, size_t length) {
    if (length > 2048) return;
    enter();
    memcpy(w->crumbs[w->next], bytes, length);
    w->lengths[w->next] = length;
    w->next = (w->next + 1) % 100;
    if (w->count < 100) ++w->count;
    atomic_flag_clear(&busy);
}

void DPClear(DPWriter *w) {
    enter();
    w->count = w->next = 0;
    atomic_flag_clear(&busy);
}
