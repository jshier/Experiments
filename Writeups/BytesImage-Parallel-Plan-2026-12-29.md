# Decoding one PNG on several cores

Status: planned and reviewed (13 findings, all but two taken in: "What the review changed"); **built on 2026-12-29, its code reviewed (five findings, all fixed: "What the code's review found")**. Numbers: `BytesImage/RESULTS.md`; how it is now: `BytesImage/ARCHITECTURE.md`. Asked for: "For images, explore the parallel decoding. Plan, review, and implement."

## What was measured first (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4; probes in C, `~/Scratch/parallel-png.noindex`)

- **`iDOT` is no way.** It's in 1 of the suite's 2,848 files, and ImageIO of this macOS doesn't write it any more (`sips`, six images). `BytesImage/RESULTS.md` says otherwise: to be corrected.
- **Unfiltering on another thread than inflating** wins 20% at most: inflating is 80 to 85% of the time.
- So the DEFLATE stream has to be cut where nobody prepared it. Its blocks have 15 to 35 KB of input, and matches reach 32 KB back. Started at a block in the middle, with 192 KB of input each, 11 to 39% of the bytes come from the unknown 32 KB, by way of other matches; in most
  images hardly any piece ever gets clear of them. (One set of photos has no matches at all.)
- **pugz's and rapidgzip's way**, 16-bit output with marks for what's unknown, needs a second decoder and twice the memory traffic. **Another**: decode with the usual loop behind 32 KB of zeros, and note every match (one store of 8 bytes). Once the true 32 KB are known, copy all matches again in order: only
  bytes that came from the unknown ones change. Checked on 58 images: the same bytes. Its cost, against today's whole decoding, ms a megapixel:

  | | copied again | decoded today |
  |---|--:|--:|
  | photo_tecnick | 0 | 3.9 |
  | photo_wikipedia | 0.41 | 4.1 |
  | textures_photo | 0.53 | 4.6 |
  | textures_pk02 | 0.73 | 4.7 |
  | textures_plants | 0.48 | 3.1 |
  | pngimg | 0.59 | 1.6 |
  | screenshot_game | 1.11 | 1.9 |
  | screenshot_web | 0.33 | 1.3 |

  It has to be done in order, since each piece needs the one before it whole. Leaving out matches that never touched unknown bytes costs more than it saves (0.6 to 1.6 ms a megapixel to find out which).
- Expected: photos 3 to 4 times as fast on 8 cores, screenshots of games 1.5, for a third more CPU.

## The engine: `ParallelInflater` (BytesCompression, public, as BytesImage is another package)

```swift
var inflater = ParallelInflater(lanes: 8)
// Raw DEFLATE, whole. `consume` gets the output in order, a piece at a time, on any of the threads, one after the other.
let end = try inflater.decompress(input, expecting: byteCount, leadByteCount: n) { piece in … }
```

- **Pieces**: the input is cut into windows of 128 KB, as many as there are. A piece begins at the first dynamic block found in its window, at any bit: type bits, at most 286 and 30 codes, a complete code of code lengths (these three for 8 bit positions at once, with NEON), then the whole header read as
  `MessageTables.read` does. No fixed or stored blocks: a window without a dynamic one belongs to the piece before it.
- **A start is a guess until the piece before ends exactly there, between blocks.** A place in a table for each window holds its start: *unknown*, *none*, or a bit position, set once (compare and exchange). A piece that comes to the end of a block within a later window looks there: unknown, it sets its own position (a guess like any other: the piece itself may be a wrong one); the same, it ends; further on, the guess was wrong, and it goes on through that window. Whoever searches finds his place taken, and begins there.
- **Decoding** is `InflateStream`'s, with two additions: a bit position from which it stops at a block's end, and a second copy of the symbol loop (by a generic parameter) that notes matches: position, length, and distance in 64 bits. The usual loop's machine code must not change. A piece but the first starts behind 32 KB of zeros, so
  distances are checked against that. Room for matches: a third of the output's, as each makes three bytes or more; pages never written cost nothing.
- **The front** is the first piece that isn't done with. Only what follows from piece 0, each ending where the next begins, is ever believed; pieces that this chain passes over are told to stop, and their buffers are free again.
- **Buffers have one size** (32 KB of history, 2 MB of output, 256 K matches; pages never written cost nothing), `lanes + 2` of them. A piece whose buffer or list of matches is full waits until it's the front: then it's mended, consumed, and goes on in steps
  as the serial decoder does, with its true history and nothing noted. So a stream that can't be cut, one that's hostile, or a single huge block runs in bounded memory at the speed of one thread, and nothing gives up for it. A piece that begins when the one before it is mended has its true history from the start.
- **Jobs**, by whichever thread is free, the first that there is: (1) *mend* the next piece in order: the true 32 KB go before it, its matches are copied again (exact ends: the literals after them are final), its last 32 KB are copied out for the next one; then its Adler-32, which holds nobody up; (2) *consume* the next that's
  ready, one at a time; (3) go on with the front; (4) the next window, taken with a buffer, in order, under the lock. One lock and one condition, all woken at every change of state. A thread waits only when others are at work. The call returns when all have left.
- **The search** has a budget of candidates for each window, after which it has no start, and looks every few hundred bytes whether it's still wanted.
- The engine gives up (`nil`) for: an error on the chain, more or less output than expected, and a piece but the first that begins less than 32 KB into the output (it could reach before its start unnoticed).
- **Notes in both loops**: the fast one gets a third wrapper with a constant flag, the careful one a list to append to.
- `ParallelDeflateDecoder` stays as it is: it streams, has containers, and needs no mending where there are flushes. This engine could be what it turns to where there are none; not now.

## In BytesImage

- `PNGDecoder(lanes:)`, 1 unless said otherwise. `decode` is the same call, on the calling thread and Dispatch's others (`concurrentPerform`).
- **Whatever isn't perfectly in order is decoded again by one thread, from the start**: damaged or cut chunks, wrong checksums, data too short or too long, a filter over 4. So errors, warnings, `decodedRowCount`, and rows before the damage are the serial decoder's by construction, for at most twice the time. Rows after `decodedRowCount` may hold anything then: to be said in the documentation.
- The loop over groups of rows becomes a type of its own (`RowSink`: pass, row, and what's left over of a piece) that both ways use. What's left of a group goes before the next piece (`leadByteCount`).
- Several `IDAT` chunks are gathered into one buffer first, and CRCs checked, by all lanes; a single one is used in place.
- When: enough input for three pieces (measured), an image within the limits, and a group of rows of 1 MB at most (what's left of one is moved before the next piece). Memory: the compressed data once more if it's in several chunks, and the pieces' buffers.
- `BytesImageAsync`: `decode(…, on: queue)`, as the codecs' (the task suspends; cancelling stops it, by their `StopFlag`). No task group: threads that wait for each other don't belong in the cooperative pool.

## Tests, gates, measuring

- Engine: every lane count from 1 to 10 over PngSuite-like streams, all of zlib's levels and strategies, stored and fixed blocks between, blocks of a few bytes, false starts put in on purpose (a stored block with a whole dynamic block in it), a cut at every byte of a small stream, a stream with little output at its start, random damage: the serial decoder's
  bytes, without a checksum to hide behind, and never `nil` for a good stream; how many pieces were believed is counted and checked. A literal right after a match for every length and distance below 32. A stored block full of what the search takes for blocks, by its count of candidates. Pieces' sizes are a `package` parameter, so that small streams make many. Thread and address sanitizers.
- PNG: every type and interlacing with 8 lanes against 1, and that nothing was decoded twice; the damage tests with lanes; the whole suite's checksums (`compare --all`).
- Allocations 0 from the second image on; gates for the noting loop, the search, and the copies; the usual loop's thresholds as they are.
- `ImageComparison`: BytesImage with 2, 4, 8 lanes beside zenpng's threads; wall time and CPU.

## Steps

1. The search, the noting loop, the engine, its tests. 2. `RowSink`, lanes, gathering. 3. Sizes and threshold by measurement; whether unfiltering is what's left, and if so in two halves of the columns. 4. `BytesImageAsync`. 5. Independent review of the code. 6. Comparison, records.

## What the review changed

A search that a file could keep busy (359 ms a window), memory that followed the image, a race between what's put before a piece and its history, tests that a broken engine would have passed, matches in the careful loop, copies that write beyond their end: all as above now. Confirmed by it on real files: 88 pieces that began at true block
starts, 76 of them wrong before mending, none after. Not done: `ParallelDeflateDecoder`'s arithmetic for windows (these are all alike), and a serial start for streams whose first windows have no block (the front is one).

## What the code's review found

No wrong output, memory error, race, or deadlock in 12,960 streams and 2,620 images, damaged ones among them, also under both sanitizers. But:

1. **A file could make threads 50 to 280 times slower than one**: stored blocks full of dynamic headers that are refused only at their last table. The front had come to a window long before the thread that searched it was through its 1,024 candidates, and all waited for that thread. The front says so now (`isPlaced`), and a search asks before each candidate; the budget is in
   proportion to the window. 64 MB: 3.0 ms with one lane, 3.6 with two, 4.1 with four, 7 to 9 with eight. (On a machine with more to do than cores it can still be tens of times slower: the threads that search are then the ones that aren't running.)
2. **Tests passed when nothing was decoded ahead.** `mendedPieceCount` counts now, and a test holds the first piece back until another thread has one without its history. (With threads of its own: in a full test run Dispatch has none to spare.)
3. Cancelling in the middle wasn't tested: a signal that stops after n looks, for n from 0 on, and the decoder used again after each.
4. After a stop the image was begun again on one thread; and the row count said more than was documented.
5. The memory with lanes was documented wrongly.

Changed after it, too: waking one thread for each job that's there instead of all at every change (an image with eight lanes: 240 system calls to 55 to 110; with four 48 to 14 to 20).
