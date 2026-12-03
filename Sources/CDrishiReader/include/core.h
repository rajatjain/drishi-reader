#ifndef DRISHI_READER_CORE_H
#define DRISHI_READER_CORE_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint8_t *data;
    size_t len;
    int32_t failed;
} SPBuffer;

// Both inputs must be valid, non-null buffers for the duration of the call.
// The output is a suffix for this exact base, or UTF-8 error text on failure.
// Release either result by passing its data and length once to sp_free.
SPBuffer sp_revision(const uint8_t *base, size_t length, const uint8_t *ops, size_t count);
SPBuffer sp_inspect(const uint8_t *base, size_t length);
void sp_free(uint8_t *data, size_t size);

#ifdef __cplusplus
}
#endif
#endif
