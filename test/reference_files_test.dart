import 'dart:convert';
import 'dart:typed_data';

import 'package:brotli/brotli.dart';
import 'package:test/test.dart';

import 'support/assets.dart';

// Pairs of `<name>.br` / `<name>.txt` files. Most of them come from the
// integration tests of the reference implementation:
// https://github.com/google/brotli/tree/master/java/org/brotli/integration
const _referenceFiles = [
  '16k_minus_one',
  '16k_plus_one',
  'allbytevalues_16k',
  'allbytevalues_twice',
  'alice',
  'ascii',
  'bible',
  'bref65536',
  'buffer_sized_chunks',
  'E.coli',
  'fox',
  'monkey',
  'random',
  'ukkonooa',
  'unicode',
  'world192',
  'x',
  'x10y10',
  'x64',
  'xyzzy',
];

void main() {
  group('reference files', () {
    late Map<String, Uint8List> assets;

    setUpAll(() async {
      assets = await loadAssets([
        for (final name in _referenceFiles) ...['$name.br', '$name.txt'],
      ]);
    });

    for (final name in _referenceFiles) {
      test(name, () {
        expect(brotli.decode(assets['$name.br']!), assets['$name.txt']);
      });
    }
  });

  group('every compression quality', () {
    late Map<String, Uint8List> assets;

    setUpAll(() async {
      assets = await loadAssets([
        'mussum_ipsum.txt',
        for (var quality = 0; quality <= 11; quality++)
          'mussum_ipsum.$quality.br',
      ]);
    });

    for (var quality = 0; quality <= 11; quality++) {
      test('quality $quality', () {
        expect(
          brotli.decode(assets['mussum_ipsum.$quality.br']!),
          assets['mussum_ipsum.txt'],
        );
      });
    }
  });

  group('text', () {
    late Map<String, Uint8List> assets;

    setUpAll(() async {
      assets = await loadAssets(['alice.br', 'brotli.br', 'unicode.br']);
    });

    test('lorem ipsum', () {
      expect(
        brotli.decodeToString(assets['brotli.br']!),
        'Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do '
        'eiusmod tempor incididunt ut labore et dolore magna aliqua. Ut enim '
        'ad minim veniam, quis nostrud exercitation ullamco laboris nisi ut '
        'aliquip ex ea commodo consequat. Duis aute irure dolor in '
        'reprehenderit in voluptate velit esse cillum dolore eu fugiat nulla '
        'pariatur. Excepteur sint occaecat cupidatat non proident, sunt in '
        'culpa qui officia deserunt mollit anim id est laborum.',
      );
    });

    test('alice', () {
      final output = brotli.decodeToString(assets['alice.br']!);

      expect(output, hasLength(152088));
      expect(output, startsWith('\r\n\r\n\r\n\r\n                ALICE'));
      expect(output, contains('Off with their heads!'));
      expect(output, endsWith('END\r\n'));
    });

    test('unicode', () {
      // UTF-8 is the default encoding.
      final output = brotli.decodeToString(assets['unicode.br']!);

      expect(output, hasLength(12217));
      expect(output, contains('Ā ā Ă ă Ą ą Ć ć Ĉ ĉ Ċ ċ Č č Ď ď'));
      expect(output, contains('ぁ あ ぃ い ぅ う ぇ え ぉ お か が'));
      // CJK compatibility ideographs (U+F900 to U+F90B).
      expect(
        output,
        contains(
          '\uF900 \uF901 \uF902 \uF903 \uF904 \uF905 '
          '\uF906 \uF907 \uF908 \uF909 \uF90A \uF90B',
        ),
      );
    });

    test('unicode, from a stream', () async {
      final output = await brotli.decodeStream(
        _chunked(assets['unicode.br']!, 1000),
      );

      expect(output, brotli.decodeToString(assets['unicode.br']!));
    });
  });

  // Compressed with the smallest window (1 KiB), so the decoder wraps around
  // its ring buffer hundreds of times, also in the middle of dictionary words,
  // copies and literal runs.
  group('small window', () {
    const qualities = [11, 5];
    late Map<String, Uint8List> assets;

    setUpAll(() async {
      assets = await loadAssets([
        'alice.txt',
        for (final quality in qualities) 'alice.window10.q$quality.br',
      ]);
    });

    for (final quality in qualities) {
      test('quality $quality', () {
        expect(
          brotli.decode(assets['alice.window10.q$quality.br']!),
          assets['alice.txt'],
        );
      });
    }
  });

  // Compressed with `--large_window`, at quality 11 (30-bit window) and
  // quality 5 (25-bit window).
  group('large window', () {
    const qualities = [11, 5];
    late Map<String, Uint8List> assets;

    setUpAll(() async {
      assets = await loadAssets([
        'alice.br',
        'alice.txt',
        for (final quality in qualities) 'alice.large_window.q$quality.br',
      ]);
    });

    for (final quality in qualities) {
      test('quality $quality is decoded when enabled', () {
        const codec = BrotliCodec(largeWindow: true);

        expect(
          codec.decode(assets['alice.large_window.q$quality.br']!),
          assets['alice.txt'],
        );
      });
    }

    test('is rejected by default', () {
      expect(
        () => brotli.decode(assets['alice.large_window.q11.br']!),
        throwsA(
          isA<BrotliException>().having(
            (e) => e.message,
            'message',
            contains('largeWindow: true'),
          ),
        ),
      );
    });

    test('is supported by BrotliDecoder', () {
      const decoder = BrotliDecoder(largeWindow: true);

      expect(
        decoder.convert(assets['alice.large_window.q11.br']!),
        assets['alice.txt'],
      );
    });

    test('is supported when decoding a stream', () async {
      const codec = BrotliCodec(largeWindow: true);
      final chunks = await _chunked(
        assets['alice.large_window.q11.br']!,
        4096,
      ).transform(codec.decoder).toList();

      expect(chunks.expand((chunk) => chunk), assets['alice.txt']);
    });

    test('does not affect regular streams', () {
      const codec = BrotliCodec(largeWindow: true);

      expect(codec.decode(assets['alice.br']!), assets['alice.txt']);
    });
  });

  group('streaming', () {
    late Map<String, Uint8List> assets;

    setUpAll(() async {
      assets = await loadAssets(['random.br', 'random.txt']);
    });

    test('emits independent chunks that add up to the output', () async {
      final chunks = await _chunked(
        assets['random.br']!,
        4096,
      ).transform(brotli.decoder).toList();

      // The output is larger than one chunk, so several must be emitted, and
      // none of them may be overwritten by the next one.
      expect(chunks.length, greaterThan(1));
      expect(chunks.expand((chunk) => chunk), assets['random.txt']);
    });

    test('supports addSlice', () {
      final chunks = <List<int>>[];
      final input = assets['random.br']!;
      final sink = brotli.decoder.startChunkedConversion(
        ChunkedConversionSink.withCallback(chunks.addAll),
      );

      sink
        ..addSlice(input, 0, 1000, false)
        ..addSlice(input, 1000, input.length, true);

      expect(chunks.expand((chunk) => chunk), assets['random.txt']);
    });
  });
}

Stream<List<int>> _chunked(Uint8List data, int chunkSize) async* {
  for (var start = 0; start < data.length; start += chunkSize) {
    final end = start + chunkSize < data.length
        ? start + chunkSize
        : data.length;
    yield Uint8List.sublistView(data, start, end);
  }
}
