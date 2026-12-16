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
