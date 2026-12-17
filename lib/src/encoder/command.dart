// Commands (insert and copy lengths, and distance) of the general encoder,
// ported from c/enc/command.h and c/enc/prefix.h of the reference encoder.
//
// ignore_for_file: public_member_api_docs

import 'dart:typed_data';

import 'fast_log.dart';

const numDistanceShortCodes = 16;

const insertBase = [
  0, 1, 2, 3, 4, 5, 6, 8, 10, 14, 18, 26, 34, 50, 66, 98, 130, 194, 322, 578, 1090, 2114, 6210, 22594, //
];
const insertExtra = [0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 9, 10, 12, 14, 24];
const copyBase = [
  2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 14, 18, 22, 30, 38, 54, 70, 102, 134, 198, 326, 582, 1094, 2118, //
];
const copyExtra = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 9, 10, 24];

/// The distance parameters of a stream (`BrotliDistanceParams`).
final class DistanceParams {
  DistanceParams(this.postfixBits, this.numDirectCodes)
    : alphabetSizeMax = numDistanceShortCodes + numDirectCodes + (24 << (postfixBits + 1)),
      maxDistance = numDirectCodes + (1 << (24 + postfixBits + 2)) - (1 << (postfixBits + 2)) {
    alphabetSizeLimit = alphabetSizeMax;
  }

  final int postfixBits;
  final int numDirectCodes;
  final int alphabetSizeMax;
  late final int alphabetSizeLimit;
  final int maxDistance;
}

int insertLengthCode(int insertLength) {
  if (insertLength < 6) {
    return insertLength;
  } else if (insertLength < 130) {
    final nbits = log2FloorNonZero(insertLength - 2) - 1;
    return (nbits << 1) + ((insertLength - 2) >> nbits) + 2;
  } else if (insertLength < 2114) {
    return log2FloorNonZero(insertLength - 66) + 10;
  } else if (insertLength < 6210) {
    return 21;
  } else if (insertLength < 22594) {
    return 22;
  } else {
    return 23;
  }
}

int copyLengthCode(int copyLength) {
  if (copyLength < 10) {
    return copyLength - 2;
  } else if (copyLength < 134) {
    final nbits = log2FloorNonZero(copyLength - 6) - 1;
    return (nbits << 1) + ((copyLength - 6) >> nbits) + 4;
  } else if (copyLength < 2118) {
    return log2FloorNonZero(copyLength - 70) + 12;
  } else {
    return 23;
  }
}

int combineLengthCodes(int insertCode, int copyCode, bool useLastDistance) {
  final bits64 = (copyCode & 0x7) | ((insertCode & 0x7) << 3);

  if (useLastDistance && insertCode < 8 && copyCode < 16) {
    return copyCode < 8 ? bits64 : bits64 | 64;
  }

  // Specification, 5: offset = 2 * index, where index is in [0..8].
  var offset = 2 * ((copyCode >> 3) + 3 * (insertCode >> 3));
  offset = (offset << 5) + 0x40 + ((0x520D40 >> offset) & 0xC0);
  return offset | bits64;
}

/// The command prefix code (`GetLengthCode`).
int lengthCode(int insertLength, int copyLength, bool useLastDistance) =>
    combineLengthCodes(insertLengthCode(insertLength), copyLengthCode(copyLength), useLastDistance);

/// Commands, as parallel arrays (`Command` in C).
final class Commands {
  Commands([int capacity = 16])
    : insertLen = Uint32List(capacity),
      copyLen = Uint32List(capacity),
      distExtra = Uint32List(capacity),
      cmdPrefix = Uint16List(capacity),
      distPrefix = Uint16List(capacity);

  Uint32List insertLen;

  /// The copy length in the low 25 bits, and `copy code - copy length` in the
  /// high 7 bits.
  Uint32List copyLen;

  /// The distance extra bits.
  Uint32List distExtra;
  Uint16List cmdPrefix;

  /// The distance code in the low 10 bits, and its number of extra bits in
  /// the high 6 bits.
  Uint16List distPrefix;

  int get capacity => insertLen.length;

  /// Makes room for [size] commands, keeping the first [count].
  void reserve(int size, int count) {
    if (size <= capacity) {
      return;
    }

    Uint32List grow32(Uint32List list) => Uint32List(size)..setRange(0, count, list);
    Uint16List grow16(Uint16List list) => Uint16List(size)..setRange(0, count, list);

    insertLen = grow32(insertLen);
    copyLen = grow32(copyLen);
    distExtra = grow32(distExtra);
    cmdPrefix = grow16(cmdPrefix);
    distPrefix = grow16(distPrefix);
  }

  /// `InitCommand`: [distanceCode] is 0 for the last distance, 16 for an
  /// offset of 1, etc.
  void init(int i, DistanceParams dist, int insertLength, int copyLength, int copyLengthCodeDelta, int distanceCode) {
    final delta = copyLengthCodeDelta & 0xFF;

    insertLen[i] = insertLength;
    copyLen[i] = copyLength | (delta << 25);

    // `PrefixEncodeCopyDistance`. The distance prefix and extra bits are
    // stored as if npostfix and ndirect were 0; they are recomputed later if
    // needed.
    final numDirectCodes = dist.numDirectCodes;

    if (distanceCode < numDistanceShortCodes + numDirectCodes) {
      distPrefix[i] = distanceCode;
      distExtra[i] = 0;
    } else {
      final postfixBits = dist.postfixBits;
      final offset = (1 << (postfixBits + 2)) + (distanceCode - numDistanceShortCodes - numDirectCodes);
      final bucket = log2FloorNonZero(offset) - 1;
      final prefix = (offset >> bucket) & 1;
      final nbits = bucket - postfixBits;

      distPrefix[i] =
          (nbits << 10) |
          (numDistanceShortCodes +
              numDirectCodes +
              ((2 * (nbits - 1) + prefix) << postfixBits) +
              (offset & ((1 << postfixBits) - 1)));
      distExtra[i] = (offset - ((2 + prefix) << bucket)) >> postfixBits;
    }

    cmdPrefix[i] = lengthCode(insertLength, copyLength + copyLengthCodeDelta, distanceCode == 0);
  }

  /// `InitInsertCommand`.
  void initInsert(int i, int insertLength) {
    insertLen[i] = insertLength;
    copyLen[i] = 4 << 25;
    distExtra[i] = 0;
    distPrefix[i] = numDistanceShortCodes;
    cmdPrefix[i] = lengthCode(insertLength, 4, false);
  }

  /// `CommandRestoreDistanceCode`.
  int restoreDistanceCode(int i, DistanceParams dist) {
    final code = distPrefix[i] & 0x3FF;

    if (code < numDistanceShortCodes + dist.numDirectCodes) {
      return code;
    }

    final nbits = distPrefix[i] >> 10;
    final extra = distExtra[i];
    final postfixMask = (1 << dist.postfixBits) - 1;
    final hcode = (code - dist.numDirectCodes - numDistanceShortCodes) >> dist.postfixBits;
    final lcode = (code - dist.numDirectCodes - numDistanceShortCodes) & postfixMask;
    final offset = ((2 + (hcode & 1)) << nbits) - 4;

    return ((offset + extra) << dist.postfixBits) + lcode + dist.numDirectCodes + numDistanceShortCodes;
  }

  /// `CommandCopyLen`.
  int copyLength(int i) => copyLen[i] & 0x1FFFFFF;

  /// `CommandCopyLenCode`.
  int copyLengthCodeOf(int i) {
    final modifier = copyLen[i] >> 25;
    final delta = ((modifier | ((modifier & 0x40) << 1)) & 0xFF).toSigned(8);
    return (copyLen[i] & 0x1FFFFFF) + delta;
  }

  /// `CommandDistanceContext`.
  int distanceContext(int i) {
    final r = cmdPrefix[i] >> 6;
    final c = cmdPrefix[i] & 7;

    if ((r == 0 || r == 2 || r == 4 || r == 7) && c <= 2) {
      return c;
    }

    return 3;
  }
}

/// The distance symbol of [distanceCode], with its number of extra bits in
/// bits 10 and up (`PrefixEncodeCopyDistance`).
int distancePrefix(int distanceCode, int numDirectCodes, int postfixBits) {
  if (distanceCode < numDistanceShortCodes + numDirectCodes) {
    return distanceCode;
  }

  final dist = (1 << (postfixBits + 2)) + (distanceCode - numDistanceShortCodes - numDirectCodes);
  final bucket = log2FloorNonZero(dist) - 1;
  final postfix = dist & ((1 << postfixBits) - 1);
  final prefix = (dist >> bucket) & 1;
  final nbits = bucket - postfixBits;

  return (nbits << 10) |
      (numDistanceShortCodes + numDirectCodes + ((2 * (nbits - 1) + prefix) << postfixBits) + postfix);
}

/// The extra bits of the distance symbol of [distanceCode]
/// (`PrefixEncodeCopyDistance`).
int distanceExtraBits(int distanceCode, int numDirectCodes, int postfixBits) {
  if (distanceCode < numDistanceShortCodes + numDirectCodes) {
    return 0;
  }

  final dist = (1 << (postfixBits + 2)) + (distanceCode - numDistanceShortCodes - numDirectCodes);
  final bucket = log2FloorNonZero(dist) - 1;
  final prefix = (dist >> bucket) & 1;
  final offset = (2 + prefix) << bucket;

  return (dist - offset) >> postfixBits;
}
