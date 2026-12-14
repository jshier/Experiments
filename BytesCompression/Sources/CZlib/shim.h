// zlib, for comparison in tests and benchmarks only: the SDK's on macOS (headers in the SDK, the library in the shared
// cache), the distribution's elsewhere (Ubuntu's zlib1g-dev). One module on both, where macOS's SDK alone has a
// `zlib` module; reached through BytesReferenceCodecs, which re-exports it.
#include <zlib.h>
