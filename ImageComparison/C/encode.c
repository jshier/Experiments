// The PNG encoders in C and C++, and the system's: `encode MILLISECONDS LIST [ENCODER…]`. LIST names a file of pixels a line: width, height, and channels (3 or 4) as words of 32 bits, and rows of 8 bits
// a channel, as `ours pixels` writes them.
// Lines: encoder, file, width, height, bytes of pixels, nanoseconds (the best), instructions, cycles, the PNG's size, and whether libpng reads the same pixels from it.
#include "measure.h"
#include <ImageIO/ImageIO.h>
#include <png.h>
#include <spng.h>
#include "lodepng.h"

typedef struct { const uint8_t *pixels; uint32_t width, height, channels; size_t count; uint8_t *file; size_t room; } Image;
/// Encodes into the image's room, and says how many bytes that made; 0 if it can't.
typedef size_t (*Encode)(Image *image, int level);

typedef struct { uint8_t *at, *end; } Target;
static void take(png_structp png, png_bytep from, png_size_t count) {
    Target *target = png_get_io_ptr(png);
    if ((size_t)(target->end - target->at) < count) png_error(png, "room");
    memcpy(target->at, from, count);
    target->at += count;
}
static void nothing(png_structp png) { (void)png; }
static size_t byLibpng(Image *image, int level) {
    png_structp png = png_create_write_struct(PNG_LIBPNG_VER_STRING, NULL, NULL, NULL);
    png_infop info = png_create_info_struct(png);
    if (setjmp(png_jmpbuf(png))) { png_destroy_write_struct(&png, &info); return 0; }
    Target target = { image->file, image->file + image->room };
    png_set_write_fn(png, &target, take, nothing);
    png_set_IHDR(png, info, image->width, image->height, 8, image->channels == 4 ? PNG_COLOR_TYPE_RGBA : PNG_COLOR_TYPE_RGB, PNG_INTERLACE_NONE, 0, 0);
    png_set_compression_level(png, level);
    png_write_info(png, info);
    for (uint32_t y = 0; y < image->height; y++) png_write_row(png, image->pixels + (size_t)y * image->width * image->channels);
    png_write_end(png, NULL);
    png_destroy_write_struct(&png, &info);
    return target.at - image->file;
}
static size_t bySpng(Image *image, int level) {
    spng_ctx *context = spng_ctx_new(SPNG_CTX_ENCODER);
    struct spng_ihdr header = { image->width, image->height, 8, image->channels == 4 ? SPNG_COLOR_TYPE_TRUECOLOR_ALPHA : SPNG_COLOR_TYPE_TRUECOLOR, 0, 0, 0 };
    spng_set_option(context, SPNG_ENCODE_TO_BUFFER, 1);
    spng_set_option(context, SPNG_IMG_COMPRESSION_LEVEL, level);
    spng_set_ihdr(context, &header);
    size_t count = 0; int error = 0;
    if (spng_encode_image(context, image->pixels, image->count, SPNG_FMT_PNG, SPNG_ENCODE_FINALIZE)) { spng_ctx_free(context); return 0; }
    uint8_t *file = spng_get_png_buffer(context, &count, &error);
    if (file && count <= image->room) memcpy(image->file, file, count); else count = 0;
    free(file);
    spng_ctx_free(context);
    return count;
}
static size_t byLodepng(Image *image, int level) {
    (void)level;
    unsigned char *file = NULL; size_t count = 0;
    if (lodepng_encode_memory(&file, &count, image->pixels, image->width, image->height, image->channels == 4 ? LCT_RGBA : LCT_RGB, 8)) return 0;
    if (count <= image->room) memcpy(image->file, file, count); else count = 0;
    free(file);
    return count;
}
static size_t byImageIO(Image *image, int level) {
    (void)level;
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, image->pixels, image->count, NULL);
    CGImageRef made = CGImageCreate(image->width, image->height, 8, 8 * image->channels, (size_t)image->width * image->channels, space,
        image->channels == 4 ? (CGBitmapInfo)kCGImageAlphaLast : (CGBitmapInfo)kCGImageAlphaNone, provider, NULL, false, kCGRenderingIntentDefault);
    CFMutableDataRef data = CFDataCreateMutable(NULL, 0);
    CGImageDestinationRef destination = CGImageDestinationCreateWithData(data, CFSTR("public.png"), 1, NULL);
    CGImageDestinationAddImage(destination, made, NULL);
    size_t count = CGImageDestinationFinalize(destination) ? CFDataGetLength(data) : 0;
    if (count <= image->room) memcpy(image->file, CFDataGetBytePtr(data), count); else count = 0;
    CFRelease(destination); CFRelease(data); CGImageRelease(made); CGDataProviderRelease(provider); CGColorSpaceRelease(space);
    return count;
}
size_t encodeByFpng(const uint8_t *pixels, uint32_t width, uint32_t height, uint32_t channels, int slower, uint8_t *file, size_t room);
static size_t byFpng(Image *image, int level) { return encodeByFpng(image->pixels, image->width, image->height, image->channels, level, image->file, image->room); }

static bool isSame(const Image *image, size_t count) {
    png_image read = { .version = PNG_IMAGE_VERSION };
    if (!png_image_begin_read_from_memory(&read, image->file, count)) return false;
    read.format = image->channels == 4 ? PNG_FORMAT_RGBA : PNG_FORMAT_RGB;
    if (read.width != image->width || read.height != image->height) { png_image_free(&read); return false; }
    uint8_t *pixels = malloc(image->count);
    bool is = png_image_finish_read(&read, NULL, pixels, 0, NULL) && memcmp(pixels, image->pixels, image->count) == 0;
    free(pixels);
    return is;
}

int main(int count, char **arguments) {
    if (count < 3) { fprintf(stderr, "usage: encode MILLISECONDS LIST [ENCODER…]\n"); return 2; }
    const struct { const char *name; Encode encode; int level; } encoders[] = {
        { "libpng 1", byLibpng, 1 }, { "libpng 6", byLibpng, 6 }, { "libspng 1", bySpng, 1 }, { "libspng 6", bySpng, 6 }, { "lodepng", byLodepng, 0 }, { "ImageIO", byImageIO, 0 },
        { "fpng", byFpng, 0 }, { "fpng, slower", byFpng, 1 },
    };
    const uint64_t budget = strtoull(arguments[1], NULL, 10) * 1000000;
    FILE *list = fopen(arguments[2], "r");
    if (!list) { perror(arguments[2]); return 2; }
    char path[4096];
    while (fgets(path, sizeof path, list)) {
        path[strcspn(path, "\n")] = 0;
        FILE *file = fopen(path, "rb");
        uint32_t header[3];
        if (!file || fread(header, 4, 3, file) != 3) { perror(path); return 2; }
        Image image = { .width = header[0], .height = header[1], .channels = header[2], .count = (size_t)header[0] * header[1] * header[2] };
        uint8_t *pixels = malloc(image.count);
        if (fread(pixels, 1, image.count, file) != image.count) { fprintf(stderr, "%s is short\n", path); return 2; }
        fclose(file);
        image.pixels = pixels;
        image.room = image.count * 2 + (1 << 20);
        image.file = malloc(image.room);
        for (size_t i = 0; i < sizeof encoders / sizeof *encoders; i++) {
            bool is = count == 3;
            for (int name = 3; name < count; name++) is |= strcmp(arguments[name], encoders[i].name) == 0;
            if (!is) continue;
            size_t made = encoders[i].encode(&image, encoders[i].level);
            if (made == 0) { fprintf(stderr, "%s can't encode %s\n", encoders[i].name, path); continue; }
            bool same = isSame(&image, made);
            uint64_t best = UINT64_MAX, spent = 0, rounds = 0, before[2], after[2];
            counts(&before[0], &before[1]);
            do {
                uint64_t start = nanoseconds();
                encoders[i].encode(&image, encoders[i].level);
                uint64_t time = nanoseconds() - start;
                if (time < best) best = time;
                spent += time; rounds++;
            } while (spent < budget || rounds < leastRounds(budget));
            counts(&after[0], &after[1]);
            printf("%s\t%s\t%u\t%u\t%zu\t%llu\t%llu\t%llu\t%zu\t%s\n", encoders[i].name, path, image.width, image.height, image.count, best, (after[0] - before[0]) / rounds,
                (after[1] - before[1]) / rounds, made, same ? "ok" : "bad");
        }
        free(pixels); free(image.file);
    }
    return 0;
}
