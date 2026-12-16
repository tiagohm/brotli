// Simple throughput benchmark for the Brotli decoder.
//
// Run it in AOT mode for stable numbers:
//
//     dart compile exe benchmark/decode_benchmark.dart -o build/bench.exe
//     build/bench.exe
//
// ignore_for_file: avoid_print

import 'dart:io';

import 'package:brotli/brotli.dart';

const _files = ['alice', 'bible', 'E.coli', 'world192', 'random'];
const _warmupIterations = 3;
const _measureIterations = 10;

void main() {
  for (final name in _files) {
    final input = File('test/assets/$name.br').readAsBytesSync();
    var outputLength = 0;

    for (var i = 0; i < _warmupIterations; i++) {
      outputLength = brotli.decode(input).length;
    }

    final stopwatch = Stopwatch()..start();

    for (var i = 0; i < _measureIterations; i++) {
      brotli.decode(input);
    }

    stopwatch.stop();

    final seconds = stopwatch.elapsedMicroseconds / 1e6 / _measureIterations;
    final mibPerSecond = outputLength / seconds / (1024 * 1024);

    print(
      '${name.padRight(10)} '
      '${(seconds * 1000).toStringAsFixed(2).padLeft(8)} ms  '
      '${mibPerSecond.toStringAsFixed(1).padLeft(7)} MiB/s',
    );
  }
}
