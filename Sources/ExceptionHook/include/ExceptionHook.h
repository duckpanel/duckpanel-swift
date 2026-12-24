#include <stddef.h>

typedef struct DPWriter DPWriter;
typedef void (*DPAfter)(void *, const char *);
DPWriter *DPInstall(int fd, DPAfter after, void *context);
void DPAttempt(void (^work)(void));
int DPCancelled(void);
void DPRemove(DPWriter *writer);
void DPAppend(DPWriter *writer, const void *bytes, size_t length);
void DPClear(DPWriter *writer);

#include <stdint.h>
#include <stdbool.h>

typedef struct {
    uintptr_t base, textEnd;
    uint8_t uuid[16];
    const char *arch;
    bool inApp;
    char name[64];
} DPImage;

void DPImagesStart(void);
int DPImageCount(void);
const DPImage *DPImageAt(int index);
int DPImageFind(uintptr_t addr);

#include <TargetConditionals.h>
#if !TARGET_OS_WATCH
void DPSignalsStart(void);
void DPSignalsStop(void);
void DPTestFaultStage(void);
void DPTestRemoveImage(uintptr_t base);
#include <mach/mach.h>
void DPMainCapture(void);
int DPSampleMain(uintptr_t *out, int max);
int DPSample(thread_t target, uintptr_t low, uintptr_t high, uintptr_t *out, int max);
void DPTestSampleFailure(bool fail);
void DPTestInterruptSample(void);
void DPTestSampleFault(void);
void DPTestSampleFlags(bool crashing, bool traced);
#ifndef __swift__
#include <stdatomic.h>
#include <pthread.h>
extern _Atomic(pthread_t) DPCrashing;
extern _Atomic(thread_t) DPSuspendedTarget;
extern atomic_bool DPWritten, DPReading;
extern atomic_int DPSignalFD;
char *DPSignalCrumbs(int fd, char *out);
#endif
#endif
