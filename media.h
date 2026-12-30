#include <stddef.h>
#include <stdint.h>

// Pictures and video frames are handed out as retained CVPixelBufferRefs that are
// IOSurface backed, so the UI binds them as Metal textures without copying pixels.

void vp_photo_request(const uint8_t *path, size_t path_len, uint64_t key,
                      uint32_t max_dim, uint32_t square, uint32_t page, uint32_t turns);
int32_t vp_photo_take(uint64_t *key, uint32_t *w, uint32_t *h, uint32_t *source_w,
                      uint32_t *source_h, uint32_t *pages, uint64_t *buffer);
void vp_release(uint64_t buffer);

int32_t vp_video_open(const uint8_t *path, size_t path_len, uint32_t autoplay);
int32_t vp_video_frame(uint32_t *w, uint32_t *h, uint64_t *buffer);
void vp_video_info(uint32_t *pos_ms, uint32_t *dur_ms, uint32_t *playing);
void vp_video_seek(uint32_t permille);
void vp_video_mute(uint32_t muted);
void vp_video_toggle(void);
void vp_video_close(void);
uint32_t vp_video_surface(float x, float y, float w, float h, uint32_t on);
