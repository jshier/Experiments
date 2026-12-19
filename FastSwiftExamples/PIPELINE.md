# Pipeline listings: the hot loops, instruction by instruction

For the click-by-click slides. Release build, Xcode 27.3 Swift 6.4.4, Apple M3 Ultra.
Addresses are from `Tools/loops --target FastSwiftExamples Base64Ladder PATTERN --body`.

## Measured cycles and IPC (real counters)

Measured with `/usr/bin/time -l`, which reports the process's `instructions retired` and `cycles elapsed`, on a small
driver that decodes the same 1 MB (1,398,104 characters) 4,000 times with one step (the reviewer's probe,
`~/Scratch/fast-swift-review.noindex/probe`, run again here), minus the same driver run with 0 decodes (setup
and start-up: 58 M instructions, 19 M cycles). The clock the counters imply is cycles elapsed / wall time =
**about 3.88 GHz** (the P-core's 4.014 GHz, `Tools/cpu-probe freq`, is its peak on a dependent add chain; under
real load it runs lower).

| Loop | Instructions per decode | Cycles per decode | IPC | Per iteration |
|---|---:|---:|---:|---|
| Step 4c | 8.81 M | 1.10 M | **8.0** | 25 instructions, **3.15 cycles** per 4-character group (349,526 groups) |
| Step 5 | 3.40 M | 0.757 M | **4.5** | 305 instructions, **69 cycles** per 128 characters (10,923 iterations) |
| Step 6 (Bytes) | 1.07 M | 0.309 M | **3.5** | 48.8 instructions, **14.1 cycles** per 64-character block (21,845 blocks) |

Each figure includes a few percent outside the loop (the output allocation and zero-fill, about 9 us), so the loops are
at least this fast. The earlier version of this file derived cycles from benchmark time at an assumed 4.014 GHz; those
numbers (3.15 and 69) agree, the IPCs (7.9, 4.4) were slightly low, and its explanation for 4c was wrong:

**Why 4c is fast, and what binds it.** 25 instructions in 3.15 cycles is IPC 8: 4c is **dispatch-width bound**. The M3
P-core can decode, rename and retire about 8 instructions per cycle, and this loop gives it 25 independent-enough
instructions per group (the iterations overlap; nothing in one depends on the previous but the pointers and counters),
so the front end and the integer ALUs, not the 8 loads and 3 stores per group (the load/store units can take them in
that time), set the pace. `Tools/mca` (apple-m3 model) says 9 cycles per iteration, IPC 2.5: **about 3x pessimistic for
this loop**, because the model's scheduling of byte loads and integer micro-ops is much more conservative than the
real core. For step 5, mca says 88 cycles (IPC 3.45) against 69 measured, 1.3x pessimistic; there the 265 vector
micro-ops of 305 instructions on the vector pipes set the pace, and IPC 4.5 is what four vector pipes plus the loads
and stores allow. Step 6 gets only IPC 3.5 but does 64 characters in 14 cycles because each of its instructions
(`tbl`, `uzp`, ...) does 16 lanes of work: instructions per character, not IPC, is what makes it fast (0.75 against
4c's 6.3).

## Step 4c: one iteration = 4 characters in, 3 bytes out (25 instructions)

`x8` = the 256-byte table, `x12` = input pointer (+3), `x11` = output pointer (+2), `x10` = `x9` = groups left.

```asm
2704  cbz   x10, done                  ; no groups left? leave the loop (loop header)
2708  ldurb w13, [x12, #-3]            ; load character 0 of the group
270c  ldrb  w13, [x8, x13]             ; a = table[character 0]
2710  ldurb w14, [x12, #-2]            ; load character 1
2714  ldrb  w14, [x8, x14]             ; b = table[character 1]
2718  ldurb w15, [x12, #-1]            ; load character 2
271c  ldrb  w15, [x8, x15]             ; c = table[character 2]
2720  ldrb  w16, [x12], #4             ; load character 3, then advance the input pointer by 4
2724  ldrb  w16, [x8, x16]             ; d = table[character 3]
2728  orr   w17, w14, w13              ; b | a
272c  orr   w2,  w15, w16              ; c | d
2730  orr   w17, w17, w2               ; a | b | c | d (an invalid character is 0xFF here)
2734  cmp   w17, #0x3f                 ; is any value above 63?
2738  b.hi  invalid                    ; yes: leave through the failure path (never taken for valid input)
273c  lsr   w17, w14, #4               ; b >> 4
2740  orr   w13, w17, w13, lsl #2      ; byte 0 = a << 2 | b >> 4
2744  sturb w13, [x11, #-2]            ; store byte 0
2748  lsr   w13, w15, #2               ; c >> 2
274c  orr   w13, w13, w14, lsl #4      ; byte 1 = b << 4 | c >> 2
2750  orr   w14, w16, w15, lsl #6      ; byte 2 = c << 6 | d
2754  sturb w13, [x11, #-1]            ; store byte 1
2758  strb  w14, [x11], #3             ; store byte 2, then advance the output pointer by 3
275c  sub   x10, x10, #1               ; one group fewer (the loop's own counter)
2760  subs  x9,  x9,  #1               ; the second counter, setting the flags
2764  b.ne  2704                       ; more groups: back to the top
```

Critical path per iteration: pointer increment -> table load (about 4 cycles) -> ORs -> compare. Iterations overlap
(nothing in one depends on the previous but the two pointers and the counters), so the machine runs about 2 to 3
iterations at once.

## Step 5: one iteration = 128 characters in, 96 bytes out (305 instructions)

The vector loop `Tools/loops` reports as loop 2 of `decodeStep5` (`vector128`): the compiler's width-16 loop,
interleaved twice. Each `ld4.16b` loads 64 bytes and splits them by position in the group into four vectors (character 0
of 16 groups, character 1 of 16 groups, ...); every instruction below works on 16 groups at once. The comment on each
line says what that instruction does *in its class*: the compiler schedules the two copies and the five range tests
of the four characters together, so one `cmhi` belongs to a particular character and range, and the listing's register
numbers show which. The full listing follows, one comment per instruction, written from the mnemonic:

```asm
1  30bc: stp	q1, q0, [sp, #0x1e0]                             ; spill two registers to the stack
2  30c0: sub	x14, x11, #0x40                                              ; pointer/counter arithmetic
3  30c4: ld4.16b	{ v28, v29, v30, v31 }, [x14]                            ; load 64 chars, de-interleaved: v28..v31 = char 0,1,2,3 of 16 groups
4  30c8: movi.16b	v7, #0xbf                                               ; load a splat constant
5  30cc: add.16b	v0, v28, v7                                              ; add the range offset to the character
6  30d0: movi.16b	v15, #0x9f                                              ; load a splat constant
7  30d4: add.16b	v2, v28, v15                                             ; add the range offset to the character
8  30d8: stur	q2, [x29, #-0xd0]                                           ; spill to the stack
9  30dc: movi.16b	v8, #0xd0                                               ; load a splat constant
10  30e0: add.16b	v2, v28, v8                                              ; add the range offset to the character
11  30e4: stp	q2, q0, [x29, #-0xc0]                                        ; spill two registers to the stack
12  30e8: movi.16b	v13, #0x2b                                              ; load a splat constant
13  30ec: cmeq.16b	v2, v28, v13                                            ; mask: 0xFF where character == constant (+ or /)
14  30f0: stur	q2, [x29, #-0x100]                                          ; spill to the stack
15  30f4: movi.16b	v6, #0x2f                                               ; load a splat constant
16  30f8: cmeq.16b	v2, v28, v6                                             ; mask: 0xFF where character == constant (+ or /)
17  30fc: str	q2, [sp, #0x200]                                             ; spill a vector to the stack
18  3100: movi.16b	v5, #0xb9                                               ; load a splat constant
19  3104: add.16b	v0, v28, v5                                              ; add the range offset to the character
20  3108: movi.16b	v4, #0x4                                                ; load a splat constant
21  310c: add.16b	v2, v28, v4                                              ; add the range offset to the character
22  3110: stp	q2, q0, [x29, #-0xf0]                                        ; spill two registers to the stack
23  3114: add.16b	v25, v29, v7                                             ; add the range offset to the character
24  3118: add.16b	v1, v29, v15                                             ; add the range offset to the character
25  311c: add.16b	v0, v29, v8                                              ; add the range offset to the character
26  3120: stp	q1, q0, [sp, #0xc0]                                          ; spill two registers to the stack
27  3124: cmeq.16b	v1, v29, v13                                            ; mask: 0xFF where character == constant (+ or /)
28  3128: cmeq.16b	v19, v29, v6                                            ; mask: 0xFF where character == constant (+ or /)
29  312c: add.16b	v0, v29, v5                                              ; add the range offset to the character
30  3130: str	q0, [sp, #0x70]                                              ; spill a vector to the stack
31  3134: add.16b	v0, v29, v4                                              ; add the range offset to the character
32  3138: stp	q1, q0, [sp, #0x50]                                          ; spill two registers to the stack
33  313c: add.16b	v17, v30, v7                                             ; add the range offset to the character
34  3140: add.16b	v1, v30, v15                                             ; add the range offset to the character
35  3144: add.16b	v0, v30, v8                                              ; add the range offset to the character
36  3148: stp	q1, q0, [sp, #0x30]                                          ; spill two registers to the stack
37  314c: cmeq.16b	v14, v30, v13                                           ; mask: 0xFF where character == constant (+ or /)
38  3150: cmeq.16b	v11, v30, v6                                            ; mask: 0xFF where character == constant (+ or /)
39  3154: add.16b	v1, v30, v5                                              ; add the range offset to the character
40  3158: add.16b	v0, v30, v4                                              ; add the range offset to the character
41  315c: stp	q0, q1, [sp, #0x10]                                          ; spill two registers to the stack
42  3160: add.16b	v26, v31, v7                                             ; add the range offset to the character
43  3164: add.16b	v18, v31, v15                                            ; add the range offset to the character
44  3168: add.16b	v0, v31, v8                                              ; add the range offset to the character
45  316c: str	q0, [sp]                                                     ; spill a vector to the stack
46  3170: cmeq.16b	v9, v31, v13                                            ; mask: 0xFF where character == constant (+ or /)
47  3174: cmeq.16b	v10, v31, v6                                            ; mask: 0xFF where character == constant (+ or /)
48  3178: add.16b	v22, v31, v5                                             ; add the range offset to the character
49  317c: ld4.16b	{ v0, v1, v2, v3 }, [x11]                                ; load 64 chars, de-interleaved: v28..v31 = char 0,1,2,3 of 16 groups
50  3180: add.16b	v21, v31, v4                                             ; add the range offset to the character
51  3184: add.16b	v23, v0, v7                                              ; add the range offset to the character
52  3188: add.16b	v27, v0, v15                                             ; add the range offset to the character
53  318c: add.16b	v28, v0, v8                                              ; add the range offset to the character
54  3190: cmeq.16b	v24, v0, v13                                            ; mask: 0xFF where character == constant (+ or /)
55  3194: cmeq.16b	v16, v0, v6                                             ; mask: 0xFF where character == constant (+ or /)
56  3198: add.16b	v20, v0, v5                                              ; add the range offset to the character
57  319c: stp	q20, q27, [sp, #0x80]                                        ; spill two registers to the stack
58  31a0: add.16b	v20, v0, v4                                              ; add the range offset to the character
59  31a4: stp	q20, q28, [sp, #0xa0]                                        ; spill two registers to the stack
60  31a8: add.16b	v29, v1, v7                                              ; add the range offset to the character
61  31ac: add.16b	v28, v1, v15                                             ; add the range offset to the character
62  31b0: add.16b	v30, v1, v8                                              ; add the range offset to the character
63  31b4: cmeq.16b	v31, v1, v13                                            ; mask: 0xFF where character == constant (+ or /)
64  31b8: cmeq.16b	v27, v1, v6                                             ; mask: 0xFF where character == constant (+ or /)
65  31bc: add.16b	v20, v1, v5                                              ; add the range offset to the character
66  31c0: stp	q20, q28, [sp, #0xe0]                                        ; spill two registers to the stack
67  31c4: add.16b	v20, v1, v4                                              ; add the range offset to the character
68  31c8: stp	q20, q30, [sp, #0x100]                                       ; spill two registers to the stack
69  31cc: add.16b	v28, v2, v7                                              ; add the range offset to the character
70  31d0: add.16b	v20, v2, v15                                             ; add the range offset to the character
71  31d4: stp	q28, q20, [sp, #0x140]                                       ; spill two registers to the stack
72  31d8: add.16b	v28, v2, v8                                              ; add the range offset to the character
73  31dc: cmeq.16b	v30, v2, v13                                            ; mask: 0xFF where character == constant (+ or /)
74  31e0: cmeq.16b	v12, v2, v6                                             ; mask: 0xFF where character == constant (+ or /)
75  31e4: add.16b	v20, v2, v5                                              ; add the range offset to the character
76  31e8: stp	q30, q20, [sp, #0x120]                                       ; spill two registers to the stack
77  31ec: add.16b	v20, v2, v4                                              ; add the range offset to the character
78  31f0: stp	q20, q28, [sp, #0x160]                                       ; spill two registers to the stack
79  31f4: add.16b	v7, v3, v7                                               ; add the range offset to the character
80  31f8: str	q7, [sp, #0x1a0]                                             ; spill a vector to the stack
81  31fc: add.16b	v7, v3, v15                                              ; add the range offset to the character
82  3200: str	q7, [sp, #0x1b0]                                             ; spill a vector to the stack
83  3204: add.16b	v7, v3, v8                                               ; add the range offset to the character
84  3208: str	q7, [sp, #0x1d0]                                             ; spill a vector to the stack
85  320c: cmeq.16b	v7, v3, v13                                             ; mask: 0xFF where character == constant (+ or /)
86  3210: cmeq.16b	v28, v3, v6                                             ; mask: 0xFF where character == constant (+ or /)
87  3214: add.16b	v5, v3, v5                                               ; add the range offset to the character
88  3218: stp	q7, q5, [sp, #0x180]                                         ; spill two registers to the stack
89  321c: add.16b	v0, v3, v4                                               ; add the range offset to the character
90  3220: str	q0, [sp, #0x1c0]                                             ; spill a vector to the stack
91  3224: ldr	q4, [sp, #0x50]                                              ; reload a constant or vector from the stack
92  3228: bic.16b	v0, v4, v19                                              ; AND NOT (clear bits)
93  322c: movi.16b	v15, #0x3e                                              ; load a splat constant
94  3230: and.16b	v0, v0, v15                                              ; AND: apply a range mask to its offset
95  3234: movi.16b	v20, #0x3f                                              ; load a splat constant
96  3238: and.16b	v1, v19, v20                                             ; AND: apply a range mask to its offset
97  323c: orr.16b	v0, v1, v0                                               ; OR: combine masks or merge bit fields
98  3240: movi.16b	v13, #0x1a                                              ; load a splat constant
99  3244: ldr	q1, [sp, #0xc0]                                              ; reload a constant or vector from the stack
100  3248: cmhi.16b	v1, v13, v1                                             ; range mask: 0xFF where the unsigned compare holds
101  324c: cmhi.16b	v2, v13, v25                                            ; range mask: 0xFF where the unsigned compare holds
102  3250: and.16b	v3, v2, v25                                              ; AND: apply a range mask to its offset
103  3254: ldp	q5, q6, [sp, #0x60]                                          ; reload two registers from the stack
104  3258: and.16b	v25, v1, v6                                              ; AND: apply a range mask to its offset
105  325c: orr.16b	v3, v25, v3                                              ; OR: combine masks or merge bit fields
106  3260: orr.16b	v0, v0, v3                                               ; OR: combine masks or merge bit fields
107  3264: movi.16b	v8, #0xa                                                ; load a splat constant
108  3268: ldr	q3, [sp, #0xd0]                                              ; reload a constant or vector from the stack
109  326c: cmhi.16b	v3, v8, v3                                              ; range mask: 0xFF where the unsigned compare holds
110  3270: and.16b	v25, v3, v5                                              ; AND: apply a range mask to its offset
111  3274: orr.16b	v0, v0, v25                                              ; OR: combine masks or merge bit fields
112  3278: orr.16b	v1, v2, v1                                               ; OR: combine masks or merge bit fields
113  327c: orr.16b	v2, v4, v3                                               ; OR: combine masks or merge bit fields
114  3280: orr.16b	v1, v2, v1                                               ; OR: combine masks or merge bit fields
115  3284: orr.16b	v1, v19, v1                                              ; OR: combine masks or merge bit fields
116  3288: and.16b	v0, v0, v1                                               ; AND: apply a range mask to its offset
117  328c: orn.16b	v30, v0, v1                                              ; OR NOT: invalid lanes become 0xFF
118  3290: bic.16b	v0, v14, v11                                             ; AND NOT (clear bits)
119  3294: and.16b	v0, v0, v15                                              ; AND: apply a range mask to its offset
120  3298: and.16b	v1, v11, v20                                             ; AND: apply a range mask to its offset
121  329c: orr.16b	v0, v1, v0                                               ; OR: combine masks or merge bit fields
122  32a0: ldp	q4, q1, [sp, #0x20]                                          ; reload two registers from the stack
123  32a4: cmhi.16b	v1, v13, v1                                             ; range mask: 0xFF where the unsigned compare holds
124  32a8: cmhi.16b	v2, v13, v17                                            ; range mask: 0xFF where the unsigned compare holds
125  32ac: and.16b	v3, v2, v17                                              ; AND: apply a range mask to its offset
126  32b0: and.16b	v7, v1, v4                                               ; AND: apply a range mask to its offset
127  32b4: orr.16b	v3, v7, v3                                               ; OR: combine masks or merge bit fields
128  32b8: orr.16b	v0, v0, v3                                               ; OR: combine masks or merge bit fields
129  32bc: ldr	q3, [sp, #0x40]                                              ; reload a constant or vector from the stack
130  32c0: cmhi.16b	v3, v8, v3                                              ; range mask: 0xFF where the unsigned compare holds
131  32c4: ldr	q4, [sp, #0x10]                                              ; reload a constant or vector from the stack
132  32c8: and.16b	v7, v3, v4                                               ; AND: apply a range mask to its offset
133  32cc: orr.16b	v0, v0, v7                                               ; OR: combine masks or merge bit fields
134  32d0: orr.16b	v1, v2, v1                                               ; OR: combine masks or merge bit fields
135  32d4: orr.16b	v2, v14, v3                                              ; OR: combine masks or merge bit fields
136  32d8: orr.16b	v1, v2, v1                                               ; OR: combine masks or merge bit fields
137  32dc: orr.16b	v1, v11, v1                                              ; OR: combine masks or merge bit fields
138  32e0: and.16b	v0, v0, v1                                               ; AND: apply a range mask to its offset
139  32e4: orn.16b	v25, v0, v1                                              ; OR NOT: invalid lanes become 0xFF
140  32e8: bic.16b	v0, v9, v10                                              ; AND NOT (clear bits)
141  32ec: and.16b	v0, v0, v15                                              ; AND: apply a range mask to its offset
142  32f0: and.16b	v1, v10, v20                                             ; AND: apply a range mask to its offset
143  32f4: orr.16b	v0, v1, v0                                               ; OR: combine masks or merge bit fields
144  32f8: cmhi.16b	v1, v13, v18                                            ; range mask: 0xFF where the unsigned compare holds
145  32fc: cmhi.16b	v2, v13, v26                                            ; range mask: 0xFF where the unsigned compare holds
146  3300: and.16b	v3, v2, v26                                              ; AND: apply a range mask to its offset
147  3304: and.16b	v7, v1, v22                                              ; AND: apply a range mask to its offset
148  3308: orr.16b	v3, v7, v3                                               ; OR: combine masks or merge bit fields
149  330c: orr.16b	v0, v0, v3                                               ; OR: combine masks or merge bit fields
150  3310: ldr	q3, [sp]                                                     ; reload a constant or vector from the stack
151  3314: cmhi.16b	v3, v8, v3                                              ; range mask: 0xFF where the unsigned compare holds
152  3318: and.16b	v7, v3, v21                                              ; AND: apply a range mask to its offset
153  331c: orr.16b	v0, v0, v7                                               ; OR: combine masks or merge bit fields
154  3320: orr.16b	v1, v2, v1                                               ; OR: combine masks or merge bit fields
155  3324: orr.16b	v2, v9, v3                                               ; OR: combine masks or merge bit fields
156  3328: orr.16b	v1, v2, v1                                               ; OR: combine masks or merge bit fields
157  332c: orr.16b	v1, v10, v1                                              ; OR: combine masks or merge bit fields
158  3330: and.16b	v0, v0, v1                                               ; AND: apply a range mask to its offset
159  3334: orn.16b	v1, v0, v1                                               ; OR NOT: invalid lanes become 0xFF
160  3338: shl.16b	v0, v25, #0x6                                            ; shift left (a<<2, b<<4, c<<6)
161  333c: ushr.16b	v2, v25, #0x2                                           ; shift right (b>>4, c>>2)
162  3340: shl.16b	v3, v30, #0x4                                            ; shift left (a<<2, b<<4, c<<6)
163  3344: orr.16b	v19, v0, v1                                              ; OR: combine masks or merge bit fields
164  3348: orr.16b	v18, v2, v3                                              ; OR: combine masks or merge bit fields
165  334c: ldur	q5, [x29, #-0x100]                                          ; reload from the stack
166  3350: ldr	q6, [sp, #0x200]                                             ; reload a constant or vector from the stack
167  3354: bic.16b	v0, v5, v6                                               ; AND NOT (clear bits)
168  3358: and.16b	v0, v0, v15                                              ; AND: apply a range mask to its offset
169  335c: and.16b	v2, v6, v20                                              ; AND: apply a range mask to its offset
170  3360: orr.16b	v0, v2, v0                                               ; OR: combine masks or merge bit fields
171  3364: ldur	q2, [x29, #-0xd0]                                           ; reload from the stack
172  3368: cmhi.16b	v2, v13, v2                                             ; range mask: 0xFF where the unsigned compare holds
173  336c: ldur	q4, [x29, #-0xb0]                                           ; reload from the stack
174  3370: cmhi.16b	v3, v13, v4                                             ; range mask: 0xFF where the unsigned compare holds
175  3374: and.16b	v7, v3, v4                                               ; AND: apply a range mask to its offset
176  3378: ldur	q4, [x29, #-0xe0]                                           ; reload from the stack
177  337c: and.16b	v21, v2, v4                                              ; AND: apply a range mask to its offset
178  3380: orr.16b	v7, v21, v7                                              ; OR: combine masks or merge bit fields
179  3384: orr.16b	v0, v0, v7                                               ; OR: combine masks or merge bit fields
180  3388: ldur	q4, [x29, #-0xc0]                                           ; reload from the stack
181  338c: cmhi.16b	v7, v8, v4                                              ; range mask: 0xFF where the unsigned compare holds
182  3390: ldur	q4, [x29, #-0xf0]                                           ; reload from the stack
183  3394: and.16b	v21, v7, v4                                              ; AND: apply a range mask to its offset
184  3398: orr.16b	v0, v0, v21                                              ; OR: combine masks or merge bit fields
185  339c: orr.16b	v2, v3, v2                                               ; OR: combine masks or merge bit fields
186  33a0: orr.16b	v3, v5, v7                                               ; OR: combine masks or merge bit fields
187  33a4: orr.16b	v2, v3, v2                                               ; OR: combine masks or merge bit fields
188  33a8: orr.16b	v2, v6, v2                                               ; OR: combine masks or merge bit fields
189  33ac: and.16b	v0, v0, v2                                               ; AND: apply a range mask to its offset
190  33b0: orn.16b	v2, v0, v2                                               ; OR NOT: invalid lanes become 0xFF
191  33b4: ushr.16b	v0, v30, #0x4                                           ; shift right (b>>4, c>>2)
192  33b8: shl.16b	v3, v2, #0x2                                             ; shift left (a<<2, b<<4, c<<6)
193  33bc: orr.16b	v17, v0, v3                                              ; OR: combine masks or merge bit fields
194  33c0: sub	x14, x12, #0x30                                              ; pointer/counter arithmetic
195  33c4: st3.16b	{ v17, v18, v19 }, [x14]                                 ; store 48 decoded bytes, interleaved (3 bytes per group)
196  33c8: bic.16b	v0, v24, v16                                             ; AND NOT (clear bits)
197  33cc: and.16b	v0, v0, v15                                              ; AND: apply a range mask to its offset
198  33d0: and.16b	v3, v16, v20                                             ; AND: apply a range mask to its offset
199  33d4: orr.16b	v0, v3, v0                                               ; OR: combine masks or merge bit fields
200  33d8: ldp	q4, q3, [sp, #0x80]                                          ; reload two registers from the stack
201  33dc: cmhi.16b	v3, v13, v3                                             ; range mask: 0xFF where the unsigned compare holds
202  33e0: cmhi.16b	v7, v13, v23                                            ; range mask: 0xFF where the unsigned compare holds
203  33e4: and.16b	v5, v7, v23                                              ; AND: apply a range mask to its offset
204  33e8: and.16b	v17, v3, v4                                              ; AND: apply a range mask to its offset
205  33ec: orr.16b	v5, v17, v5                                              ; OR: combine masks or merge bit fields
206  33f0: orr.16b	v0, v0, v5                                               ; OR: combine masks or merge bit fields
207  33f4: ldp	q4, q6, [sp, #0xa0]                                          ; reload two registers from the stack
208  33f8: cmhi.16b	v5, v8, v6                                              ; range mask: 0xFF where the unsigned compare holds
209  33fc: and.16b	v17, v5, v4                                              ; AND: apply a range mask to its offset
210  3400: orr.16b	v0, v0, v17                                              ; OR: combine masks or merge bit fields
211  3404: orr.16b	v3, v7, v3                                               ; OR: combine masks or merge bit fields
212  3408: orr.16b	v5, v24, v5                                              ; OR: combine masks or merge bit fields
213  340c: orr.16b	v3, v5, v3                                               ; OR: combine masks or merge bit fields
214  3410: orr.16b	v3, v16, v3                                              ; OR: combine masks or merge bit fields
215  3414: and.16b	v0, v0, v3                                               ; AND: apply a range mask to its offset
216  3418: orn.16b	v0, v0, v3                                               ; OR NOT: invalid lanes become 0xFF
217  341c: bic.16b	v3, v31, v27                                             ; AND NOT (clear bits)
218  3420: and.16b	v3, v3, v15                                              ; AND: apply a range mask to its offset
219  3424: and.16b	v5, v27, v20                                             ; AND: apply a range mask to its offset
220  3428: orr.16b	v3, v5, v3                                               ; OR: combine masks or merge bit fields
221  342c: cmhi.16b	v5, v13, v29                                            ; range mask: 0xFF where the unsigned compare holds
222  3430: ldr	q4, [sp, #0xf0]                                              ; reload a constant or vector from the stack
223  3434: cmhi.16b	v7, v13, v4                                             ; range mask: 0xFF where the unsigned compare holds
224  3438: and.16b	v6, v5, v29                                              ; AND: apply a range mask to its offset
225  343c: ldr	q4, [sp, #0xe0]                                              ; reload a constant or vector from the stack
226  3440: and.16b	v16, v7, v4                                              ; AND: apply a range mask to its offset
227  3444: orr.16b	v6, v16, v6                                              ; OR: combine masks or merge bit fields
228  3448: orr.16b	v3, v3, v6                                               ; OR: combine masks or merge bit fields
229  344c: ldp	q4, q17, [sp, #0x110]                                        ; reload two registers from the stack
230  3450: cmhi.16b	v6, v8, v4                                              ; range mask: 0xFF where the unsigned compare holds
231  3454: ldr	q4, [sp, #0x100]                                             ; reload a constant or vector from the stack
232  3458: and.16b	v16, v6, v4                                              ; AND: apply a range mask to its offset
233  345c: orr.16b	v3, v3, v16                                              ; OR: combine masks or merge bit fields
234  3460: orr.16b	v5, v5, v7                                               ; OR: combine masks or merge bit fields
235  3464: orr.16b	v4, v31, v6                                              ; OR: combine masks or merge bit fields
236  3468: orr.16b	v4, v4, v5                                               ; OR: combine masks or merge bit fields
237  346c: orr.16b	v4, v27, v4                                              ; OR: combine masks or merge bit fields
238  3470: and.16b	v3, v3, v4                                               ; AND: apply a range mask to its offset
239  3474: orn.16b	v3, v3, v4                                               ; OR NOT: invalid lanes become 0xFF
240  3478: bic.16b	v4, v17, v12                                             ; AND NOT (clear bits)
241  347c: and.16b	v4, v4, v15                                              ; AND: apply a range mask to its offset
242  3480: and.16b	v5, v12, v20                                             ; AND: apply a range mask to its offset
243  3484: orr.16b	v4, v5, v4                                               ; OR: combine masks or merge bit fields
244  3488: ldp	q7, q6, [sp, #0x140]                                         ; reload two registers from the stack
245  348c: cmhi.16b	v5, v13, v7                                             ; range mask: 0xFF where the unsigned compare holds
246  3490: cmhi.16b	v6, v13, v6                                             ; range mask: 0xFF where the unsigned compare holds
247  3494: and.16b	v7, v5, v7                                               ; AND: apply a range mask to its offset
248  3498: ldr	q16, [sp, #0x130]                                            ; reload a constant or vector from the stack
249  349c: and.16b	v16, v6, v16                                             ; AND: apply a range mask to its offset
250  34a0: orr.16b	v7, v16, v7                                              ; OR: combine masks or merge bit fields
251  34a4: orr.16b	v4, v4, v7                                               ; OR: combine masks or merge bit fields
252  34a8: ldp	q16, q7, [sp, #0x160]                                        ; reload two registers from the stack
253  34ac: cmhi.16b	v7, v8, v7                                              ; range mask: 0xFF where the unsigned compare holds
254  34b0: and.16b	v16, v7, v16                                             ; AND: apply a range mask to its offset
255  34b4: orr.16b	v4, v4, v16                                              ; OR: combine masks or merge bit fields
256  34b8: orr.16b	v5, v5, v6                                               ; OR: combine masks or merge bit fields
257  34bc: orr.16b	v6, v17, v7                                              ; OR: combine masks or merge bit fields
258  34c0: orr.16b	v5, v6, v5                                               ; OR: combine masks or merge bit fields
259  34c4: orr.16b	v5, v12, v5                                              ; OR: combine masks or merge bit fields
260  34c8: and.16b	v4, v4, v5                                               ; AND: apply a range mask to its offset
261  34cc: orn.16b	v4, v4, v5                                               ; OR NOT: invalid lanes become 0xFF
262  34d0: ldp	q18, q17, [sp, #0x180]                                       ; reload two registers from the stack
263  34d4: bic.16b	v5, v18, v28                                             ; AND NOT (clear bits)
264  34d8: and.16b	v5, v5, v15                                              ; AND: apply a range mask to its offset
265  34dc: and.16b	v6, v28, v20                                             ; AND: apply a range mask to its offset
266  34e0: orr.16b	v5, v6, v5                                               ; OR: combine masks or merge bit fields
267  34e4: ldp	q16, q7, [sp, #0x1a0]                                        ; reload two registers from the stack
268  34e8: cmhi.16b	v6, v13, v16                                            ; range mask: 0xFF where the unsigned compare holds
269  34ec: cmhi.16b	v7, v13, v7                                             ; range mask: 0xFF where the unsigned compare holds
270  34f0: and.16b	v16, v6, v16                                             ; AND: apply a range mask to its offset
271  34f4: and.16b	v17, v7, v17                                             ; AND: apply a range mask to its offset
272  34f8: orr.16b	v16, v17, v16                                            ; OR: combine masks or merge bit fields
273  34fc: orr.16b	v5, v5, v16                                              ; OR: combine masks or merge bit fields
274  3500: ldp	q17, q16, [sp, #0x1c0]                                       ; reload two registers from the stack
275  3504: cmhi.16b	v16, v8, v16                                            ; range mask: 0xFF where the unsigned compare holds
276  3508: and.16b	v17, v16, v17                                            ; AND: apply a range mask to its offset
277  350c: orr.16b	v5, v5, v17                                              ; OR: combine masks or merge bit fields
278  3510: orr.16b	v6, v6, v7                                               ; OR: combine masks or merge bit fields
279  3514: orr.16b	v7, v18, v16                                             ; OR: combine masks or merge bit fields
280  3518: orr.16b	v6, v7, v6                                               ; OR: combine masks or merge bit fields
281  351c: orr.16b	v6, v28, v6                                              ; OR: combine masks or merge bit fields
282  3520: and.16b	v5, v5, v6                                               ; AND: apply a range mask to its offset
283  3524: orn.16b	v5, v5, v6                                               ; OR NOT: invalid lanes become 0xFF
284  3528: shl.16b	v6, v4, #0x6                                             ; shift left (a<<2, b<<4, c<<6)
285  352c: orr.16b	v18, v6, v5                                              ; OR: combine masks or merge bit fields
286  3530: ushr.16b	v6, v4, #0x2                                            ; shift right (b>>4, c>>2)
287  3534: shl.16b	v7, v3, #0x4                                             ; shift left (a<<2, b<<4, c<<6)
288  3538: orr.16b	v17, v6, v7                                              ; OR: combine masks or merge bit fields
289  353c: ushr.16b	v6, v3, #0x4                                            ; shift right (b>>4, c>>2)
290  3540: shl.16b	v7, v0, #0x2                                             ; shift left (a<<2, b<<4, c<<6)
291  3544: orr.16b	v16, v6, v7                                              ; OR: combine masks or merge bit fields
292  3548: st3.16b	{ v16, v17, v18 }, [x12]                                 ; store 48 decoded bytes, interleaved (3 bytes per group)
293  354c: ldp	q7, q6, [sp, #0x1e0]                                         ; reload two registers from the stack
294  3550: orr.16b	v2, v2, v7                                               ; OR: combine masks or merge bit fields
295  3554: orr.16b	v0, v0, v6                                               ; OR: combine masks or merge bit fields
296  3558: orr.16b	v6, v30, v25                                             ; OR: combine masks or merge bit fields
297  355c: orr.16b	v2, v2, v6                                               ; OR: combine masks or merge bit fields
298  3560: orr.16b	v3, v3, v4                                               ; OR: combine masks or merge bit fields
299  3564: orr.16b	v0, v0, v3                                               ; OR: combine masks or merge bit fields
300  3568: orr.16b	v1, v2, v1                                               ; OR: combine masks or merge bit fields
301  356c: orr.16b	v0, v0, v5                                               ; OR: combine masks or merge bit fields
302  3570: add	x11, x11, #0x80                                              ; advance a pointer or counter
303  3574: add	x12, x12, #0x60                                              ; advance a pointer or counter
304  3578: subs	x13, x13, #0x20                                             ; count down iterations, set flags
305  357c: b.ne	0x30bc                                                      ; loop back while iterations remain
```
