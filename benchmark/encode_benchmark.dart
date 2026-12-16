// Simple throughput benchmark for the Brotli encoder.
//
// Run it in AOT mode for stable numbers:
//
//     dart compile exe benchmark/encode_benchmark.dart -o build/encode.exe
//     build/encode.exe
//
// ignore_for_file: avoid_print

import 'dart:io';

import 'package:brotli/brotli.dart';

const _files = ['alice', 'bible', 'E.coli', 'world192', 'random'];
const _warmupIterations = 3;
const _measureIterations = 10;

void main() {
  for (final quality in [0, 1]) {
    final encoder = BrotliEncoder(quality: quality);

    for (final name in _files) {
      final input = File('test/assets/$name.txt').readAsBytesSync();
      var outputLength = 0;

      for (var i = 0; i < _warmupIterations; i++) {
        outputLength = encoder.convert(input).length;
      }

      final stopwatch = Stopwatch()..start();

      for (var i = 0; i < _measureIterations; i++) {
        encoder.convert(input);
      }

      stopwatch.stop();

      final seconds = stopwatch.elapsedMicroseconds / 1e6 / _measureIterations;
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
