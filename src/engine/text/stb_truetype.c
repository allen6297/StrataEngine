// stb_truetype, compiled once and kept to this translation unit.
//
// STB_TRUETYPE_STATIC is what keeps it from colliding with dvui's copy; the
// wrappers below are the only symbols that escape.
#define STB_TRUETYPE_IMPLEMENTATION
#define STB_TRUETYPE_STATIC
#include "stb_truetype.h"

#include "strata_font.h"
#include <stdlib.h>

struct strata_font {
    stbtt_fontinfo info;
};

strata_font *strata_font_open(const unsigned char *bytes, int len) {
    if (len <= 0) return 0;
    strata_font *font = (strata_font *)calloc(1, sizeof(strata_font));
    if (!font) return 0;

    // Offset of the first font in the file: a .ttc holds several, and a plain
    // .ttf is the one-font case of the same lookup.
    int offset = stbtt_GetFontOffsetForIndex(bytes, 0);
    if (offset < 0 || !stbtt_InitFont(&font->info, bytes, offset)) {
        free(font);
        return 0;
    }
    return font;
}

void strata_font_close(strata_font *font) { free(font); }

float strata_font_scale(strata_font *font, float pixels) {
    return stbtt_ScaleForPixelHeight(&font->info, pixels);
}

void strata_font_vmetrics(strata_font *font, int *ascent, int *descent, int *line_gap) {
    stbtt_GetFontVMetrics(&font->info, ascent, descent, line_gap);
}

int strata_font_glyph(strata_font *font, int codepoint) {
    return stbtt_FindGlyphIndex(&font->info, codepoint);
}

void strata_font_hmetrics(strata_font *font, int glyph, int *advance, int *bearing) {
    stbtt_GetGlyphHMetrics(&font->info, glyph, advance, bearing);
}

int strata_font_kern(strata_font *font, int a, int b) {
    return stbtt_GetGlyphKernAdvance(&font->info, a, b);
}

void strata_font_bitmap_box(strata_font *font, int glyph, float scale,
                            int *x0, int *y0, int *x1, int *y1) {
    stbtt_GetGlyphBitmapBox(&font->info, glyph, scale, scale, x0, y0, x1, y1);
}

void strata_font_rasterize(strata_font *font, int glyph, float scale,
                           unsigned char *out, int width, int height, int stride) {
    stbtt_MakeGlyphBitmap(&font->info, out, width, height, stride, scale, scale, glyph);
}
