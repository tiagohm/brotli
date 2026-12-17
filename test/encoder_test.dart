import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:brotli/brotli.dart';
import 'package:brotli/src/decoder/decode.dart';
import 'package:test/test.dart';

import 'support/assets.dart';
import 'support/encoder_fixtures.dart';

// The fixtures are outputs of the reference C encoder (libbrotlienc 1.2.0),
// listed in support/encoder_fixtures.dart.
const _fixtures = oneShotFixtures;

// Inputs of more than 1 MB, round-tripped in fewer configurations on the web,
// where they take seconds each.
const _largeTexts = {'bible', 'E.coli', 'world192'};

const _isWeb = bool.fromEnvironment('dart.library.js_interop');

// The supported qualities.
const _qualities = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11];

// Qualities 10 and 11 are slow: fewer windows, the C fixtures cover others.
final _textConfigs = [
  for (final quality in _qualities)
    for (final windowBits in quality < 10 ? [10, 16, 22, 24] : [10, 22]) (quality, windowBits),
];

// From quality 2, encoding takes seconds per MB: large inputs are round-tripped
// in fewer configurations, more so on the web.
const _largeTextConfigs = _isWeb
    ? [(0, 22), (1, 22), (5, 22)]
    : [(0, 10), (0, 22), (1, 16), (1, 24), (2, 22), (4, 18), (5, 22), (7, 16)];

// Inputs that are only round-tripped.
const _texts = [
  '16k_minus_one',
  'allbytevalues_16k',
  'allbytevalues_twice',
  'bible',
  'buffer_sized_chunks',
  'E.coli',
  'monkey',
  'x10y10',
  'xyzzy',
];

void main() {
  late Map<String, Uint8List> assets;

  setUpAll(() async {
    // A set: some assets are both inputs and dictionaries.
    assets = await loadAssets({
      for (final MapEntry(key: name, value: configs) in _fixtures.entries) ...[
        '$name.txt',
        for (final (q, w) in configs) 'encoded/$name.q$q.w$w.br',
      ],
      for (final name in _texts) '$name.txt',
      for (final q in zerosQualities) 'encoded/zeros.q$q.w22.br',
      for (final q in flushQualities) 'encoded/alice.flushed.q$q.w16.br',
      for (final MapEntry(key: name, value: configs) in fontFixtures.entries)
        for (final (q, w) in configs) 'encoded/$name.font.q$q.w$w.br',
      for (final MapEntry(key: name, value: fixture) in dictionaryFixtures.entries) ...[
        '${fixture.input}.txt',
        '${fixture.dictionary.$1}.txt',
        for (final (q, w) in fixture.configs) 'encoded/$name.q$q.w$w.br',
      ],
      for (final q in dictionaryFlushQualities) 'encoded/alice.dict_alice.flushed.q$q.w16.br',
    });
  });

  Uint8List dictionaryOf((String, int, int?) dictionary) {
    final (name, start, end) = dictionary;
    return Uint8List.sublistView(assets['$name.txt']!, start, end);
  }

  group('compoundDictionary', () {
    for (final MapEntry(key: name, value: fixture) in dictionaryFixtures.entries) {
      for (final (quality, windowBits) in fixture.configs) {
        test('gives the output of the reference encoder ($name, quality $quality, window $windowBits)', () {
          final input = assets['${fixture.input}.txt']!;
          final dictionary = dictionaryOf(fixture.dictionary);
          final mode = fixture.font ? BrotliEncoderMode.font : BrotliEncoderMode.generic;
          final encoder = BrotliEncoder(
            quality: quality,
            windowBits: windowBits,
            mode: mode,
            compoundDictionary: dictionary,
          );
          final encoded = encoder.convert(input);

          expect(encoded, assets['encoded/$name.q$quality.w$windowBits.br']);
          expect(BrotliDecoder(compoundDictionary: dictionary).convert(encoded), input);

          // So does a chunked conversion, which knows the size of the input.
          if (!_largeTexts.contains(fixture.input)) {
            final hinted = BrotliEncoder(
              quality: quality,
              windowBits: windowBits,
              mode: mode,
              sizeHint: input.length,
              compoundDictionary: dictionary,
            );

            expect(_encodeInChunks(hinted, input, [5000]), encoded);
          }
        }, skip: _isWeb && quality >= 10 && _largeTexts.contains(fixture.input) ? 'Too slow on the web' : false);
      }
    }

    test('gives the output of the reference encoder for a flushed stream', () {
      final alice = assets['alice.txt']!;
      final dictionary = dictionaryOf(dictionaryFixtures['alice.dict_alice']!.dictionary);

      for (final quality in dictionaryFlushQualities) {
        final output = BytesBuilder();
        final sink = BrotliEncoder(
          quality: quality,
          windowBits: 16,
          compoundDictionary: dictionary,
        ).startChunkedConversion(_OutputSink(output));
        var start = 0;

        for (final offset in flushOffsets) {
          sink
            ..addSlice(alice, start, offset, false)
            ..flush();
          start = offset;
        }

        sink.addSlice(alice, start, alice.length, true);

        final encoded = output.takeBytes();

        expect(encoded, assets['encoded/alice.dict_alice.flushed.q$quality.w16.br'], reason: 'quality $quality');
        expect(BrotliDecoder(compoundDictionary: dictionary).convert(encoded), alice, reason: 'quality $quality');
      }
    });

    test('is not used at qualities 0 and 1', () {
      final input = assets['alice.txt']!;
      final dictionary = Uint8List.sublistView(input, 30000, 100000);

      for (final quality in [0, 1]) {
        final encoded = BrotliEncoder(quality: quality, compoundDictionary: dictionary).convert(input);

        expect(encoded, BrotliEncoder(quality: quality).convert(input), reason: 'quality $quality');
        expect(brotli.decode(encoded), input, reason: 'quality $quality');
      }
    });

    test('compresses better data that resembles it', () {
      final input = assets['alice.txt']!;
      final dictionary = Uint8List.sublistView(input, 30000, 100000);

      for (final quality in [5, 9, 11]) {
        final encoded = BrotliEncoder(quality: quality, compoundDictionary: dictionary).convert(input);

        expect(
          encoded.length,
          lessThan(BrotliEncoder(quality: quality).convert(input).length * 0.6),
          reason: 'quality $quality',
        );

        // The data can't be decompressed without it.
        Uint8List? decoded;

        try {
          decoded = brotli.decode(encoded);
        } on BrotliException {
          decoded = null;
        }

        expect(decoded, isNot(input), reason: 'quality $quality');
      }
    });

    test('round-trips with dictionaries of any size', () {
      final random = Random(5);
      final words = [
        for (var i = 0; i < 40; i++)
          String.fromCharCodes([for (var j = 0; j < 2 + i % 7; j++) 97 + random.nextInt(26)]),
      ];

      Uint8List text(int length) {
        final buffer = StringBuffer();

        while (buffer.length < length) {
          buffer
            ..write(words[random.nextInt(words.length)])
            ..write(random.nextInt(9) == 0 ? '.\n' : ' ');
        }

        return Uint8List.fromList(buffer.toString().codeUnits.sublist(0, length));
      }

      for (final dictionaryLength in [1, 7, 8, 9, 100, 5000, 70000]) {
        final dictionary = text(dictionaryLength);

        for (final inputLength in [0, 1, 50, 3000, 20000]) {
          // The input, with parts of the dictionary in it.
          final input = Uint8List.fromList([
            ...text(inputLength ~/ 2),
            ...dictionary.sublist(
              dictionaryLength ~/ 3,
              min(dictionaryLength, dictionaryLength ~/ 3 + inputLength ~/ 4),
            ),
            ...text(inputLength ~/ 4),
          ]);

          for (final quality in _qualities) {
            for (final windowBits in [10, 18]) {
              final reason =
                  'dictionary of $dictionaryLength, input of ${input.length}, quality $quality, window $windowBits';
              final encoder = BrotliEncoder(quality: quality, windowBits: windowBits, compoundDictionary: dictionary);
              final encoded = encoder.convert(input);

              expect(BrotliDecoder(compoundDictionary: dictionary).convert(encoded), input, reason: reason);
              expect(
                BrotliDecoder(compoundDictionary: dictionary).convert(_encodeInChunks(encoder, input, [777])),
                input,
                reason: reason,
              );
            }
          }
        }
      }
    });

    test('empty is the same as none', () {
      final input = assets['alice.txt']!;

      for (final quality in [2, 5, 10]) {
        expect(
          BrotliEncoder(quality: quality, compoundDictionary: Uint8List(0)).convert(input),
          BrotliEncoder(quality: quality).convert(input),
          reason: 'quality $quality',
        );
      }
    });

    test('may be a List<int> that is not a Uint8List', () {
      final input = assets['unicode.txt']!;
      final dictionary = assets['alice.txt']!.sublist(0, 20000);

      for (final quality in [4, 5, 11]) {
        expect(
          BrotliEncoder(quality: quality, compoundDictionary: dictionary.toList()).convert(input),
          BrotliEncoder(quality: quality, compoundDictionary: dictionary).convert(input),
          reason: 'quality $quality',
        );
      }
    });

    test('is passed by the codec to its encoder', () {
      final input = assets['alice.txt']!;
      final dictionary = Uint8List.sublistView(input, 30000, 100000);
      final codec = BrotliCodec(quality: 6, compoundDictionary: dictionary);

      expect(codec.encoder.compoundDictionary, same(dictionary));
      expect(codec.encode(input), BrotliEncoder(quality: 6, compoundDictionary: dictionary).convert(input));
      expect(codec.decode(codec.encode(input)), input);
      expect(brotli.encoder.compoundDictionary, isEmpty);
    });
  });

  group('mode', () {
    for (final MapEntry(key: name, value: configs) in fontFixtures.entries) {
      for (final (quality, windowBits) in configs) {
        test('font gives the output of the reference encoder ($name, quality $quality, window $windowBits)', () {
          final encoder = BrotliEncoder(quality: quality, windowBits: windowBits, mode: BrotliEncoderMode.font);
          final input = assets['$name.txt']!;
          final encoded = encoder.convert(input);

          expect(encoded, assets['encoded/$name.font.q$quality.w$windowBits.br']);
          expect(brotli.decode(encoded), input);

          // So does a chunked conversion.
          expect(_encodeInChunks(encoder, input, [5000]), encoded);
        });
      }
    }

    test('font only changes the output from quality 4', () {
      final input = assets['unicode.txt']!;

      for (final quality in _qualities) {
        final generic = BrotliEncoder(quality: quality).convert(input);
        final font = BrotliEncoder(quality: quality, mode: BrotliEncoderMode.font).convert(input);

        if (quality < 4) {
          expect(font, generic, reason: 'quality $quality');
        } else {
          expect(font, isNot(generic), reason: 'quality $quality');
        }
      }
    });

    test('text gives the same output as generic', () {
      final input = assets['unicode.txt']!;

      for (final quality in _qualities) {
        expect(
          BrotliEncoder(quality: quality, mode: BrotliEncoderMode.text).convert(input),
          BrotliEncoder(quality: quality).convert(input),
          reason: 'quality $quality',
        );
      }
    });

    test('is passed by the codec to its encoder', () {
      expect(const BrotliCodec(mode: BrotliEncoderMode.font).encoder.mode, BrotliEncoderMode.font);
      expect(brotli.encoder.mode, BrotliEncoderMode.generic);
    });
  });

  group('sizeHint', () {
    test('with the length of the input, a chunked conversion gives the output of convert', () {
      // From 1 MiB, the size of the input changes the hashers and the
      // context modeling.
      final input = assets['world192.txt']!;

      for (final quality in _isWeb ? [4] : [4, 5, 6]) {
        final expected = BrotliEncoder(quality: quality).convert(input);
        final hinted = BrotliEncoder(quality: quality, sizeHint: input.length);

        expect(_encodeInChunks(hinted, input, [10000]), expected, reason: 'quality $quality');

        // Without the hint, the encoder guesses a small input.
        expect(
          _encodeInChunks(BrotliEncoder(quality: quality), input, [10000]),
          isNot(expected),
          reason: 'quality $quality',
        );
      }
    });

    test("doesn't have to be exact", () {
      final input = assets['alice.txt']!;

      // Hints of 2^30 or more act as 2^30, as in the reference encoder.
      for (final sizeHint in [0, 1, 1 << 20, 5000000000]) {
        for (final quality in [1, 4, 9]) {
          final encoded = _encodeInChunks(BrotliEncoder(quality: quality, sizeHint: sizeHint), input, [7000]);

          expect(brotli.decode(encoded), input, reason: 'quality $quality, size hint $sizeHint');
        }
      }
    });

    test('must not be negative', () {
      expect(() => const BrotliEncoder(sizeHint: -1).convert(const [1]), throwsRangeError);
      expect(
        () => const BrotliEncoder(sizeHint: -1).startChunkedConversion(_OutputSink(BytesBuilder())),
        throwsRangeError,
      );
    });
  });

  group('maxCompressedLength', () {
    test('is the one of the reference encoder', () {
      expect(BrotliEncoder.maxCompressedLength(0), 2);
      expect(BrotliEncoder.maxCompressedLength(1), 7);
      expect(BrotliEncoder.maxCompressedLength(16384), 16384 + 10);
      expect(BrotliEncoder.maxCompressedLength(1 << 24), (1 << 24) + 6 + 4096);
      expect(() => BrotliEncoder.maxCompressedLength(-1), throwsRangeError);
    });

    test('bounds the output of convert', () {
      final random = Random(11);

      for (final length in [0, 1, 100, 16384, 70000]) {
        // Random bytes don't compress.
        final input = Uint8List.fromList([for (var i = 0; i < length; i++) random.nextInt(256)]);

        for (final quality in _qualities) {
          expect(
            BrotliEncoder(quality: quality).convert(input).length,
            lessThanOrEqualTo(BrotliEncoder.maxCompressedLength(length)),
            reason: 'length $length, quality $quality',
          );
        }
      }
    });
  });

  group('output of the reference encoder', () {
    for (final MapEntry(key: name, value: configs) in _fixtures.entries) {
      for (final (quality, windowBits) in configs) {
        test(
          '$name, quality $quality, window $windowBits',
          () {
            final encoder = BrotliEncoder(quality: quality, windowBits: windowBits);

            expect(encoder.convert(assets['$name.txt']!), assets['encoded/$name.q$quality.w$windowBits.br']);
          },
          // Levels 10 and 11 take seconds per MB on the web, close to the timeout.
          skip: _isWeb && quality >= 10 && _largeTexts.contains(name) ? 'Too slow on the web' : false,
        );
      }
    }

    test('a run of zeros', () {
      for (final quality in zerosQualities) {
        expect(
          BrotliEncoder(quality: quality).convert(Uint8List(zerosLength)),
          assets['encoded/zeros.q$quality.w22.br'],
          reason: 'quality $quality',
        );
      }
    });

    test('empty input', () {
      for (final quality in _qualities) {
        expect(BrotliEncoder(quality: quality).convert(const []), [6]);

        // A stream: the encoder ends it without input, flushed or not.
        for (final windowBits in [10, 16, 22]) {
          for (final flush in [false, true]) {
            final output = BytesBuilder();
            final sink = BrotliEncoder(
              quality: quality,
              windowBits: windowBits,
            ).startChunkedConversion(_OutputSink(output));

            if (flush) {
              sink.flush();
            }

            sink.close();

            final encoded = output.takeBytes();
            final reason = 'quality $quality, window $windowBits, flush $flush';

            expect(encoded, isNotEmpty, reason: reason);
            expect(brotli.decode(encoded), isEmpty, reason: reason);
          }
        }
      }
    });

    test('flushed stream', () {
      // As `BrotliEncoderCompressStream`, flushed after each of `flushOffsets`,
      // then finished.
      final alice = assets['alice.txt']!;

      for (final quality in flushQualities) {
        final output = BytesBuilder();
        final sink = BrotliEncoder(quality: quality, windowBits: 16).startChunkedConversion(_OutputSink(output));

        var start = 0;

        for (final offset in flushOffsets) {
          sink
            ..addSlice(alice, start, offset, false)
            ..flush();
          start = offset;
        }

        sink.addSlice(alice, start, alice.length, true);

        expect(output.takeBytes(), assets['encoded/alice.flushed.q$quality.w16.br'], reason: 'quality $quality');
      }
    });
  });

  group('round trip', () {
    for (final name in [..._fixtures.keys, ..._texts]) {
      test(name, () {
        final input = assets['$name.txt']!;

        for (final (quality, windowBits) in _largeTexts.contains(name) ? _largeTextConfigs : _textConfigs) {
          final encoded = BrotliEncoder(quality: quality, windowBits: windowBits).convert(input);

          expect(brotli.decode(encoded), input, reason: 'quality $quality, window $windowBits');
        }
      });
    }

    test('random bytes of every length up to 300', () {
      final random = Random(7);

      for (var length = 0; length <= 300; length++) {
        final input = Uint8List.fromList([for (var i = 0; i < length; i++) random.nextInt(length % 7 + 1)]);

        for (final quality in _qualities) {
          expect(
            brotli.decode(BrotliEncoder(quality: quality).convert(input)),
            input,
            reason: 'length $length, quality $quality',
          );
        }
      }
    });

    test('a List<int> that is not a Uint8List', () {
      final input = List<int>.generate(5000, (i) => i * 7 % 13);

      expect(brotli.decode(brotli.encode(input)), input);
    });
  });

  group('chunked conversion', () {
    test('gives the same output however the input is split', () {
      final input = assets['alice.txt']!;
      final random = Random(3);

      for (final quality in [0, 1, 2, 4, 5, 9, 10]) {
        for (final windowBits in [10, 16]) {
          final encoder = BrotliEncoder(quality: quality, windowBits: windowBits);
          final expected = _encodeInChunks(encoder, input, [input.length]);

          for (final sizes in [
            [1],
            [1000],
            [1 << windowBits],
            [(1 << windowBits) + 1],
            [for (var i = 0; i < 20; i++) 1 + random.nextInt(5000)],
          ]) {
            expect(
              _encodeInChunks(encoder, input, sizes),
              expected,
              reason:
                  'quality $quality, window $windowBits, chunks '
                  '${sizes.take(3)}',
            );
          }

          if (quality >= 2) {
            // Below 1 MB, the guessed size of the input changes nothing.
            expect(expected, encoder.convert(input), reason: 'quality $quality, window $windowBits');
          }

          expect(brotli.decode(expected), input);
        }
      }
    });

    test('transforms a stream', () async {
      final input = assets['alice.txt']!;
      final chunks = [for (var i = 0; i < input.length; i += 10000) input.sublist(i, min(i + 10000, input.length))];
      final encoded = await Stream<List<int>>.fromIterable(
        chunks,
      ).transform(const BrotliEncoder()).expand<int>((chunk) => chunk).toList();

      expect(brotli.decode(encoded), input);
      expect(await Stream.value(encoded).transform(brotli.decoder).expand((c) => c).toList(), input);
    });

    test('flush makes everything added so far decodable', () {
      final input = assets['alice.txt']!;

      for (final quality in _qualities) {
        final decoded = BytesBuilder();
        final decoder = StreamDecoder(decoded.add);
        final sink = BrotliEncoder(quality: quality).startChunkedConversion(_CallbackSink(decoder.add));

        for (final end in [1, 100, 5000, 5001, 80000, input.length]) {
          sink
            ..addSlice(input, decoded.length, end, false)
            ..flush();

          expect(decoded.toBytes(), input.sublist(0, end), reason: 'quality $quality, after $end bytes');
        }

        sink.close();
        decoder.close();

        expect(decoder.isDone, isTrue);
      }
    });

    test('flushing an empty or already flushed stream is valid', () {
      final output = BytesBuilder();
      final sink = const BrotliEncoder().startChunkedConversion(_OutputSink(output));

      sink
        ..flush()
        ..flush()
        ..add(utf8.encode('hello'))
        ..flush()
        ..flush()
        ..close();

      expect(utf8.decode(brotli.decode(output.takeBytes())), 'hello');
    });

    test('accepts chunks that are not Uint8List', () {
      final input = assets['alice.txt']!;

      for (final quality in [0, 5]) {
        final encoder = BrotliEncoder(quality: quality, windowBits: 10);
        final expected = _encodeInChunks(encoder, input, [input.length]);

        for (final size in [1, 700, 1024, 5000]) {
          final output = BytesBuilder();
          final sink = encoder.startChunkedConversion(_OutputSink(output));

          for (var i = 0; i < input.length; i += size) {
            // Growable lists, mixed with Uint8List ones.
            final chunk = input.sublist(i, min(i + size, input.length));
            sink.add(i.isEven ? chunk.toList() : chunk);
          }

          sink.close();

          expect(output.takeBytes(), expected, reason: 'quality $quality, chunks of $size bytes');
        }
      }
    });

    test('stops for good after the output sink throws', () {
      final input = assets['alice.txt']!;

      // alice.txt is more than two blocks of 64 KiB: at quality 1, the second
      // one fails; at quality 5, the first meta-block does, written once 128
      // KiB are gathered.
      for (final (quality, failAt) in [(1, 2), (5, 1)]) {
        final output = _FailingSink(failAt: failAt);
        final sink = BrotliEncoder(quality: quality, windowBits: 16).startChunkedConversion(output);

        expect(() => sink.add(input), throwsStateError, reason: 'quality $quality');
        expect(output.adds, failAt);

        expect(() => sink.add(input), throwsStateError);
        expect(sink.flush, throwsStateError);

        // Closing still closes the output sink, without writing to it.
        sink.close();

        expect(output.adds, failAt);
        expect(output.closeCount, 1);
      }
    });

    test('rejects calls from the output sink while it emits output', () {
      final input = assets['alice.txt']!;

      for (final quality in [1, 5]) {
        final output = BytesBuilder();
        final errors = <Object>[];
        late final BrotliEncoderSink sink;

        sink = BrotliEncoder(quality: quality).startChunkedConversion(
          _CallbackSink((data) {
            output.add(data);

            for (final call in [
              () => sink.add([1]),
              sink.flush,
              sink.close,
            ]) {
              try {
                call();
              } on StateError catch (error) {
                errors.add(error);
              }
            }
          }),
        );

        sink
          ..add(input)
          ..flush()
          ..close();

        // The calls changed nothing: the output is the input alone.
        expect(errors, isNotEmpty, reason: 'quality $quality');
        expect(brotli.decode(output.takeBytes()), input, reason: 'quality $quality');
      }
    });

    test('closes the output sink, once', () {
      final output = _OutputSink(BytesBuilder());
      final sink = const BrotliEncoder().startChunkedConversion(output)
        ..close()
        ..close();

      expect(output.closeCount, 1);
      expect(() => sink.add([1]), throwsStateError);
      expect(sink.flush, throwsStateError);
    });
  });

  group('parameters', () {
    test('out of range values are rejected', () {
      for (final encoder in const [
        BrotliEncoder(quality: -1),
        BrotliEncoder(quality: 12),
        BrotliEncoder(windowBits: 9),
        BrotliEncoder(windowBits: 25),
      ]) {
        expect(() => encoder.convert([1]), throwsRangeError);
      }
    });

    test('the window size is in the stream header', () {
      // At qualities 0 and 1, the header declares at least 18 bits.
      for (final (windowBits, header) in [(10, 18), (18, 18), (24, 24)]) {
        final encoded = BrotliEncoder(windowBits: windowBits).convert(Uint8List(100));

        expect(encoded[0] & 1, 1);
        expect(17 + ((encoded[0] >> 1) & 7), header);
      }
    });
  });
}

Uint8List _encodeInChunks(BrotliEncoder encoder, Uint8List input, List<int> sizes) {
  final output = BytesBuilder();
  final sink = encoder.startChunkedConversion(_OutputSink(output));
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
  int closeCount = 0;

  @override
  void add(List<int> data) => _output.add(data);

  @override
  void close() => closeCount++;
}

final class _CallbackSink implements Sink<List<int>> {
  _CallbackSink(this._onData);

  final void Function(List<int> data) _onData;

  @override
  void add(List<int> data) => _onData(data);

  @override
  void close() {}
}

/// A sink whose [failAt]-th call to [add] throws.
final class _FailingSink implements Sink<List<int>> {
  _FailingSink({required this.failAt});

  final int failAt;
  int adds = 0;
  int closeCount = 0;

  @override
  void add(List<int> data) {
    if (++adds == failAt) {
      throw StateError('The connection is closed');
    }
  }

  @override
  void close() => closeCount++;
}
