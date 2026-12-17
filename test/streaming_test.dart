import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:brotli/brotli.dart';
import 'package:brotli/src/decoder/decode.dart';
import 'package:test/test.dart';

import 'support/assets.dart';

// Streams that are decoded with their input split in many ways.
const _files = [
  '16k_minus_one',
  '16k_plus_one',
  'allbytevalues_16k',
  'alice',
  'bible',
  'buffer_sized_chunks',
  'E.coli',
  'monkey',
  'random',
  'ukkonooa',
  'unicode',
  'world192',
  'x',
  'xyzzy',
];

// Streams of the reference encoder with a part of alice.txt as compound
// dictionary (see dictionaryFixtures in support/encoder_fixtures.dart), by
// quality and window: they copy from it with the last distance.
const _dictionaryStreams = [(10, 22), (11, 16)];

// Streams compressed with `BROTLI_OPERATION_FLUSH` after each of 12 messages,
// with the size of the compressed stream after each flush. The messages are
// the first bytes of `alice.txt`, cut in pieces of these lengths.
const _messageLengths = [1, 7, 50, 300, 2000, 9000, 1, 7, 50, 300, 2000, 9000];
const _flushOffsets = {
  0: [4, 14, 67, 258, 1349, 5809, 5813, 5823, 5876, 6070, 7065, 11403],
  1: [4, 14, 67, 258, 1347, 5731, 5735, 5745, 5798, 5988, 6969, 11185],
  5: [4, 14, 57, 223, 1136, 4796, 4800, 4810, 4859, 5019, 5817, 9335],
  11: [4, 14, 57, 195, 995, 4280, 4284, 4294, 4339, 4487, 5177, 8386],
};

void main() {
  late Map<String, Uint8List> assets;

  setUpAll(() async {
    assets = await loadAssets([
      for (final name in _files) ...['$name.br', '$name.txt'],
      for (final quality in _flushOffsets.keys) 'flushed_q$quality.br',
      'alice.large_window.q5.br',
      'alice.window10.q5.br',
      for (final (quality, windowBits) in _dictionaryStreams) 'encoded/alice.dict_alice.q$quality.w$windowBits.br',
      for (var quality = 0; quality <= 11; quality++) 'mussum_ipsum.$quality.br',
      'mussum_ipsum.txt',
    ]);
  });

  group('input split in chunks', () {
    for (final name in _files) {
      test(name, () {
        final input = assets['$name.br']!;
        final expected = assets['$name.txt']!;
        final random = Random(name.length);

        for (final sizes in [
          if (input.length < 100000) [1],
          [7],
          [4095],
          [4096],
          [4097],
          [65536],
          [for (var i = 0; i < 100; i++) 1 + random.nextInt(1000)],
        ]) {
          expect(_decodeInChunks(input, sizes), expected, reason: 'chunk sizes: ${sizes.take(5)}');
        }
      });
    }

    test('every compression quality, one byte at a time', () {
      for (var quality = 0; quality <= 11; quality++) {
        expect(
          _decodeInChunks(assets['mussum_ipsum.$quality.br']!, [1]),
          assets['mussum_ipsum.txt'],
          reason: 'quality $quality',
        );
      }
    });

    test('small window', () {
      expect(_decodeInChunks(assets['alice.window10.q5.br']!, [1, 2, 3]), assets['alice.txt']);
    });

    test('large window', () {
      expect(
        _decodeInChunks(assets['alice.large_window.q5.br']!, [5, 300], decoder: const BrotliDecoder(largeWindow: true)),
        assets['alice.txt'],
      );
    });

    test('compound dictionary', () {
      const input = [
        0xa1, 0xa8, 0x00, 0xc0, 0x2f, 0x01, 0x10, //
        0xc4, 0x44, 0x09, 0x00, //
      ];
      final decoder = BrotliDecoder(compoundDictionary: ascii.encode('Kot lomom kolol slona!'));

      expect(ascii.decode(_decodeInChunks(Uint8List.fromList(input), [1], decoder: decoder)), 'Kot lomom kolol slona!');
    });

    test('compound dictionary of the reference encoder', () {
      final alice = assets['alice.txt']!;
      final decoder = BrotliDecoder(compoundDictionary: Uint8List.sublistView(alice, 30000, 100000));

      for (final (quality, windowBits) in _dictionaryStreams) {
        expect(
          _decodeInChunks(assets['encoded/alice.dict_alice.q$quality.w$windowBits.br']!, [1, 7, 300], decoder: decoder),
          alice,
          reason: 'quality $quality, window $windowBits',
        );
      }
    });

    test('empty chunks', () {
      expect(_decodeInChunks(assets['monkey.br']!, [0, 1, 0, 0, 5]), assets['monkey.txt']);
    });
  });

  group('output', () {
    test('is emitted before the input ends', () {
      final input = assets['alice.br']!;
      final expected = assets['alice.txt']!;
      final output = BytesBuilder();
      final decoder = _OutputSink(output);
      final chunked = brotli.decoder.startChunkedConversion(decoder);

      chunked.addSlice(input, 0, input.length ~/ 2, false);

      final halfway = output.toBytes();

      // About half of the output, and only bytes of the output.
      expect(halfway.length, greaterThan(expected.length ~/ 4));
      expect(halfway, expected.sublist(0, halfway.length));

      chunked.addSlice(input, input.length ~/ 2, input.length, true);

      expect(output.takeBytes(), expected);
      expect(decoder.isClosed, isTrue);
    });

    for (final MapEntry(key: quality, value: offsets) in _flushOffsets.entries) {
      test('includes everything before a flush (quality $quality)', () {
        final input = assets['flushed_q$quality.br']!;
        final text = assets['alice.txt']!;

        for (final byteByByte in [false, true]) {
          final output = BytesBuilder();
          final sink = brotli.decoder.startChunkedConversion(_OutputSink(output));
          var position = 0;
          var expectedLength = 0;

          for (var i = 0; i < offsets.length; i++) {
            if (byteByByte) {
              for (; position < offsets[i]; position++) {
                sink.addSlice(input, position, position + 1, false);
              }
            } else {
              sink.addSlice(input, position, offsets[i], false);
              position = offsets[i];
            }

            expectedLength += _messageLengths[i];

            expect(
              output.toBytes(),
              text.sublist(0, expectedLength),
              reason: 'after flush $i, byte by byte: $byteByByte',
            );
          }

          sink.addSlice(input, position, input.length, true);

          expect(output.length, expectedLength);
        }
      });
    }

    test('is emitted in chunks of at most 16 KiB that can be kept', () {
      final chunks = <List<int>>[];
      final input = assets['bible.br']!;
      final sink = brotli.decoder.startChunkedConversion(ChunkedConversionSink<List<int>>.withCallback(chunks.addAll));

      for (var i = 0; i < input.length; i += 1000) {
        sink.addSlice(input, i, min(i + 1000, input.length), false);
      }

      sink.close();

      expect(chunks.every((chunk) => chunk.length <= 16384), isTrue);
      expect(chunks.expand((chunk) => chunk), assets['bible.txt']);
    });
  });

  group('input', () {
    test('is not kept once decoded', () {
      final input = assets['bible.br']!;
      var maxRetained = 0;
      var outputLength = 0;
      final decoder = StreamDecoder((chunk) => outputLength += chunk.length);

      for (var i = 0; i < input.length; i += 1024) {
        decoder.add(input, i, min(i + 1024, input.length));
        maxRetained = max(maxRetained, decoder.retainedInput);
      }

      decoder.close();

      expect(outputLength, assets['bible.txt']!.length);
      expect(maxRetained, lessThanOrEqualTo(8192));
    });

    test('after the end of the stream is ignored', () {
      final input = assets['monkey.br']!;
      final output = BytesBuilder();
      final sink = brotli.decoder.startChunkedConversion(_OutputSink(output));

      sink
        ..add(input)
        ..add([1, 2, 3])
        ..add(List.filled(10000, 0xFF))
        ..close();

      expect(output.takeBytes(), assets['monkey.txt']);
    });

    test('that ends too early is rejected when closed', () {
      final input = assets['alice.br']!;

      for (final end in [0, 1, 2, 100, input.length ~/ 2, input.length - 1]) {
        final sink = brotli.decoder.startChunkedConversion(ChunkedConversionSink<List<int>>.withCallback((_) {}));

        sink.addSlice(input, 0, end, false);

        expect(sink.close, throwsA(isA<BrotliException>()), reason: '$end');
      }
    });

    test('that ends too early is reported as truncated, after output that is all right', () {
      final input = assets['alice.window10.q5.br']!;
      final expected = assets['alice.txt']!;
      final isTruncated = isA<BrotliException>().having((e) => e.message, 'message', 'Truncated input');

      // Wherever it ends: the bit reader holds bytes after the end of the
      // input, which must never be decoded as if they were part of it. Cut at
      // 45840 bytes, they gave 159 more bytes of output, then another error.
      for (final end in [for (var end = 1; end < input.length; end += 997) end, 45840]) {
        for (final chunkSize in [end, 1000]) {
          final output = BytesBuilder();
          final sink = brotli.decoder.startChunkedConversion(_OutputSink(output));
          final reason = '$end bytes, in chunks of $chunkSize';

          for (var start = 0; start < end; start += chunkSize) {
            sink.addSlice(input, start, min(start + chunkSize, end), false);
          }

          expect(sink.close, throwsA(isTruncated), reason: reason);

          final emitted = output.takeBytes();

          expect(emitted.length, lessThanOrEqualTo(expected.length), reason: reason);
          expect(emitted, Uint8List.sublistView(expected, 0, emitted.length), reason: reason);
        }

        // Decoded at once, it's the same error.
        expect(() => brotli.decode(Uint8List.sublistView(input, 0, end)), throwsA(isTruncated), reason: '$end bytes');
      }
    });

    test('that ends too early is reported by decoded streams', () {
      final input = assets['alice.br']!;
      final stream = Stream<List<int>>.fromIterable([input.sublist(0, 1000), input.sublist(1000, 2000)]);

      expect(stream.transform(brotli.decoder).drain<void>(), throwsA(isA<BrotliException>()));
    });

    test('that ends too early ends decoded streams after the error', () async {
      final input = assets['alice.br']!;
      final errors = <Object>[];
      final done = Completer<void>();

      Stream<List<int>>.fromIterable([
        input.sublist(0, 1000),
      ]).transform(brotli.decoder).listen((_) {}, onError: errors.add, onDone: done.complete);

      await done.future;

      expect(errors, [isA<BrotliException>()]);
    });

    test('that is invalid is rejected while decoding', () {
      final input = Uint8List.fromList(assets['alice.br']!);
      // The window size code of a large window, which is not enabled.
      input[0] = 0x11;

      final sink = brotli.decoder.startChunkedConversion(ChunkedConversionSink<List<int>>.withCallback((_) {}));

      expect(
        () => sink.addSlice(input, 0, 10, false),
        throwsA(isA<BrotliException>().having((e) => e.message, 'message', contains('large window'))),
      );
    });

    test('is ignored after an error', () {
      final input = Uint8List.fromList(assets['alice.br']!);
      input[0] = 0x11;

      final errors = <Object>[];
      final sink = brotli.decoder.startChunkedConversion(ChunkedConversionSink<List<int>>.withCallback((_) {}));

      try {
        sink.addSlice(input, 0, 10, false);
      } on BrotliException catch (error) {
        errors.add(error);
      }

      sink
        ..addSlice(input, 10, input.length, false)
        ..close();

      expect(errors, hasLength(1));
    });

    test('added from the output sink is rejected', () {
      final input = assets['alice.br']!;
      final output = BytesBuilder();
      Object? error;
      late ByteConversionSink loop;
      loop = brotli.decoder.startChunkedConversion(
        _CallbackSink((chunk) {
          output.add(chunk);

          try {
            loop.add([0]);
          } on StateError catch (e) {
            error = e;
          }
        }),
      );
      loop.addSlice(input, 0, input.length, true);

      expect(error, isA<StateError>());
      // Decoding was not disturbed.
      expect(output.takeBytes(), assets['alice.txt']);
    });

    test('added after close is rejected by StreamDecoder', () {
      final input = assets['monkey.br']!;
      final decoder = StreamDecoder((_) {})
        ..add(input)
        ..close();

      expect(() => decoder.add([0]), throwsStateError);

      // Closing again does nothing.
      decoder.close();
    });

    test('that ends too early fails StreamDecoder for good', () {
      final input = assets['alice.br']!;
      final decoder = StreamDecoder((_) {})..add(input, 0, 1000);

      expect(decoder.close, throwsA(isA<BrotliException>()));
      expect(decoder.isDone, isFalse);
      expect(() => decoder.add(input, 1000), throwsStateError);
    });

    test('gives the same result as decoding it at once', () {
      // Valid and corrupted streams: split in chunks, they must decode to the
      // same output, or fail as well.
      final random = Random(42);
      final sources = [
        for (final name in ['alice', 'monkey', 'random', 'ukkonooa', 'x']) assets['$name.br']!,
        assets['flushed_q5.br']!,
        assets['mussum_ipsum.1.br']!,
      ];
      var failures = 0;

      for (var i = 0; i < 300; i++) {
        final source = sources[random.nextInt(sources.length)];
        final input = Uint8List.fromList(source);

        switch (random.nextInt(3)) {
          case 0:
            input[random.nextInt(input.length)] ^= 1 << random.nextInt(8);
          case 1:
            input[random.nextInt(input.length)] = random.nextInt(256);
          default:
            break;
        }

        final end = random.nextBool() ? input.length : random.nextInt(input.length);
        final data = Uint8List.sublistView(input, 0, end);
        final maxChunk = [1, 5, 100, 5000][random.nextInt(4)];

        Uint8List? expected;

        try {
          expected = brotli.decode(data);
        } on BrotliException {
          failures++;
        }

        final sizes = [for (var k = 0; k < 50; k++) 1 + random.nextInt(maxChunk)];

        if (expected == null) {
          expect(() => _decodeInChunks(data, sizes), throwsA(isA<BrotliException>()));
        } else {
          expect(_decodeInChunks(data, sizes), expected);
        }
      }

      // Both cases are covered.
      expect(failures, inInclusiveRange(30, 270));
    });
  });
}

/// Decodes [input] with a chunked conversion sink of [decoder], adding it in
/// chunks whose sizes are [sizes], repeated.
Uint8List _decodeInChunks(Uint8List input, List<int> sizes, {BrotliDecoder decoder = const BrotliDecoder()}) {
  final output = BytesBuilder();
  final sink = decoder.startChunkedConversion(_OutputSink(output));
  var position = 0;

  for (var i = 0; position < input.length; i++) {
    final end = min(position + sizes[i % sizes.length], input.length);

    sink.addSlice(input, position, end, false);
    position = end;
  }

  sink.close();

  return output.takeBytes();
}

final class _OutputSink implements Sink<List<int>> {
  _OutputSink(this._output);

  final BytesBuilder _output;
  bool isClosed = false;

  @override
  void add(List<int> data) {
    expect(isClosed, isFalse);
    _output.add(data);
  }

  @override
  void close() {
    isClosed = true;
  }
}

final class _CallbackSink implements Sink<List<int>> {
  _CallbackSink(this._onData);

  final void Function(List<int> data) _onData;

  @override
  void add(List<int> data) => _onData(data);

  @override
  void close() {}
}
