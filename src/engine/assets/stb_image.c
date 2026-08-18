// stb_image is header-only; this compiles the implementation once, statically,
// behind the narrow API in strata_image.h.
//
// STB_IMAGE_STATIC keeps every stb symbol internal to this translation unit.
// dvui links its own copy, and two non-static copies in one binary are a
// duplicate-symbol error at link time.
//
// Only the formats the engine imports are enabled. Each decoder stb can build
// is code in the binary and attack surface against untrusted files, so the list
// is opt-in.
#define STB_IMAGE_IMPLEMENTATION
#define STB_IMAGE_STATIC
#define STBI_ONLY_PNG
#define STBI_ONLY_JPEG
#define STBI_NO_STDIO
#define STBI_NO_LINEAR
#define STBI_NO_HDR
#include "stb_image.h"

#include "strata_image.h"

unsigned char *strata_image_decode(const unsigned char *bytes, int len, int *width, int *height) {
    int channels = 0;
    // Forced to 4 channels: the GPU pipeline wants RGBA either way, and
    // handling every source layout downstream would be pointless work.
    return stbi_load_from_memory(bytes, len, width, height, &channels, 4);
}

void strata_image_free(void *pixels) {
    stbi_image_free(pixels);
}

const char *strata_image_error(void) {
    const char *reason = stbi_failure_reason();
    return reason ? reason : "unknown";
}
