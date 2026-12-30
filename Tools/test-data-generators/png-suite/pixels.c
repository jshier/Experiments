// pixels FILE...: what libpng makes of each PNG, a line each, tab-separated: name, width, height, CRC-32 of its pixels as the file has them (libpng's packed rows) and as 8-bit
// RGBA (the high byte of 16), or "error" for both. Unused bits at a row's end are cleared.
#include <png.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <zlib.h>

static void quiet(png_structp png, png_const_charp text) { (void)png; (void)text; }
static int decode(const char *path, int rgba, png_uint_32 *width, png_uint_32 *height, unsigned long *sum) {
    FILE *file = fopen(path, "rb");
    if (!file) return 0;
    png_structp png = png_create_read_struct(PNG_LIBPNG_VER_STRING, NULL, NULL, quiet);
    png_infop info = png_create_info_struct(png);
    png_bytep volatile pixels = NULL;
    if (setjmp(png_jmpbuf(png))) { png_destroy_read_struct(&png, &info, NULL); free(pixels); fclose(file); return 0; }
    png_init_io(png, file);
    png_read_info(png, info);
    if (rgba) { png_set_expand(png); png_set_strip_16(png); png_set_gray_to_rgb(png); png_set_filler(png, 255, PNG_FILLER_AFTER); }
    int passes = png_set_interlace_handling(png);
    png_read_update_info(png, info);
    *width = png_get_image_width(png, info); *height = png_get_image_height(png, info);
    size_t row = png_get_rowbytes(png, info);
    pixels = calloc(*height, row);
    for (int pass = 0; pass < passes; pass++) for (png_uint_32 y = 0; y < *height; y++) png_read_row(png, pixels + y * row, NULL);
    png_read_end(png, NULL);
    unsigned used = (unsigned)((unsigned long long)*width * png_get_bit_depth(png, info) * png_get_channels(png, info) % 8);
    if (used) for (png_uint_32 y = 0; y < *height; y++) pixels[(y + 1) * row - 1] &= 0xFF00 >> used;
    *sum = crc32_z(0, pixels, row * *height);
    png_destroy_read_struct(&png, &info, NULL); free(pixels); fclose(file);
    return 1;
}
int main(int count, char **paths) {
    for (int i = 1; i < count; i++) {
        png_uint_32 width = 0, height = 0; unsigned long native, rgba;
        const char *name = strrchr(paths[i], '/') ? strrchr(paths[i], '/') + 1 : paths[i];
        if (decode(paths[i], 0, &width, &height, &native) && decode(paths[i], 1, &width, &height, &rgba)) printf("%s\t%u\t%u\t%08lx\t%08lx\n", name, width, height, native, rgba);
        else printf("%s\t0\t0\terror\terror\n", name);
    }
    return 0;
}
