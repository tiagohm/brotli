/// A pure Dart [Brotli](https://www.rfc-editor.org/rfc/rfc7932) decoder and
/// encoder.
///
/// Use the top-level `brotli` codec to decompress and compress data:
///
/// ```dart
/// import 'package:brotli/brotli.dart';
///
/// final bytes = brotli.decode(compressed);
/// final text = brotli.decodeToString(compressed); // UTF-8 by default.
///
/// final compressed = brotli.encode(bytes);
/// ```
///
/// Or transform a stream with `BrotliDecoder` and `BrotliEncoder`:
///
/// ```dart
/// final decompressed = File('data.br').openRead().transform(brotli.decoder);
/// final compressed = File('data').openRead().transform(brotli.encoder);
/// ```
library;

export 'src/brotli_codec.dart';
export 'src/brotli_encoder.dart';
export 'src/exception.dart';
