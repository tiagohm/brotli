/// A pure Dart [Brotli](https://www.rfc-editor.org/rfc/rfc7932) decoder.
///
/// Use the top-level `brotli` codec to decompress data:
///
/// ```dart
/// import 'package:brotli/brotli.dart';
///
/// final bytes = brotli.decode(compressed);
/// final text = brotli.decodeToString(compressed); // UTF-8 by default.
/// ```
///
/// Or transform a stream with `BrotliDecoder`:
///
/// ```dart
/// final decompressed = File('data.br').openRead().transform(brotli.decoder);
/// ```
library;

export 'src/brotli_codec.dart';
export 'src/exception.dart';
