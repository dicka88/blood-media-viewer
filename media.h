#include <stddef.h>
#include <stdint.h>

// Pictures and video frames are handed out as retained CVPixelBufferRefs that are
// IOSurface backed, so the UI binds them as Metal textures without copying pixels.

void vp_photo_request(const uint8_t *path, size_t path_len, uint64_t key,
                      uint32_t max_dim, uint32_t mode, uint32_t page, uint32_t turns);
// Takes a request back if its decode has not begun; returns 1 if so, and then no
// result comes.
uint32_t vp_photo_cancel(uint64_t key);
void vp_photo_cancel_all(void);
int32_t vp_photo_take(uint64_t *key, uint32_t *w, uint32_t *h, uint32_t *source_w,
                      uint32_t *source_h, uint32_t *pages, uint64_t *buffer);
void vp_release(uint64_t buffer);

// One row of the grid is one texture, filled in place as its cells are decoded.
uint64_t vp_row_open(uint32_t w, uint32_t h, uint64_t *row);
void vp_row_close(uint64_t row);
void vp_cell_request(const uint8_t *path, size_t path_len, uint64_t row, uint32_t x, uint32_t side);

// Plays an animated picture; returns 0 if it has only one frame.
uint32_t vp_anim_open(const uint8_t *path, size_t path_len, uint32_t box, uint32_t turns);
int32_t vp_anim_frame(uint64_t *buffer);
void vp_anim_close(void);

int32_t vp_video_open(const uint8_t *path, size_t path_len, uint32_t autoplay);
int32_t vp_video_frame(uint32_t *w, uint32_t *h, uint64_t *buffer);
void vp_video_info(uint32_t *pos_ms, uint32_t *dur_ms, uint32_t *playing);
void vp_video_seek(uint32_t ms);
void vp_video_mute(uint32_t muted);
void vp_video_toggle(void);
void vp_video_loop(uint32_t on);
void vp_video_speed(uint32_t percent);
void vp_video_step(int32_t frames);
// The volume, 0 to 100, is kept between runs.
void vp_video_volume(uint32_t percent);
uint32_t vp_video_volume_saved(void);
void vp_video_close(void);
uint32_t vp_video_surface(float x, float y, float w, float h, uint32_t on);
