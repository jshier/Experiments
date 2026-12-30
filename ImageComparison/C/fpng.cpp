// fpng for `encode.c`.
#include "fpng.h"
#include <string.h>

extern "C" size_t encodeByFpng(const uint8_t *pixels, uint32_t width, uint32_t height, uint32_t channels, int slower, uint8_t *file, size_t room) {
    static bool is = (fpng::fpng_init(), true);
    static std::vector<uint8_t> made;
    if (!is || !fpng::fpng_encode_image_to_memory(pixels, width, height, channels, made, slower ? fpng::FPNG_ENCODE_SLOWER : 0) || made.size() > room) return 0;
    memcpy(file, made.data(), made.size());
    return made.size();
}
