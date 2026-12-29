/* A clipboard that is always empty, for systems other than macOS. */
#include <stdint.h>

int64_t bloodlight_clipboard_count(void) { return 0; }
int32_t bloodlight_clipboard_take(uint32_t) { return 0; }
uint64_t bloodlight_clipboard_len(uint32_t) { return 0; }
uint64_t bloodlight_clipboard_read(uint32_t, uint8_t *, uint64_t) { return 0; }
uint64_t bloodlight_clipboard_number(uint32_t) { return 0; }
int32_t bloodlight_clipboard_save(const uint8_t *, uint64_t) { return 0; }
void bloodlight_clipboard_drop(void) {}
int32_t bloodlight_clipboard_put(int32_t, const uint8_t *, uint64_t) { return 0; }
int32_t bloodlight_clipboard_paste(void) { return 0; }
int32_t bloodlight_picture_load(const uint8_t *, uint64_t, uint32_t) { return 0; }
int32_t bloodlight_open(int32_t, const uint8_t *, uint64_t) { return 0; }
