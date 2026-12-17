import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:brotli/brotli.dart';
import 'package:brotli/src/decoder/decode.dart';
import 'package:test/test.dart';

import 'support/assets.dart';
import 'support/encoder_fixtures.dart';

void main() {
  late Map<String, Uint8List> assets;
  late Uint8List unicode;

  setUpAll(() async {
    assets = await loadAssets([
      'unicode.txt',
      for (final quality in metadataQualities) 'encoded/unicode.metadata.q$quality.w16.br',
    ]);
    unicode = assets['unicode.txt']!;
  });

  // The metadata blocks of the fixtures, with the length of the data before
  // each one.
  List<(int, List<int>)> expectedMetadata() => [
    for (final (i, (offset, length)) in metadataBlocks.indexed)
      if (length > 0) (offset, metadataContent(i, length)),
    (unicode.length, metadataContent(metadataBlocks.length, finalMetadataLength)),
  ];

  group('BrotliEncoderSink.addMetadata', () {
    test('gives the output of the reference encoder', () {
      final random = Random(5);

      for (final quality in metadataQualities) {
        // However the input is split.
        for (final maxChunk in [1 << 20, 1000, 7]) {
          final output = BytesBuilder();
          final sink = BrotliEncoder(quality: quality, windowBits: 16).startChunkedConversion(_OutputSink(output));
          var start = 0;

          void addUntil(int end) {
            while (start < end) {
              final chunkEnd = min(end, start + 1 + random.nextInt(maxChunk));

              sink.addSlice(unicode, start, chunkEnd, false);
              start = chunkEnd;
            }
          }

          for (final (i, (offset, length)) in metadataBlocks.indexed) {
            addUntil(offset);
            sink.addMetadata(metadataContent(i, length));
          }

          addUntil(unicode.length);
          sink
            ..addMetadata(metadataContent(metadataBlocks.length, finalMetadataLength))
            ..close();

          expect(
            output.takeBytes(),
            assets['encoded/unicode.metadata.q$quality.w16.br'],
            reason: 'quality $quality, chunks of up to $maxChunk bytes',
          );
        }
      }
    });

    test('accepts metadata of up to 16 MiB', () {
      expect(BrotliEncoderSink.maxMetadataLength, 1 << 24);

      // MSKIPLEN takes 3 bytes from 64 KiB.
      for (final length in [65536, 65537, 200000]) {
        final metadata = Uint8List.fromList(metadataContent(1, length));
        final received = <Uint8List>[];
        final output = BytesBuilder();

        const BrotliEncoder(quality: 5).startChunkedConversion(_OutputSink(output))
          ..add(unicode)
          ..addMetadata(metadata)
          ..close();

        expect(BrotliDecoder(onMetadata: (m, _) => received.add(m)).convert(output.takeBytes()), unicode);
        expect(received, [metadata], reason: 'length $length');
      }
    });

    test('rejects metadata longer than 16 MiB', () {
      final sink = brotli.encoder.startChunkedConversion(_OutputSink(BytesBuilder()));

      expect(
        () => sink.addMetadata(Uint8List(BrotliEncoderSink.maxMetadataLength + 1)),
        throwsA(isRangeError.having((e) => e.invalidValue, 'invalidValue', BrotliEncoderSink.maxMetadataLength + 1)),
      );

      // The stream can go on.
      sink
        ..add(unicode)
        ..close();
    });

    test('is rejected after close', () {
      final sink = brotli.encoder.startChunkedConversion(_OutputSink(BytesBuilder()))..close();

      expect(() => sink.addMetadata([1, 2, 3]), throwsStateError);
    });

    test('is rejected from the output sink', () {
      late BrotliEncoderSink sink;
      Object? error;

      sink = brotli.encoder.startChunkedConversion(
        _CallbackSink((_) {
          try {
            sink.addMetadata([1]);
          } on Object catch (e) {
            error ??= e;
          }
        }),
      );
      sink.addMetadata([1, 2, 3]);

      expect(error, isStateError);
    });

    test("doesn't change the decoded data", () {
      for (final quality in [0, 1, 2, 4, 5, 9, 10, 11]) {
        final output = BytesBuilder();

        BrotliEncoder(quality: quality).startChunkedConversion(_OutputSink(output))
          ..addMetadata([0])
          ..addSlice(unicode, 0, 10000, false)
          ..addMetadata(List.filled(500, 7))
          ..addMetadata(const [])
          ..addSlice(unicode, 10000, unicode.length, false)
          ..addMetadata([9, 9])
          ..close();

        expect(brotli.decode(output.takeBytes()), unicode, reason: 'quality $quality');
      }
    });
  });

  group('BrotliDecoder.onMetadata', () {
    test('receives each metadata block once, after the data before it', () {
      for (final quality in metadataQualities) {
        final input = assets['encoded/unicode.metadata.q$quality.w16.br']!;
        final random = Random(quality);

        // Decoded at once, and in chunks, down to one byte, for which the
        // decoder goes back to checkpoints.
        for (final maxChunk in [input.length, 4096, 100, 1]) {
          final output = BytesBuilder();
          final received = <(int, List<int>)>[];
          final sink = BrotliDecoder(
            onMetadata: (metadata, position) {
              // The data before it was added to the output sink.
              expect(output.length, position);
              received.add((position, metadata));
            },
          ).startChunkedConversion(_OutputSink(output));
          var start = 0;

          while (start < input.length) {
            final end = min(input.length, start + 1 + random.nextInt(maxChunk));

            sink.addSlice(input, start, end, false);
            start = end;
          }

          sink.close();

          final reason = 'quality $quality, chunks of up to $maxChunk bytes';

          expect(output.takeBytes(), unicode, reason: reason);
          // Records compare lists by identity: compare their fields.
          expect(
            [for (final (position, _) in received) position],
            [for (final (position, _) in expectedMetadata()) position],
            reason: reason,
          );
          expect(
            [for (final (_, metadata) in received) metadata],
            [for (final (_, metadata) in expectedMetadata()) metadata],
            reason: reason,
          );
        }

        final received = <(int, List<int>)>[];

        // convert gives the positions in its output too.
        expect(BrotliDecoder(onMetadata: (m, position) => received.add((position, m))).convert(input), unicode);
        expect(
          [for (final (position, _) in received) position],
          [for (final (position, _) in expectedMetadata()) position],
          reason: 'quality $quality',
        );
        expect(
          [for (final (_, metadata) in received) metadata],
          [for (final (_, metadata) in expectedMetadata()) metadata],
          reason: 'quality $quality',
        );
      }
    });

    test('only receives blocks of the stream, wherever it is truncated', () {
      final isTruncated = isA<BrotliException>().having((e) => e.message, 'message', 'Truncated input');

      for (final quality in [0, 5, 11]) {
        final input = assets['encoded/unicode.metadata.q$quality.w16.br']!;
        final expected = expectedMetadata();

        // A decoder that goes on with what its buffer holds after the end of
        // the input finds metadata blocks there, or other content for those
        // of the stream.
        for (var end = 0; end < input.length; end += end < 64 ? 1 : 23) {
          final truncated = Uint8List.sublistView(input, 0, end);

          for (final atOnce in [true, false]) {
            final received = <(int, List<int>)>[];
            final decoder = BrotliDecoder(onMetadata: (metadata, position) => received.add((position, metadata)));
            final reason = 'quality $quality, $end bytes, ${atOnce ? 'at once' : 'in chunks'}';

            expect(
              () {
                if (atOnce) {
                  decoder.convert(truncated);
                } else {
                  final sink = decoder.startChunkedConversion(_CallbackSink((_) {}));

                  for (var start = 0; start < end; start += 100) {
                    sink.addSlice(truncated, start, min(start + 100, end), false);
                  }

                  sink.close();
                }
              },
              throwsA(isTruncated),
              reason: reason,
            );

            expect(received.length, lessThanOrEqualTo(expected.length), reason: reason);
            expect(
              [for (final (position, _) in received) position],
              [for (final (position, _) in expected.take(received.length)) position],
              reason: reason,
            );
            expect(
              [for (final (_, metadata) in received) metadata],
              [for (final (_, metadata) in expected.take(received.length)) metadata],
              reason: reason,
            );
          }
        }
      }
    });

    test('is called as soon as the metadata block is received', () {
      for (final quality in [0, 1, 2, 4, 5, 9, 11]) {
        final decoded = BytesBuilder();
        final received = <Uint8List>[];
        final decoder = BrotliDecoder(
          onMetadata: (m, _) => received.add(m),
        ).startChunkedConversion(_OutputSink(decoded));
        final sink = BrotliEncoder(quality: quality).startChunkedConversion(_CallbackSink(decoder.add));

        for (var i = 0; i < 5; i++) {
          final end = (i + 1) * 4000;

          sink
            ..addSlice(unicode, i * 4000, end, false)
            ..addMetadata([i]);

          // Like a flush, it made the data before it decodable.
          expect(decoded.length, end, reason: 'quality $quality, message $i');
          expect(received, hasLength(i + 1), reason: 'quality $quality, message $i');
          expect(received.last, [i]);
        }

        sink.close();
        decoder.close();

        expect(decoded.takeBytes(), unicode.sublist(0, 20000));
      }
    });

    test('is not called for the padding of flushes', () {
      final output = BytesBuilder();
      final sink = const BrotliEncoder(quality: 5).startChunkedConversion(_OutputSink(output));

      for (var i = 0; i < 10; i++) {
        sink
          ..addSlice(unicode, i * 1000, i * 1000 + 999, false)
          ..flush();
      }

      sink.close();

      final received = <Uint8List>[];

      BrotliDecoder(onMetadata: (m, _) => received.add(m)).convert(output.takeBytes());

      expect(received, isEmpty);
    });

    test('is not needed to decode streams with metadata', () {
      for (final quality in metadataQualities) {
        expect(brotli.decode(assets['encoded/unicode.metadata.q$quality.w16.br']!), unicode);
      }
    });

    test('fails decoding when it throws', () {
      final input = assets['encoded/unicode.metadata.q5.w16.br']!;
      final decoder = BrotliDecoder(onMetadata: (_, _) => throw StateError('no metadata'));

      expect(() => decoder.convert(input), throwsStateError);

      final sink = decoder.startChunkedConversion(_OutputSink(BytesBuilder()));

      expect(() => sink.add(input), throwsStateError);
    });

    test('fails a transformed stream when it throws, which still ends', () async {
      final input = assets['encoded/unicode.metadata.q5.w16.br']!;
      final events = <Object>[];
      final done = Completer<void>();

      Stream<List<int>>.fromIterable([input.sublist(0, 100), input.sublist(100)])
          .transform(BrotliDecoder(onMetadata: (_, _) => throw const FormatException('Bad metadata')))
          .listen((_) {}, onError: events.add, onDone: done.complete);
      await done.future;

      expect(events, [isFormatException]);
    });

    test('gives positions that hold for a paused listener', () async {
      final input = assets['encoded/unicode.metadata.q5.w16.br']!;
      final positions = <int>[];
      final received = BytesBuilder();

      // The stream is paused while the loop awaits, so the data comes later
      // than the metadata after it.
      await for (final chunk in Stream<List<int>>.value(
        input,
      ).transform(BrotliDecoder(onMetadata: (_, position) => positions.add(position)))) {
        await Future<void>.delayed(Duration.zero);
        received.add(chunk);
      }

      expect(received.takeBytes(), unicode);
      expect(positions, [for (final (position, _) in expectedMetadata()) position]);
    });

    test('keeps a buffer as large as the metadata received, not as declared', () {
      final output = BytesBuilder();

      brotli.encoder.startChunkedConversion(_OutputSink(output))
        ..addMetadata(Uint8List(BrotliEncoderSink.maxMetadataLength))
        ..close();

      final encoded = output.takeBytes();
      final decoder = StreamDecoder((_) {}, onMetadata: (_, _) {});

      // Only the header and 3000 bytes of the 16 MiB.
      decoder.add(encoded, 0, 3000);

      expect(decoder.retainedMetadata, lessThanOrEqualTo(8192));

      // The rest is received, and fills the buffer exactly.
      final received = <Uint8List>[];
      final whole = StreamDecoder((_) {}, onMetadata: (m, _) => received.add(m))
        ..add(encoded, 0, 3000)
        ..add(encoded, 3000)
        ..close();

      expect(whole.isDone, isTrue);
      expect(received.single, hasLength(BrotliEncoderSink.maxMetadataLength));
    });

    test('cannot add input to the decoder', () {
      late ByteConversionSink sink;
      Object? error;

      sink = BrotliDecoder(
        onMetadata: (_, _) {
          try {
            sink.add([0]);
          } on Object catch (e) {
            error ??= e;
          }
        },
      ).startChunkedConversion(_OutputSink(BytesBuilder()));

      sink
        ..add(assets['encoded/unicode.metadata.q2.w16.br']!)
        ..close();

      expect(error, isStateError);
    });
  });
}

final class _OutputSink implements Sink<List<int>> {
  _OutputSink(this._output);

  final BytesBuilder _output;

  @override
  void add(List<int> data) => _output.add(data);

  @override
  void close() {}
}

final class _CallbackSink implements Sink<List<int>> {
  _CallbackSink(this._onData);

  final void Function(List<int> data) _onData;

  @override
  void add(List<int> data) => _onData(data);

  @override
  void close() {}
}
