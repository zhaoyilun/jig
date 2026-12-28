#ifndef JIG_FFI_H
#define JIG_FFI_H

#include <stddef.h>
#include <stdint.h>

typedef struct {
    const uint8_t* ptr;
    size_t len;
} JigConstSliceU8;

typedef struct {
    uint8_t* ptr;
    size_t len;
} JigSliceU8;

#endif /* JIG_FFI_H */
