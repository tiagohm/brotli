// Ports of `DictionaryTest` and `TransformTest`, from the test suite of the
// reference Java decoder:
// https://github.com/google/brotli/tree/master/java/org/brotli/dec

import 'dart:typed_data';

import 'package:brotli/src/decoder/dictionary.dart';
import 'package:brotli/src/decoder/transforms.dart';
import 'package:test/test.dart';

void main() {
  group('static dictionary', () {
    test('has the expected content', () {
      expect(dictionaryData, hasLength(122784));
      expect(_crc64(dictionaryData), BigInt.parse('37084801881332636'));
    });
  });

  group('transforms', () {
    test('trim all', () {
      final output = Int8List(0);
      final input = Int8List.fromList([119, 111, 114, 100]); // "word"

      final length = transformDictionaryWord(
        output,
        0,
        input,
        0,
        input.length,
        rfcTransforms,
        39,
      );

      expect(length, 0);
    });

    test('capitalize', () {
      final output = Int8List(6);
      final input = Int8List.fromList([113, -61, -90, -32, -92, -86]); // "qæप"

      transformDictionaryWord(
        output,
        0,
        input,
        0,
        input.length,
        rfcTransforms,
        44,
      );

      expect(output, [81, -61, -122, -32, -92, -81]); // "QÆय"
    });

    test('all transforms', () {
      // Allows applying every transform (cutting the head or the tail,
      // capitalizing, upper casing) with mutually different results.
      final word = Int8List.fromList('o123456789abcdef'.codeUnits);
      final output = Int8List(2259);
      var offset = 0;

      for (var i = 0; i < rfcTransforms.numTransforms; i++) {
        offset += transformDictionaryWord(
          output,
          offset,
          word,
          0,
          word.length,
          rfcTransforms,
          i,
        );
        output[offset++] = -1;
      }

      expect(offset, output.length);
      expect(_crc64(output), BigInt.parse('8929191060211225186'));
    });
  });
}

/// CRC-64 (ECMA-182, reflected), as computed by the Java tests.
///
/// It's computed on two 32-bit halves so that it also works when compiled to
/// JavaScript.
BigInt _crc64(List<int> data) {
  // The polynomial 0xC96C5795D7870F42.
  const polyHigh = 0xC96C5795;
  const polyLow = 0xD7870F42;
  var crcHigh = 0xFFFFFFFF;
  var crcLow = 0xFFFFFFFF;

  for (final byte in data) {
    var cHigh = 0;
    var cLow = (crcLow ^ byte) & 0xFF;

    for (var k = 0; k < 8; k++) {
      final carry = cLow & 1;

      cLow = ((cLow >>> 1) | ((cHigh & 1) << 31)) & 0xFFFFFFFF;
      cHigh >>>= 1;

      if (carry != 0) {
        cHigh ^= polyHigh;
        cLow ^= polyLow;
      }
    }

    final shiftedLow = ((crcLow >>> 8) | ((crcHigh & 0xFF) << 24)) & 0xFFFFFFFF;
    crcHigh = cHigh ^ (crcHigh >>> 8);
    crcLow = (cLow ^ shiftedLow) & 0xFFFFFFFF;
  }

  crcHigh = (~crcHigh) & 0xFFFFFFFF;
  crcLow = (~crcLow) & 0xFFFFFFFF;

  return (BigInt.from(crcHigh) << 32) | BigInt.from(crcLow);
}
