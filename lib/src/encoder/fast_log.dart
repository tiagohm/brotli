// ignore_for_file: public_member_api_docs

import 'dart:math' as math;
import 'dart:typed_data';

import 'tables.dart';

/// `log2Table` rounded to single precision, as in C, where its literals have
/// an `f` suffix.
final Float64List _log2Table = Float64List.fromList(Float32List.fromList(log2Table));

/// The position of the highest set bit of [n], which must not be 0.
int log2FloorNonZero(int n) {
  var result = 0;

  while ((n >>= 1) != 0) {
    result++;
  }

  return result;
}

/// log2(v), with log2(0) = 0 (`FastLog2`).
double fastLog2(int v) {
  if (v < 256) {
    return _log2Table[v];
  }

  return math.log(v) / math.ln2;
}

/// The number of bits needed to code the symbols counted in `population`
/// (`BrotliBitsEntropy`).
double bitsEntropy(Uint32List population, int size) {
  var sum = 0;
  var result = 0.0;

  for (var i = 0; i < size; i++) {
    final p = population[i];
    sum += p;
    result -= p * fastLog2(p);
  }

  if (sum != 0) {
    result += sum * fastLog2(sum);
  }

  // At least one bit per symbol is needed.
  if (result < sum) {
    result = sum.toDouble();
  }

  return result;
}
