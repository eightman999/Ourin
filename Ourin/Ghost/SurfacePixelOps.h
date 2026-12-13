#ifndef OURIN_SURFACE_PIXEL_OPS_H
#define OURIN_SURFACE_PIXEL_OPS_H

#include <stddef.h>
#include <stdint.h>

typedef enum {
    OurinNormal,
    OurinOverlayFast,
    OurinInterpolate,
    OurinAsIs,
    OurinReplace,
    OurinReduce
} OurinPixelMode;

// Count is in RGBA pixels, not bytes. The caller clips the row to both buffers.
void OurinCompositeRow(uint8_t * _Nonnull dst, const uint8_t * _Nonnull src,
                       size_t count, OurinPixelMode mode, double opacity);
void OurinUnpremultiplyRGBA(uint8_t * _Nonnull pixels, size_t count);

#endif
