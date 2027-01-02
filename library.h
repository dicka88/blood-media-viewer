#include <stddef.h>
#include <stdint.h>

// The folder on screen: listing and watching it, star ratings, moving files.

// Lists `path` in the background, which ends with EvListed, and again whenever it
// changes. With `now` a first listing, without ratings or subfolders, is there at once.
void vp_folder(const uint8_t *path, size_t path_len, uint32_t deep, uint32_t now);
// The latest listing: "name 0x1f modified 0x1f size 0x1f stars 0x1e" per file.
uint64_t vp_listing_size(void);
void vp_listing(uint8_t *out, size_t out_cap, uint64_t *out_len);
// Stars are kept as a Finder tag; 0 removes them. Returns 0 on success.
int32_t vp_rate(const uint8_t *path, size_t path_len, uint32_t stars);
// Asks for a folder, then moves or copies `paths` (split by 0x1e) into it.
void vp_batch(uint32_t copy, const uint8_t *paths, size_t paths_len);
int32_t vp_trash(const uint8_t *path, size_t path_len);
// Takes back the last trash or move; `path` is a file that returned.
int32_t vp_undo(uint8_t *path, size_t path_cap, uint64_t *path_len);
#ifdef __OBJC__
// Is there a trash or move to take back?
BOOL vp_can_take_back(void);
// The folders last looked at, the latest first.
NSArray<NSString *> *vp_recent_folders(void);
void vp_forget_folders(void);
#endif
// The file last looked at in each folder.
void vp_remember(const uint8_t *folder, size_t folder_len, const uint8_t *name, size_t name_len);
void vp_recall(const uint8_t *folder, size_t folder_len, uint8_t *name, size_t name_cap, uint64_t *name_len);
