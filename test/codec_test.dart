import 'dart:convert';
import 'dart:typed_data';

import 'package:brotli/brotli.dart';
import 'package:test/test.dart';

// A hand-made stream holding the UTF-8 bytes of "Hello, Brotli! ¡Olá!":
// - 0x50 0x01 0x10: 16-bit window, then a non-last, uncompressed meta-block
//   of 22 bytes;
// - the 22 raw bytes;
// - 0x03: last, empty meta-block.
const _hello = [
  0x50, 0x01, 0x10, 0x48, 0x65, 0x6c, 0x6c, 0x6f, //
  0x2c, 0x20, 0x42, 0x72, 0x6f, 0x74, 0x6c, 0x69, //
  0x21, 0x20, 0xc2, 0xa1, 0x4f, 0x6c, 0xc3, 0xa1, //
  0x21, 0x03, //
];
const _helloText = 'Hello, Brotli! ¡Olá!';

void main() {
  group('BrotliCodec', () {
    test('decode returns a Uint8List', () {
      expect(brotli.decode(_hello), isA<Uint8List>());
      expect(utf8.decode(brotli.decode(_hello)), _helloText);
    });

    test('brotliDecode is a shorthand for brotli.decode', () {
      expect(brotliDecode(_hello), brotli.decode(_hello));
    });

    test('decodeToString uses UTF-8 by default', () {
      expect(brotli.decodeToString(_hello), _helloText);
    });

    test('decodeToString uses the given encoding', () {
      expect(
        brotli.decodeToString(_hello, encoding: latin1),
        latin1.decode(utf8.encode(_helloText)),
      );
    });

    test('decodeToString throws for bytes invalid in the encoding', () {
      // "¡Olá!" isn't ASCII.
      expect(
        () => brotli.decodeToString(_hello, encoding: ascii),
        throwsFormatException,
      );
    });

    test('decodeStream uses UTF-8 by default', () async {
      final output = await brotli.decodeStream(
        Stream.fromIterable([_hello.sublist(0, 10), _hello.sublist(10)]),
      );

      expect(output, _helloText);
    });

    test('can be fused with other codecs', () {
      expect(utf8.fuse(brotli).decode(_hello), _helloText);
    });

    test('does not support encoding', () {
      expect(() => brotli.encoder, throwsUnsupportedError);
      expect(() => brotli.encode(const [1, 2, 3]), throwsUnsupportedError);
    });
  });

  group('BrotliDecoder', () {
    test('converts', () {
      expect(utf8.decode(const BrotliDecoder().convert(_hello)), _helloText);
    });

    test('transforms a stream', () async {
      final output = await Stream.fromIterable([
        _hello,
      ]).transform(brotli.decoder).transform(utf8.decoder).join();

      expect(output, _helloText);
    });

    test('chunked conversion sink rejects data after close', () {
      final sink = brotli.decoder.startChunkedConversion(
        ChunkedConversionSink.withCallback((_) {}),
      );

      sink
        ..add(_hello)
        ..close()
        ..close(); // Closing twice is harmless.

      expect(() => sink.add(_hello), throwsStateError);
    });
  });

  group('BrotliException', () {
    test('is thrown for invalid input', () {
      expect(() => brotli.decode(const []), throwsA(isA<BrotliException>()));
      expect(
        () => brotli.decode(_hello.sublist(0, _hello.length - 2)),
        throwsA(isA<BrotliException>()),
      );
    });

    test('is thrown for unused trailing bytes', () {
      expect(
        () => brotli.decode([..._hello, 0]),
        throwsA(
          isA<BrotliException>().having(
            (e) => e.message,
            'message',
            'Unused bytes after end',
          ),
        ),
      );
    });

    test('is a FormatException', () {
      expect(() => brotli.decode(const []), throwsFormatException);
    });

    test('has a readable toString', () {
      expect(
        const BrotliException('Corrupted padding bits').toString(),
        'BrotliException: Corrupted padding bits',
      );
    });

    test('is reported by decoded streams', () {
      expect(
        Stream.fromIterable([const <int>[]]).transform(brotli.decoder).toList(),
        throwsA(isA<BrotliException>()),
      );
    });
  });
}
