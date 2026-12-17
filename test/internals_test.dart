// Ports of `DictionaryTest` and `TransformTest`, from the test suite of the
// reference Java decoder:
// https://github.com/google/brotli/tree/master/java/org/brotli/dec
//
// And the logarithms of the encoder.

import 'dart:math';
import 'dart:typed_data';

import 'package:brotli/src/decoder/dictionary.dart';
import 'package:brotli/src/decoder/transforms.dart';
import 'package:brotli/src/encoder/fast_log.dart';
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

      final length = transformDictionaryWord(output, 0, input, 0, input.length, rfcTransforms, 39);

      expect(length, 0);
    });

    test('capitalize', () {
      final output = Int8List(6);
      final input = Int8List.fromList([113, -61, -90, -32, -92, -86]); // "qæप"

      transformDictionaryWord(output, 0, input, 0, input.length, rfcTransforms, 44);

      expect(output, [81, -61, -122, -32, -92, -81]); // "QÆय"
    });

    test('all transforms', () {
      // Allows applying every transform (cutting the head or the tail,
      // capitalizing, upper casing) with mutually different results.
      final word = Int8List.fromList('o123456789abcdef'.codeUnits);
      final output = Int8List(2259);
      var offset = 0;

      for (var i = 0; i < rfcTransforms.numTransforms; i++) {
        offset += transformDictionaryWord(output, offset, word, 0, word.length, rfcTransforms, i);
        output[offset++] = -1;
      }

      expect(offset, output.length);
      expect(_crc64(output), BigInt.parse('8929191060211225186'));
    });
  });

  // The logarithms of the encoder decide how it splits blocks at qualities 10
  // and 11: 1 ulp away from those of the reference encoder is enough for
  // another output.
  group('fastLog2', () {
    test('takes the logarithms below 256 from the table of the reference encoder', () {
      expect(fastLog2(0), 0);
      expect(fastLog2(1), 0);
      expect(fastLog2(8), 3);
      // Single precision there.
      expect(fastLog2(3), 1.5849624872207642);
      expect(fastLog2(255), 7.994353294372559);
    });

    test('gives the double nearest to the logarithm from 256', () {
      var seed = 1;
      final values = [
        // Among them 314, 380 and 382, which a logarithm computed from `log`
        // missed by 1 ulp, as 6 integers in a thousand.
        for (var v = 256; v < (_isWeb ? 400 : 3000); v++) v,
        for (var bits = 9; bits < 31; bits++) ...[(1 << bits) - 1, 1 << bits, (1 << bits) + 1],
        0x7FFFFFFF,
        // Of every size. The products stay below 2^53, for JavaScript.
        for (var i = 0; i < (_isWeb ? 100 : 3000); i++) 256 + (seed = seed * 16807 % 0x7FFFFFFF) % (1 << (9 + i % 22)),
      ];

      for (final v in values) {
        expect(fastLog2(v), _nearestLog2(v), reason: '$v');
      }
    });
  });
}

/// Whether the tests are compiled to JavaScript or WebAssembly, where
/// [BigInt] is slow.
const _isWeb = bool.fromEnvironment('dart.library.js_interop');

/// The double nearest to log2([v]), for [v] from 256, computed with integers.
///
/// One bit at a time: with [v] scaled to [1, 2), squaring it doubles its
/// logarithm, whose integer part is the next bit.
double _nearestLog2(int v) {
  // Bits after the binary point of the logarithm, and of the scaled value:
  // each squaring doubles its error.
  const bits = 90;
  const workingBits = 256;
  final two = BigInt.two << workingBits;
  final exponent = v.bitLength - 1;
  var x = BigInt.from(v) << (workingBits - exponent);
  var logarithm = BigInt.from(exponent);

  for (var i = 0; i < bits; i++) {
    x = (x * x) >> workingBits;
    logarithm <<= 1;

    if (x >= two) {
      x >>= 1;
      logarithm |= BigInt.one;
    }
  }

  // To 53 bits, up if the next one is set: the logarithm is never halfway
  // between two doubles, as it's irrational unless v is a power of two.
  final shift = logarithm.bitLength - 53;
  final mantissa = (logarithm >> shift) + ((logarithm >> (shift - 1)) & BigInt.one);

  return mantissa.toDouble() / pow(2.0, bits - shift);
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
