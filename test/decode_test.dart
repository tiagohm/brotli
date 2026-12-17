import 'dart:convert';

import 'package:brotli/brotli.dart';
import 'package:test/test.dart';

// Small hand-crafted streams, mostly taken from the test suite of the
// reference implementation: https://github.com/google/brotli
void main() {
  group('decodes', () {
    test('base dictionary words', () {
      const input = [
        0x1b, 0x03, 0x00, 0x00, 0x00, 0x00, 0x80, 0xe3, //
        0xb4, 0x0d, 0x00, 0x00, 0x07, 0x5b, 0x26, 0x31, //
        0x40, 0x02, 0x00, 0xe0, 0x4e, 0x1b, 0x41, 0x02, //
      ];

      expect(brotli.decodeToString(input), 'time');
    });

    test('a metadata block', () {
      expect(brotli.decode(const [1, 11, 0, 42, 3]), isEmpty);
    });

    test('an empty stream', () {
      expect(brotli.decode(const [6]), isEmpty);
      expect(brotli.decode(const [0x81, 1]), isEmpty);
    });

    test('block count message', () {
      const input = [
        0x1b, 0x0b, 0x00, 0x11, 0x01, 0x8c, 0xc1, 0xc5, //
        0x0d, 0x08, 0x00, 0x22, 0x65, 0xe1, 0xfc, 0xfd, //
        0x22, 0x2c, 0xc4, 0x00, 0x00, 0x38, 0xd8, 0x32, //
        0x89, 0x01, 0x12, 0x00, 0x00, 0x77, 0xda, 0x04, //
        0x10, 0x42, 0x00, 0x00, 0x00, //
      ];

      expect(brotli.decodeToString(input), 'aabbaaaaabab');
    });

    test('with an intact distance ring buffer', () {
      const input = [
        0x1b, 0x0a, 0x00, 0x00, 0x00, 0x00, 0x80, 0xe3, //
        0xb4, 0x0d, 0x00, 0x00, 0x07, 0x5b, 0x26, 0x31, //
        0x40, 0x02, 0x00, 0xe0, 0x4e, 0x1b, 0xa1, 0x80, //
        0x20, 0x00, //
      ];

      expect(brotli.decodeToString(input), 'himselfself');
    });

    test('compressed, uncompressed and short blocks with a small window', () {
      const input = [
        0x21, 0xf4, 0x0f, 0x00, 0x00, 0x00, 0x00, 0x1c, //
        0xa7, 0x6d, 0x00, 0x00, 0x38, 0xd8, 0x32, 0x89, //
        0x01, 0x12, 0x00, 0x00, 0x77, 0xda, 0x34, 0x7b, //
        0xdb, 0x50, 0x80, 0x02, 0x80, 0x62, 0x62, 0x62, //
        0x62, 0x62, 0x62, 0x31, 0x00, 0x00, 0x00, 0x00, //
        0x00, 0x38, 0x4e, 0xdb, 0x00, 0x00, 0x70, 0xb0, //
        0x65, 0x12, 0x03, 0x24, 0x00, 0x00, 0xee, 0xb4, //
        0x11, 0x24, 0x00, //
      ];

      expect(brotli.decodeToString(input), '${'a' * 1022}${'b' * 10}');
    });
  });

  group('compound dictionary', () {
    const input = [
      0xa1, 0xa8, 0x00, 0xc0, 0x2f, 0x01, 0x10, //
      0xc4, 0x44, 0x09, 0x00, //
    ];
    final dictionary = ascii.encode('Kot lomom kolol slona!');

    test('is not used by default', () {
      expect(brotli.decodeToString(input), 'alternate" type="appli');
    });

    test('is used by BrotliCodec', () {
      final codec = BrotliCodec(compoundDictionary: dictionary);

      expect(codec.decodeToString(input), 'Kot lomom kolol slona!');
    });

    test('is used by BrotliDecoder', () {
      final decoder = BrotliDecoder(compoundDictionary: dictionary);

      expect(ascii.decode(decoder.convert(input)), 'Kot lomom kolol slona!');
    });

    test('is used when decoding a stream', () async {
      final codec = BrotliCodec(compoundDictionary: dictionary);
      final output = await codec.decodeStream(
        Stream.fromIterable([input.sublist(0, 4), input.sublist(4)]),
        encoding: ascii,
      );

      expect(output, 'Kot lomom kolol slona!');
    });

    // The stream copies the last 22 bytes of the dictionary, so a longer
    // dictionary makes the copy start past its first byte.
    test('can be larger than 256 bytes', () {
      // Bigger dictionaries are split in more than 256 blocks to be looked up.
      final codec = BrotliCodec(compoundDictionary: ascii.encode('${'-' * 5000}Kot lomom kolol slona!'));

      expect(codec.decodeToString(input), 'Kot lomom kolol slona!');
    });

    test('can be any List<int>', () {
      final codec = BrotliCodec(compoundDictionary: 'Kot lomom kolol slona!'.codeUnits);

      expect(codec.decodeToString(input), 'Kot lomom kolol slona!');
    });

    test('is copied from the right offset', () {
      final codec = BrotliCodec(compoundDictionary: ascii.encode('A longer prefix. Kot lomom kolol slona!'));

      expect(codec.decodeToString(input), 'Kot lomom kolol slona!');
    });

    // The reference Java decoder rejects copies that don't reach the end of
    // the dictionary, and accepts those that run past it.
    group('bounds', () {
      final dictionary = ascii.encode('0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz');

      test('allow copies ending before the end of the dictionary', () {
        // `input` with a longer distance: copies 22 bytes from offset 24.
        final data = [...input]..[4] = 0x00;
        final codec = BrotliCodec(compoundDictionary: dictionary);

        expect(codec.decodeToString(data), 'OPQRSTUVWXYZabcdefghij');
      });

      test('reject copies running past the end of the dictionary', () {
        // `input` with a shorter distance, so the copy overflows the
        // one-byte dictionary.
        final data = [...input]..[7] = 0x18;
        final codec = BrotliCodec(compoundDictionary: dictionary.sublist(0, 1));

        expect(() => codec.decode(data), throwsA(isA<BrotliException>()));
      });
    });

    // From the reference encoder, at quality 11: a copy from the dictionary
    // with the last distance (distance code 0), which leaves the last
    // distances as they are, then copies whose distance codes refer to them.
    // The reference Java decoder updates them after the first copy too, so
    // it decodes other distances.
    test('copies with the last distance leave the last distances as they are', () {
      const input = [
        0xa1, 0xa8, 0x00, 0xc0, 0x2f, 0xd5, 0xe2, 0x92, //
        0x17, 0x08, 0xc2, 0x48, 0x3d, 0xb0, 0xc3, 0x2a, //
      ];
      final codec = BrotliCodec(
        compoundDictionary: ascii.encode('0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz'),
      );

      expect(codec.decodeToString(input), '-JKLMNO.-RSTUVWXYZTUVW');
    });
  });

  // A large window header is 0x11 (whose bit 7 is reserved), followed by the
  // window size on 6 bits, which must be within 10..30.
  group('large window header', () {
    const codec = BrotliCodec(largeWindow: true);
    final invalidWindowBits = throwsA(
      isA<BrotliException>().having((e) => e.message, 'message', "Invalid 'windowBits' code"),
    );

    test('rejects the reserved bit', () {
      expect(() => codec.decode(const [0x91, 0x10, 0x00]), invalidWindowBits);
    });

    test('rejects windows that are too small', () {
      expect(() => codec.decode(const [0x11, 0x09, 0x00]), invalidWindowBits);
    });

    test('rejects windows that are too large', () {
      expect(() => codec.decode(const [0x11, 0x1f, 0x00]), invalidWindowBits);
    });

    test('accepts the smallest and largest windows', () {
      // A window of 10 and 30 bits, then an empty last meta-block.
      expect(codec.decode(const [0x11, 0xca]), isEmpty);
      expect(codec.decode(const [0x11, 0xde]), isEmpty);
    });
  });

  group('distance codes relative to the last distances', () {
    // A hand-made stream of 10 "a", in one meta-block. Its bits, from the
    // first one:
    // - 0: a window of 16 bits;
    // - 1, 0, 00, then 9 in 16 bits: last meta-block, not empty, of 10 bytes;
    // - 000, 00, 0000, 00, 00: one block type of each kind, no postfix bits
    //   nor direct distance codes, one tree for literals and for distances;
    // - a code with one symbol for the literals ("a"), and one for the
    //   commands (152: insert 3 literals, copy 2 bytes, with a distance);
    // - a code with two symbols for the distances: 4 (the last distance
    //   minus 1) for bit 0, and 8 (the last distance minus 3) for bit 1;
    // - 0, 0: the distance codes of its two commands, which take no other
    //   bits. The last distance is 4 at first, so they copy from 3, then
    //   from 2 bytes before.
    const tenLetters = [0x22, 0x01, 0x00, 0x00, 0x44, 0x58, 0x60, 0x52, 0x04, 0x02];

    test('are decoded', () {
      expect(brotli.decodeToString(tenLetters), 'a' * 10);
    });

    test('are rejected when they give a distance of 0', () {
      // The second distance code becomes 8: the last distance, 3, minus 3.
      // The reference C decoder rejects it; the Java one copies from where
      // the copy goes, that is, what the ring buffer holds there.
      final input = [...tenLetters]..[9] = 0x22;

      expect(() => brotli.decode(input), throwsA(isA<BrotliException>()));

      // One byte at a time, too.
      final sink = brotli.decoder.startChunkedConversion(ByteConversionSink.withCallback((_) {}));

      expect(() {
        for (final byte in input) {
          sink.add([byte]);
        }

        sink.close();
      }, throwsA(isA<BrotliException>()));
    });
  });
}
