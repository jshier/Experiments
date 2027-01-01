# The Bytes series: every document, here and online

The long-form documents that are published as web pages. Each has its Markdown in this repository and a page (an artifact on claude.ai) that's built from it. To update one, edit the Markdown,
then build and publish as below. Everything else in `Writeups/` is a plan or a record and isn't published.

In the series' order (the pages say "document N of 13"):

| | Page | Markdown | Link | Shared | Build name |
|--:|---|---|---|---|---|
| 1 | Extremely Fast Swift | `Writeups/EXTREMELY-FAST-SWIFT.md` | <https://claude.ai/artifact/AgqsQSUvbSoDh3JLs7MkiW> | organization | `EXTREME` |
| 2 | Swift to Silicon | `Bytes/FOUNDATIONS.md` | <https://claude.ai/artifact/Etu8CfFYpuBuHuQjPkkCzi> | organization | `FOUNDATIONS` |
| 3 | Fast Swift for Binary Data | `Bytes/OPTIMIZATION.md` | <https://claude.ai/artifact/HZtxE3JpWQnTm7gVkhjiJq> | organization | `OPTIMIZATION` |
| 4 | Inside Swift's Inliners | `Writeups/INLINERS.md` | <https://claude.ai/artifact/PEFtvc1CLwo3fVGnt9fPHQ> | organization | `INLINERS` |
| 5 | Every core, no waiting | `Bytes/CONCURRENCY.md` | <https://claude.ai/artifact/7Wt8GvrZXtgf1K25T14cfX> | organization | `CONCURRENCY` |
| 6 | From Bits to Ciphertext | `Bytes/CRYPTO-FOUNDATIONS.md` | <https://claude.ai/artifact/TTGUVKy56XRzW9BNgVU2Du> | organization | `CRYPTO-FOUNDATIONS` |
| 7 | Fast, Safe Cryptography in Swift | `Bytes/CRYPTO-OPTIMIZATION.md` | <https://claude.ai/artifact/2Wxb4dLDCRgcPEQhZXiZEi> | organization | `CRYPTO-OPTIMIZATION` |
| 8 | Fast Networking in Swift | `Bytes/NETWORKING.md` | <https://claude.ai/artifact/3NRtriapvDt3rHbsCYxbFj> | organization | `NETWORKING` |
| 9 | Fast HTTP Networking in Swift (until 2026-12-31: HTTPBytes) | `HTTPBytes/WRITEUP.md` | <https://claude.ai/artifact/NcCmjU4jmAT5K3PYS4HT9k> | organization | `HTTP` |
| 10 | Vectorized JSON in Swift | `Bytes/JSON.md` | <https://claude.ai/artifact/DcCqptDhQxpmsPepHpiLWY> | organization | `JSON` |
| 11 | Fast Images in Swift | `BytesImage/WRITEUP.md` | <https://claude.ai/artifact/1VSFuP2ziBhzSz2dt1RBus> | organization | `IMAGES` |
| 12 | From archive to disk | `Disk/APFS.md` | <https://claude.ai/artifact/8sLvX4cZBQVANrg6CL8hZz> | organization | `APFS` |
| 13 | Inside Unwrap | `Unwrap/UNWRAP.md` | <https://claude.ai/artifact/CQf952bhTa2oQ3zRRdS5se> | organization | `UNWRAP` |
| | Bytes Series: the style guide | `~/Scratch/docs-asm.noindex/design/` | <https://claude.ai/artifact/1rX79SeXC7eMN5HcjxqyFi> | no | (`node build/design.mjs`) |

"Shared" is how it was on 2026-12-31; only the page itself can change it. The slide deck "Extremely High Performance Swift" is separate, with a style of its own.

## What every document follows

- **The reader**: a computer science degree, and no experience with the document's subject. Never said in the text.
- **The voice, the figures, the frame**: the style guide (`design/README.md`), with "The same subject, the same picture" for figures that recur and `V.vector`, the grid of blocks, for vector code.
- **The numbers**: the newest measured on the M3 Ultra, each with a `<!-- src: … -->` comment (the build leaves these out of the page). What exists only for the M1 Max is named as such, and listed in
  [M1-Max-Only.md](M1-Max-Only.md) until it has been measured again.

## Updating

The build is in `~/Scratch/docs-asm.noindex` (`W`), outside the repository: `build/docs.json` has each document's Markdown, title, figures (`figures/NAME.js`), and title art (`build/hero/NAME.svg`);
`build/links.json` has the links above. The brief of the last update, `UPDATE-BRIEF-2026-12-31.md`, is the one to copy for the next.

1. Edit the Markdown and `figures/NAME.js`.
2. `node build/build.mjs NAME… | all`, then `node build/check.mjs`, `node tools/link-check.mjs`, `node tools/prose-lint.mjs NAME`. They write and check `out/NAME/index.html` and the published Markdown beside it.
3. Look: `node tools/serve.mjs`, then `http://localhost:8765/NAME/`; `node tools/gallery.mjs PREFIX…` puts any figures side by side at `/gallery/`.
4. Publish both files of `out/NAME/` to the page's artifact (its version first, sharing as it is).
5. After a change to the kit, the styles, or the tokens: `node build/design.mjs`, and publish the style guide too. All pages have to be built again, since each has its own copy.

**Published pages can be newer than this folder** if another Mac made them: compare `out/` with what's online before building over it (the pages have their figures' script in them).
