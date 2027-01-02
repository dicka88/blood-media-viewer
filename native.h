#include <stddef.h>
#include <stdint.h>

// macOS behaviour pkg/ui does not expose: menus, keyboard, trackpad and mouse
// gestures, "Open With", file drag and drop, fullscreen and the Trash.

// Events native code sends to the app, shared with the numbers in state.blood.
// Gestures carry x and y.
enum {
    EvPinch = 40, EvSmartZoom, EvPan, EvWheelZoom, EvOpenPath, EvResize, EvChrome, EvFullscreen,
    EvListed,  // a listing made in the background is ready
    EvSay,     // a message to show, in `path`
    EvScroll,  // scrolling over the grid
    EvCell,    // part of a picture on screen was drawn
    EvPoint,   // right click, in points from the top left
    EvStrip,   // scrolling over the thumbnails
    EvAim,     // where the pointer is as it zooms, in points from the top left
};
#ifdef __OBJC__
#include "codecs/codecs.h"
@class NSString, NSURL;
@class CIImage;
// Defined in media.m: any picture file, upright and in full size; the colour
// space of everything on screen; and the decoders for what macOS can not open.
CIImage *vp_picture(NSURL *url);
CGColorSpaceRef vp_screen_space(void);
const VcApi *vp_codecs(void);

void vp_push(uint32_t kind, float x, float y, NSString *path);
#endif

void vp_app_start(uint64_t host);
int32_t vp_app_event(uint32_t *kind, float *x, float *y, uint8_t *path, size_t path_cap, uint64_t *path_len);
// `bottom` and `right` are the points taken by bars below and beside the picture.
void vp_app_state(uint32_t zoomed, const uint8_t *title, size_t title_len, const uint8_t *subtitle,
                  size_t subtitle_len, uint32_t top, uint32_t bottom, uint32_t right, uint32_t flags);
void vp_fullscreen(uint32_t on);
uint32_t vp_window_width(void);
uint32_t vp_window_height(void);
// Screen pixels per point of the display the window is on.
float vp_window_scale(void);
uint32_t vp_resizing(void);
// Is Reduce Motion on in System Settings?
uint32_t vp_reduce_motion(void);
// Copy, print, export, edit, open with, wallpaper and new window for the file on screen; 0 on success.
int32_t vp_action(uint32_t cmd, const uint8_t *path, size_t path_len, uint32_t turns);
// Camera details of a file as "LABEL\tvalue\n" lines.
void vp_details(const uint8_t *path, size_t path_len, uint8_t *out, size_t out_cap, uint64_t *out_len);
