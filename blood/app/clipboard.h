/* What the window needs from the system clipboard. Call everything on the main thread.
 * A copy is taken once and then read part by part, so a picture goes from the clipboard to its file
 * without passing through Blood's memory. */
#ifndef BLOODLIGHT_CLIPBOARD_H
#define BLOODLIGHT_CLIPBOARD_H

#include <stdint.h>

enum { BL_NONE = 0, BL_TEXT = 1, BL_FILES = 2, BL_IMAGE = 3 };
/* Paths in BL_PART_TEXT are separated by a NUL. */
enum { BL_PART_TEXT = 0, BL_PART_APP = 1, BL_PART_APP_NAME = 2, BL_PART_HASH = 3, BL_PART_PIXELS = 4 };
enum { BL_WIDTH = 0, BL_HEIGHT = 1, BL_PIXELS_WIDTH = 2, BL_PIXELS_HEIGHT = 3, BL_FILE_BYTES = 4 };

/* Goes up with every copy anywhere. */
int64_t bloodlight_clipboard_count(void);
/* Takes what is on the clipboard: BL_NONE when it is marked private, too large or Bloodlight's own. */
int32_t bloodlight_clipboard_take(uint32_t pixels);
uint64_t bloodlight_clipboard_len(uint32_t part);
uint64_t bloodlight_clipboard_read(uint32_t part, uint8_t *out, uint64_t cap);
uint64_t bloodlight_clipboard_number(uint32_t which);
/* Writes the picture that was taken as a PNG at `path`, which appears whole or not at all. */
int32_t bloodlight_clipboard_save(const uint8_t *path, uint64_t len);
/* Lets go of what was taken. */
void bloodlight_clipboard_drop(void);
/* Puts text, or the file or PNG at a path, on the clipboard. */
int32_t bloodlight_clipboard_put(int32_t kind, const uint8_t *text, uint64_t len);
/* Presses Command-V in the app in front, when the person has allowed Bloodlight to. */
int32_t bloodlight_clipboard_paste(void);
/* Reads the picture at `path` into BL_PART_PIXELS, at most `pixels` on its wider side. */
int32_t bloodlight_picture_load(const uint8_t *path, uint64_t len, uint32_t pixels);

#endif
