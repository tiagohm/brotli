## 1.1.0

### Features

- Brotli encoding, at every compression level, 0 to 11
  ([#4](https://github.com/tiagohm/brotli/issues/4)). `brotli.encode`,
  `brotliEncode` and the new `BrotliEncoder` converter compress bytes and
  streams, with the same output as the reference C encoder (as built by GCC or
  Clang for 64-bit platforms); `BrotliCodec` takes
  the `quality` (1 by default) and `windowBits` (22 by default) to use.
  `BrotliEncoderSink.flush` makes everything added so far decodable, as for
  messages over a connection.
- The encoder takes the other parameters of the reference encoder that change
  its output: `mode` (`BrotliEncoderMode.generic`, `text` or `font`, for
  WOFF 2.0 fonts) and `sizeHint`, the expected size of a stream, with which a
  chunked conversion makes the same choices as `convert`. `BrotliCodec` takes the
  `mode` too. `BrotliEncoder.maxCompressedLength` gives the largest output of
  `convert` for an input length (`BrotliEncoderMaxCompressedSize`).
- Compound dictionaries for the encoder: `BrotliEncoder` takes a
  `compoundDictionary`, a raw dictionary that copies can reach beyond the
  window, so data that resembles it compresses much better, as for the `dcb`
  content encoding of Compression Dictionary Transport (RFC 9842). The output is
  the one of the reference encoder with the dictionary attached
  (`BrotliEncoderPrepareDictionary` with `BROTLI_SHARED_DICTIONARY_RAW`, or
  `brotli -D`). The `compoundDictionary` of `BrotliCodec` now goes to its
  encoder too.
- New `maxDecodedLength` option in `BrotliCodec` and `BrotliDecoder`, to decode
  untrusted data safely: a stream that decompresses to more bytes is rejected
  with a `BrotliLimitException` (a `BrotliException`), before the data past
  the limit is decompressed, since each meta-block declares its length first.
- Metadata blocks. `BrotliEncoderSink.addMetadata` writes one after the data
  added so far (`BROTLI_OPERATION_EMIT_METADATA`), and the new `onMetadata`
  callback of `BrotliDecoder` receives the content of each one and its
  position in the decompressed data, once the data before it has been output.
- Streams are now decoded as their input arrives. Before, the chunked
  conversion sink (used by `brotli.decoder.bind`, `Stream.transform` and
  `decodeStream`) collected the whole compressed input and only decoded it when
  closed. Now decompressed bytes are emitted as soon as the compressed bytes
  they come from are received, including everything written before each flush
  of the encoder, and the compressed input is no longer kept in memory.
  Decoding with `brotli.decode` is unchanged.

### Changes

- `BrotliCodec.encoder` and `BrotliCodec.encode` no longer throw an
  `UnsupportedError`.
- Errors are reported as soon as they are found. The chunked conversion sink
  now throws a `BrotliException` from `add` and `addSlice` too, not only from
  `close`, and adding to it from the sink that receives its output throws a
  `StateError`. Output also comes in more, smaller chunks: whatever can be
  decoded from each chunk of input.
- Decoding is faster: by about half for text, and more than twice as fast for
  data that is mostly literals, as measured on the Dart VM (AOT). Commands are
  decoded by a loop that keeps the bit reader in local variables, copies
  within the window go 8 bytes at a time, the literals of a block type with a
  single Huffman code skip the context lookup (as in the reference C decoder),
  and the Huffman codes of a meta-block are read without allocating. Small
  inputs gain the most from the last one.
- Encoding is faster on the Dart VM, with the same output: by about 60% at
  qualities 0 and 1, 30% to 45% from 2 to 4, and 15% to 40% from 5 to 9.
  Qualities 10 and 11 gain little on text, and up to twice the speed on data
  with long repetitions. Hashes and match lengths read 8 bytes at once, and
  bits are written 8 bytes at once.

### Fixes

- A stream transformed by `brotli.decoder` now ends after reporting an error
  for an incomplete input. Before, it emitted the error but never a done
  event, so listeners waiting for `onDone` waited forever.
- Streams with non-empty metadata blocks, as written by
  `BROTLI_OPERATION_EMIT_METADATA` of the reference encoder, are decoded
  correctly. As the reference Java decoder, the decoder read an
  `ISUNCOMPRESSED` bit after the length of a metadata block, which only data
  meta-blocks have: when the length ended at a byte boundary, it took the first
  bit of the metadata, and the stream was rejected with "Corrupted padding
  bits", or its metadata misread.
- Streams with a compound dictionary are decoded correctly when they copy from
  it with the last distance (distance code 0), as the reference C encoder does.
  Like the reference Java decoder, the decoder added the distance to the last
  distances again, which copies with distance code 0 don't do, so the next
  copies that referred to them could take other distances: the stream was
  decoded to other bytes, or rejected.
- Streams with a distance code that gives a distance of 0 are rejected, as
  RFC 7932 requires and the reference C decoder does. Like the reference Java
  decoder, the decoder only rejected negative distances: for 0, it copied the
  bytes that its buffer held where the copy went, so a corrupted stream could
  be decoded to other data instead of being rejected.
- A stream that ends too early is always rejected with the message "Truncated
  input". Like the reference Java decoder, the decoder went on with the bytes
  that its buffer held after the input until some check failed, so the message
  was often that of another error, and depended on the platform.

## 1.0.0

> [!NOTE]
> First of all, I'm sorry for leaving this package without updates for more
> than three years. I didn't realize how many people were using it, and I ended
> up neglecting it. Thank you for your patience, and for keeping on using it.
> It's maintained again, so feel free to open issues and pull requests.

This release modernizes the package for Dart 3.

### Breaking changes

- Requires Dart 3.8 or later.
- `BrotliCodec`, `BrotliDecoder` and `BrotliException` are now `final`
  classes and can no longer be extended or implemented.
- `BrotliException` now extends `FormatException`, and its `toString()`
  returns `BrotliException: <message>`.
- `BrotliCodec.decodeToString` now decodes the output as UTF-8 by default,
  like `decodeStream`. Previously each byte was mapped to the character with
  the same code; pass `encoding: latin1` to keep that behavior. The `encoding`
  parameter is no longer nullable.

### Fixes

- Fixed decoding on the web when compiled to JavaScript (dart2js), where the
  64-bit bit reader produced wrong results. A 32-bit bit reader is now used
  there. WebAssembly (dart2wasm) is supported as well
  ([#5](https://github.com/tiagohm/brotli/issues/5)).
- The chunked conversion sink (used when transforming streams) now honors
  `compoundDictionary`.
- Chunks emitted while transforming a stream are no longer reused. Before, a
  chunk could be overwritten by the next one before an asynchronous listener
  read it, silently corrupting outputs larger than 16 KiB (as with
  `dio_brotli_transformer`).
- Decoded bytes are no longer signed when transforming a stream.
- Fixed compound dictionary copies, which read from the wrong offset (producing
  garbage) unless they started at the beginning of the dictionary.
- Fixed the bounds check of compound dictionary copies, inherited reversed from
  the reference Java decoder: valid copies ending before the end of the
  dictionary were rejected, while copies running past it crashed with a
  `RangeError`. It now matches the reference C decoder.
- Fixed the output being truncated when a compound dictionary copy reached the
  end of the ring buffer.
- Bytes after the end of the stream are now ignored, like the reference C
  decoder and browsers do, instead of failing with `Unused bytes after end`.
  That error only happened when there were few of them, so it depended on the
  input ([#3](https://github.com/tiagohm/brotli/issues/3)). Truncated streams
  are still rejected.
- Commands inserting more literals than their meta-block holds are now rejected
  before decoding them, as in the reference C decoder. Before, up to 16 MiB of
  invalid data were decoded, and handed to stream listeners, before the error:
  a 24-byte input was enough. No output is emitted past the end of a
  meta-block anymore.
- With a single block type, the block count is now 2^24 as specified by
  RFC 7932 (instead of 2^28, as in the Java decoder), and running out of it is
  an error, as in the C decoder, instead of reading a block switch from an
  empty tree.

### Improvements

- New `largeWindow` option in `BrotliCodec` and `BrotliDecoder` to decode
  streams that use the "Large Window Brotli" extension
  (`brotli --large_window`). Those streams are still rejected by default, now
  with a clear error message.
- `brotli.decode`, `brotliDecode` and `BrotliDecoder.convert` now return a
  `Uint8List`.
- `BrotliCodec.decoder` now returns a `BrotliDecoder`.
- The chunked conversion sink is a `ByteConversionSink`, supporting `addSlice`.
- Decoding is faster, thanks to typed internal buffers and fewer copies.
- Stricter static analysis, API documentation for every public member, a
  runnable example and a benchmark.
- Tests run on the Dart VM and in browsers, with JavaScript and WebAssembly.
- Clearer error messages, named after the error codes of the reference
  decoders.
- Ported the test suites of the reference Java decoder: the 46 synthetic
  streams of `SynthTest` (regenerated with `tool/generate_synth_test.dart`),
  plus checksums of the static dictionary and of every transform.

## 0.6.0

- Dart SDK >= 2.14
- Compound Dictionary
- Some fixes

## 0.5.0

- Null safety support

## 0.4.0

- Web support ([#1](https://github.com/tiagohm/brotli/pull/1))

## 0.3.0+1

- Update documentation.

## 0.3.0

- Optimizations.
- New methods: `brotliDecode` and `decodeStream`.
- Add `encoding` parameter to `decodeToString` method.

## 0.2.2

- Bug fix.

## 0.2.1

- Bug fix.

## 0.2.0

- Implemented startChunkedConversion method.

## 0.1.1

- Added const variable to BrotliCodec class.

## 0.1.0+1

- Lint fixes.

## 0.1.0

- Initial version.
