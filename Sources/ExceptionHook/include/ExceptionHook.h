#include <stddef.h>

typedef struct DPWriter DPWriter;
typedef void (*DPAfter)(void *, const char *);
DPWriter *DPInstall(int fd, DPAfter after, void *context);
void DPAttempt(void (^work)(void));
int DPCancelled(void);
void DPRemove(DPWriter *writer);
void DPAppend(DPWriter *writer, const void *bytes, size_t length);
void DPClear(DPWriter *writer);
