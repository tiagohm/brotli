import 'dart:convert';
import 'dart:io';

import 'package:brotli/brotli.dart';

/// Decompresses the Brotli file given as argument and writes it to stdout.
///
/// Without arguments, decodes a small built-in sample.
///
///     dart run example/main.dart test/assets/alice.br
Future<void> main(List<String> args) async {
  if (args.isEmpty) {
    _decodeSample();
    return;
  }

  try {
    // Decode a file as a stream, without loading it into memory first.
    await File(args.first).openRead().transform(brotli.decoder).pipe(stdout);
  } on BrotliException catch (e) {
    stderr.writeln('Invalid Brotli file: ${e.message}');
    exitCode = 1;
  }
}

void _decodeSample() {
  // "Hello, Brotli! ¡Olá!" stored in a single uncompressed meta-block.
  const compressed = [
    0x50, 0x01, 0x10, 0x48, 0x65, 0x6c, 0x6c, 0x6f, 0x2c, 0x20, 0x42, //
    0x72, 0x6f, 0x74, 0x6c, 0x69, 0x21, 0x20, 0xc2, 0xa1, 0x4f, 0x6c, //
    0xc3, 0xa1, 0x21, 0x03, //
  ];

  // Decode into bytes...
  final bytes = brotli.decode(compressed);
  stdout.writeln('${bytes.length} bytes: $bytes');

  // ...or straight into a string.
  final text = brotli.decodeToString(compressed); // UTF-8 by default.
  stdout.writeln(text);

  // And compress it again.
  final encoded = brotli.encode(utf8.encode(text * 10));
  stdout.writeln('${text.length * 10} characters compressed to ${encoded.length} bytes');
}
