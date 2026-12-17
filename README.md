# Brotli

[![Actively Maintained](https://img.shields.io/badge/Maintenance%20Level-Actively%20Maintained-green.svg)](https://gist.github.com/cheerfulstoic/d107229326a01ff0f333a1d3476e068d)
[![pub package](https://img.shields.io/pub/v/brotli)](https://pub.dev/packages/brotli)
[![CI](https://github.com/tiagohm/brotli/actions/workflows/ci.yml/badge.svg)](https://github.com/tiagohm/brotli/actions/workflows/ci.yml)

A pure Dart decoder and encoder for [Brotli](https://www.rfc-editor.org/rfc/rfc7932)
compressed data.

- **No native dependencies**: works anywhere Dart runs — the Dart VM, Flutter
  (mobile and desktop), and the web, compiled to JavaScript or WebAssembly.
- **Standard `dart:convert` API**: a `Codec` and a `Converter` that plug into
  streams and other codecs.
- **Streaming**: decodes the input as it arrives, with little memory.
- **Encoding**: compresses at every level, 0 to 11, with the same output as the
  reference C encoder, including its font mode and size hint.
- **Safe with untrusted input**: an optional size limit rejects decompression
  bombs before decompressing them.
- **Metadata**: writes and reads the metadata blocks of Brotli streams.
- **Compound dictionaries**: compresses and decodes data with a custom
  dictionary, as for Compression Dictionary Transport (RFC 9842).
- **Large windows**: optionally decodes streams created with
  `brotli --large_window`.
- **Well tested**: checked against the test vectors and the synthetic test
  suite of [google/brotli](https://github.com/google/brotli), on the VM and
  in browsers.

## Installation

```sh
dart pub add brotli
```

## Usage

### Decoding bytes

```dart
import 'package:brotli/brotli.dart';

final bytes = brotli.decode(compressed); // A Uint8List.
```

### Decoding text

```dart
import 'dart:convert';

import 'package:brotli/brotli.dart';

// UTF-8 by default.
final text = brotli.decodeToString(compressed);

// Any other encoding can be used.
final latin1Text = brotli.decodeToString(compressed, encoding: latin1);

// Or fuse it with another codec:
final sameText = utf8.fuse(brotli).decode(compressed);
```

Both `decodeToString` and `decodeStream` use UTF-8 unless told otherwise, and
throw a `FormatException` if the decompressed bytes aren't valid for the
encoding. Use `latin1` to map each byte to the character with the same code,
which never fails.

### Decoding streams

`brotli.decoder` is a `Converter`, so it can transform a stream:

```dart
import 'dart:io';

import 'package:brotli/brotli.dart';

Future<void> main() async {
  await File('data.txt.br')
      .openRead()
      .transform(brotli.decoder)
      .pipe(File('data.txt').openWrite());

  // Or decode a stream straight into a string (UTF-8 by default):
  final text = await brotli.decodeStream(File('page.html.br').openRead());
}
```

The input is decoded as it arrives: decompressed bytes are emitted as soon as
the compressed bytes they come from are received, including everything written
before each flush of the encoder, so it also suits long-lived streams such as
server-sent events. The compressed input is not accumulated in memory: only the
sliding window of decompressed data is (at most 16 MiB, as chosen by the
encoder).

### Encoding

```dart
import 'dart:convert';

import 'package:brotli/brotli.dart';

final compressed = brotli.encode(utf8.encode(text)); // A Uint8List.

// Choose the level (0 to 11, 1 by default) and the window size (10 to 24 bits, 22 by default):
const encoder = BrotliEncoder(quality: 5, windowBits: 18);
final smaller = encoder.convert(bytes);

// Fonts, as in WOFF 2.0 files, compress better in font mode, from level 4:
final woff2Data = const BrotliEncoder(quality: 11, mode: BrotliEncoderMode.font).convert(fontTables);
```

The output of `convert` is at most `BrotliEncoder.maxCompressedLength(length)`
bytes, a few more than the input: data that doesn't compress is stored as is.

`brotli.encoder` (or any `BrotliEncoder`) transforms a stream too:

```dart
await File('data.txt')
    .openRead()
    .transform(brotli.encoder)
    .pipe(File('data.txt.br').openWrite());
```

From level 4, the encoder compresses inputs of 1 MiB or more differently, when
it knows their size. `convert` knows it; for a stream, pass it as `sizeHint`, so
that the encoder makes the same choices as `convert`:

```dart
final file = File('data.txt');

await file
    .openRead()
    .transform(BrotliEncoder(quality: 5, sizeHint: await file.length()))
    .pipe(File('data.txt.br').openWrite());
```

The output comes as blocks of input are compressed. To send what was added so
far right away, as messages over a connection, use a chunked conversion and call
`flush`:

```dart
final sink = brotli.encoder.startChunkedConversion(socket);

sink
  ..add(utf8.encode('first message'))
  ..flush(); // Decodable by the other side now.
```

The output is the same, byte for byte, as the one of the reference C encoder
(`libbrotlienc` 1.2.0, as built by GCC or Clang for 64-bit platforms, as in
most Linux distributions and Homebrew) with the same parameters. Higher levels
compress better, but more slowly: see [Performance](#performance).

Encoding and decoding run synchronously. In a Flutter app, compress or
decompress large data in another isolate, with `Isolate.run` or `compute`, to
keep the UI responsive:

```dart
final compressed = await Isolate.run(() => const BrotliEncoder(quality: 9).convert(data));
```

### Metadata

Brotli streams can carry metadata blocks, which decoders skip: they don't change
the decompressed data. `addMetadata` writes one after the data added so far, and
the `onMetadata` callback of a decoder receives each one, with its position in
the decompressed data, once the data before it has been decoded:

```dart
final sink = brotli.encoder.startChunkedConversion(socket);

sink
  ..add(utf8.encode('first message'))
  ..addMetadata(utf8.encode('end of message 1')); // Also flushes.

// On the other side, `position` is the number of decompressed bytes before the
// metadata:
final decoder = BrotliDecoder(
  onMetadata: (metadata, position) => print('${utf8.decode(metadata)} after $position bytes'),
);
```

The callback is called as soon as the metadata is decoded, which can be before a
listener of a transformed stream receives the data before it, if the stream is
paused: rely on the position rather than on the order of the events. Metadata
blocks hold up to 16 MiB each, stored without compression.

### Compound dictionaries

Data that resembles a known dictionary compresses much better with it: a new
version of a file, with the previous one as the dictionary, or short messages,
with typical ones. Copies reach into the dictionary beyond the window, as if it
came before the data. Pass the same dictionary to compress and to decompress:

```dart
final codec = BrotliCodec(quality: 9, compoundDictionary: dictionary);
final compressed = codec.encode(data);
final bytes = codec.decode(compressed);

// Or with a converter, for streams too:
final encoder = BrotliEncoder(quality: 9, compoundDictionary: dictionary);
final decoder = BrotliDecoder(compoundDictionary: dictionary);
```

Choose a level from 5: as in the reference encoder, copies come from the
dictionary from level 5, levels 0 and 1 (the default is 1) don't use it, and at
levels 2 to 4 it only shifts the distances of the built-in dictionary of Brotli.
The output is the same as the one of `brotli -D dictionary` with the same
parameters, except that `convert` stores empty input and data that doesn't
compress as `BrotliEncoderCompress` does. From level 5, each conversion first
indexes the dictionary, in time proportional to its size.

[Compression Dictionary Transport](https://www.rfc-editor.org/rfc/rfc9842)
compresses HTTP responses this way, with a previous response as the dictionary.
Its `dcb` content encoding puts a header before the Brotli stream: 4 bytes,
`FF 44 43 42`, then the SHA-256 hash of the dictionary, which the server also
needs to match the `Available-Dictionary` header of requests. With
[`package:crypto`](https://pub.dev/packages/crypto):

```dart
import 'package:crypto/crypto.dart';

final header = [0xFF, 0x44, 0x43, 0x42, ...sha256.convert(dictionary).bytes];
final body = [...header, ...encoder.convert(response)];

// The other way round, once the body is known to start with the header:
final bytes = decoder.convert(body.sublist(header.length));
```

### Large windows

Streams compressed with the "Large Window Brotli" extension
(`brotli --large_window`) can reference data up to 1 GiB back, instead of the
16 MiB allowed by RFC 7932. They are rejected by default; to accept them, enable
`largeWindow`:

```dart
const codec = BrotliCodec(largeWindow: true);
final bytes = codec.decode(compressed);
```

Note that decoding such a stream may allocate a buffer as large as its window.

### Untrusted input

Brotli compresses so well that a few bytes can decompress to gigabytes. When
decoding data from untrusted sources, such as HTTP responses, limit the size of
the decompressed data with `maxDecodedLength`:

```dart
const codec = BrotliCodec(maxDecodedLength: 10 * 1024 * 1024); // 10 MiB.

try {
  final bytes = codec.decode(compressed);
} on BrotliLimitException catch (e) {
  print('Too large: more than ${e.limit} bytes');
}
```

Since every part of a stream declares its length before its data, the part
that would go past the limit is rejected before it is decompressed, whether the
stream is decoded at once or as a stream. A `BrotliLimitException` is a
`BrotliException`, so code that rejects invalid data rejects it too.

### Error handling

Invalid or corrupted input throws a `BrotliException`, which is a
`FormatException`:

```dart
try {
  brotli.decode(data);
} on BrotliException catch (e) {
  print('Invalid Brotli data: ${e.message}');
}
```

Truncated streams are rejected, while bytes after the end of a complete stream
are ignored, as browsers and the reference C decoder do.

## Performance

Throughput for `bible.txt` (4.2 MiB of English text), compiled ahead of time
(`dart compile exe`) with Dart 3.14 on an Intel Core i5-6500T, next to
[brotli_fast](https://pub.dev/packages/brotli_fast) 1.0.0, another pure Dart
implementation. The size is that of the output, as a share of the input.

|                              |  `brotli` |  Size | `brotli_fast` |  Size |
| ---------------------------- | --------: | ----: | ------------: | ----: |
| Decoding (quality 11 stream) | 160 MiB/s |       |      42 MiB/s |       |
| Encoding, quality 0          |  81 MiB/s | 37.9% |      32 MiB/s | 37.2% |
| Encoding, quality 1          |  61 MiB/s | 34.9% |      31 MiB/s | 33.0% |
| Encoding, quality 2          |  29 MiB/s | 33.0% |      23 MiB/s | 33.0% |
| Encoding, quality 3          |  25 MiB/s | 32.6% |      22 MiB/s | 33.0% |
| Encoding, quality 4          |  17 MiB/s | 29.6% |      23 MiB/s | 33.0% |
| Encoding, quality 5          | 8.9 MiB/s | 28.3% |      22 MiB/s | 33.0% |
| Encoding, quality 6          | 6.8 MiB/s | 27.6% |     5.9 MiB/s | 28.6% |
| Encoding, quality 7          | 5.3 MiB/s | 27.1% |     4.5 MiB/s | 27.8% |
| Encoding, quality 8          | 3.6 MiB/s | 26.7% |       3 MiB/s | 27.3% |
| Encoding, quality 9          | 2.8 MiB/s | 26.4% |     2.2 MiB/s | 26.9% |
| Encoding, quality 10         | 0.4 MiB/s | 24.6% |     0.6 MiB/s | 26.9% |
| Encoding, quality 11         | 0.2 MiB/s | 24.0% |     0.4 MiB/s | 26.9% |

The quality levels of this package are those of the reference encoder, whose
output it reproduces, so each one costs what it costs there: from quality 4 on,
more of the time goes into a smaller output. `brotli_fast` gives its qualities
2 to 5 the same output, of the size of quality 2 here. Numbers change with the
machine and the data.

## Development

```sh
dart pub get
dart format .
dart analyze --fatal-infos
dart test                                # Dart VM
dart test -p chrome                      # Web (dart2js)
dart test -p chrome -c dart2wasm         # Web (WebAssembly)
```

The benchmarks are meant to be compiled ahead of time:

```sh
dart compile exe benchmark/decode_benchmark.dart -o build/bench.exe && build/bench.exe
dart compile exe benchmark/encode_benchmark.dart -o build/encode.exe && build/encode.exe 0 1 5 9
```

## License

[MIT](LICENSE). The decoder is a port of the Java decoder of
[google/brotli](https://github.com/google/brotli), and the encoder a port of its C
encoder, both also MIT-licensed.
