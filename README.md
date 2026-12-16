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
- **Encoding**: compresses at the fastest levels, 0 and 1, with the same output
  as the reference C encoder.
- **Compound dictionaries**: decodes data compressed with a custom dictionary.
- **Large windows**: optionally decodes streams created with
  `brotli --large_window`.
- **Well tested**: checked against the test vectors and the synthetic test
  suite of [google/brotli](https://github.com/google/brotli), on the VM and
  in browsers.

> [!NOTE]
> Only compression levels 0 and 1 are supported for now. Higher levels, which
> compress better but more slowly, are planned.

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

// Choose the level (0 or 1) and the window size (10 to 24 bits):
const encoder = BrotliEncoder(quality: 0, windowBits: 18);
final faster = encoder.convert(bytes);
```

`brotli.encoder` (or any `BrotliEncoder`) transforms a stream too:

```dart
await File('data.txt')
    .openRead()
    .transform(brotli.encoder)
    .pipe(File('data.txt.br').openWrite());
```

The input is compressed in blocks of `1 << windowBits` bytes, 4 MiB by default.
To send what was added so far right away, as messages over a connection, use a
chunked conversion and call `flush`:

```dart
final sink = brotli.encoder.startChunkedConversion(socket);

sink
  ..add(utf8.encode('first message'))
  ..flush(); // Decodable by the other side now.
```

The output is the same, byte for byte, as the one of the reference C encoder
(`libbrotlienc`) with the same parameters. In compression ratio, level 0 is close
to `gzip -1`, and level 1 is between `gzip -1` and `gzip -6`; both compress
tens of MiB per second on the Dart VM.

### Compound dictionaries

If the data was compressed with a custom dictionary, pass the same dictionary
to the codec:

```dart
final codec = BrotliCodec(compoundDictionary: dictionary);
final bytes = codec.decode(compressed);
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

## Development

```sh
dart pub get
dart format .
dart analyze
dart test                                # Dart VM
dart test -p chrome                      # Web (dart2js)
dart test -p chrome -c dart2wasm         # Web (WebAssembly)
dart run benchmark/decode_benchmark.dart # Decoding throughput
dart run benchmark/encode_benchmark.dart # Encoding throughput
```

## License

[MIT](LICENSE). The decoder is a port of the Java decoder of
[google/brotli](https://github.com/google/brotli), and the encoder a port of its C
encoder, both also MIT-licensed.
