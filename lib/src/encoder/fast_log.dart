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

  return _log2(v);
}

/// log2(v), for 0 < v < 2^31 (counts of block symbols), as close as possible
/// to C's `log2`.
///
/// Dart has no `log2`, and `log(v) / ln2` differs from it for about a quarter
/// of the integers. Taking the exponent apart, and the logarithm of a mantissa
/// around 1, makes powers of two exact and leaves a difference of 1 ulp for
/// about 0.5% of them. That only matters for a decision that compares a sum
/// of such logarithms with a value it is within 1e-12 of, which the C
/// libraries themselves don't agree on, as their `log2` differ too.
double _log2(int v) {
  var exponent = log2FloorNonZero(v);
  final power = 1 << exponent;

  if (v == power) {
    return exponent.toDouble();
  }

  var mantissa = v / power;

  if (mantissa > math.sqrt2) {
    mantissa /= 2;
    exponent++;
  }

  return exponent + math.log(mantissa) / math.ln2;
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
