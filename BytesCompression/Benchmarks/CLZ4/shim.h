// liblz4 (Homebrew: brew install lz4), for comparison only.
#if !__has_include(<lz4.h>)
#error "CompressionBenchmarks needs liblz4: brew install lz4"
#endif
#include <lz4.h>
