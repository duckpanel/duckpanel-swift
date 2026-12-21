#include <stddef.h>

typedef struct DPWriter DPWriter;
DPWriter *DPInstall(int fd);
void DPRemove(DPWriter *writer);
void DPAppend(DPWriter *writer, const void *bytes, size_t length);
void DPClear(DPWriter *writer);
