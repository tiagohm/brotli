# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project

`brotli` on pub.dev: a pure Dart Brotli (RFC 7932) decoder and encoder with no native dependencies, for the Dart VM, Flutter and the web (dart2js and dart2wasm). Dart `^3.8`.

## Commands

```sh
dart pub get
dart format .                            # page width 120 (analysis_options.yaml)
dart analyze --fatal-infos               # CI fails on infos too
dart test                                # VM
dart test -p chrome                      # web, dart2js
dart test -p chrome -c dart2wasm         # web, WebAssembly
dart test test/limit_test.dart --plain-name "rejects data over the limit"  # one test
dart test test/encoder_test.dart -n "^(mode|sizeHint) "                    # tests matching a regex
dart pub publish --dry-run               # package validation, run by CI
```

Benchmarks are meant to run in AOT mode:

```sh
dart compile exe benchmark/decode_benchmark.dart -o build/bench.exe && build/bench.exe
dart compile exe benchmark/encode_benchmark.dart -o build/encode.exe && build/encode.exe 0 1 5 9
```

Generated files, never edited by hand:

- `test/assets/encoded/*.br`: outputs of the reference C encoder, from `dart run tool/generate_encoder_fixtures.dart path/to/libbrotlienc`. It loads libbrotlienc 1.2.0 through FFI. Git for Windows ships one in `mingw64/bin/`, next to a `brotli.exe` that can check streams against the C decoder. The list of fixtures is `test/support/encoder_fixtures.dart`, shared by the generator and the tests. Regenerating must leave the existing fixtures unchanged.
- `test/synth_test.dart`: from `dart run tool/generate_synth_test.dart path/to/SynthTest.java`, then `dart format`.
- `lib/src/encoder/log2_table.dart`: the constants of `fastLog2`, from `dart run tool/generate_log2_table.dart`, then `dart format`. With `check`, the tool compares `fastLog2` with exact arithmetic for every integer below 2^25, in a few minutes.

## Architecture

The public API is `lib/brotli.dart`, which exports three files:

- `src/brotli_codec.dart`: `BrotliCodec` (with the top-level `brotli` instance) and `BrotliDecoder`.
- `src/brotli_encoder.dart`: `BrotliEncoder`, `BrotliEncoderSink` and `BrotliEncoderMode`.
- `src/exception.dart`: `BrotliException` and `BrotliLimitException`.

Everything in `src/decoder/` and `src/encoder/` is internal; those files opt out of `public_member_api_docs`.

### Decoder: a port of the reference Java decoder

- **State machine.** `src/decoder/decode.dart` runs over `State.runningState`, whose states are those of the Java decoder plus `_metadataDone`. `State` uses concrete typed-data fields on purpose, so element accesses stay monomorphic in the hot loop.
- **Fast path.** `_processCommands` runs the main loop, insert loop, distance and copy states with the bit reader and the hot state in local variables, while the bit reader holds all the input that they can read before their next checkpoint (`halfOffset <= halfWaterline`). The cases of `_decompress` for those states take over elsewhere: low input, block switches, dictionary references, copies that wrap around the ring buffer. A change to one must be made in the other.
- **Java vs C.** Where Java and the C decoder disagree, the code follows C and a comment says so. Examples: bytes after the end of the stream are ignored, `ISUNCOMPRESSED` isn't read after a metadata length, a distance of 0 is rejected, and the literals of a block type with a single Huffman code skip the context lookup.
- **Bit reader.** The bit window is 64 bits on the VM and dart2wasm, and 32 bits on dart2js, chosen by `_isJsNumber = identical(0, 0.0)`.
- **One decoder for both inputs.** `StreamDecoder` decodes a whole input (`decodeBytes`, behind `convert`) and chunks added over time (the chunked conversion sink).
- **Streaming with partial input.** When the input received so far is incomplete, the decoder runs in "careful" mode. It may read past the received input. `_verify` then detects it, restores the last snapshot (`_saveCheckpoint` / `_restoreSnapshot`, fields copied into `State.snapshot`) and throws `_NeedsMoreInput` until more input arrives.
- **End of the input.** The same verifications reject a truncated stream. Once a closed input is read to its end, `_verify` throws "Truncated input" if the decoder read past it, and `_decode` turns any other error found past it into that one. The Java decoder goes on with what its buffer holds after the input.
- **New decoder state** must be in the snapshot or safe to replay from a checkpoint. Anything visible to callers (output, callbacks, limit checks) happens only after `_verify` has passed.
- **Output** goes out in chunks of at most 16 KiB that are never written again. For a whole input (`decodeBytes`), each chunk takes all that the ring buffer holds instead.
- **`maxDecodedLength`** is checked against the length each meta-block declares in its header, before its data is decoded.

### Encoder: a port of libbrotlienc 1.2.0, byte for byte

- **Byte-exact output.** The output must equal that of the C encoder as built by GCC or Clang for 64-bit platforms, with the same parameters. For example, `_chooseHasher` assumes `BROTLI_MAX_SIMD_QUALITY` = 6.
- **Traceability.** Each file's header comment names the C files it ports. Doc comments name the C functions in backticks (`EncodeData`, `ChooseHasher`), and the order of operations, tie-breaking and float precision follow C.
- **Logarithms.** `fastLog2` (`fast_log.dart`) is correctly rounded from 256 on, as C's `log2` nearly always is: it's computed with double-double arithmetic, not with `log` of `dart:math`. One ulp of difference changes how blocks are split at qualities 10 and 11.
- **Two paths.** `createStreamEncoder` in `encode.dart` picks one:
  - Qualities 0 and 1: `FastEncoder`, with `compress_fragment.dart` (one pass) and `compress_fragment_two_pass.dart`. Each call compresses its input right away.
  - Qualities 2 to 11: `GeneralEncoder` (`general_encoder.dart`). Input goes into a ring buffer, the hashers in `hasher.dart` find backward references (`backward_references.dart`), and meta-blocks are written once enough of them gather.
- **Qualities 10 and 11** use `zopfli.dart` (binary-tree hasher, shortest-path search) and `static_dictionary_matches.dart`.
- **Meta-block building** depends on the quality:
  - Quality 2: `storeMetaBlockFast`.
  - Quality 3: `storeMetaBlockTrivial`.
  - Qualities 4 to 9: greedy splitting in `metablock.dart`.
  - Qualities 10 and 11: `buildMetaBlock` and `block_splitter.dart`.
- **Compound dictionary.** `compound_dictionary.dart` ports the raw dictionary (`BROTLI_SHARED_DICTIONARY_RAW`, one chunk, as the public API of the decoder takes). From quality 2, static dictionary distances are shifted by its size (`gap`). Qualities 5 to 9 look it up after the hasher in `createBackwardReferences`, and 10 and 11 merge its matches with those of H10 in `zopfli.dart`. Qualities 0 and 1 ignore it.
- **Output.** `bit_stream.dart` and `entropy_encode.dart` write the bits through `BitWriter`.
- **Wide loads.** On the VM (`hasWideLoads` in `hash.dart`), hashes, match lengths and `BitWriter` read and write 8 bytes at once through a `ByteData` view of the data (`wideView`, `matchLengthWithin`). They read up to 8 bytes from a position, where C does too: only where the margins of the encoders leave room.
- **`BrotliEncoderSink` buffering.** At qualities 0 and 1, the sink buffers input into blocks of `1 << windowBits`, so the output doesn't depend on how the input is split. From quality 2, the ring buffer takes care of that.
- **`convert`** (`encodeBytes`) behaves like `BrotliEncoderCompress`: an empty input becomes `[6]`, and an output larger than `maxCompressedSize` is replaced by a stored stream.

## Conventions

- **Matching C is the test of correctness for the encoder.** Encoder changes keep every fixture in `test/assets/encoded` identical. New encoder behavior gets new fixtures from libbrotlienc, added to `encoder_fixtures.dart` and to the generator.
- **Keep code safe for dart2js**, where integers are doubles and bitwise operators work on 32 bits.
  - No shifts or masks beyond 32 bits, and no products beyond 2^53.
  - Follow the existing patterns: `BitWriter` writes at most 24 bits at once, `hash.dart` has branches for JS, and bit positions are computed with multiplications instead of shifts.
  - Test scripts too: their arithmetic must give the same results on the VM and in JS.
  - What only the VM does fast is behind a constant (`hasWideLoads` in the encoder, `_hasWideCopies` and `_sharesInputBuffers` in the decoder): 64-bit `ByteData` accessors, which dart2js doesn't have, and `Float32x4`. Each of those paths keeps the one for the web next to it, with the same result.
- **Performance.**
  - Each access to a typed list costs about as much as a few arithmetic operations: hot loops keep their state in local variables, read several bytes per access, and take what doesn't change out of the loop.
  - Hot code takes `Uint8List`, `Uint16List`, etc., not `List<int>`: with lists of several types, each access is a virtual call.
  - Measure in AOT mode (`dart compile exe`), with the benchmarks: the JIT and `dart run` give other numbers, and many changes that should help don't.
- **Tests run on the VM and in browsers.**
  - Assets are read with `loadAssets` (`test/support/assets.dart`, through a hybrid VM isolate), never with `dart:io`.
  - Cases too slow for the web are reduced or skipped with `_isWeb`.
- **Errors.**
  - Invalid data throws `BrotliException`. It is `final`, so subclasses live in `exception.dart`.
  - Misuse throws `StateError` or `RangeError`. Parameters are checked when used, since the converters have `const` constructors.
  - The sinks throw `StateError` when their output sink calls them back.
  - When transforming a stream, errors are reported as error events and the stream still ends.
- **Docs.** `comment_references` is on: every `[name]` in a doc comment must resolve, so use backticks otherwise.
- **CHANGELOG and README.**
  - Entries go in the topmost version section of `CHANGELOG.md`, under Features, Changes or Fixes, until that version is tagged.
  - User-facing features are documented in `README.md`.
  - Pushing a version tag without a `v` prefix (`1.1.0`) publishes to pub.dev.
- **Fixtures stay byte-exact.** `.gitattributes` marks `test/assets/**` as `-text`, so line endings are never converted.
- **Commits and PRs.**
  - Commit subjects are imperative ("Add qualities 10 and 11 to the encoder"), with a prose body.
  - Fixes after a review go in a separate commit, "Address review findings on …".
  - PR descriptions have Summary, What changed, Notes for reviewers, and a Testing table.
