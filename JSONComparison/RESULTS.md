# Results

BytesJSON against the fastest JSON parsers of C, C++, Rust, and Swift at the same work. One core; GB of text a second, the fastest of 15 rounds in which all parsers take turns.

## 2026-12-25: Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4

simdjson 5.5, yyjson 0.13, glaze 9.1, sonic-rs 0.5.12, serde_json 1.0.157, each with its best options for this CPU; `./compare`, geometric means over 17 texts:

| Job | BytesJSON | Fastest other | |
|---|--:|---|---|
| `validate`: UTF-8 and the whole grammar, nothing kept | **3.00** | glaze 1.58 | 1.9 times as fast |
| `value`: a tree that owns its memory (`JSONValue`) | **0.70** | glaze 0.61 | 1.15 times as fast; JSONSerialization 0.14 |
| `document`: every value found, in new memory | **2.17** | yyjson 2.08 | level: ahead by numbers, behind by strings and short tokens |
| `find`: the same, memory used again | **2.16** | simdjson 2.14 | level, in the same way |
| `lines`: JSON Lines (`JSONStream`) | 1.78 | simdjson **2.12** | behind; simdjson has a second thread and the whole text in memory, `JSONStream` copies 64 KB pieces |
| `walk`: every value found and read | 1.29 | yyjson **1.80** | 0.72 times as fast |
| Types, by swift-serialization's macros (`Typed`) | 0.91 | glaze **1.46** | 0.63 times as fast; the fastest of Swift's |
| Types, by `Decodable` | 0.46 | | 3.5 times JSONDecoder's 0.133 |

What that comes from:

- **Validating** has no branch for a token: the grammar is checked on masks of 64 bytes (`JSONIndexer`), so all texts take nearly the same time. simdjson's column in the table below is its first stage, which finds tokens and doesn't
  check what they say: not the same work, but a bound.
- **Finding** checks everything and keeps where each value is, but converts nothing, and simdjson and yyjson convert numbers as they go. So BytesJSON leads where there are many numbers (`canada`, `mesh`), and is behind on `twitter` and
  `citm_catalog`, by 1.4 to 1.7 times.
- **Walking** is where the numbers have to be paid for: a second pass over the text. Finding is 79% of `citm_catalog`'s time and 42% of `canada`'s. Reading few of a text's values is what this design is for; for all of them, one pass
  that converts would be faster.
- **`JSONValue`**: glaze is faster on `gsoc-2018`, `numbers`, and `apache_builds`.

| validate | KB | BytesJSON | simdjson's tokens | glaze | sonic-rs | serde_json |
|---|--:|--:|--:|--:|--:|--:|
| twitter | 631.5 | 2.65 | 4.51 | 1.75 | 1.61 | 1.65 |
| citm_catalog | 1727.2 | 2.73 | 6.49 | 1.96 | 2.29 | 1.61 |
| canada | 2251.1 | 2.45 | 5.23 | 1.71 | 1.33 | 1.55 |
| github_events | 65.1 | 3.33 | 7.16 | 1.65 | 1.68 | 1.75 |
| apache_builds | 127.3 | 3.05 | 6.54 | 1.45 | 1.37 | 1.48 |
| gsoc-2018 | 3327.8 | 4.45 | 6.86 | 3.14 | 3.53 | 3.48 |
| instruments | 220.3 | 2.93 | 4.88 | 1.54 | 1.40 | 1.34 |
| marine_ik | 2983.5 | 2.85 | 4.21 | 1.30 | 0.877 | 1.09 |
| mesh | 723.6 | 3.56 | 5.00 | 1.37 | 0.816 | 1.21 |
| mesh.pretty | 1577.4 | 3.64 | 5.77 | 1.89 | 1.31 | 1.42 |
| numbers | 150.1 | 3.78 | 5.38 | 1.67 | 1.23 | 1.50 |
| random | 510.5 | 2.50 | 3.87 | 1.14 | 1.11 | 1.07 |
| twitterescaped | 562.4 | 2.75 | 5.06 | 1.14 | 0.816 | 1.41 |
| update-center | 533.2 | 2.77 | 3.71 | 1.23 | 1.50 | 1.32 |
| semanticscholar-corpus | 8593.4 | 3.18 | 4.35 | 1.86 | 2.14 | 2.05 |
| demo | 0.4 | 2.46 | 5.66 | 1.67 | 1.18 | 1.33 |
| message | 0.3 | 2.68 | 4.91 | 1.20 | 1.06 | 1.03 |
| **geometric mean** | | 3.00 | 5.18 | 1.58 | 1.38 | 1.48 |

| find | KB | BytesJSON | simdjson | yyjson |
|---|--:|--:|--:|--:|
| twitter | 631.5 | 2.01 | 2.70 | 2.88 |
| citm_catalog | 1727.2 | 2.20 | 3.69 | 3.48 |
| canada | 2251.1 | 1.91 | 1.19 | 1.48 |
| github_events | 65.1 | 2.53 | 3.52 | 2.90 |
| apache_builds | 127.3 | 2.07 | 3.57 | 2.25 |
| gsoc-2018 | 3327.8 | 3.83 | 4.11 | 3.39 |
| instruments | 220.3 | 2.07 | 2.54 | 2.63 |
| marine_ik | 2983.5 | 1.88 | 1.21 | 1.43 |
| mesh | 723.6 | 2.18 | 1.15 | 1.28 |
| mesh.pretty | 1577.4 | 2.55 | 1.79 | 1.63 |
| numbers | 150.1 | 2.29 | 1.28 | 1.43 |
| random | 510.5 | 1.77 | 1.97 | 1.58 |
| twitterescaped | 562.4 | 2.15 | 2.02 | 2.32 |
| update-center | 533.2 | 2.01 | 2.08 | 1.97 |
| semanticscholar-corpus | 8593.4 | 2.44 | 2.52 | 2.37 |
| demo | 0.4 | 1.83 | 2.53 | 2.57 |
| message | 0.3 | 1.70 | 1.66 | 2.00 |
| **geometric mean** | | 2.16 | 2.14 | 2.11 |

| walk | KB | BytesJSON | simdjson | simdjson On-Demand | yyjson |
|---|--:|--:|--:|--:|--:|
| twitter | 631.5 | 1.68 | 2.33 | 2.36 | 2.59 |
| citm_catalog | 1727.2 | 1.73 | 2.87 | 3.11 | 2.98 |
| canada | 2251.1 | 0.797 | 0.932 | 0.923 | 1.20 |
| github_events | 65.1 | 2.10 | 3.03 | 2.75 | 2.92 |
| apache_builds | 127.3 | 1.75 | 2.88 | 2.76 | 2.02 |
| gsoc-2018 | 3327.8 | 2.68 | 3.79 | 3.62 | 3.28 |
| instruments | 220.3 | 1.47 | 1.96 | 2.15 | 2.21 |
| marine_ik | 2983.5 | 0.685 | 0.872 | 0.960 | 1.05 |
| mesh | 723.6 | 0.706 | 0.835 | 0.925 | 0.947 |
| mesh.pretty | 1577.4 | 1.12 | 1.42 | 1.47 | 1.37 |
| numbers | 150.1 | 0.772 | 1.06 | 1.12 | 1.15 |
| random | 510.5 | 1.30 | 1.53 | 1.54 | 1.38 |
| twitterescaped | 562.4 | 1.13 | 1.77 | 1.74 | 2.10 |
| update-center | 533.2 | 1.56 | 1.76 | 1.72 | 1.75 |
| semanticscholar-corpus | 8593.4 | 1.92 | 2.08 | 2.07 | 2.08 |
| demo | 0.4 | 1.33 | 1.85 | 2.15 | 2.14 |
| message | 0.3 | 0.916 | 1.22 | 1.39 | 1.57 |
| **geometric mean** | | 1.29 | 1.72 | 1.77 | 1.80 |

| document | KB | BytesJSON | simdjson | yyjson | sonic-rs |
|---|--:|--:|--:|--:|--:|
| twitter | 631.5 | 2.13 | 3.02 | 3.16 | 1.73 |
| citm_catalog | 1727.2 | 2.22 | 3.78 | 3.52 | 2.45 |
| canada | 2251.1 | 1.89 | 1.19 | 1.48 | 1.14 |
| github_events | 65.1 | 2.73 | 3.78 | 3.45 | 2.18 |
| apache_builds | 127.3 | 2.13 | 3.61 | 2.29 | 1.92 |
| gsoc-2018 | 3327.8 | 3.82 | 4.04 | 3.40 | 3.95 |
| instruments | 220.3 | 2.17 | 2.63 | 2.70 | 1.62 |
| marine_ik | 2983.5 | 1.87 | 1.21 | 1.23 | 0.989 |
| mesh | 723.6 | 2.14 | 1.15 | 1.29 | 0.925 |
| mesh.pretty | 1577.4 | 2.48 | 1.82 | 1.66 | 1.33 |
| numbers | 150.1 | 2.29 | 1.27 | 1.43 | 1.04 |
| random | 510.5 | 1.79 | 1.99 | 1.59 | 1.83 |
| twitterescaped | 562.4 | 2.24 | 2.18 | 2.44 | 1.66 |
| update-center | 533.2 | 2.04 | 2.23 | 2.08 | 2.20 |
| semanticscholar-corpus | 8593.4 | 2.44 | 2.52 | 2.38 | 2.98 |
| demo | 0.4 | 1.68 | 1.16 | 1.96 | 1.13 |
| message | 0.3 | 1.54 | 0.826 | 1.53 | 0.870 |
| **geometric mean** | | 2.17 | 2.01 | 2.08 | 1.61 |

| value | KB | BytesJSON | glaze | serde_json | JSONSerialization |
|---|--:|--:|--:|--:|--:|
| twitter | 631.5 | 0.894 | 0.649 | 0.377 | 0.171 |
| citm_catalog | 1727.2 | 1.04 | 0.900 | 0.616 | 0.323 |
| canada | 2251.1 | 0.462 | 0.410 | 0.374 | 0.113 |
| github_events | 65.1 | 0.780 | 0.757 | 0.429 | 0.169 |
| apache_builds | 127.3 | 0.650 | 0.729 | 0.393 | 0.166 |
| gsoc-2018 | 3327.8 | 1.37 | 1.59 | 1.12 | 0.223 |
| instruments | 220.3 | 0.903 | 0.565 | 0.385 | 0.209 |
| marine_ik | 2983.5 | 0.474 | 0.387 | 0.336 | 0.107 |
| mesh | 723.6 | 0.534 | 0.484 | 0.364 | 0.111 |
| mesh.pretty | 1577.4 | 0.924 | 0.801 | 0.674 | 0.098 |
| numbers | 150.1 | 0.648 | 0.744 | 0.462 | 0.109 |
| random | 510.5 | 0.505 | 0.409 | 0.262 | 0.123 |
| twitterescaped | 562.4 | 0.692 | 0.529 | 0.331 | 0.084 |
| update-center | 533.2 | 0.565 | 0.462 | 0.285 | 0.129 |
| semanticscholar-corpus | 8593.4 | 0.747 | 0.682 | 0.457 | 0.151 |
| demo | 0.4 | 0.684 | 0.663 | 0.476 | 0.150 |
| message | 0.3 | 0.548 | 0.388 | 0.294 | 0.072 |
| **geometric mean** | | 0.699 | 0.611 | 0.419 | 0.138 |

| lines | KB | BytesJSON | simdjson |
|---|--:|--:|--:|
| messages | 604.0 | 1.61 | 1.75 |
| statuses | 1866.3 | 1.96 | 2.58 |
| **geometric mean** | | 1.78 | 2.12 |

### Swift types

`Typed/compare`: three texts into the same types, each library through its own macros or protocol; every result is compared with JSONDecoder's. "BytesJSON macros" are swift-serialization's types read from BytesJSON's index (`BytesSerialization`),
"Codable" the types JSONDecoder reads. direct-json from a checkout (it has no licence: measured only).

| typed | KB | BytesJSON macros | BytesJSON Codable | JSONDecoder | swift-serialization | direct-json | glaze | sonic-rs | serde_json |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| twitter | 631.5 | 1.48 | 1.09 | 0.297 | 0.739 | 1.21 | 2.19 | 1.43 | 1.16 |
| citm_catalog | 1727.2 | 1.22 | 0.324 | 0.139 | 0.672 | 2.15 | 2.37 | 1.52 | 1.19 |
| canada | 2251.1 | 0.425 | 0.276 | 0.058 | 0.238 | 0.266 | 0.602 | 0.605 | 0.665 |
| **geometric mean** | | 0.914 | 0.460 | 0.133 | 0.490 | 0.884 | 1.46 | 1.10 | 0.971 |

- With the same macros, reading from the index is 1.9 times as fast as swift-serialization's own parser.
- direct-json is far ahead on `citm_catalog` (1.8 times), and behind on the other two. Why hasn't been looked into.
- An element that fails to decode and is tried as another type costs a coding path: 80,000 of them take 0.084 s, JSONDecoder 0.036 s.
- Allocations: reading in place and JSON Lines, none (`Bytes/Thresholds/JSONBenchmarks.*`); `JSONValue`, 5 for 300 bytes and 78 for 8 KB.

### What the review found

An adversarial review of the new code found no unsafe access (ASan, 60,000 random texts, 150,000 random trees), but time that grew with the square of the text's length in six places, now linear:

| | Before | After | JSONDecoder |
|---|--:|--:|--:|
| `[String: Int]` of 80,000 with one name twice | 11.3 s | 0.047 s | 0.047 s |
| 80,000 elements that fail as one type and decode as another | 2.85 s | 0.084 s | 0.036 s |
| `count` asked before each of 80,000 elements | 3.5 s | 0.003 s | 0.004 s |
| A stream of 40,000 lines, a byte added after each | 0.74 s | 0.003 s | |
| Memory for 3,000 decoders kept from one text of 260 KB | 921 MB | one copy | |

Where BytesJSON differs from JSONDecoder on purpose (tested in `JSONTextDecoderTests`): it refuses `[1,]`, reads `0e5` and `1e-400` as `Double`s, refuses `1e-400` as an integer, says where a number is that doesn't fit, and doesn't take a Kelvin
sign for a `K`. swift-serialization's parser refuses `0E1` as a floating-point number, which is JSON.
