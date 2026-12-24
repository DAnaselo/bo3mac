#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Decode an image file to 8-bit B,G,R,X rows of *width * 4 bytes, top row first, transparent parts
// over black. Images larger than 4096 pixels on a side are scaled down. The caller frees the
// result. Returns NULL if the file is not an image macOS can read.
uint8_t *bo3_workshop_load_image(const char *path, uint32_t *width, uint32_t *height);

// The "Description" of a workshop.json, unshortened UTF-8. The caller frees it. Returns NULL if the
// file cannot be read or has no such text.
char *bo3_workshop_read_description(const char *json_path);

#ifdef __cplusplus
}
#endif
