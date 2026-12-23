# NativeTNEF: how it's built

TNEF (Outlook's `winmail.dat`, MS-OXTNEF), 2026-12-22. The plan is `Writeups`' small-formats plan and its design T; numbers are in
`RESULTS.md`.

## Pieces

| Piece | Where | Who else could use it |
|---|---|---|
| `RawSpan.byteSum()` | Bytes | any format with a plain sum |
| `PayloadPump`, its `give` for content readers | Disk | NativeLha |
| `NameFold` | Disk | formats that number names which would collide |
| Attribute and property walks, names, extraction | here | |

## Decisions

- **The stream is walked twice**, once to count and once to fill arrays of that size. Neither walk allocates per attribute.
- **Data is a range of the mapping**, stored as it is, so nothing is copied.
- **Sums.** An attachment's data is summed as it's extracted, verified, or read. Data inside a property list is summed with the
  list, so the other bytes' sum is taken off at opening. Every other attribute is checked at opening; the first wrong one is
  `damage`. The message class's isn't checked (2.3.3.4). A sum of bytes can't see bytes moved.
- **Names**: long, short, `attAttachTitle`, display name, an embedded message's subject (in its own code page), `Untitled`. A UTF-16
  value is never replaced by an 8-bit one, and UTF-16 names come first where Bytes has no table for the code page. Those
  pages are converted by Core Foundation (Darwin only). One that can't be read is taken as 1252 and reported.
- **Code pages**: `attOemCodepage`, then `PidTagInternetCodepage`, then `PidTagMessageCodepage`.
- **Colliding names are numbered** (`a 2.txt`), compared by Disk's `NameFold`, which is deliberately generous: `resume` and
  `résumé` are numbered apart even where a volume would keep both. The next number is kept per stem as written, so it's linear.
- **An attachment with no data** (neither `attAttachData` nor a property's; an OLE object without its property) is damage, not an
  empty file. By reference (methods 2 to 4) is "stored elsewhere". A file cut between attributes can't otherwise be told from a
  whole one.
- **Embedded messages** are folders, 16 deep; the deepest, and ones of another version, are left as their stored stream.
  Paths are bounded at max(16 MiB, 4 times the file).
- Zeros, CR, and LF after the last attribute are its end. Versions other than 1.0 are refused.

## Not done

The message's text and RTF; MacBinary-encoded attachments (written as stored).
