#pragma once
#include <stdint.h>
#include <string.h>

// Each vector spans two repetitions of the same stationary 4x4 threshold tile.
// Arithmetic stays in x420's high ten bits. Interior offsets are whole vectors.
static inline void MEGradientRow(const uint16_t *src, uint16_t *dst, int width, int row) {
    typedef int16_t Lane __attribute__((ext_vector_type(8), aligned(2)));
    static const Lane threshold[] = {
        {-15,1,-11,5,-15,1,-11,5}, {9,-7,13,-3,9,-7,13,-3},
        {-9,7,-13,3,-9,7,-13,3}, {15,-1,11,-5,15,-1,11,-5}
    };
    const Lane t = threshold[row & 3];
    memcpy(dst, src, 16);
    int x = 8;
    for (; x+16 <= width; x+=8) {
        Lane y, left, right;
        memcpy(&y, src+x, 16);
        memcpy(&left, src+x-8, 16);
        memcpy(&right, src+x+8, 16);
        // Unsigned logical shift, including highlights above code 511.
        Lane code = (y >> 6) & 1023;
        Lane a = ((left >> 6) & 1023) - code, b = ((right >> 6) & 1023) - code;
        Lane smooth = (code > 66) & (code < 256) & (a >= -1) & (a <= 1) & (b >= -1) & (b <= 1);
        Lane delta = (t + 4 + 2*(a+b)) >> 3;
        Lane result = y + ((delta & smooth) * 64);
        memcpy(dst+x, &result, 16);
    }
    memcpy(dst+x, src+x, (width-x)*2);
}
