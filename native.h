#include <stddef.h>
#include <stdint.h>

// macOS behaviour pkg/ui does not expose: menus, keyboard, trackpad and mouse
// gestures, "Open With", file drag and drop, fullscreen and the Trash.

void vp_app_start(uint64_t host);
int32_t vp_app_event(uint32_t *kind, float *x, float *y, uint8_t *path, size_t path_cap, uint64_t *path_len);
// `bottom` and `right` are the points taken by bars below and beside the picture.
void vp_app_state(uint32_t zoomed, const uint8_t *title, size_t title_len, const uint8_t *subtitle,
                  size_t subtitle_len, uint32_t top, uint32_t bottom, uint32_t right, uint32_t flags);
void vp_fullscreen(uint32_t on);
uint32_t vp_window_width(void);
// Screen pixels per point of the display the window is on.
float vp_window_scale(void);
uint32_t vp_resizing(void);
// Copy, print, export, edit, wallpaper and new window for the file on screen; 0 on success.
int32_t vp_action(uint32_t cmd, const uint8_t *path, size_t path_len, uint32_t turns);
// Camera details of a file as "LABEL\tvalue\n" lines.
void vp_details(const uint8_t *path, size_t path_len, uint8_t *out, size_t out_cap, uint64_t *out_len);
int32_t vp_trash(const uint8_t *path, size_t path_len);
int32_t vp_untrash(uint8_t *path, size_t path_cap, uint64_t *path_len);
