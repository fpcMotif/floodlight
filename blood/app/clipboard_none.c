/* A clipboard that is always empty, for systems other than macOS. */
#include "clipboard.h"

int64_t bloodlight_clipboard_count(void) { return 0; }
int32_t bloodlight_clipboard_take(uint32_t pixels) { (void)pixels; return BL_NONE; }
uint64_t bloodlight_clipboard_len(uint32_t part) { (void)part; return 0; }
uint64_t bloodlight_clipboard_read(uint32_t part, uint8_t *out, uint64_t cap) { (void)part; (void)out; (void)cap; return 0; }
uint64_t bloodlight_clipboard_number(uint32_t which) { (void)which; return 0; }
int32_t bloodlight_clipboard_save(const uint8_t *path, uint64_t len) { (void)path; (void)len; return 0; }
void bloodlight_clipboard_drop(void) {}
int32_t bloodlight_clipboard_put(int32_t kind, const uint8_t *text, uint64_t len) { (void)kind; (void)text; (void)len; return 0; }
int32_t bloodlight_clipboard_paste(void) { return 0; }
int32_t bloodlight_picture_load(const uint8_t *path, uint64_t len, uint32_t pixels) { (void)path; (void)len; (void)pixels; return 0; }
