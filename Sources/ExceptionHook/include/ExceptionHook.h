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
