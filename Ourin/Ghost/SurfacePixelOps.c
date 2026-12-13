#include "SurfacePixelOps.h"
#include <math.h>
#include <string.h>

// Keep the Swift renderer's order of operations, including at half-byte ties.
#pragma clang fp contract(off)

static uint8_t channel(double x) {
    return (uint8_t)round(fmin(1.0, fmax(0.0, x)) * 255.0);
}

void OurinUnpremultiplyRGBA(uint8_t *pixels, size_t count) {
    for (size_t i = 0; i < count; ++i, pixels += 4) {
        const unsigned alpha = pixels[3];
        if (alpha == 255) continue;
        if (alpha == 0) {
            memset(pixels, 0, 3);
            continue;
        }
        for (int c = 0; c < 3; ++c) {
            const unsigned value = (pixels[c] * 255u + alpha / 2) / alpha;
            pixels[c] = value > 255 ? 255 : (uint8_t)value;
        }
    }
}

void OurinCompositeRow(uint8_t *dst, const uint8_t *src, size_t count,
                       OurinPixelMode mode, double opacity) {
    if (mode == OurinReplace && opacity == 1.0) {
        memmove(dst, src, 4 * count);
        return;
    }
    for (size_t i = 0; i < count; ++i, dst += 4, src += 4) {
        // Replace also copies RGB at zero alpha. Reduce keeps the original
        // destination RGB even when the new alpha becomes zero.
        if (mode == OurinReplace) {
            memcpy(dst, src, 3);
            dst[3] = channel(src[3] / 255.0 * opacity);
            continue;
        }
        if (mode == OurinReduce) {
            dst[3] = channel(dst[3] / 255.0 * (src[3] / 255.0 * opacity));
            continue;
        }
        const double da = dst[3] / 255.0;
        double sa = src[3] / 255.0 * opacity;
        switch (mode) {
            case OurinAsIs: sa = opacity; break;
            case OurinOverlayFast: sa *= da; break;
            case OurinInterpolate: sa *= 1.0 - da; break;
            default: break;
        }
        if (sa == 0) {
            if (dst[3] == 0) memset(dst, 0, 3);
            continue;
        }
        if (sa == 1 || dst[3] == 0) {
            memcpy(dst, src, 3);
            dst[3] = sa == 1 ? 255 : channel(sa);
            continue;
        }
        const double out = sa + da * (1 - sa);
        for (int c = 0; c < 3; ++c) {
            const double source = src[c] / 255.0;
            const double dest = dst[c] / 255.0;
            dst[c] = channel((source * sa + dest * da * (1 - sa)) / out);
        }
        dst[3] = channel(out);
    }
}
