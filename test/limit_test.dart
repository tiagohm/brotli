import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:brotli/brotli.dart';
import 'package:brotli/src/decoder/decode.dart';
import 'package:test/test.dart';

import 'support/assets.dart';

void main() {
  late Map<String, Uint8List> assets;

  setUpAll(() async {
    assets = await loadAssets(['alice.br', 'alice.txt', 'empty.br', 'encoded/alice.q4.w10.br']);
  });

  // 16 MiB of zeros, in less than 100 bytes.
  final bomb = const BrotliEncoder(quality: 2).convert(Uint8List(1 << 24));

  group('maxDecodedLength', () {
    test('accepts data up to the limit', () {
      final input = assets['alice.br']!;
      final expected = assets['alice.txt']!;

      expect(BrotliDecoder(maxDecodedLength: expected.length).convert(input), expected);
      expect(BrotliCodec(maxDecodedLength: expected.length).decode(input), expected);
      expect(_decodeInChunks(BrotliDecoder(maxDecodedLength: expected.length), input, 1), expected);
      expect(const BrotliDecoder(maxDecodedLength: 0).convert(assets['empty.br']!), isEmpty);
    });

    test('rejects data over the limit', () {
      final input = assets['alice.br']!;
      final limit = assets['alice.txt']!.length - 1;

      for (final decode in <Uint8List Function()>[
        () => BrotliDecoder(maxDecodedLength: limit).convert(input),
        () => BrotliCodec(maxDecodedLength: limit).decode(input),
        () => _decodeInChunks(BrotliDecoder(maxDecodedLength: limit), input, 1),
        () => _decodeInChunks(BrotliDecoder(maxDecodedLength: limit), input, 1000),
      ]) {
        expect(
          decode,
          throwsA(
            isA<BrotliLimitException>()
                .having((e) => e.limit, 'limit', limit)
                .having((e) => e.message, 'message', 'Decompressed data exceeds the limit of $limit bytes'),
          ),
        );
      }
    });

    test('is a BrotliException and a FormatException', () {
      const exception = BrotliLimitException(10);

      expect(exception, isA<BrotliException>());
      expect(exception, isFormatException);
      expect(exception.toString(), 'BrotliLimitException: Decompressed data exceeds the limit of 10 bytes');
    });

    test('rejects a decompression bomb before decoding it', () {
      expect(bomb.length, lessThan(100));

      final output = BytesBuilder();
      final sink = const BrotliDecoder(maxDecodedLength: 1000).startChunkedConversion(_OutputSink(output));

      // Its first meta-block declares megabytes.
      expect(() => sink.add(bomb), throwsA(isA<BrotliLimitException>()));
      expect(output.length, 0);
    });

    test('emits at most the limit before the error', () {
      // Meta-blocks of megabytes: some are decoded, then one is rejected.
      final input = const BrotliEncoder(quality: 2).convert(Uint8List(2 << 24));
      final output = BytesBuilder();
      final sink = const BrotliDecoder(maxDecodedLength: 20 << 20).startChunkedConversion(_OutputSink(output));

      expect(() {
        for (var i = 0; i < input.length; i++) {
          sink.addSlice(input, i, i + 1, false);
        }
      }, throwsA(isA<BrotliLimitException>()));
      expect(output.length, lessThanOrEqualTo(20 << 20));
    });

    test('reports the error to a transformed stream, then ends it', () async {
      final events = <Object>[];
      final done = Completer<void>();

      Stream<List<int>>.value(bomb)
          .transform(const BrotliDecoder(maxDecodedLength: 1 << 20))
          .listen((chunk) => events.add(chunk.length), onError: events.add, onDone: done.complete);
      await done.future;

      expect(events, [isA<BrotliLimitException>()]);
    });

    test('does not take a truncated stream for one over the limit', () {
      final input = assets['encoded/alice.q4.w10.br']!;
      final decoder = BrotliDecoder(maxDecodedLength: assets['alice.txt']!.length);

      // Cut where the bytes left in the buffer of the bit reader, after the
      // input, read as the header of a meta-block that went over the limit.
      for (final end in [29564, 29807, 30087, 59742]) {
        final truncated = Uint8List.sublistView(input, 0, end);

        for (final decode in [() => decoder.convert(truncated), () => _decodeInChunks(decoder, truncated, 1000)]) {
          expect(
            decode,
            throwsA(allOf(isA<BrotliException>(), isNot(isA<BrotliLimitException>()))),
            reason: '$end bytes',
          );
        }
      }
    });

    test('does not count metadata', () {
      final output = BytesBuilder();
      final received = <Uint8List>[];

      brotli.encoder.startChunkedConversion(_OutputSink(output))
        ..addMetadata(Uint8List(5000))
        ..add(utf8.encode('hello'))
        ..close();

      expect(
        BrotliDecoder(maxDecodedLength: 5, onMetadata: (m, _) => received.add(m)).convert(output.takeBytes()),
        utf8.encode('hello'),
      );
      expect(received.single, hasLength(5000));
    });

    test('must not be negative', () {
      expect(() => StreamDecoder((_) {}, maxOutputLength: -1), throwsRangeError);
      expect(() => const BrotliDecoder(maxDecodedLength: -1).convert([6]), throwsRangeError);
      expect(
        () => const BrotliDecoder(maxDecodedLength: -1).startChunkedConversion(_OutputSink(BytesBuilder())),
        throwsRangeError,
      );
    });

    test('is passed by the codec to its decoder', () {
      expect(const BrotliCodec(maxDecodedLength: 42).decoder.maxDecodedLength, 42);
      expect(brotli.decoder.maxDecodedLength, isNull);
    });
  });
}

Uint8List _decodeInChunks(BrotliDecoder decoder, Uint8List input, int chunkSize) {
  final output = BytesBuilder();
  final sink = decoder.startChunkedConversion(_OutputSink(output));

  for (var i = 0; i < input.length; i += chunkSize) {
    sink.addSlice(input, i, i + chunkSize < input.length ? i + chunkSize : input.length, false);
  }

  sink.close();

  return output.takeBytes();
}

final class _OutputSink implements Sink<List<int>> {
  _OutputSink(this._output);

  final BytesBuilder _output;

  @override
  void add(List<int> data) => _output.add(data);

  @override
  void close() {}
}
