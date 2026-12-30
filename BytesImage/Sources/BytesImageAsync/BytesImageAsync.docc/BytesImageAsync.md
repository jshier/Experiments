# ``BytesImageAsync``

Decoding and encoding images from tasks, on a dispatch queue.

## Overview

A decoder or encoder of `BytesImage` works on the thread that calls it. Large images take milliseconds, too long for the threads that tasks share. The calls here move that
to a queue, and stop when the task is cancelled. `PNGDecoder(resources: .current)` and `PNGEncoder(resources: .current)` make
one with as many threads as pay on a machine.
