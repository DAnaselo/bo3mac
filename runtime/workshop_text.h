#pragma once
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// Turn a Steam Workshop description (UTF-8 with Steam's [h1] / [b] / [list] markup) into plain
// text that is safe in the game's menus: nothing in it is read as the game's own markup. Writes at
// most dst_size bytes including the terminator, never splits a UTF-8 character, and ends text that
// had to be cut with "...". Returns the length written. The buffers must not overlap.
size_t bo3_workshop_plain_text(const char *src, char *dst, size_t dst_size);

#ifdef __cplusplus
}
#endif
