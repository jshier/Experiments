// The PNG decoders in C and C++, and the system's: `peers rgba|native MILLISECONDS LIST [DECODER…]`. LIST names a PNG a line.
// Lines: decoder, file, width, height, bytes made, nanoseconds (the best), instructions, cycles, CRC-32 of the pixels.
#include "measure.h"
#include <Accelerate/Accelerate.h>
#include <ImageIO/ImageIO.h>
#include <png.h>
#include <spng.h>
#define STB_IMAGE_IMPLEMENTATION
#define STBI_ONLY_PNG
#include "stb_image.h"
#define WUFFS_IMPLEMENTATION
#define WUFFS_CONFIG__STATIC_FUNCTIONS
#define WUFFS_CONFIG__MODULES
#define WUFFS_CONFIG__MODULE__ADLER32
#define WUFFS_CONFIG__MODULE__BASE
#define WUFFS_CONFIG__MODULE__CRC32
#define WUFFS_CONFIG__MODULE__DEFLATE
#define WUFFS_CONFIG__MODULE__PNG
#define WUFFS_CONFIG__MODULE__ZLIB
#include "wuffs.c"

typedef struct { const uint8_t *at, *end; } Source;
static void feed(png_structp png, png_bytep to, png_size_t count) {
    Source *source = png_get_io_ptr(png);
    if ((size_t)(source->end - source->at) < count) png_error(png, "short");
    memcpy(to, source->at, count);
    source->at += count;
}
static void quiet(png_structp png, png_const_charp text) { (void)png; (void)text; }
static size_t byLibpng(Job *job, const uint8_t **made) {
    png_structp png = png_create_read_struct(PNG_LIBPNG_VER_STRING, NULL, NULL, quiet);
    png_infop info = png_create_info_struct(png);
    if (setjmp(png_jmpbuf(png))) { png_destroy_read_struct(&png, &info, NULL); return 0; }
    Source source = { job->bytes, job->bytes + job->count };
    png_set_read_fn(png, &source, feed);
    png_read_info(png, info);
    if (job->rgba) { png_set_expand(png); png_set_strip_16(png); png_set_gray_to_rgb(png); png_set_filler(png, 255, PNG_FILLER_AFTER); }
    int passes = png_set_interlace_handling(png);
    png_read_update_info(png, info);
    size_t row = png_get_rowbytes(png, info), height = png_get_image_height(png, info);
    if (row * height > job->roomCount) png_error(png, "room");
    for (int pass = 0; pass < passes; pass++) for (size_t y = 0; y < height; y++) png_read_row(png, job->room + y * row, NULL);
    png_read_end(png, NULL);
    png_destroy_read_struct(&png, &info, NULL);
    *made = job->room;
    return row * height;
}
static size_t bySpng(Job *job, const uint8_t **made) {
    spng_ctx *context = spng_ctx_new(0);
    size_t count = 0;
    int format = job->rgba ? SPNG_FMT_RGBA8 : SPNG_FMT_PNG;
    bool is = !spng_set_png_buffer(context, job->bytes, job->count) && !spng_decoded_image_size(context, format, &count) && count <= job->roomCount
        && !spng_decode_image(context, job->room, count, format, job->rgba ? SPNG_DECODE_TRNS : 0);
    spng_ctx_free(context);
    *made = job->room;
    return is ? count : 0;
}
static size_t byWuffs(Job *job, const uint8_t **made) {
    if (!job->rgba) return 0;
    static wuffs_png__decoder decoder;
    static uint8_t *work; static size_t workCount;
    if (wuffs_png__decoder__initialize(&decoder, sizeof decoder, WUFFS_VERSION, WUFFS_INITIALIZE__LEAVE_INTERNAL_BUFFERS_UNINITIALIZED).repr) return 0;
    wuffs_base__image_config config; wuffs_base__io_buffer source = wuffs_base__ptr_u8__reader((uint8_t *)job->bytes, job->count, true);
    if (wuffs_png__decoder__decode_image_config(&decoder, &config, &source).repr) return 0;
    uint32_t width = wuffs_base__pixel_config__width(&config.pixcfg), height = wuffs_base__pixel_config__height(&config.pixcfg);
    wuffs_base__pixel_config__set(&config.pixcfg, WUFFS_BASE__PIXEL_FORMAT__RGBA_NONPREMUL, 0, width, height);
    uint64_t needed = wuffs_png__decoder__workbuf_len(&decoder).max_incl;
    if (needed > workCount) { free(work); work = malloc(needed); workCount = needed; }
    size_t count = (size_t)width * height * 4;
    if (count > job->roomCount) return 0;
    wuffs_base__pixel_buffer pixels;
    if (wuffs_base__pixel_buffer__set_from_slice(&pixels, &config.pixcfg, wuffs_base__make_slice_u8(job->room, count)).repr) return 0;
    if (wuffs_png__decoder__decode_frame(&decoder, &pixels, &source, WUFFS_BASE__PIXEL_BLEND__SRC, wuffs_base__make_slice_u8(work, needed), NULL).repr) return 0;
    *made = job->room;
    return count;
}
static size_t byStb(Job *job, const uint8_t **made) {
    static uint8_t *last;
    free(last);
    int width, height, channels;
    last = stbi_load_from_memory(job->bytes, (int)job->count, &width, &height, &channels, job->rgba ? 4 : 0);
    *made = last;
    return last && (job->rgba || job->made == (size_t)width * height * channels) ? (size_t)width * height * (job->rgba ? 4 : channels) : 0;
}
extern unsigned lodepng_decode_memory(unsigned char **out, unsigned *w, unsigned *h, const unsigned char *in, size_t count, int type, unsigned depth);
static size_t byLodepng(Job *job, const uint8_t **made) {
    if (!job->rgba) return 0;
    static uint8_t *last;
    free(last); last = NULL;
    unsigned width, height;
    if (lodepng_decode_memory(&last, &width, &height, job->bytes, job->count, 6, 8)) return 0;
    *made = last;
    return (size_t)width * height * 4;
}
/// ImageIO, as an app has it decode: at once, and its pixels as they come (its own order of channels, premultiplied or not).
static CGImageRef image(Job *job) {
    CFDataRef data = CFDataCreateWithBytesNoCopy(NULL, job->bytes, job->count, kCFAllocatorNull);
    const void *keys[] = { kCGImageSourceShouldCacheImmediately }, *values[] = { kCFBooleanTrue };
    CFDictionaryRef options = CFDictionaryCreate(NULL, keys, values, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CGImageSourceRef source = CGImageSourceCreateWithData(data, NULL);
    CGImageRef image = source ? CGImageSourceCreateImageAtIndex(source, 0, options) : NULL;
    if (source) CFRelease(source);
    CFRelease(options); CFRelease(data);
    return image;
}
static size_t byImageIO(Job *job, const uint8_t **made) {
    if (job->rgba) return 0;
    static CFDataRef last;
    if (last) CFRelease(last);
    last = NULL;
    CGImageRef decoded = image(job);
    if (!decoded) return 0;
    last = CGDataProviderCopyData(CGImageGetDataProvider(decoded));
    CGImageRelease(decoded);
    *made = last ? CFDataGetBytePtr(last) : NULL;
    return last ? CFDataGetLength(last) : 0;
}
/// ImageIO and vImage: 8-bit RGBA, not premultiplied, in the image's own color space.
static size_t byVImage(Job *job, const uint8_t **made) {
    if (!job->rgba) return 0;
    CGImageRef decoded = image(job);
    if (!decoded) return 0;
    CGColorSpaceRef space = CGImageGetColorSpace(decoded);
    vImage_CGImageFormat format = { .bitsPerComponent = 8, .bitsPerPixel = 32, .colorSpace = CGColorSpaceGetModel(space) == kCGColorSpaceModelRGB ? space : NULL,
        .bitmapInfo = (CGBitmapInfo)kCGImageAlphaLast | kCGBitmapByteOrderDefault };
    vImage_Buffer buffer = { job->room, CGImageGetHeight(decoded), CGImageGetWidth(decoded), CGImageGetWidth(decoded) * 4 };
    bool is = buffer.rowBytes * buffer.height <= job->roomCount && vImageBuffer_InitWithCGImage(&buffer, &format, NULL, decoded, kvImageNoAllocate) == kvImageNoError;
    CGImageRelease(decoded);
    *made = job->room;
    return is ? buffer.rowBytes * buffer.height : 0;
}

static const struct { const char *name; Decode decode; } decoders[] = {
    { "libpng", byLibpng }, { "libspng", bySpng }, { "wuffs", byWuffs }, { "stb_image", byStb }, { "lodepng", byLodepng }, { "ImageIO", byImageIO }, { "ImageIO+vImage", byVImage },
};

int main(int count, char **arguments) {
    if (count < 4) { fprintf(stderr, "usage: peers rgba|native MILLISECONDS LIST [DECODER…]\n"); return 2; }
    bool rgba = !strcmp(arguments[1], "rgba");
    uint64_t budget = strtoull(arguments[2], NULL, 10) * 1000000;
    FILE *list = fopen(arguments[3], "r");
    if (!list) { perror(arguments[3]); return 2; }
    char path[4096];
    while (fgets(path, sizeof path, list)) {
        path[strcspn(path, "\n")] = 0;
        FILE *file = fopen(path, "rb");
        if (!file) { perror(path); return 2; }
        fseek(file, 0, SEEK_END);
        size_t size = ftell(file);
        rewind(file);
        uint8_t *bytes = malloc(size);
        if (fread(bytes, 1, size, file) != size || size < 33) return 2;
        fclose(file);
        uint32_t width = __builtin_bswap32(*(uint32_t *)(bytes + 16)), height = __builtin_bswap32(*(uint32_t *)(bytes + 20));
        static const int channels[7] = { 1, 0, 3, 1, 2, 0, 4 };
        Job job = { bytes, size, rgba, NULL, (size_t)width * height * 8 + 64, width, height, ((size_t)width * channels[bytes[25] % 7] * bytes[24] + 7) / 8 * height };
        job.room = malloc(job.roomCount);
        for (size_t i = 0; i < sizeof decoders / sizeof *decoders; i++) {
            bool isAsked = count == 4;
            for (int j = 4; j < count; j++) isAsked |= !strcmp(arguments[j], decoders[i].name);
            if (!isAsked) continue;
            const uint8_t *made = NULL;
            // Pages that are there already, and nothing in them: libpng leaves the bits after the last pixel of a row as they are.
            memset(job.room, 0, job.roomCount);
            size_t produced = decoders[i].decode(&job, &made);
            if (!produced) continue;
            uLong sum = crc32_z(0, made, produced);
            uint64_t best = UINT64_MAX, rounds = 0, spent = 0, instructions, cycles, instructionsAfter, cyclesAfter;
            counts(&instructions, &cycles);
            do {
                uint64_t start = nanoseconds();
                decoders[i].decode(&job, &made);
                uint64_t time = nanoseconds() - start;
                if (time < best) best = time;
                spent += time;
                rounds++;
            } while (spent < budget || rounds < leastRounds(budget));
            counts(&instructionsAfter, &cyclesAfter);
            printf("%s\t%s\t%u\t%u\t%zu\t%llu\t%llu\t%llu\t%08lx\n", decoders[i].name, path, width, height, produced, best, (instructionsAfter - instructions) / rounds, (cyclesAfter - cycles) / rounds, sum);
        }
        free(bytes); free(job.room);
    }
    return 0;
}
