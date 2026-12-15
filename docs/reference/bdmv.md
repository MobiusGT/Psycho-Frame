# BDMV reference (decrypted Blu-ray folders)

What `FolderBDMVSourceProvider` and `PlayItemSplicer` rely on. All integers are big-endian.

## Folder layout

`BDMV/PLAYLIST/*.mpls`, `BDMV/CLIPINF/*.clpi` and `BDMV/STREAM/*.m2ts`. Every folder and file
name matches case-insensitively (`bdmv/playlist/00001.MPLS` resolves). Playlists are keyed by the
number in their stem.

## MPLS

**Header (40 bytes).** `"MPLS"`, version `0100`, `0200` or `0300`, then three 32-bit start
addresses (PlayList, PlayListMark, ExtensionData) and 20 reserved bytes.

**PlayList.** 32-bit length, 16 reserved bits, 16-bit PlayItem count, 16-bit SubPath count.

**PlayItem.** A 16-bit length, then the fields below. Always advance by `2 + length`.

| Field | Size |
| --- | --- |
| Clip ID (`00001`) and codec (`M2TS`) | 5 + 4 bytes |
| Flags: `isMultiAngle = flags & 0x0010`, connection condition `flags & 0x000F` | 2 |
| `refToSTCID` | 1 |
| In time, out time (45 kHz) | 4 + 4 |
| UO mask, random access, still mode, still time | 8 + 1 + 1 + 2 |
| Multi-angle only: angle count, angle flags, then `angleCount - 1` records of 10 bytes (clip ID, codec, STC ID) | 1 + 1 + n |
| STN table | rest |

**STN table.** 16-bit length (bounds every read), 2 reserved bytes, 8 count bytes (video, audio,
PG, IG, secondary audio, secondary video, PiP PG, reserved), 4 reserved bytes. Each entry is a
stream entry (length, type; for type 1 the PID is at bytes 2..3; advance `1 + length`) followed by
stream attributes (length, coding type; advance `1 + length`).

| Coding type | Codec |
| --- | --- |
| `0x02`, `0x1B`, `0x24`, `0xEA` | MPEG-2, H.264, HEVC, VC-1 |
| `0x80` to `0x86` | LPCM, AC-3, DTS, TrueHD, E-AC-3, DTS-HD HRA, DTS-HD MA |
| `0x90`, `0x92` | PGS, TextST |

Languages are 3 ASCII bytes counted from the byte after the attribute length: audio bytes 2..4,
PGS 1..3, TextST 2..4. Video bytes carry format (high nibble) and frame rate (low nibble).

**PlayListMark.** 16-bit count, then 14-byte marks: reserved, type, PlayItem ref (16), time
(32, 45 kHz), entry ES PID (16), duration (32). Type `0x01` is a chapter (entry mark).

## CLPI

`"HDMV"` plus version, then start offsets at `0x08` (SequenceInfo), `0x0C` (ProgramInfo) and
`0x10` (CPI). The first presentation time of STC 0 sits 18 bytes into SequenceInfo (45 kHz).

## Encryption fast-fail

Read the first 64 KiB of each clip as 192-byte packets with `pkt[4] == 0x47`. AACS marks the copy
permission bits (`pkt[0] & 0xC0 != 0`). A payload packet (`pkt[7] & 0x10`) with
`(pkt[7] & 0xC0) != 0` is scrambled. Either throws `encryptedBDMV`.

## One timeline from many PlayItems

- `offset[i]` is the sum of earlier `(out - in) * 2` in 90 kHz ticks. The playlist duration is the
  total.
- A packet of item `i` gets `pts' = pts - in*2 + offset[i]` (same for DTS). Positions are tagged
  `(i << 40) | pos`.
- Filter `[in, out)`: entering an item seeks to `in - 2 s` (mpegts seeks by DTS and would skip the
  IDR), holds the video GOP until a picture with `PTS >= in`, drops audio and subtitles before `in`,
  drops every packet with `PTS >= out` and ends the item when `DTS >= out + 1 s` or at EOF.
- PIDs map to the first clip's streams through `AVStream.id`. Later clips open as `mpegts` without
  `find_stream_info`, each with the 256 KiB buffered reader on mounted shares.
- Audio overlap guard: an audio packet whose DTS does not advance is dropped.
- Chapter time is `offset[ref] + max(0, mark - in) * 2`, deduplicated and sorted; `[0]` when empty.

## Playlist filtering

Drop playlists with missing clips. Drop stubs under 5 s unless every playlist is short. Dedupe by
clip list and in and out times, keeping the lowest ID. `mainPlaylist` is the longest (ties: lowest).

## Export notes

Matroska has no `pcm_bluray` tag: strip the 4-byte header and the pad channel (odd channel counts
are stored as even), reorder to FFmpeg's layout and write `pcm_s16be` or `pcm_s24be`. The muxer's
automatic `pgs_frame_merge` filter is not in the build, so display sets are merged in Swift (PCS
`0x16` starts a set, END `0x80` closes it). A TrueHD AC-3 core shares the TrueHD PID and is not kept.
