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
      expect(brotli.decodeToString(_hello, encoding: latin1), latin1.decode(utf8.encode(_helloText)));
    });

    test('decodeToString throws for bytes invalid in the encoding', () {
      // "¡Olá!" isn't ASCII.
      expect(() => brotli.decodeToString(_hello, encoding: ascii), throwsFormatException);
    });

    test('decodeStream uses UTF-8 by default', () async {
      final output = await brotli.decodeStream(Stream.fromIterable([_hello.sublist(0, 10), _hello.sublist(10)]));

      expect(output, _helloText);
    });

    test('can be fused with other codecs', () {
      expect(utf8.fuse(brotli).decode(_hello), _helloText);
    });

    test('encodes', () {
      final encoded = brotli.encode(utf8.encode(_helloText));

      expect(encoded, isA<Uint8List>());
      expect(brotli.decodeToString(encoded), _helloText);
      expect(brotliEncode(utf8.encode(_helloText)), encoded);
    });

    test('passes its encoding parameters to the encoder', () {
      const codec = BrotliCodec(quality: 0, windowBits: 16);

      expect(codec.encoder.quality, 0);
      expect(codec.encoder.windowBits, 16);
      expect(brotli.encoder.quality, BrotliEncoder.defaultQuality);
      expect(brotli.encoder.windowBits, BrotliEncoder.defaultWindowBits);
    });

    test('round-trips through utf8.fuse', () {
      final codec = utf8.fuse(brotli);

      expect(codec.decode(codec.encode(_helloText)), _helloText);
    });
  });

  group('BrotliDecoder', () {
    test('converts', () {
      expect(utf8.decode(const BrotliDecoder().convert(_hello)), _helloText);
    });

    test('transforms a stream', () async {
      final output = await Stream.fromIterable([_hello]).transform(brotli.decoder).transform(utf8.decoder).join();

      expect(output, _helloText);
    });

    test('chunked conversion sink rejects data after close', () {
      final sink = brotli.decoder.startChunkedConversion(ChunkedConversionSink.withCallback((_) {}));

      sink
        ..add(_hello)
        ..close()
        ..close(); // Closing twice is harmless.

      expect(() => sink.add(_hello), throwsStateError);
    });
  });

  // Like the reference C decoder and browsers, and unlike the Java one, which
  // only rejected a few of them (see https://github.com/tiagohm/brotli/issues/3).
  group('bytes after the end of the stream', () {
    test('are ignored', () {
      for (final count in [1, 3, 100, 4096, 10000]) {
        expect(
          utf8.decode(brotli.decode([..._hello, ...List.filled(count, 42)])),
          _helloText,
          reason: '$count trailing bytes',
        );
      }
    });

    test('are ignored when transforming a stream', () async {
      final output = await brotli.decodeStream(
        Stream.fromIterable([
          _hello,
          const [1, 2, 3],
        ]),
      );

      expect(output, _helloText);
    });

    // `SimplePrefixPlusExtraData` of the synthetic test suite, disabled there
    // because the Java decoder rejects it.
    test('are ignored after padding', () {
      const input = [
        0x1b, 0x03, 0x00, 0x00, 0xa0, 0xc3, 0xc4, 0xc6, 0xc8, //
        0x02, 0x00, 0x70, 0xb0, 0x65, 0x12, 0x03, 0x24, 0x00, //
        0x00, 0xee, 0xb4, 0x51, 0xa0, 0x1d, 0x55, 0xaa, //
      ];

      expect(brotli.decodeToString(input), 'abcd');
    });

    test('do not hide truncated streams', () {
      expect(() => brotli.decode(_hello.sublist(0, _hello.length - 1)), throwsA(isA<BrotliException>()));
    });
  });

  group('invalid meta-block lengths', () {
    // `ZeroCostLiterals` of the synthetic test suite: one command inserting
    // 16 MiB of 0-bit literals...
    const zeroCostLiterals = [
      0x9b, 0xff, 0xff, 0xff, 0x00, 0x20, 0x54, 0x00, 0x00, 0x38, 0xd8, 0x32, //
      0x89, 0x01, 0x12, 0x00, 0x00, 0x77, 0xda, 0xcc, 0xe1, 0x7b, 0xfa, 0x0f, //
    ];
    // ...in a meta-block declaring 1 MiB only.
    final tooLongInsert = [...zeroCostLiterals]
      ..[1] = 0x00
      ..[2] = 0x00
      ..[3] = 0x10;

    test('are rejected', () {
      expect(brotli.decode(zeroCostLiterals), hasLength(16777216));
      expect(() => brotli.decode(tooLongInsert), throwsA(isA<BrotliException>()));
    });

    test('are rejected before emitting any output', () async {
      var emitted = 0;

      await expectLater(
        Stream.value(tooLongInsert).transform(brotli.decoder).forEach((chunk) => emitted += chunk.length),
        throwsA(isA<BrotliException>()),
      );

      expect(emitted, 0);
    });
  });

  group('BrotliException', () {
    test('is thrown for invalid input', () {
      expect(() => brotli.decode(const []), throwsA(isA<BrotliException>()));
      expect(() => brotli.decode(_hello.sublist(0, _hello.length - 2)), throwsA(isA<BrotliException>()));
    });

    test('is a FormatException', () {
      expect(() => brotli.decode(const []), throwsFormatException);
    });

    test('has a readable toString', () {
      expect(const BrotliException('Corrupted padding bits').toString(), 'BrotliException: Corrupted padding bits');
    });

    test('is reported by decoded streams', () {
      expect(Stream.fromIterable([const <int>[]]).transform(brotli.decoder).toList(), throwsA(isA<BrotliException>()));
    });
  });
}
