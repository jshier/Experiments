// zipwrite METHOD [LARGE_WINDOW LITERAL_TREE] < file > stream: a file compressed with one of ZIP's old methods by
// hwzip 2.4's compressors (public domain; the hwzip-source set), the raw stream alone on stdout. METHOD is `shrink`,
// `reduce1`..`reduce4`, or `implode` with its two flags (0 or 1). The stream is decompressed with hwzip's own
// decompressor and compared before it's written. For Tools/test-data's zip-legacy set only.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "implode.h"
#include "reduce.h"
#include "shrink.h"

static void die(const char *message) {
    fprintf(stderr, "zipwrite: %s\n", message);
    exit(1);
}

int main(int argc, char **argv) {
    size_t length = 0, capacity = 1 << 20, got;
    uint8_t *src = malloc(capacity);
    if (argc < 2 || !src) die("usage: zipwrite METHOD [LARGE LITERAL] < file");
    while ((got = fread(src + length, 1, capacity - length, stdin)) > 0) {
        length += got;
        if (length == capacity && !(src = realloc(src, capacity *= 2))) die("out of memory");
    }
    size_t room = length * 2 + 4096, used = 0, consumed = 0, written = 0;
    uint8_t *dst = malloc(room), *back = malloc(length + 1);
    if (!dst || !back) die("out of memory");
    if (!strcmp(argv[1], "shrink")) {
        if (!hwshrink(src, length, dst, room, &used)) die("shrink failed");
        if (length && hwunshrink(dst, used, &consumed, back, length, &written) != HWUNSHRINK_OK) die("unshrink failed");
    } else if (!strncmp(argv[1], "reduce", 6)) {
        int factor = argv[1][6] - '0';
        if (!hwreduce(src, length, factor, dst, room, &used)) die("reduce failed");
        if (length && hwexpand(dst, used, length, factor, &consumed, back) != HWEXPAND_OK) die("expand failed");
        written = length;
    } else if (!strcmp(argv[1], "implode") && argc == 4) {
        bool large = atoi(argv[2]), literal = atoi(argv[3]);
        if (!hwimplode(src, length, large, literal, dst, room, &used)) die("implode failed");
        if (length && hwexplode(dst, used, length, large, literal, false, &consumed, back) != HWEXPLODE_OK) {
            die("explode failed");
        }
        written = length;
    } else {
        die("unknown method");
    }
    if (length && (written != length || memcmp(src, back, length))) die("round trip differs");
    if (fwrite(dst, 1, used, stdout) != used || fflush(stdout)) die("write failed");
    return 0;
}
