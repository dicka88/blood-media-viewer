#pragma once
#import <CoreVideo/CoreVideo.h>
#import <QuartzCore/CALayer.h>
#include <stdbool.h>

// libcodecs.dylib: pictures and videos macOS can not open itself, decoded by
// FFmpeg. The app loads it the first time it meets such a file. `vc_api` is the
// only symbol it exports. Pixel buffers are BGRA in Display P3 and retained.
typedef struct VcMovie VcMovie;

typedef struct {
    // The first picture, or the video frame at `seconds`; NULL if it can not be read.
    CVPixelBufferRef (*still)(const char *path, double seconds, bool *clear);
    // One line on the streams, such as "VP9 1920 x 1080, 30 fps, Opus".
    bool (*describe)(const char *path, char *out, size_t cap, int *w, int *h, double *seconds);

    // All of these are called on the main thread.
    VcMovie *(*open)(const char *path, bool play, float speed, float volume, bool muted);
    void (*close)(VcMovie *m);
    // The frame to show now, or NULL when that has not changed.
    CVPixelBufferRef (*frame)(VcMovie *m, bool loop);
    // The layer that can show the video by itself, or NULL. While `direct` is on
    // it does, and `frame` returns nothing.
    CALayer *(*layer)(VcMovie *m);
    void (*direct)(VcMovie *m, bool on);
    void (*info)(VcMovie *m, double *pos, double *seconds, bool *playing);
    void (*play)(VcMovie *m, bool on);
    void (*seek)(VcMovie *m, double seconds);
    void (*step)(VcMovie *m, int frames);
    void (*speed)(VcMovie *m, float speed);
    void (*volume)(VcMovie *m, float volume);
    void (*mute)(VcMovie *m, bool muted);
} VcApi;

const VcApi *vc_api(void);
