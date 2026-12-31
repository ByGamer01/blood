# xz

Pure-Blood, zero-`unsafe` XZ stream codec with no capabilities (`caps: []`) and no FFI.

## Decoder

```blood
let bytes: Vec<u8> = xz.decompress(input, max_out)?
let decoded: xz.Decoded = xz.decompress_consumed(input, xz.Options { max_out: 16_777_216u64 })?
```

- `decompress(input: [u8], max_out: u64) -> Vec<u8> fails { Error }` — one-shot decode; `max_out` is a hard cap on decoded bytes appended (`0` admits only empty output).
- `decompress_with(input, options: Options) -> Vec<u8> fails { Error }` — explicit limits and policies.
- `decompress_into(input, options: Options, mut out: Vec<u8>) -> u64 fails { Error }` — appends to `out` and returns bytes appended; `max_out` bounds only the new bytes, and `out` is restored to its prior length on error.
- `decompress_consumed(input, options: Options = Options {}) -> Decoded fails { Error }` — one-shot decode returning `bytes`, `consumed` input bytes, and the first `unsupported_check` warning.
- `decompress_consumed_into(input, mut out: Vec<u8>, options: Options = Options {}) -> DecodedInto fails { Error }` — appends to `out` and returns `written`, `consumed`, and `unsupported_check`; `out` is restored on error.
- `Options.default()` — default options below.

`Options` defaults (hard caps and policies): `max_out = DEFAULT_MAX_OUT` (64 MiB, `0` admits only empty output), `max_dict = DEFAULT_MAX_DICT` (64 MiB), `max_blocks = DEFAULT_MAX_BLOCKS` (65,536), `max_memusage: Option<u64> = .None` (unlimited per-block decoder memory: base + LZMA2 fixed/dictionary + Delta/BCJ overhead), `single_stream = false` (stop after the first stream and ignore trailing bytes), and `check_policy: CheckPolicy = .Verify`.

`CheckPolicy` selects integrity-check handling: `.Verify` (default) verifies supported checks and fails `UnsupportedCheck` on unsupported check IDs; `.AllowUnsupported` verifies supported checks and decodes unsupported check IDs unverified, reporting the first ID in `unsupported_check`; `.Ignore` skips payload check verification for supported and unsupported check IDs, like `xz --ignore-check`, while stream header, block-header, index, and footer checks still apply and no warning is reported.

Decoding is in-memory and bounded: memory is proportional to decoded output plus LZMA2 probability state and filter history, and no allocation is made from declared sizes. History for LZMA matches lives in the output buffer, so `max_dict` is a policy cap on the filter's declared LZMA2 dictionary size; `xz -9` (64 MiB dictionary) fits the default.

### Supported XZ subset

- Stream header/footer magic, flags, header CRC32, footer CRC32, Backward Size, index CRC32, and footer/header stream-flag agreement.
- Single or concatenated XZ streams with optional four-byte-aligned zero stream padding between/after streams; trailing garbage and misaligned padding fail `TrailingData` unless `single_stream` stops at the first stream.
- Multi-block streams and multi-record indexes: block header CRC32, optional compressed/uncompressed sizes (nonzero declared Compressed Size is validated immediately after its VLI), reserved block flags/padding rejected as `UnsupportedFilter`, index record validation `unpadded_size = header + compressed + check`, and block bounds.
- Filter chains of 1..4 filters: a final LZMA2 filter (`0x21`, property 0..40) preceded by optional Delta (`0x03`, distance 1..256) and BCJ (x86, PowerPC, IA64, ARM, ARMThumb, SPARC, ARM64, RISC-V with aligned start offsets) filters. Invalid properties, unknown filters, misaligned starts, or bad chain order fail `UnsupportedFilter`. Stored and compressed LZMA2 chunks (reset modes 0..3) use bounded history; after LZMA2 decoding, Delta/BCJ filters are reversed in chain order before payload check verification.
- Integrity checks: `None` (0), `CRC32` (1), `CRC64` (4, CRC-64/XZ), and `SHA-256` (10). Unsupported check IDs fail `UnsupportedCheck` under `CheckPolicy.Verify`; `CheckPolicy.AllowUnsupported` and `CheckPolicy.Ignore` admit them as described above.

Refused explicitly with named `Error` variants: unknown check IDs (`UnsupportedCheck`), unsupported filters/options/reserved flags/padding (`UnsupportedFilter`), dictionary or memory caps (`DictionaryTooLarge`), output caps (`OutputTooLarge`), block caps (`TooManyBlocks`), declared/actual size mismatches (`SizeMismatch`), index/footer agreement (`IndexMismatch`, `FooterMismatch`), header/block/index/footer CRCs, block/buffer truncation (`Truncated`), malformed framing/VLIs (`Malformed`), corrupt LZMA2 streams (`Corrupt`), integrity mismatches (`ChecksumMismatch`), bad magic (`BadMagic`, `BadFooterMagic`), and trailing bytes/padding (`TrailingData`).

Not supported: streaming decode (input must be in memory), building filter chains (Delta/BCJ), XZ streams larger than the caller's limits, or LZMA1 (`.lzma`) containers.

## Encoder

```blood
let archive: Vec<u8> = xz.compress(input)
let archive_crc32: Vec<u8> = xz.compress_with(input, xz.EncodeOptions { check: xz.Check.Crc32 })
```

`compress` / `compress_with(input, options: EncodeOptions)` emit valid XZ streams with real LZMA2 compression and stored fallback. All four checks are available via `EncodeOptions.check` (default `CRC64`), in a single block with index, footer, and block padding.

Encoder subset and bounds:
- Fixed LZMA properties `lc=3, lp=0, pb=2` (props byte `0x5d`) and XZ block dictionary property `0x0c` (256 KiB), matching the `xz -0` dictionary window.
- Input is split into 128 KiB chunks with dictionary continuity: a compressed first chunk uses reset mode 3, following compressed chunks keep state, probabilities, and dictionary with reset mode 0 (a stored chunk forces the next compressed chunk to reset state/properties with mode 2 while keeping the dictionary). Range coding reuses the decoder's probability model and offsets.
- Symbols are literals (normal and matched), new matches, long rep-distance matches (`rep0`..`rep3`), and short 1-byte `rep0` matches. The bounded match finder uses a 4-byte hash chain (depth 14 over a 131072-slot head table) plus a 32768-slot 3-byte head table for short matches, a 256 KiB dictionary window, 8-byte word match comparison, cost-guided match selection, and one-step lazy parsing for new matches (up to 32 bytes, lookahead chain depth 2).
- Inputs of 1–8 bytes emit stored chunks directly without allocating match-finder tables (a first compressed chunk needs at least 11 bytes). Larger inputs emit a chunk stored whenever its compressed form is not smaller or exceeds LZMA2's 64 KiB compressed-chunk cap, so incompressible data expands only by XZ framing (about 68 bytes for 100 KB), while repeated text and patterned binaries shrink substantially.
- Bounded and deterministic: greedy/lazy parsing only (no optimal parser), fixed window/chunk/chain limits, no allocations from untrusted size claims. Every output stream is standard XZ and is verified with XZ Utils `xz -t` and `xz -dc`.

## Checks and helpers

`crc64`, `crc64_from` (takes a seeded finalized CRC-64/XZ and input bytes, returns the finalized CRC-64/XZ, so `crc64(d) == crc64_from(0, d)`), `crc32`, `Check.{size,id,name_for_id,size_for_id}`, `lzma2_dict_size`, and `lzma2_dict_prop` are exported.

## Tests

`pkg/xz/xz_tests.blood` embeds real XZ Utils 5.8.4 fixtures: empty and stored streams, CRC64/CRC32/None/SHA-256, compressed LZMA2, multi-chunk state continuation over 3 MB output, 3-block indexes, non-default `lc=0, lp=2, pb=1`, malformed/truncated/limit/option cases, encoder compression/fallback roundtrips across chunk boundaries and checks, dictionary-continuity and rep-distance/reset-after-stored-chunk tests, and a byte truncation plus single-bit-flip sweep. `pkg/xz/filters_tests.blood` covers Delta/BCJ transforms, streaming boundaries, properties, chain validation, and native xz 5.8.4 filter-chain archive decoding (Delta plus all eight BCJ filters, multi-block chains, max_memusage boundaries, unsupported check warnings, single-stream, and rollback).

```sh
blood check pkg/xz/
blood test pkg/xz/
blood lint pkg/xz/
```
