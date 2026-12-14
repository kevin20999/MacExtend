#include "SpeakerBuffer.h"
#include <assert.h>
#include <stdio.h>

int main(void) {
    for (int direction = -1; direction <= 1; direction += 2) {
        MXSpeakerBuffer *ring = MXCreateSpeakerBuffer();
        float data[2048], l[256], r[256];
        for (int i = 0; i < 1024; i++) {
            data[2*i] = i / 1024.f;
            data[2*i+1] = -data[2*i];
        }
        MXEnqueue(ring, data, 1024, 10000, 1);
        MXRender(ring, 10000, 256, l, r);
        float last = l[255];
        MXRender(ring, 10256 + direction * 4, 256, l, r);
        float error = 0;
        for (int i = 0; i < 256; i++) {
            assert(l[i] == -r[i]);
            error = fmaxf(error, fabsf((l[i] - last) * 1024 - 1));
            last = l[i];
        }
        printf("direction=%d max step error=%.6f\n", direction, error);
        assert(error < .01f && !MXMissing(ring));
        assert(ring->previousRenderEnd == 10512 + direction);
        free(ring);
    }
}
