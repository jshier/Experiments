// Colors from one ICC profile's space to another's, by the converters in C and C++, and the system's: `colors MILLISECONDS SOURCE.icc TARGET.icc FILE…`. Each FILE has RGBA pixels of 8 bits
// (or 16, the machine's order, if its name ends in .rgba16) without padding.
// Lines: converter, file, 0, 0, pixels, nanoseconds (the best), instructions, cycles, the largest difference of a sample from lcms2 in doubles without shortcuts, how many samples differ, in percent.
// Output is RGBA of 8 bits, relative to white, alpha as it is, on one thread.
#include "measure.h"
#include <Accelerate/Accelerate.h>
#include <ApplicationServices/ApplicationServices.h>
#include <lcms2.h>
#include "skcms.h"
#include <math.h>

typedef struct { const uint8_t *in; uint8_t *out; size_t count, width; bool deep; } Pixels;
static CFDataRef contents(const char *path) {
    FILE *file = fopen(path, "rb");
    if (!file) { perror(path); exit(2); }
    fseek(file, 0, SEEK_END);
    CFMutableDataRef data = CFDataCreateMutable(NULL, 0);
    CFDataSetLength(data, ftell(file));
    rewind(file);
    fread(CFDataGetMutableBytePtr(data), 1, CFDataGetLength(data), file);
    fclose(file);
    return data;
}

static skcms_ICCProfile skSource, skTarget;
static bool bySkcms(Pixels *p) {
    // (Its intent for tables is perceptual unless told otherwise: A2B1 is asked for.)
    return skcms_Transform(p->in, p->deep ? skcms_PixelFormat_RGBA_16161616LE : skcms_PixelFormat_RGBA_8888, skcms_AlphaFormat_Unpremul, &skSource,
                           p->out, skcms_PixelFormat_RGBA_8888, skcms_AlphaFormat_Unpremul, &skTarget, p->count);
}
static cmsHTRANSFORM lcms8, lcms16, lcmsExact;
static bool byLcms(Pixels *p) { cmsDoTransform(p->deep ? lcms16 : lcms8, p->in, p->out, (cmsUInt32Number)p->count); return true; }
static ColorSyncTransformRef colorSync;
static bool byColorSync(Pixels *p) {
    size_t row = p->width * 4, height = p->count / p->width;
    return ColorSyncTransformConvert(colorSync, p->width, height, p->out, kColorSync8BitInteger, kColorSyncAlphaLast | kColorSyncByteOrderDefault, row,
        p->in, p->deep ? kColorSync16BitInteger : kColorSync8BitInteger, kColorSyncAlphaLast | (p->deep ? kColorSyncByteOrder16Little : kColorSyncByteOrderDefault), row * (p->deep ? 2 : 1), NULL);
}
static vImageConverterRef vImage8, vImage16;
static bool byVImage(Pixels *p) {
    vImageConverterRef converter = p->deep ? vImage16 : vImage8;
    if (!converter) return false;
    size_t height = p->count / p->width;
    vImage_Buffer from = { (void *)p->in, height, p->width, p->width * (p->deep ? 8 : 4) }, to = { p->out, height, p->width, p->width * 4 };
    return vImageConvert_AnyToAny(converter, &from, &to, NULL, kvImageDoNotTile) == kvImageNoError;
}
static vImageConverterRef converter(CGColorSpaceRef source, CGColorSpaceRef target, bool deep) {
    vImage_CGImageFormat from = { deep ? 16 : 8, deep ? 64 : 32, source, (CGBitmapInfo)kCGImageAlphaLast | (deep ? kCGBitmapByteOrder16Little : 0), 0, NULL, kCGRenderingIntentRelativeColorimetric };
    vImage_CGImageFormat to = { 8, 32, target, (CGBitmapInfo)kCGImageAlphaLast, 0, NULL, kCGRenderingIntentRelativeColorimetric };
    vImage_Error error;
    return vImageConverter_CreateWithCGImageFormat(&from, &to, NULL, kvImageNoFlags, &error);
}

int main(int count, char **arguments) {
    if (count < 5) { fprintf(stderr, "usage: colors MILLISECONDS SOURCE.icc TARGET.icc FILE…\n"); return 2; }
    uint64_t budget = strtoull(arguments[1], NULL, 10) * 1000000;
    CFDataRef source = contents(arguments[2]), target = contents(arguments[3]);
    const int priority[] = { 1, 0 };
    bool hasSkcms = skcms_ParseWithA2BPriority(CFDataGetBytePtr(source), CFDataGetLength(source), priority, 2, &skSource)
        && skcms_Parse(CFDataGetBytePtr(target), CFDataGetLength(target), &skTarget) && skcms_MakeUsableAsDestination(&skTarget);
    cmsHPROFILE from = cmsOpenProfileFromMem(CFDataGetBytePtr(source), (cmsUInt32Number)CFDataGetLength(source));
    cmsHPROFILE to = cmsOpenProfileFromMem(CFDataGetBytePtr(target), (cmsUInt32Number)CFDataGetLength(target));
    lcms8 = cmsCreateTransform(from, TYPE_RGBA_8, to, TYPE_RGBA_8, INTENT_RELATIVE_COLORIMETRIC, cmsFLAGS_COPY_ALPHA);
    lcms16 = cmsCreateTransform(from, TYPE_RGBA_16, to, TYPE_RGBA_8, INTENT_RELATIVE_COLORIMETRIC, cmsFLAGS_COPY_ALPHA);
    lcmsExact = cmsCreateTransform(from, TYPE_RGB_DBL, to, TYPE_RGB_DBL, INTENT_RELATIVE_COLORIMETRIC, cmsFLAGS_NOOPTIMIZE | cmsFLAGS_NOCACHE);
    ColorSyncProfileRef one = ColorSyncProfileCreate(source, NULL), two = ColorSyncProfileCreate(target, NULL);
    if (one && two) {
        const void *keys[] = { kColorSyncProfile, kColorSyncRenderingIntent, kColorSyncTransformTag };
        const void *first[] = { one, kColorSyncRenderingIntentRelative, kColorSyncTransformDeviceToPCS }, *second[] = { two, kColorSyncRenderingIntentRelative, kColorSyncTransformPCSToDevice };
        const void *steps[] = { CFDictionaryCreate(NULL, keys, first, 3, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks),
                                CFDictionaryCreate(NULL, keys, second, 3, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks) };
        colorSync = ColorSyncTransformCreate(CFArrayCreate(NULL, steps, 2, &kCFTypeArrayCallBacks), NULL);
    }
    CGColorSpaceRef spaceOne = CGColorSpaceCreateWithICCData(source), spaceTwo = CGColorSpaceCreateWithICCData(target);
    if (spaceOne && spaceTwo) { vImage8 = converter(spaceOne, spaceTwo, false); vImage16 = converter(spaceOne, spaceTwo, true); }
    struct { const char *name; bool (*convert)(Pixels *); bool is; } all[] = {
        { "skcms", bySkcms, hasSkcms }, { "lcms2", byLcms, lcms8 && lcms16 }, { "ColorSync", byColorSync, colorSync }, { "vImage", byVImage, vImage8 } };
    for (int index = 4; index < count; index++) {
        const char *path = arguments[index];
        size_t length = strlen(path);
        CFDataRef file = contents(path);
        Pixels p = { CFDataGetBytePtr(file), NULL, 0, 1024, length > 7 && !strcmp(path + length - 7, ".rgba16") };
        p.count = CFDataGetLength(file) / (p.deep ? 8 : 4);
        // (Whole rows of 1,024 pixels: the last few are left out.)
        if (p.count < p.width) p.width = p.count;
        p.count -= p.count % p.width;
        p.out = malloc(p.count * 4);
        uint8_t *exact = malloc(p.count * 3);
        for (size_t at = 0; at < p.count; at += p.width) {
            static double in[1024 * 3], out[1024 * 3];
            for (size_t x = 0; x < p.width; x++) for (int c = 0; c < 3; c++) {
                in[x * 3 + c] = p.deep ? ((const uint16_t *)p.in)[(at + x) * 4 + c] / 65535.0 : p.in[(at + x) * 4 + c] / 255.0;
            }
            cmsDoTransform(lcmsExact, in, out, (cmsUInt32Number)p.width);
            for (size_t x = 0; x < p.width * 3; x++) exact[at * 3 + x] = (uint8_t)lround(fmin(fmax(out[x], 0), 1) * 255);
        }
        // Another program's result, to be compared alone: FILE.other.
        char other[4096];
        snprintf(other, sizeof other, "%s.other", path);
        FILE *theirs = fopen(other, "rb");
        for (int which = theirs ? -1 : 0; which < 4; which++) {
            uint64_t best = UINT64_MAX, spent = 0, rounds = 0, i0 = 0, c0 = 0, i1 = 0, c1 = 0;
            if (which < 0) {
                fread(p.out, 4, p.count, theirs);
                fclose(theirs);
                best = 0; rounds = 1;
            } else {
                if (!all[which].is || !all[which].convert(&p)) { fprintf(stderr, "%s can't: %s\n", all[which].name, path); continue; }
                counts(&i0, &c0);
                do {
                    uint64_t start = nanoseconds();
                    all[which].convert(&p);
                    uint64_t time = nanoseconds() - start;
                    if (time < best) best = time;
                    spent += time; rounds++;
                } while (spent < budget);
                counts(&i1, &c1);
            }
            int most = 0; size_t differ = 0;
            for (size_t x = 0; x < p.count; x++) for (int c = 0; c < 3; c++) {
                int d = abs(p.out[x * 4 + c] - exact[x * 3 + c]);
                if (d > most) most = d;
                differ += d > 0;
            }
            printf("%s\t%s\t0\t0\t%zu\t%llu\t%llu\t%llu\t%d\t%.3f\n", which < 0 ? "BytesImage" : all[which].name, path, p.count, best, (i1 - i0) / rounds, (c1 - c0) / rounds, most, differ * 100.0 / (p.count * 3));
        }
        free(p.out); free(exact); CFRelease(file);
    }
    return 0;
}
