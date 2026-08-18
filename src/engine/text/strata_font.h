// Prefixed wrappers around stb_truetype.
//
// Same reason stb_image has one: dvui vendors its own copy, and two
// non-static copies of the same symbols collide at link time. The
// implementation here is static, so only these `strata_font_*` names escape.
#ifndef STRATA_FONT_H
#define STRATA_FONT_H

typedef struct strata_font strata_font;

/// Parses a TTF. Borrows `bytes`, which must outlive the font.
strata_font *strata_font_open(const unsigned char *bytes, int len);
void strata_font_close(strata_font *font);

/// Scale factor mapping the font's internal units to `pixels` of height.
float strata_font_scale(strata_font *font, float pixels);

/// Vertical metrics, in font units. Multiply by the scale for pixels.
void strata_font_vmetrics(strata_font *font, int *ascent, int *descent, int *line_gap);

/// Glyph index for a codepoint, or 0 when the font has no such glyph.
int strata_font_glyph(strata_font *font, int codepoint);

/// Horizontal advance and left side bearing, in font units.
void strata_font_hmetrics(strata_font *font, int glyph, int *advance, int *bearing);

/// Kerning between two glyphs, in font units.
int strata_font_kern(strata_font *font, int a, int b);

/// The pixel box a glyph occupies at `scale`, relative to the baseline origin.
void strata_font_bitmap_box(strata_font *font, int glyph, float scale,
                            int *x0, int *y0, int *x1, int *y1);

/// Rasterises a glyph as 8-bit coverage into `out`, which must be at least
/// `width * height` bytes.
void strata_font_rasterize(strata_font *font, int glyph, float scale,
                           unsigned char *out, int width, int height, int stride);

#endif
