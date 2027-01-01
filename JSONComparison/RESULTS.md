# Results

BytesJSON against the fastest JSON parsers and writers of C, C++, Rust, and Swift at the same work. GB of text a second, the fastest of 15 rounds in which all of them take turns; one core unless it says otherwise.

## 2027-01-01: numbers written, and the index without a pass of its own for UTF-8 (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4; others building beside it, load 10 to 35)

Cycles and instructions of one core, by `proc_pid_rusage`, the least of 15 to 20 rounds; the machine was busy, so the GB/s of this section compare only within a row.

**Numbers with fractions are written in two thirds of the cycles**, and are ahead of glaze's now. Per number, in an array of them, with the comma:

| | Before | Now | glaze (`zmij`) |
|---|--:|--:|--:|
| canada (111,126 numbers) | 32.2 | **22.5** | 24.0 |
| mesh | 29.5 | **21.6** | 22.8 |
| numbers | 30.4 | **24.1** | 24.9 |
| marine_ik | 28.4 | **22.1** | 24.0 |
| random from 0 to 1 | 30.4 | **24.2** | 24.8 |
| prices (two decimals) | 32.3 | **24.1** | 24.7 |
| random bits (most with an exponent) | 49.6 | 31.5 | **23.6** |
| `Float`, random from -1 to 1 | 154 | **28.1** | - |

In the comparison, old and new program in turn (GB/s, glaze as measured beside the new one):

| `write` | Before | Now | glaze |
|---|--:|--:|--:|
| canada, from types | 1.96 | **2.71** | 2.48 |
| canada, from values | 1.71 | **2.36** | 1.65 |
| numbers | 1.80 | **2.20** | 1.61 |
| mesh | 1.75 | **1.94** | 1.02 (yyjson 1.72) |
| marine_ik | 1.17 | **1.35** | 0.655 (yyjson 1.16) |
| mean of the 20 texts | 3.45 | **3.65** | 1.48 (yyjson 2.64) |
| mean of the 5 types | 4.72 | **5.15** | 3.5 |


- **The text is the same, byte for byte**: 50 million random bit patterns, 50 million with usual exponents, every exponent with 256 significands at its ends, each power of two and ten with its neighbours, 5 million subnormal numbers, and 38 million short decimals, old against new, each read back by `strtod` to the same bits. Every `Float` that isn't negative (2^31 of them) has `Float.description`'s digits.
- **How**: one multiplication that leaves the 16th digit's place before the point, so the last digit is one more multiplication by ten and not a division; digits by `sqdmulh` and `mla` in reverse order; where they go, the point, and the end from a table of 1.3 KB by the first digit's power of ten. 133 instructions for 175 in an array.
- **Most of it was latency, not instructions.** One number by itself took 33.7 cycles and 180 instructions. 16 instructions fewer took 3 cycles off; 17 more, chosen for what waited for them, another 6 (24.4).
- `Float` went through `description` and its `String` before. It has the same code now, and `[Float]` its loop.
- **Left**: numbers with exponents, 1.33 times glaze's, which writes them from a table of 5 KB and without the `+`. No text in the comparison has many.

**`find` and `document`**: whether a text is ASCII is seen by the index's first pass, and its characters are checked from the first chunk on that isn't. It was a pass of its own before. Cycles for 64 bytes:

| | Before | Now | |
|---|--:|--:|--:|
| gsoc-2018 | 38.6 | 35.4 | -8% |
| apache_builds | 58.5 | 54.5 | -7% |
| instruments | 66.3 | 62.2 | -6% |
| canada | 95.6 | 92.1 | -4% |
| github_events | 52.8 | 50.8 | -4% |
| random | 80.2 | 78.0 | -3% |
| citm_catalog | 65.9 | 64.1 | -3% |
| twitter | 64.2 | 62.9 | -2% |

In the comparison the mean of the 20 texts went from 2.97 to 3.10 GB/s (simdjson 2.50, yyjson 2.37, as slowed by the machine's load as ours). simdjson is now at 1.30 times on `citm_catalog` (1.34), 1.14 on `twitter` (1.23), 1.09 on `apache_builds` (1.15), and 1.05 on `github_events` (1.08); `gsoc-2018` is won (5.56 to 5.30). Texts below 256 bytes take the other loop, which hasn't changed, and neither has `validate`'s.


The same values, names, and errors for 22 whole texts and 768,000 made and damaged ones, old against new.

**Still behind**: `find` on texts of names and short strings. A block of `citm_catalog` is 445 instructions at 6.9 a cycle, so only fewer of them would help: some 140 for the strings' and brackets' masks, 70 for numbers, 170 for nodes and brackets, 65 for what follows what. Also as they were: `citm_catalog` shuffled, into types (1.18 times glaze's), `canada` read (1.02 times serde_json's), the visitor on texts of 0.4 KB. They weren't worked on.

**Tried, and not kept** (numbers and Base64):

- Writing an array of `Double`s with the loop's constants in registers: 27.2 cycles for the call's 30.8 at first, level once the chain was shorter.
- 15 digits brought to 16 by a conditional multiplication: 6 to 8 cycles on the chain. A second row in the layout's table instead.
- Base64's 16 characters by one shift in place, `sri`, and a mask: LLVM took it apart into lane moves (35 instructions for 9).

## 2026-12-31: everything on the M3 Ultra (Apple M3 Ultra (24P+8E, 256 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 2.7 to 5.3)

`./compare` and `Typed/compare`, every job. One pass, everyone in turn, nothing else running; raw output `~/Scratch/comparisons-1231.noindex/first`. GB of text a second. The first run on this Mac. On average BytesJSON is first at every job where all do the same work:

| | BytesJSON | The best other | First in |
|---|--:|---|---|
| `walk`, every value read (`JSONVisitor`) | **2.52** | simdjson On-Demand 2.30, which checks only what it goes past | 13 of 20 |
| `validate` | **4.13** | glaze 1.95 | 20 of 20 |
| `value`, a tree of values | **0.939** | glaze 0.709 | 17 of 20 |
| `write` | **3.86** | yyjson 3.00 | 17 of 20 |
| `typed` (`@JSONRecord`) | **1.78** | glaze 1.63 with everything checked, 1.77 without | 3 of 5 |
| `write`, from types | **5.44** | glaze 4.16 | 4 of 5 |
| `enums` | **0.976** | sonic-rs 0.596 | 5 of 5 |

**Where it's behind:**

- **Types**: shuffled `citm_catalog` 1.16 times glaze's time (1.19 unchecked), `canada` 1.01 times serde_json's; `twitter` is 1.56 times On-Demand's, which leaves unchecked what the type doesn't have. Written, `canada` 1.27 times glaze's.
- **`walk`**: 1.01 to 1.08 times on six texts, 1.24 on `demo` (0.4 KB). `value`: 1.02 to 1.10 times glaze's on `github_events`, `apache_builds`, and `gsoc-2018`. `write`: 1.02 and 1.03 on three.
- **`find` and `document` aren't the same work**: BytesJSON leaves strings and numbers as they are, simdjson and yyjson convert them. Ahead on average (3.30 and 2.79; 3.28 and 2.59), and behind on seven of the twenty all the same, `citm_catalog` the most (1.34).

**On all cores**, 50 MB: lines at 52.8 GB/s (14 times one thread's), lines read as types 14.7 (6.4 times), an array as types 13.5 (5.1 times).

```
walk: every value found, and every name, string, and number read. All do the same (but On-Demand checks only what it goes past): judge by this one.
walk                        KB  BytesJSON  visitor  simdjson  simdjson On-Demand  yyjson
twitter                  631.5       2.75     3.57      3.31                3.50    3.45
citm_catalog            1727.2       2.87     5.05      3.93                4.21    3.94
canada                  2251.1       1.00     1.93      1.26                1.33    1.59
github_events             65.1       3.67     4.39      4.11                4.21    3.77
apache_builds            127.3       3.33     4.12      3.96                3.82    2.72
gsoc-2018               3327.8       3.64     6.51      4.95                4.97    4.22
instruments              220.3       2.49     3.03      2.69                3.11    2.87
marine_ik               2983.5      0.978     1.67      1.18                1.38    1.46
mesh                     723.6      0.998     1.56      1.17                1.43    1.41
mesh.pretty             1577.4       1.63     2.61      1.99                2.43    1.84
numbers                  150.1       1.15     2.13      1.72                1.89    1.76
random                   510.5       2.15     2.28      2.09                2.30    1.75
twitterescaped           562.4       1.66     2.68      2.51                2.52    2.76
update-center            533.2       2.76     3.02      2.75                2.83    2.39
semanticscholar-corpus  8593.4       2.92     4.29      2.75                2.77    2.69
demo                       0.4       1.90     2.32      2.24                2.87    2.60
message                    0.3       1.24     1.89      1.53                1.92    2.04
varied                  1086.1       1.08     1.33      1.14                1.21    1.25
shuffled                 951.3      0.874    0.873     0.750               0.901   0.806
twitter-shuffled        3732.9       1.33     1.54      1.30                1.46    1.57
geometric mean                       1.81     2.52      2.09                2.30    2.16

validate: "simdjson's tokens" is its first stage, which checks no grammar: a bound, not a rival. sonic-rs and serde_json read values and drop them.
validate                    KB  BytesJSON  simdjson's tokens  glaze  sonic-rs  serde_json
twitter                  631.5       3.94               8.92   2.37      2.18        2.26
citm_catalog            1727.2       4.09              10.44   2.52      3.04        2.09
canada                  2251.1       3.48               7.03   2.10      1.85        1.96
github_events             65.1       5.28              10.97   2.66      2.42        2.54
apache_builds            127.3       4.42              10.70   2.07      1.77        1.94
gsoc-2018               3327.8       6.36               9.87   4.08      4.73        4.66
instruments              220.3       4.54               8.64   2.23      1.95        1.82
marine_ik               2983.5       4.04               5.95   1.84      1.13        1.42
mesh                     723.6       4.98               6.63   1.96      1.08        1.64
mesh.pretty             1577.4       5.12              10.21   2.46      1.78        1.91
numbers                  150.1       5.37               7.34   2.15      1.62        1.98
random                   510.5       3.63               6.15   1.74      1.45        1.37
twitterescaped           562.4       4.11               9.83   1.58      1.17        1.84
update-center            533.2       3.90              10.03   1.68      1.96        1.70
semanticscholar-corpus  8593.4       4.35               6.10   2.56      2.84        2.66
demo                       0.4       3.34               7.70   2.10      1.51        1.70
message                    0.3       3.52               6.82   1.64      1.34        1.29
varied                  1086.1       3.67               4.55   1.08      1.12       0.978
shuffled                 951.3       3.59               4.14  0.837     0.933       0.812
twitter-shuffled        3732.9       2.51               3.84   1.44      1.60        1.41
geometric mean                       4.13               7.44   1.95      1.73        1.77

find: NOT the same work: simdjson and yyjson convert strings and numbers too, BytesJSON only finds and checks them. "yyjson, raw numbers" is the nearest to that; it still copies strings.
find                        KB  BytesJSON, unconverted  yyjson, raw numbers  simdjson  yyjson
twitter                  631.5                    3.70                 4.05      4.56    4.27
citm_catalog            1727.2                    3.94                 4.27      5.28    4.80
canada                  2251.1                    2.67                 1.85      1.70    1.98
github_events             65.1                    4.92                 4.22      5.29    4.38
apache_builds            127.3                    4.47                 3.31      5.16    3.28
gsoc-2018               3327.8                    5.15                 4.53      5.50    4.64
instruments              220.3                    3.92                 3.34      3.69    3.61
marine_ik               2983.5                    2.73                 1.83      1.76    1.94
mesh                     723.6                    3.32                 1.48      1.67    1.76
mesh.pretty             1577.4                    3.87                 1.77      2.73    2.12
numbers                  150.1                    3.55                 1.93      2.16    2.06
random                   510.5                    3.21                 2.04      2.86    2.08
twitterescaped           562.4                    3.67                 3.23      3.19    3.36
update-center            533.2                    4.10                 3.03      3.97    3.12
semanticscholar-corpus  8593.4                    3.89                 3.15      3.37    3.20
demo                       0.4                    2.74                 3.04      3.18    3.24
message                    0.3                    2.31                 2.36      2.11    2.60
varied                  1086.1                    2.15                 1.32      1.40    1.43
shuffled                 951.3                    2.04                0.942      1.02    1.01
twitter-shuffled        3732.9                    2.13                 1.82      1.72    1.90
geometric mean                                    3.30                 2.45      2.79    2.62

document: NOT the same work: simdjson, yyjson, and sonic-rs convert strings and numbers too, BytesJSON only finds and checks them. "yyjson, raw numbers" is the nearest to that.
document                    KB  BytesJSON, unconverted  yyjson, raw numbers  simdjson  yyjson  sonic-rs
twitter                  631.5                    3.85                 4.23      4.56    4.36      2.34
citm_catalog            1727.2                    3.93                 4.28      5.21    4.78      3.51
canada                  2251.1                    2.69                 1.75      1.72    1.99      1.47
github_events             65.1                    4.85                 4.26      5.10    4.32      3.28
apache_builds            127.3                    4.39                 3.27      5.05    3.27      2.74
gsoc-2018               3327.8                    5.21                 4.77      5.44    4.77      5.70
instruments              220.3                    3.88                 3.32      3.67    3.59      2.31
marine_ik               2983.5                    2.68                 1.57      1.77    1.74      1.35
mesh                     723.6                    3.29                 1.48      1.66    1.76      1.43
mesh.pretty             1577.4                    3.84                 1.76      2.74    2.12      2.14
numbers                  150.1                    3.54                 1.94      2.14    2.07      1.99
random                   510.5                    3.21                 2.06      2.82    2.10      2.42
twitterescaped           562.4                    3.69                 3.25      3.13    3.36      2.12
update-center            533.2                    4.19                 3.23      3.96    3.33      2.83
semanticscholar-corpus  8593.4                    3.82                 3.19      3.36    3.25      3.93
demo                       0.4                    2.51                 2.46      1.47    2.62      1.43
message                    0.3                    2.12                 1.92      1.09    2.06      1.09
varied                  1086.1                    2.18                 1.36      1.41    1.47      1.23
shuffled                 951.3                    2.06                0.973      1.04    1.02     0.959
twitter-shuffled        3732.9                    2.13                 1.92      1.77    1.94      1.58
geometric mean                                    3.28                 2.42      2.59    2.57      2.06

value                       KB  BytesJSON  glaze  serde_json  JSONSerialization
twitter                  631.5       1.22  0.838       0.521              0.253
citm_catalog            1727.2       1.62   1.11       0.837              0.408
canada                  2251.1      0.728  0.529       0.577              0.140
github_events             65.1       1.06   1.08       0.701              0.260
apache_builds            127.3      0.881  0.951       0.555              0.244
gsoc-2018               3327.8       1.94   2.13        1.48              0.330
instruments              220.3       1.22  0.725       0.533              0.278
marine_ik               2983.5      0.798  0.481       0.516              0.137
mesh                     723.6      0.968  0.656       0.662              0.144
mesh.pretty             1577.4       1.78   1.05        1.17              0.135
numbers                  150.1       1.52   1.02       0.836              0.145
random                   510.5      0.606  0.506       0.346              0.172
twitterescaped           562.4      0.848  0.686       0.439              0.122
update-center            533.2      0.732  0.589       0.372              0.189
semanticscholar-corpus  8593.4       1.04  0.875       0.602              0.223
demo                       0.4      0.867  0.796       0.618              0.198
message                    0.3      0.709  0.474       0.352              0.096
varied                  1086.1      0.561  0.390       0.290              0.142
shuffled                 951.3      0.444  0.325       0.248              0.128
twitter-shuffled        3732.9      0.717  0.453       0.317              0.183
geometric mean                      0.939  0.709       0.539              0.183

write                       KB  BytesJSON  glaze  yyjson  sonic-rs  serde_json  JSONSerialization
twitter                  466.9       7.78   2.59    5.43      3.03        1.74              0.245
citm_catalog             500.3       3.88   1.24    3.62      1.57        1.30              0.135
canada                  2090.2       1.88   1.92    1.62      1.22        1.29              0.061
github_events             53.3       9.98   3.27    7.04      3.68        1.84              0.342
apache_builds             94.7       7.50   2.32    6.03      2.69        1.47              0.294
gsoc-2018               3070.0      12.83   7.20    5.59      8.09        2.37              0.462
instruments              108.3       4.81   1.35    4.23      1.48        1.14              0.137
marine_ik               1828.1       1.30  0.751    1.30     0.491       0.505              0.041
mesh                     642.7       1.86   1.17    1.91     0.589       0.634              0.056
mesh.pretty              642.7       1.87   1.16    1.86     0.590       0.640              0.039
numbers                  150.1       1.94   1.92    1.67     0.515       0.520              0.053
random                   461.5       6.32   1.55    4.47      1.99        1.27              0.169
twitterescaped           466.9       7.96   2.60    4.22      3.09        1.79              0.249
update-center            533.0       8.12   2.23    5.62      2.86        1.52              0.296
semanticscholar-corpus  8588.4       7.66   3.25    6.02      4.05        1.75              0.319
demo                       0.2       1.76  0.929    1.67      1.06       0.940              0.109
message                    0.3       2.16   1.11    2.23      1.20        1.02              0.097
varied                  1084.5       2.67   1.26    1.80     0.948       0.796              0.109
shuffled                 949.9       2.04   1.05    1.30     0.830       0.764              0.110
twitter-shuffled        3732.9       3.63   1.70    2.52      1.97        1.61              0.248
geometric mean                       3.86   1.73    3.00      1.57        1.14              0.139

lines: one thread but for the last two columns. All check every line; simdjson converts numbers and strings too, BytesJSON doesn't.
lines                KB  BytesJSON, pieces  BytesJSON  simdjson  simdjson, 2 threads  BytesJSON, all cores
messages          604.0               2.16       3.11      2.17                 2.19                  6.59
statuses         1866.3               3.19       3.67      3.63                 4.37                 13.34
50 MB           48522.7               3.16       3.65      3.48                 6.24                 52.75
geometric mean                        2.80       3.46      3.02                 3.91                 16.67
```

Types (GB/s). `BytesJSON macros` and `BytesJSON Codable` are swift-serialization's and Swift's own protocols on BytesJSON. swift-serialization is upstream's `main` of this day.

```
typed: simdjson On-Demand and glaze leave what the type doesn't have mostly unchecked, and glaze UTF-8 too; "glaze (checked)" and all the others check it.
typed                      KB  BytesJSON  BytesJSON macros  BytesJSON Codable  JSONDecoder  direct-json  swift-serialization  simdjson On-Demand  glaze  glaze (checked)  sonic-rs  serde_json
twitter                 631.5       2.93              2.54               1.86        0.412         1.69                 1.05                4.56   3.18             2.52      2.03        1.70
citm_catalog           1727.2       4.09              1.80              0.490        0.181         2.77                0.886                4.04   3.15             3.22      2.48        1.52
canada                 2251.1      0.831             0.538              0.376        0.071        0.346                0.294               0.764  0.763            0.775     0.785       0.840
twitter-shuffled       3732.9       1.53              1.41              0.899        0.293         1.06                0.729                1.03   1.62             1.32      1.34        1.06
citm_catalog-shuffled   500.3       1.17             0.596              0.149        0.053         1.06                0.298               0.743   1.39             1.36     0.865       0.673
geometric mean                      1.78              1.16              0.540        0.153         1.13                0.568                1.61   1.77             1.63      1.36        1.09

write: speeds are by the bytes that BytesJSON writes. Whoever writes more than that for the same value, as swift-serialization does with null for nil, is named on standard error with how much.
write                      KB  BytesJSON  JSONEncoder  swift-serialization  glaze  sonic-rs  serde_json  direct-json
twitter                 102.3      11.47        0.193                 1.23   6.49      5.35        2.11         3.12
citm_catalog            476.9       4.17        0.046                0.766   3.11      1.93        1.74         2.50
canada                 2090.2       2.11        0.145                0.338   2.67      1.48        1.48        0.983
twitter-shuffled        818.2      11.35        0.192                 1.26   6.66      5.42        2.11         3.16
citm_catalog-shuffled   476.9       4.16        0.047                0.760   3.48      2.34        1.76         2.48
geometric mean                      5.44        0.103                0.788   4.16      2.87        1.82         2.27

enums              KB  BytesJSON  JSONDecoder  sonic-rs  serde_json
tag             452.3       1.38      refused     0.513       0.410
tag-last        452.3      0.720      refused     0.508       0.412
tag-content     491.4       1.08      refused     0.729       0.573
content-tag     491.4      0.840      refused     0.510       0.405
untagged        427.9      0.979        0.045     0.778       0.635
geometric mean             0.976            -     0.596       0.478

lines                KB  BytesJSON, pieces  BytesJSON  BytesJSON, all cores
50 MB           49922.3               2.27       2.30                 14.73
geometric mean                        2.27       2.30                 14.73

array                KB  BytesJSON  BytesJSON, all cores
50 MB           49922.3       2.65                 13.49
geometric mean                2.65                 13.49
```

## 2026-12-29: enums whose cases have values (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 31.7: others building)

`Typed/compare --job enums`: 5,000 events (half of them commits of seven members, a quarter comments of three, the rest a number or nothing), in no order, read as an array of an enum. serde's three representations are `@JSONRecord`'s three shapes, and both read the same bytes: `tag` internally tagged (`#[serde(tag = "type")]`), `tag-content` adjacently (`tag`, `content`), `untagged` externally, which is Swift's `Codable`'s own. In `tag-last` the tag comes after the other members, and in `content-tag` the content before the tag. GB/s, the fastest of 40 rounds; a second run was within 1%.

| | BytesJSON | sonic-rs | serde_json | JSONDecoder |
|---|--:|--:|--:|--:|
| tag | **0.949** | 0.344 | 0.288 | - |
| tag-last | **0.520** | 0.364 | 0.305 | - |
| tag-content | **0.745** | 0.525 | 0.401 | - |
| content-tag | **0.577** | 0.358 | 0.288 | - |
| untagged | **0.660** | 0.558 | 0.471 | 0.030 |
| geometric mean | **0.675** | 0.420 | 0.344 | - |

- **2.8 times sonic-rs where the tag is among the members**: serde's derived code keeps all members in a tree of its own (`Content`) until it knows the tag, even if that comes first, and reads the value from there. Here the text itself is what's read again: the tag's member alone if it's the first, and otherwise all of the object.
- Without that, in the other two shapes, it's 1.2 to 1.4 times. The machine was busy: ratios between rows of one run hold better than the speeds.
- Two differences in the types: serde's `untagged` commit has its values in the variant, as ours has here; and `Ping {}` stands for Swift's `{"ping":{}}`, which serde would write as `"ping"`.

## 2026-12-28: values found in passes over 1 KB (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 6 to 9)

`find` and `document` were behind simdjson and yyjson on texts of names and short strings. Old and new program in turn, 4 rounds each, all four parsers in both; GB/s, simdjson 5.6 and yyjson 0.13 as measured beside the new one. **On average BytesJSON is now ahead of both by 20% (`find`) and 24% (`document`)**; it was ahead by 5% and 8%.

| `find` | Before | Now | simdjson | yyjson |
|---|--:|--:|--:|--:|
| twitter | 2.07 | 2.29 | 2.87 | **3.11** |
| citm_catalog | 2.15 | 2.61 | **3.54** | 3.44 |
| canada | 1.83 | **1.92** | 1.15 | 1.42 |
| github_events | 2.53 | 3.50 | **3.76** | 3.30 |
| apache_builds | 2.04 | 3.01 | **3.52** | 2.19 |
| gsoc-2018 | 3.58 | 3.69 | **3.83** | 3.32 |
| instruments | 2.08 | 2.54 | 2.55 | **2.65** |
| marine_ik | 1.78 | **1.94** | 1.26 | 1.38 |
| mesh | 2.01 | **2.32** | 1.18 | 1.22 |
| mesh.pretty | 2.29 | **2.68** | 1.78 | 1.58 |
| numbers | 2.11 | **2.49** | 1.43 | 1.37 |
| random | 1.70 | **2.13** | 1.92 | 1.54 |
| twitterescaped | 2.15 | 2.26 | 2.08 | **2.37** |
| update-center | 1.92 | **2.63** | 2.08 | 2.03 |
| semanticscholar-corpus | 2.35 | **2.85** | 2.45 | 2.28 |
| demo (0.4 KB) | 1.75 | 1.94 | 2.40 | **2.53** |
| message (0.3 KB) | 1.66 | 1.75 | 1.59 | **1.93** |
| varied | **1.67** | 1.53 | 0.975 | 1.06 |
| shuffled | **1.61** | 1.50 | 0.753 | 0.746 |
| twitter-shuffled | 1.45 | **1.56** | 1.25 | 1.40 |
| **geometric mean** | 2.00 | **2.29** | 1.91 | 1.89 |

`document` moves with it: 1.94 to 2.23 on average (simdjson 1.74, yyjson 1.80). `lines` from pieces, measured with an earlier form of the same loops: 1.66 to 1.93 on one core (simdjson 2.07).

- **Still behind:** simdjson or yyjson on 9 of the 20 texts (`find`), 12 before. The most on `citm_catalog` (1.36 times) and `twitter` (1.36), where the grammar and the brackets are what's left; both others check those while they read the values.
- **`varied` and `shuffled` got slower**, 7 to 8% here, 4 to 5% in cycles: every block of theirs has strings, numbers, words, and brackets, so there's nothing for a pass to leave out. They're 1.4 to 2 times as fast as the others.
- **`validate` keeps the one loop** (2.79 both). Passes gained up to a third on some texts there and lost up to a quarter on others, 0 to 2% on average.
- Texts below 256 bytes are read as before.

## 2026-12-28: simdjson 5.6 for 5.5, Rust 1.101 for 1.100.1 (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4, load 4.1)

Old and new program in turn (old, new, new, old), 7 rounds each, the better of each one's two runs. Everything but simdjson moved by 2% or less on average, up in one table and down in another, as such runs do (JSONEncoder by 3.6%, over five texts).

**simdjson 5.6 reads numbers 5 to 15% faster**, and texts of strings and names as before. GB/s, on the texts that moved:

| | `document`, simdjson 5.5 | 5.6 | BytesJSON | `walk`, On-Demand 5.5 | 5.6 | `JSONVisitor` |
|---|--:|--:|--:|--:|--:|--:|
| numbers | 1.29 | 1.48 | **2.21** | 1.13 | 1.27 | **1.29** |
| varied | 0.900 | 1.01 | **1.66** | 0.750 | 0.862 | **1.05** |
| marine_ik | 1.22 | 1.31 | **1.84** | 0.976 | 1.03 | **1.33** |
| mesh | 1.16 | 1.23 | **2.08** | 0.938 | 1.00 | **1.15** |
| shuffled | 0.729 | 0.767 | **1.61** | 0.607 | 0.636 | **0.669** |

BytesJSON stays ahead of it on all of those, and no place in the tables below changes. `lines` wasn't measured again: it's mostly simdjson's first stage, which didn't move (`validate`, −0.6%).

serde_json and sonic-rs are where they were: single rows went 5 to 11% either way (`semanticscholar-corpus` written by serde_json: 1.52 -> 1.35), their averages by 0.1 to 2.1%.

## 2026-12-26: types and visitors in one pass, writing, and all cores (Apple M1 Max (8P+2E, 64 GB), macOS 27.3.1 (26C91), Swift 6.4.4)

simdjson 5.5, yyjson 0.13, glaze 9.1, sonic-rs 0.5.12, serde_json 1.0.157, each with its best options for this CPU. Geometric means over 20 texts (five for types):

| Job | BytesJSON | Fastest other | |
|---|--:|---|---|
| `validate`: UTF-8 and the whole grammar, nothing kept | **2.91** | glaze 1.46 | 2.0 times as fast |
| `find`: every value found, memory used again | **2.11** | yyjson 2.02 | ahead by numbers and varied texts, behind by short tokens |
| `document`: the same in new memory | **2.04** | yyjson 1.90 | 1.07 times |
| `walk`: every value found and read (`JSONVisitor`) | **1.99** | yyjson 1.65 | 1.2 times; from the index 1.22 |
| `value`: a tree that owns its memory (`JSONValue`) | **0.749** | glaze 0.567 | 1.3 times; JSONSerialization 0.136 |
| `write`: a tree written (`JSONTextWriter`) | **2.90** | yyjson 2.27 | 1.3 times; JSONSerialization 0.112 |
| Types read (`@JSONRecord`) | **1.39** | glaze 1.33, checking UTF-8 1.23 | direct-json 0.857, swift-serialization 0.427, JSONDecoder 0.119 |
| Types written (`@JSONRecord`) | **4.09** | glaze 2.85 | direct-json 1.74, swift-serialization 0.596, JSONEncoder 0.080 |
| `lines`: JSON Lines, one core | **2.49** | simdjson 2.27 | simdjson has a second thread; from pieces of 64 KB, 1.83 |
| `lines`, 50 MB, all ten cores | **18.2** | | 7.0 times one core |

(2026-12-30: simdjson's second thread was **not** on in these runs, though the row says it has one: simdjson.h uses it only when compiled with `-pthread`, which this package didn't say. So that row is one thread against
one thread. Now both are measured, as `simdjson` and `simdjson, 2 threads`.)

Against direct-json, typed reading is 1.7 times as fast on `twitter`, 1.5 on `citm_catalog`, and 2.5 on `canada`, and with members shuffled 1.4 and 1.2; typed writing 1.7 to 3.2 times.

Where others are faster:

- **Types read:** glaze on `twitter` (2.29 against 2.11), its shuffled form (1.24 against 1.19), and shuffled `citm_catalog` (1.00 against 0.940). By default it doesn't check that text is UTF-8, which BytesJSON always does: "checked" is glaze with that. serde_json is level on `canada` (0.663 against 0.658).
- **Types written:** glaze on `canada` (1.76 against 1.67), which is all numbers of 15 to 17 digits. No branches are mispredicted there; it's the number of instructions.
- **`find` and `document`:** simdjson or yyjson on 12 of the 20 texts, those that are mostly strings and names (up to 1.8 times on `citm_catalog`); they lose more on numbers and varied records. sonic-rs' document is ahead on `gsoc-2018`, `update-center`, and `semanticscholar-corpus`.
- **`walk`:** yyjson on `twitterescaped`, `demo`, `message`, and barely on `twitter-shuffled`. **`value`:** glaze on `github_events`, `apache_builds`, `gsoc-2018`. **`write`:** yyjson on `message`, level on `citm_catalog`.

What's compared:

- **Every sum and result is compared** between parsers. (2026-12-30: not by the program, which compared nothing but how much writers wrote, and not all of them were the same. `visitor`'s sum lacked one for each string and number,
  which is no work to speak of; glaze wrote control characters as they are, which isn't JSON, in `gsoc-2018` and `semanticscholar-corpus`; and what serde_json and sonic-rs wrote of types and serde_json of values had been read by serde_json, which is
  often a double beside the nearest and so takes more digits to write. All of it is right now, and the program ends if parsers differ in anything they read or write.) All writers are measured by one byte count, the text without blanks.
- **`validate` isn't the same check for all.** sonic-rs and serde_json do it by reading a value and ignoring it, which isn't all of the grammar: their answers for 1,430 damaged texts differ from the grammar's 47 and 18 times, and serde_json accepts text that
  isn't UTF-8. (The section below calls them the same work: they aren't.) simdjson's column is its first stage, which finds tokens and doesn't check what they say.
- **Public texts flatter whoever guesses.** They repeat, and the harness repeats them: branch predictors learn them. `varied` and `shuffled` (`Tools/test-data fetch json-varied`) are records of varied lengths, with members in one order or any;
  the `-shuffled` texts are public ones with their members in another order each time. Nearly every parser reads them more slowly than the originals, by 1.3 to 3.5 times.

| `validate` | KB | BytesJSON | simdjson's tokens | glaze | sonic-rs | serde_json |
|---|--:|--:|--:|--:|--:|--:|
| twitter | 631.5 | **2.74** | 5.25 | 1.87 | 1.65 | 1.71 |
| citm_catalog | 1727.2 | **2.82** | 7.24 | 2.02 | 2.37 | 1.65 |
| canada | 2251.1 | **2.48** | 5.32 | 1.73 | 1.34 | 1.58 |
| github_events | 65.1 | **3.63** | 8.22 | 2.06 | 1.86 | 1.93 |
| apache_builds | 127.3 | **3.13** | 7.98 | 1.53 | 1.40 | 1.52 |
| gsoc-2018 | 3327.8 | **4.50** | 7.06 | 3.19 | 3.61 | 3.55 |
| instruments | 220.3 | **3.16** | 5.97 | 1.63 | 1.50 | 1.43 |
| marine_ik | 2983.5 | **2.87** | 4.41 | 1.31 | 0.885 | 1.10 |
| mesh | 723.6 | **3.57** | 5.07 | 1.40 | 0.833 | 1.24 |
| mesh.pretty | 1577.4 | **3.50** | 5.99 | 1.86 | 1.29 | 1.43 |
| numbers | 150.1 | **3.59** | 5.28 | 1.65 | 1.22 | 1.49 |
| random | 510.5 | **2.48** | 4.28 | 1.13 | 1.11 | 1.06 |
| twitterescaped | 562.4 | **2.87** | 6.44 | 1.18 | 0.817 | 1.42 |
| update-center | 533.2 | **2.79** | 4.54 | 1.25 | 1.50 | 1.32 |
| semanticscholar-corpus | 8593.4 | **3.14** | 4.46 | 1.89 | 2.18 | 2.07 |
| demo | 0.4 | **2.41** | 5.77 | 1.70 | 1.20 | 1.37 |
| message | 0.3 | **2.54** | 4.91 | 1.21 | 1.06 | 1.02 |
| varied | 1086.1 | **2.60** | 3.12 | 0.763 | 0.871 | 0.745 |
| shuffled | 951.3 | **2.53** | 3.01 | 0.603 | 0.708 | 0.625 |
| twitter-shuffled | 3732.9 | **1.87** | 2.93 | 1.06 | 1.24 | 1.11 |
| **geometric mean** |  | **2.91** | 5.15 | 1.46 | 1.32 | 1.37 |

| `find` | KB | BytesJSON | simdjson | yyjson |
|---|--:|--:|--:|--:|
| twitter | 631.5 | 2.20 | 3.12 | **3.41** |
| citm_catalog | 1727.2 | 2.22 | **3.94** | 3.66 |
| canada | 2251.1 | **1.90** | 1.20 | 1.52 |
| github_events | 65.1 | 2.69 | **4.01** | 3.53 |
| apache_builds | 127.3 | 2.18 | **3.75** | 2.38 |
| gsoc-2018 | 3327.8 | 3.87 | **4.11** | 3.57 |
| instruments | 220.3 | 2.26 | 2.81 | **2.84** |
| marine_ik | 2983.5 | **1.90** | 1.24 | 1.47 |
| mesh | 723.6 | **2.13** | 1.18 | 1.30 |
| mesh.pretty | 1577.4 | **2.43** | 1.87 | 1.68 |
| numbers | 150.1 | **2.24** | 1.31 | 1.46 |
| random | 510.5 | 1.81 | **2.08** | 1.64 |
| twitterescaped | 562.4 | 2.34 | 2.28 | **2.58** |
| update-center | 533.2 | 2.07 | **2.37** | 2.18 |
| semanticscholar-corpus | 8593.4 | 2.42 | **2.57** | 2.44 |
| demo | 0.4 | 1.80 | 2.59 | **2.68** |
| message | 0.3 | 1.71 | 1.71 | **2.06** |
| varied | 1086.1 | **1.72** | 0.918 | 1.13 |
| shuffled | 951.3 | **1.66** | 0.743 | 0.790 |
| twitter-shuffled | 3732.9 | **1.50** | 1.35 | 1.49 |
| **geometric mean** |  | **2.11** | 2.00 | 2.02 |

| `walk` | KB | BytesJSON | visitor | simdjson | simdjson On-Demand | yyjson |
|---|--:|--:|--:|--:|--:|--:|
| twitter | 631.5 | 1.71 | **2.91** | 2.55 | 2.56 | 2.73 |
| citm_catalog | 1727.2 | 1.72 | **4.17** | 3.02 | 3.20 | 3.03 |
| canada | 2251.1 | 0.805 | **1.64** | 0.951 | 0.942 | 1.22 |
| github_events | 65.1 | 2.17 | **3.65** | 3.19 | 3.17 | 3.04 |
| apache_builds | 127.3 | 1.79 | **3.20** | 2.96 | 2.83 | 2.09 |
| gsoc-2018 | 3327.8 | 2.71 | **5.15** | 3.81 | 3.71 | 3.32 |
| instruments | 220.3 | 1.54 | **2.43** | 2.10 | 2.32 | 2.29 |
| marine_ik | 2983.5 | 0.701 | **1.34** | 0.892 | 0.980 | 1.05 |
| mesh | 723.6 | 0.703 | **1.17** | 0.843 | 0.955 | 0.951 |
| mesh.pretty | 1577.4 | 1.12 | **2.00** | 1.45 | 1.51 | 1.38 |
| numbers | 150.1 | 0.777 | **1.31** | 1.08 | 1.15 | 1.17 |
| random | 510.5 | 1.32 | **1.84** | 1.59 | 1.60 | 1.40 |
| twitterescaped | 562.4 | 1.15 | 2.09 | 1.92 | 1.90 | **2.14** |
| update-center | 533.2 | 1.56 | **2.33** | 1.94 | 1.86 | 1.77 |
| semanticscholar-corpus | 8593.4 | 1.92 | **3.31** | 2.13 | 2.12 | 2.07 |
| demo | 0.4 | 1.33 | 1.96 | 1.89 | 2.19 | **2.20** |
| message | 0.3 | 0.958 | 1.60 | 1.25 | 1.43 | **1.63** |
| varied | 1086.1 | 0.871 | **1.06** | 0.783 | 0.759 | 0.991 |
| shuffled | 951.3 | **0.693** | 0.685 | 0.555 | 0.612 | 0.627 |
| twitter-shuffled | 3732.9 | 0.979 | 1.21 | 1.02 | 1.14 | **1.23** |
| **geometric mean** |  | 1.22 | **1.99** | 1.57 | 1.64 | 1.65 |

| `value` | KB | BytesJSON | glaze | serde_json | JSONSerialization |
|---|--:|--:|--:|--:|--:|
| twitter | 631.5 | **0.961** | 0.684 | 0.391 | 0.178 |
| citm_catalog | 1727.2 | **1.36** | 0.934 | 0.640 | 0.331 |
| canada | 2251.1 | **0.589** | 0.426 | 0.382 | 0.116 |
| github_events | 65.1 | 0.805 | **0.810** | 0.456 | 0.174 |
| apache_builds | 127.3 | 0.698 | **0.767** | 0.409 | 0.169 |
| gsoc-2018 | 3327.8 | 1.53 | **1.65** | 1.16 | 0.227 |
| instruments | 220.3 | **0.988** | 0.587 | 0.413 | 0.218 |
| marine_ik | 2983.5 | **0.634** | 0.396 | 0.345 | 0.109 |
| mesh | 723.6 | **0.772** | 0.490 | 0.366 | 0.114 |
| mesh.pretty | 1577.4 | **1.37** | 0.826 | 0.712 | 0.104 |
| numbers | 150.1 | **1.16** | 0.761 | 0.475 | 0.112 |
| random | 510.5 | **0.483** | 0.421 | 0.271 | 0.127 |
| twitterescaped | 562.4 | **0.679** | 0.548 | 0.342 | 0.086 |
| update-center | 533.2 | **0.591** | 0.487 | 0.294 | 0.135 |
| semanticscholar-corpus | 8593.4 | **0.830** | 0.703 | 0.470 | 0.155 |
| demo | 0.4 | **0.700** | 0.675 | 0.490 | 0.154 |
| message | 0.3 | **0.585** | 0.401 | 0.306 | 0.075 |
| varied | 1086.1 | **0.447** | 0.317 | 0.230 | 0.105 |
| shuffled | 951.3 | **0.353** | 0.246 | 0.190 | 0.090 |
| twitter-shuffled | 3732.9 | **0.574** | 0.353 | 0.246 | 0.131 |
| **geometric mean** |  | **0.749** | 0.567 | 0.392 | 0.136 |

| `document` | KB | BytesJSON | simdjson | yyjson | sonic-rs |
|---|--:|--:|--:|--:|--:|
| twitter | 631.5 | 2.15 | 3.04 | **3.30** | 1.93 |
| citm_catalog | 1727.2 | 2.22 | **3.89** | 3.62 | 2.55 |
| canada | 2251.1 | **1.89** | 1.20 | 1.51 | 1.17 |
| github_events | 65.1 | 2.59 | **3.77** | 3.36 | 2.60 |
| apache_builds | 127.3 | 2.08 | **3.58** | 2.27 | 1.94 |
| gsoc-2018 | 3327.8 | 3.68 | 3.92 | 3.44 | **4.17** |
| instruments | 220.3 | 2.24 | 2.78 | **2.79** | 1.76 |
| marine_ik | 2983.5 | **1.87** | 1.24 | 1.26 | 1.00 |
| mesh | 723.6 | **2.13** | 1.17 | 1.30 | 0.939 |
| mesh.pretty | 1577.4 | **2.43** | 1.84 | 1.67 | 1.35 |
| numbers | 150.1 | **2.18** | 1.26 | 1.41 | 1.03 |
| random | 510.5 | 1.76 | **2.00** | 1.58 | 1.83 |
| twitterescaped | 562.4 | 2.23 | 2.17 | **2.45** | 1.73 |
| update-center | 533.2 | 2.00 | 2.17 | 2.07 | **2.31** |
| semanticscholar-corpus | 8593.4 | 2.39 | 2.57 | 2.39 | **3.03** |
| demo | 0.4 | 1.67 | 1.14 | **2.02** | 1.12 |
| message | 0.3 | 1.52 | 0.835 | **1.53** | 0.882 |
| varied | 1086.1 | **1.70** | 0.900 | 1.12 | 0.935 |
| shuffled | 951.3 | **1.60** | 0.730 | 0.780 | 0.711 |
| twitter-shuffled | 3732.9 | **1.49** | 1.33 | 1.47 | 1.24 |
| **geometric mean** |  | **2.04** | 1.81 | 1.90 | 1.53 |

### Writing

| `write` | KB | BytesJSON | glaze | yyjson | sonic-rs | serde_json | JSONSerialization |
|---|--:|--:|--:|--:|--:|--:|--:|
| twitter | 466.9 | **6.12** | 2.06 | 4.37 | 2.46 | 1.39 | 0.202 |
| citm_catalog | 500.3 | 3.02 | 0.754 | **3.04** | 1.31 | 1.03 | 0.114 |
| canada | 2090.2 | **1.54** | 1.27 | 1.22 | 0.910 | 0.909 | 0.047 |
| github_events | 53.3 | **7.62** | 2.71 | 6.04 | 2.97 | 1.41 | 0.274 |
| apache_builds | 94.7 | **5.55** | 2.03 | 4.54 | 2.26 | 1.18 | 0.233 |
| gsoc-2018 | 3070.0 | **8.88** | 5.31 | 4.27 | 6.27 | 1.91 | 0.374 |
| instruments | 108.3 | **3.59** | 0.976 | 3.57 | 1.26 | 0.977 | 0.113 |
| marine_ik | 1828.1 | **1.00** | 0.482 | 0.942 | 0.438 | 0.431 | 0.033 |
| mesh | 642.7 | **1.39** | 0.750 | 1.38 | 0.565 | 0.588 | 0.044 |
| mesh.pretty | 642.7 | **1.39** | 0.750 | 1.38 | 0.569 | 0.591 | 0.031 |
| numbers | 150.1 | **1.49** | 1.30 | 1.19 | 0.703 | 0.706 | 0.041 |
| random | 461.5 | **4.69** | 1.15 | 3.27 | 1.66 | 1.01 | 0.137 |
| twitterescaped | 466.9 | **6.16** | 2.07 | 3.27 | 2.46 | 1.43 | 0.200 |
| update-center | 533.0 | **5.36** | 1.73 | 3.20 | 2.30 | 1.15 | 0.237 |
| semanticscholar-corpus | 8588.4 | **5.76** | 2.36 | 4.88 | 3.35 | 1.37 | 0.257 |
| demo | 0.2 | **1.39** | 0.632 | 1.35 | 0.845 | 0.673 | 0.086 |
| message | 0.3 | 1.54 | 0.758 | **1.67** | 0.914 | 0.742 | 0.079 |
| varied | 1084.5 | **2.01** | 0.932 | 1.32 | 0.728 | 0.620 | 0.088 |
| shuffled | 949.9 | **1.50** | 0.812 | 0.974 | 0.635 | 0.605 | 0.087 |
| twitter-shuffled | 3732.9 | **2.77** | 1.37 | 1.92 | 1.56 | 1.26 | 0.199 |
| **geometric mean** |  | **2.90** | 1.26 | 2.27 | 1.32 | 0.929 | 0.112 |

### Swift types

`Typed/compare`: the same types for each library, through its own macros or protocol; every result is compared with JSONDecoder's. "BytesJSON" is `@JSONRecord` (`BytesJSONMacros`), "BytesJSON macros" swift-serialization's types read from
BytesJSON's index (`BytesSerialization`), "BytesJSON Codable" `JSONTextDecoder`. direct-json from a checkout (it has no licence: measured only).

| `typed` | KB | BytesJSON | BytesJSON macros | BytesJSON Codable | JSONDecoder | direct-json | swift-serialization | glaze | glaze (checked) | sonic-rs | serde_json |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| twitter | 631.5 | 2.11 | 1.51 | 1.13 | 0.307 | 1.25 | 0.763 | **2.29** | 1.81 | 1.47 | 1.20 |
| citm_catalog | 1727.2 | **3.30** | 1.20 | 0.325 | 0.141 | 2.14 | 0.661 | 2.51 | 2.53 | 1.53 | 1.22 |
| canada | 2251.1 | 0.658 | 0.423 | 0.277 | 0.059 | 0.268 | 0.236 | 0.600 | 0.606 | 0.607 | **0.663** |
| twitter-shuffled | 3732.9 | 1.19 | 1.04 | 0.631 | 0.225 | 0.838 | 0.532 | **1.24** | 0.998 | 1.00 | 0.814 |
| citm_catalog-shuffled | 500.3 | 0.940 | 0.425 | 0.101 | 0.041 | 0.770 | 0.223 | 0.988 | **1.00** | 0.596 | 0.520 |
| **geometric mean** |  | **1.39** | 0.805 | 0.365 | 0.119 | 0.857 | 0.427 | 1.33 | 1.23 | 0.960 | 0.838 |

| `write` | KB | BytesJSON | JSONEncoder | swift-serialization | glaze | sonic-rs | serde_json | direct-json |
|---|--:|--:|--:|--:|--:|--:|--:|--:|
| twitter | 102.3 | **7.92** | 0.153 | 0.866 | 4.46 | 3.72 | 1.64 | 2.48 |
| citm_catalog | 476.9 | **3.14** | 0.035 | 0.617 | 2.15 | 1.50 | 1.38 | 1.90 |
| canada | 2090.2 | 1.67 | 0.109 | 0.249 | **1.76** | 1.05 | 1.06 | 0.641 |
| twitter-shuffled | 818.2 | **8.41** | 0.159 | 0.916 | 4.99 | 3.88 | 1.74 | 2.62 |
| citm_catalog-shuffled | 476.9 | **3.26** | 0.036 | 0.618 | 2.24 | 1.56 | 1.41 | 2.04 |
| **geometric mean** |  | **4.09** | 0.080 | 0.596 | 2.85 | 2.04 | 1.43 | 1.74 |

### Lines and cores

"Pieces" are 64 KB at a time (`JSONStream`), "whole" is `JSONLines`, and "all cores" `BytesJSONAsync` with eight performance and two efficiency cores. `typed`: 50 MB of statuses as `@JSONRecord` types, as lines and as one array.

| `lines` | KB | BytesJSON | BytesJSON, whole | BytesJSON, all cores | simdjson |
|---|--:|--:|--:|--:|--:|
| messages | 604.0 | 1.61 | 2.29 | **4.88** | 1.78 |
| statuses | 1866.3 | 1.93 | 2.59 | **8.62** | 2.56 |
| 50 MB | 48522.7 | 1.96 | 2.59 | **18.19** | 2.56 |
| **geometric mean** |  | 1.83 | 2.49 | **9.15** | 2.27 |

| typed, 50 MB | One core | All cores |
|---|--:|--:|
| lines | 1.74 | 8.15 |
| one array | 1.99 | 7.62 |

### What it comes from

- **One pass for all that's read.** `JSONScanner` checks, converts, and goes past each value in one step, with no index before it. The index (`JSONReader`) stays the fastest way to check a text or read a little of it.
- **Members by a perfect hash** that the macro finds when it's compiled: a multiplication, a jump, and one comparison, in any order. With members in the order of the type it's as fast as guessing the next one; shuffled, 15% faster.
- **What a type doesn't have** is gone past by the validator, 64 bytes a step.
- **Strings with escapes** are checked and written by masks of 64 bytes: a text of nothing but escapes is visited 3 times and written twice as fast as with a branch for each.
- **Writing** keeps its place in a register and makes room by constants; doubles by one multiplication, without a branch that can't be foreseen; no allocation once the writer has its memory.
- **Allocations** (`Bytes/Thresholds/JSONBenchmarks.*`): none for visiting, checking lines, or writing anything; for a record, only its own strings and arrays; `JSONValue` of 300 bytes 5 → 4.

### What the review found

Every test had passed, and an adversarial review with an oracle of its own found, all fixed and tested:

- **A write past the writer's memory**, a byte for each bracket, when more arrays or objects close together than there was room left: 128 of them, which is what's read by default, wrote one byte too many.
- **Reading long arrays of types took the square of their length** (2 million records 12 s): memory was asked for again with every kilobyte.
- **The macro** pasted a default like `!flag ? a : b` without parentheses, and got another value; wrote `null` for arrays that are `nil`; and took minutes to compile for 300 members (now 37 s; 80 take 8 s).
- **Readers disagreed** when a type tries one thing and then another; now what succeeds counts everywhere, and `readIfPossible` and `lookAhead` do it without using up depth.
- `Date` took text after a date; a stream's typed errors weren't the untyped ones; a string's token used with another text could make a `String` that isn't UTF-8.

It found no mismatch in 2.1 million texts against its own parser, nor did 1.5 million more after the fixes, with Address Sanitizer on.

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

(2026-12-30: simdjson's second thread was **not** on here, for want of `-pthread`: `lines` is one thread against one thread, and JSONStream's place behind is by that measure.)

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
