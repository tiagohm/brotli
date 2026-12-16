// Simple throughput benchmark for the Brotli encoder.
//
// Run it in AOT mode for stable numbers, with the qualities to measure (all
// by default):
//
//     dart compile exe benchmark/encode_benchmark.dart -o build/encode.exe
//     build/encode.exe 0 1 5 9
//
// ignore_for_file: avoid_print

import 'dart:io';

import 'package:brotli/brotli.dart';

const _files = ['alice', 'bible', 'E.coli', 'world192', 'random'];

/// Each measure repeats the compression for at least this long, after a
/// first run.
const _minimumMeasureTime = Duration(seconds: 2);

void main(List<String> args) {
  final qualities = args.isEmpty
      ? [for (var q = BrotliEncoder.minQuality; q <= BrotliEncoder.maxQuality; q++) q]
      : args.map(int.parse).toList();

  for (final quality in qualities) {
    final encoder = BrotliEncoder(quality: quality);

    for (final name in _files) {
      final input = File('test/assets/$name.txt').readAsBytesSync();
      final outputLength = encoder.convert(input).length;
      final stopwatch = Stopwatch()..start();
      var iterations = 0;

      do {
        encoder.convert(input);
        iterations++;
      } while (stopwatch.elapsed < _minimumMeasureTime);

      stopwatch.stop();

      final seconds = stopwatch.elapsedMicroseconds / 1e6 / iterations;
      final mibPerSecond = input.length / seconds / (1024 * 1024);
      final ratio = outputLength / input.length * 100;

      print(
        'q$quality ${name.padRight(10)} '
        '${(seconds * 1000).toStringAsFixed(2).padLeft(8)} ms  '
        '${mibPerSecond.toStringAsFixed(1).padLeft(7)} MiB/s  '
        '${ratio.toStringAsFixed(1).padLeft(5)}%',
      );
    }
  }
}
