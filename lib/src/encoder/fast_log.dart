// ignore_for_file: public_member_api_docs

import 'dart:typed_data';

import 'log2_table.dart';
import 'tables.dart';

/// `log2Table` rounded to single precision, as in C, where its literals have
/// an `f` suffix.
final Float64List _log2Table = Float64List.fromList(Float32List.fromList(log2Table));

/// The position of the highest set bit of [n], which must not be 0.
int log2FloorNonZero(int n) => n.bitLength - 1;

/// log2(v), with log2(0) = 0 (`FastLog2`).
double fastLog2(int v) {
  if (v < 256) {
    return _log2Table[v];
  }

  // The same counts come again and again: at qualities 10 and 11, which take
  // more than one logarithm per byte of input, 98% of them are found here.
  final slot = v & (_cacheSize - 1);

  if (_cacheKeys[slot] == v) {
    return _cacheValues[slot];
  }

  final result = _log2(v);

  _cacheKeys[slot] = v;
  _cacheValues[slot] = result;

  return result;
}

/// The last logarithms computed by [_log2], by the low bits of their integer
/// (0 when there is none, which is not one of them).
const _cacheSize = 4096;
final Int32List _cacheKeys = Int32List(_cacheSize);
final Float64List _cacheValues = Float64List(_cacheSize);

/// log2(v), for 256 <= v < 2^31 (counts of block symbols), correctly rounded:
/// the double nearest to it, which is what C's `log2` gives but for the few
/// values that a C library rounds the other way.
///
/// Dart has no `log2`, and an approximation from `log` is not enough: one
/// that was 1 ulp away for 6 integers in a thousand made the block splitting
/// of quality 10 take other decisions than the reference encoder, for about
/// one input in a hundred. Besides, `log` may differ between platforms.
///
/// So it is computed here with about 100 bits, as "double-double" values: the
/// sum of two doubles, the second one holding what the first one lacks. With
/// v = 2^exponent * m, and c the center of the interval of 1/128 that m is
/// in, log2(v) = exponent + log2(c) + log2(m / c), where log2(c) comes from a
/// table and log2(m / c) = 2 / ln(2) * atanh(s), with s = (m - c) / (m + c):
/// at most 2^-9, so 6 terms of the series of atanh are enough. The error is
/// below 2^-96, a 2^-47th of the distance between two doubles: only a
/// logarithm that close to the middle of two of them could be rounded the
/// wrong way. `tool/generate_log2_table.dart`, which makes the table, also
/// checks every integer below 2^25 against exact arithmetic.
double _log2(int v) {
  final exponent = log2FloorNonZero(v);
  final power = 1 << exponent;

  if (v == power) {
    return exponent.toDouble();
  }

  final index = (v - power) >> (exponent - 7);
  final m = v / power;
  final c = (257 + 2 * index) / 256;
  // Both exact: m has at most 31 bits, and c has 9.
  final a = m - c;
  final b = m + c;

  // s = a / b, as sHigh + sLow.
  final sHigh = a / b;
  final quotient = sHigh * b;
  final sLow = ((a - quotient) - _productError(sHigh, b, quotient)) / b;

  // t = s^2.
  final tHigh = sHigh * sHigh;
  final tLow = _productError(sHigh, sHigh, tHigh) + 2 * sHigh * sLow;

  // atanh(s) / s - 1 = t / 3 + t^2 / 5 + t^3 / 7 + t^4 / 9 + t^5 / 11: the
  // first term as a double-double, the other ones as a double (t is at most
  // 2^-18).
  final third = tHigh * oneThirdHigh;
  final tail =
      _productError(tHigh, oneThirdHigh, third) +
      tHigh * oneThirdLow +
      tLow * oneThirdHigh +
      tHigh * tHigh * (0.2 + tHigh * (1 / 7 + tHigh * (1 / 9 + tHigh * (1 / 11))));
  final zHigh = third + tail;
  final zLow = tail - (zHigh - third);

  // atanh(s) = s + s * z.
  final product = sHigh * zHigh;
  final productLow = _productError(sHigh, zHigh, product) + sHigh * zLow + sLow * zHigh;
  final atanhHigh = sHigh + product;
  final atanhLow = (product - (atanhHigh - sHigh)) + sLow + productLow;

  // log2(m / c).
  final ratioHigh = atanhHigh * twoOverLn2High;
  final ratioLow =
      _productError(atanhHigh, twoOverLn2High, ratioHigh) + atanhHigh * twoOverLn2Low + atanhLow * twoOverLn2High;

  // The sum, largest terms first, keeping the rounding error of each
  // addition.
  final centerHigh = _log2OfCenters[2 * index];
  final sum1 = exponent + centerHigh;
  final error1 = centerHigh - (sum1 - exponent);
  final sum2 = sum1 + ratioHigh;
  final error2 = ratioHigh - (sum2 - sum1);

  return sum2 + (((error1 + error2) + _log2OfCenters[2 * index + 1]) + ratioLow);
}

final Float64List _log2OfCenters = Float64List.fromList(log2OfCenters);

/// 2^27 + 1, which splits a double in two halves of 26 bits.
const _splitter = 134217729.0;

/// The rounding error of `x * y`, given that [product]: their sum is the
/// exact product (Dekker's algorithm).
double _productError(double x, double y, double product) {
  final xSplit = _splitter * x;
  final xHigh = xSplit - (xSplit - x);
  final xLow = x - xHigh;
  final ySplit = _splitter * y;
  final yHigh = ySplit - (ySplit - y);
  final yLow = y - yHigh;

  return ((xHigh * yHigh - product) + xHigh * yLow + xLow * yHigh) + xLow * yLow;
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
