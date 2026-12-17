// Hashes of the fast encoders (`Hash` and `HashBytesAtOffset` of
// c/enc/compress_fragment.c and c/enc/compress_fragment_two_pass.c).
//
// In C, the hash of the `n` bytes at `p` is the top `tableBits` bits of the
// 64-bit product `(bytes << (64 - 8 * n)) * kHashMul32`. That's the same as
// the bits `8 * n - tableBits` to `8 * n` of `bytes * kHashMul32`, which is
// how they are computed on JavaScript, where integers can't wrap at 64 bits.
//
// ignore_for_file: public_member_api_docs

import 'dart:typed_data';

const _hashMul32 = 0x1E35A7BD;

/// `kHashMul32`.
const hashMul32 = _hashMul32;

/// Whether several bytes of a list are read at once, through a `ByteData`
/// view of it: on the Dart VM, where its accessors compile to single loads.
/// On the web, reading them one by one is as fast.
const hasWideLoads = bool.fromEnvironment('dart.library.io');

final _noView = ByteData(0);

/// A view of [data] to read several bytes at once where [hasWideLoads], and
/// an empty one elsewhere.
ByteData wideView(Uint8List data) => hasWideLoads ? ByteData.sublistView(data) : _noView;

/// [load32], through the [view] of [data] where [hasWideLoads].
int wideLoad32(Uint8List data, ByteData view, int p) =>
    hasWideLoads ? view.getUint32(p, Endian.little) : load32(data, p);

/// `kHashMul64`.
const hashMul64 = _hashMul64High << 32 | _hashMul64Low;

/// Whether integers are JavaScript numbers (dart2js).
const _isJsNumber = identical(0, 0.0);

const _two24 = 0x1000000;
const _two48 = 0x1000000000000;

/// Powers of two up to 2^48, without shifts, which are 32-bit on JavaScript.
final List<int> _powersOfTwo = () {
  final powers = <int>[1];

  for (var i = 1; i <= 48; i++) {
    powers.add(powers[i - 1] * 2);
  }

  return powers;
}();

/// The hash of the [length] (4 to 6) bytes at [p], as a [tableBits]-bit
/// number.
int hashBytes(Uint8List data, int p, int length, int tableBits) {
  final low = data[p] | (data[p + 1] << 8) | (data[p + 2] << 16);
  var high = data[p + 3];

  if (length > 4) {
    high |= data[p + 4] << 8;
  }

  if (length > 5) {
    high |= data[p + 5] << 16;
  }

  if (_isJsNumber) {
    // bytes * kHashMul32 modulo 2^48, then its bits [8 * length - tableBits,
    // 8 * length). All the products are below 2^53, so they are exact.
    final product = (low * _hashMul32) % _two48 + ((high * _hashMul32) % _two24) * _two24;
    final bits = 8 * length;
    return (product % _powersOfTwo[bits]) ~/ _powersOfTwo[bits - tableBits];
  }

  final bytes = low | (high << 24);

  return ((bytes << (64 - 8 * length)) * _hashMul32) >>> (64 - tableBits);
}

/// [hashBytes] of 5 bytes, used by the one-pass encoder.
int hash5(Uint8List data, int p, int tableBits) {
  if (_isJsNumber) {
    return hashBytes(data, p, 5, tableBits);
  }

  final bytes = data[p] | (data[p + 1] << 8) | (data[p + 2] << 16) | (data[p + 3] << 24) | (data[p + 4] << 32);

  return ((bytes << 24) * _hashMul32) >>> (64 - tableBits);
}

/// [hashBytes] of 4 or 6 bytes, used by the two-pass encoder.
int hash4or6(Uint8List data, int p, int length, int tableBits) {
  if (_isJsNumber) {
    return hashBytes(data, p, length, tableBits);
  }

  var bytes = data[p] | (data[p + 1] << 8) | (data[p + 2] << 16) | (data[p + 3] << 24);

  if (length == 4) {
    return ((bytes << 32) * _hashMul32) >>> (64 - tableBits);
  }

  bytes |= (data[p + 4] << 32) | (data[p + 5] << 40);

  return ((bytes << 16) * _hashMul32) >>> (64 - tableBits);
}

/// `kHashMul64`, as its high and low 32 bits.
const _hashMul64High = 0x1FE35A7B;
const _hashMul64Low = 0xD3579BD3;

/// The 4 bytes at [p], little endian.
int load32(Uint8List data, int p) => data[p] | (data[p + 1] << 8) | (data[p + 2] << 16) | (data[p + 3] * 0x1000000);

/// `a * b` modulo 2^32, for 32-bit [a] and [b].
int mul32(int a, int b) {
  if (_isJsNumber) {
    // Products of 16 and 32 bits are exact.
    return ((a & 0xFFFF) * b + (((a >>> 16) * b) % 0x10000) * 0x10000) % 0x100000000;
  }

  return (a * b) & 0xFFFFFFFF;
}

/// `(load32(data, p) * kHashMul32) >> (32 - bits)`, as `uint32_t` in C.
int hash32(Uint8List data, int p, int bits) => mul32(load32(data, p), _hashMul32) >>> (32 - bits);

/// The top [bits] bits (at most 23) of `(bytes << (64 - 8 * length)) *
/// kHashMul64` modulo 2^64, where `bytes` are the [length] bytes (5 or 7) at
/// [p], as the 64-bit hashes of C.
int hash64(Uint8List data, int p, int length, int bits) {
  final low = load32(data, p);
  var high = data[p + 4];

  if (length > 5) {
    high |= (data[p + 5] << 8) | (data[p + 6] << 16);
  }

  if (!_isJsNumber) {
    final bytes = low | (high << 32);
    return ((bytes << (64 - 8 * length)) * (_hashMul64High << 32 | _hashMul64Low)) >>> (64 - bits);
  }

  // (bytes * kHashMul64) modulo 2^(8 * length), then its top bits.
  final (productHigh, productLow) = _mul64(high, low, _hashMul64High, _hashMul64Low);
  final width = 8 * length;
  final shift = width - bits;
  final top = productHigh & ((1 << (width - 32)) - 1);

  if (shift >= 32) {
    return top >>> (shift - 32);
  }

  return (top << (32 - shift)) | (productLow >>> shift);
}

/// The top [bits] bits (at most 32) of `bytes * kHashMul64` modulo 2^64,
/// where `bytes` are the 5 bytes at [p]: the hash of the prepared
/// dictionaries of c/enc/compound_dictionary.c, whose 40-bit `hash_mask`
/// keeps 5 bytes (`kPreparedDictionaryHashMul64Long` is `kHashMul64`).
int hash40(Uint8List data, int p, int bits) {
  final low = load32(data, p);
  final high = data[p + 4];

  if (!_isJsNumber) {
    return ((low | (high << 32)) * (_hashMul64High << 32 | _hashMul64Low)) >>> (64 - bits);
  }

  final (productHigh, _) = _mul64(high, low, _hashMul64High, _hashMul64Low);

  return productHigh >>> (32 - bits);
}

/// The 64-bit product of `(xHigh, xLow)` and `(yHigh, yLow)` modulo 2^64, as
/// its high and low 32 bits, with exact JavaScript arithmetic.
(int, int) _mul64(int xHigh, int xLow, int yHigh, int yLow) {
  final a = xLow & 0xFFFF;
  final b = xLow >>> 16;
  final c = yLow & 0xFFFF;
  final d = yLow >>> 16;
  final middle = b * c + a * d;
  final low = a * c + (middle % 0x10000) * 0x10000;
  final productLow = low % 0x100000000;
  final carry = (low - productLow) ~/ 0x100000000;
  final high = b * d + middle ~/ 0x10000 + carry;

  return (((high % 0x100000000) + mul32(xHigh, yLow) + mul32(xLow, yHigh)) % 0x100000000, productLow);
}
