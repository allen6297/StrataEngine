// A small prefixed decoder API over stb_image.
//
// Prefixed and static because dvui links its own copy of stb, and two
// non-static copies in one binary collide at link time. Exposing three
// functions instead of all of stb also keeps the boundary narrow.
#ifndef STRATA_IMAGE_H
#define STRATA_IMAGE_H

// Decodes to 8-bit RGBA. Returns null on failure; free with strata_image_free.
unsigned char *strata_image_decode(const unsigned char *bytes, int len, int *width, int *height);
void strata_image_free(void *pixels);
// Why the last decode failed. Borrowed, and valid only until the next call.
const char *strata_image_error(void);

#endif
