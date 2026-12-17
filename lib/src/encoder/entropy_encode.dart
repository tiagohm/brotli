// Huffman code construction and storage, ported from c/enc/entropy_encode.c,
// c/enc/entropy_encode.h and c/enc/brotli_bit_stream.c of the reference
// encoder. The order of operations, including how ties are broken, follows
// the C code, so that the output is the same.
//
// ignore_for_file: public_member_api_docs

import 'dart:typed_data';

import 'bit_writer.dart';
import 'tables.dart';

const numCommandSymbols = 704;
const _codeLengthCodes = 18;
const _repeatPreviousCodeLength = 16;
const _repeatZeroCodeLength = 17;
const _initialRepeatedCodeLength = 8;

/// A pool of Huffman tree nodes (`HuffmanTree` in C), as parallel arrays.
final class HuffmanTreePool {
  HuffmanTreePool(int size)
    : totalCount = Uint32List(size),
      indexLeft = Int16List(size),
      indexRightOrValue = Int16List(size);

  final Uint32List totalCount;
  final Int16List indexLeft;
  final Int16List indexRightOrValue;

  void _set(int i, int count, int left, int rightOrValue) {
    totalCount[i] = count;
    indexLeft[i] = left;
    indexRightOrValue[i] = rightOrValue;
  }

  void _copy(int to, int from) {
    totalCount[to] = totalCount[from];
    indexLeft[to] = indexLeft[from];
    indexRightOrValue[to] = indexRightOrValue[from];
  }

  void _setSentinel(int i) => _set(i, 0xFFFFFFFF, -1, -1);

  /// Sorts the first [n] nodes by count, least popular first. If
  /// [byValueToo], ties are sorted by decreasing value (`SortHuffmanTree` of
  /// entropy_encode.c); otherwise their order is left to the algorithm
  /// (`SortHuffmanTree` of brotli_bit_stream.c).
  void _sort(int n, bool byValueToo) {
    bool less(int count, int value, int j) {
      final other = totalCount[j];

      if (count != other) {
        return count < other;
      }

      return byValueToo && value > indexRightOrValue[j];
    }

    if (n < 13) {
      // Insertion sort.
      for (var i = 1; i < n; i++) {
        final count = totalCount[i];
        final left = indexLeft[i];
        final value = indexRightOrValue[i];
        var k = i;
        var j = i - 1;

        while (less(count, value, j)) {
          _copy(k, j);
          k = j;

          if (j-- == 0) {
            break;
          }
        }

        _set(k, count, left, value);
      }

      return;
    }

    // Shell sort.
    for (var g = n < 57 ? 2 : 0; g < 6; g++) {
      final gap = _shellGaps[g];

      for (var i = gap; i < n; i++) {
        final count = totalCount[i];
        final left = indexLeft[i];
        final value = indexRightOrValue[i];
        var j = i;

        for (; j >= gap && less(count, value, j - gap); j -= gap) {
          _copy(j, j - gap);
        }

        _set(j, count, left, value);
      }
    }
  }
}

const _shellGaps = [132, 57, 23, 10, 4, 1];

/// Assigns to [depth] the depth of each leaf of the tree rooted at [p0], and
/// returns `false` if one is deeper than [maxDepth] (`BrotliSetDepth`).
bool _setDepth(int p0, HuffmanTreePool pool, Uint8List depth, int maxDepth) {
  final stack = Int32List(16);
  var level = 0;
  var p = p0;

  stack[0] = -1;

  while (true) {
    if (pool.indexLeft[p] >= 0) {
      level++;

      if (level > maxDepth) {
        return false;
      }

      stack[level] = pool.indexRightOrValue[p];
      p = pool.indexLeft[p];
      continue;
    } else {
      depth[pool.indexRightOrValue[p]] = level;
    }

    while (level >= 0 && stack[level] == -1) {
      level--;
    }

    if (level < 0) {
      return true;
    }

    p = stack[level];
    stack[level] = -1;
  }
}

/// Merges the [n] sorted leaves of [tree] into a Huffman tree, whose root is
/// at `2 * n - 1`.
void _buildTree(HuffmanTreePool tree, int n) {
  tree
    .._setSentinel(n)
    .._setSentinel(n + 1);

  var i = 0; // The next leaf.
  var j = n + 1; // The next parent.

  for (var k = n - 1; k != 0; k--) {
    int left;
    int right;

    if (tree.totalCount[i] <= tree.totalCount[j]) {
      left = i++;
    } else {
      left = j++;
    }

    if (tree.totalCount[i] <= tree.totalCount[j]) {
      right = i++;
    } else {
      right = j++;
    }

    // The sentinel becomes the parent.
    final end = 2 * n - k;
    tree._set(end, tree.totalCount[left] + tree.totalCount[right], left, right);
    tree._setSentinel(end + 1);
  }
}

/// Computes the depths of a Huffman code of at most [treeLimit] bits for the
/// counts `data[offset:offset+length]` (`BrotliCreateHuffmanTree`).
///
/// [tree] needs room for `2 * length + 1` nodes.
void createHuffmanTree(
  Uint32List data,
  int offset,
  int length,
  int treeLimit,
  HuffmanTreePool tree,
  Uint8List depth,
  int depthOffset,
) {
  for (var countLimit = 1; ; countLimit *= 2) {
    var n = 0;

    for (var i = length; i != 0;) {
      i--;

      final count = data[offset + i];

      if (count != 0) {
        tree._set(n++, count > countLimit ? count : countLimit, -1, i);
      }
    }

    if (n == 1) {
      // Only one element.
      depth[depthOffset + tree.indexRightOrValue[0]] = 1;
      break;
    }

    tree._sort(n, true);
    _buildTree(tree, n);

    if (_setDepthAt(2 * n - 1, tree, depth, depthOffset, treeLimit)) {
      break;
    }
  }
}

bool _setDepthAt(int p0, HuffmanTreePool pool, Uint8List depth, int depthOffset, int maxDepth) {
  if (depthOffset == 0) {
    return _setDepth(p0, pool, depth, maxDepth);
  }

  return _setDepth(p0, pool, Uint8List.sublistView(depth, depthOffset), maxDepth);
}

const _reversedNibbles = [
  0x00, 0x08, 0x04, 0x0C, 0x02, 0x0A, 0x06, 0x0E, //
  0x01, 0x09, 0x05, 0x0D, 0x03, 0x0B, 0x07, 0x0F,
];

int _reverseBits(int numBits, int bits) {
  var result = _reversedNibbles[bits & 0x0F];

  for (var i = 4; i < numBits; i += 4) {
    result <<= 4;
    bits >>= 4;
    result |= _reversedNibbles[bits & 0x0F];
  }

  return result >> ((-numBits) & 0x03);
}

/// Computes the codes of the symbols `depth[offset:offset+length]` into
/// `bits[bitsOffset:]` (`BrotliConvertBitDepthsToSymbols`).
void convertBitDepthsToSymbols(Uint8List depth, int offset, int length, Uint16List bits, int bitsOffset) {
  final count = Uint16List(16);
  final nextCode = Uint16List(16);

  for (var i = 0; i < length; i++) {
    count[depth[offset + i]]++;
  }

  count[0] = 0;
  nextCode[0] = 0;

  var code = 0;

  for (var i = 1; i < 16; i++) {
    code = (code + count[i - 1]) << 1;
    nextCode[i] = code;
  }

  for (var i = 0; i < length; i++) {
    final d = depth[offset + i];

    if (d != 0) {
      bits[bitsOffset + i] = _reverseBits(d, nextCode[d]++);
    }
  }
}

/// A Huffman code in its run-length encoded form (`huffman_tree` and
/// `huffman_tree_extra_bits` in C).
final class _HuffmanTreeRle {
  final tree = Uint8List(numCommandSymbols);
  final extraBits = Uint8List(numCommandSymbols);
  int size = 0;

  void _add(int value, int extra) {
    tree[size] = value;
    extraBits[size] = extra;
    size++;
  }

  void _reverse(int start) {
    for (var i = start, j = size - 1; i < j; i++, j--) {
      final t = tree[i];
      tree[i] = tree[j];
      tree[j] = t;

      final e = extraBits[i];
      extraBits[i] = extraBits[j];
      extraBits[j] = e;
    }
  }

  void addRepetitions(int previousValue, int value, int repetitions) {
    if (previousValue != value) {
      _add(value, 0);
      repetitions--;
    }

    if (repetitions == 7) {
      _add(value, 0);
      repetitions--;
    }

    if (repetitions < 3) {
      for (var i = 0; i < repetitions; i++) {
        _add(value, 0);
      }
    } else {
      final start = size;
      repetitions -= 3;

      while (true) {
        _add(_repeatPreviousCodeLength, repetitions & 0x3);
        repetitions >>= 2;

        if (repetitions == 0) {
          break;
        }

        repetitions--;
      }

      _reverse(start);
    }
  }

  void addZeroRepetitions(int repetitions) {
    if (repetitions == 11) {
      _add(0, 0);
      repetitions--;
    }

    if (repetitions < 3) {
      for (var i = 0; i < repetitions; i++) {
        _add(0, 0);
      }
    } else {
      final start = size;
      repetitions -= 3;

      while (true) {
        _add(_repeatZeroCodeLength, repetitions & 0x7);
        repetitions >>= 3;

        if (repetitions == 0) {
          break;
        }

        repetitions--;
      }

      _reverse(start);
    }
  }
}

/// Decides whether to use run-length codes for zero and nonzero depths
/// (`DecideOverRleUse`).
(bool, bool) _decideOverRleUse(Uint8List depth, int offset, int length) {
  var totalRepsZero = 0;
  var totalRepsNonZero = 0;
  var countRepsZero = 1;
  var countRepsNonZero = 1;

  for (var i = 0; i < length;) {
    final value = depth[offset + i];
    var reps = 1;

    for (var k = i + 1; k < length && depth[offset + k] == value; k++) {
      reps++;
    }

    if (reps >= 3 && value == 0) {
      totalRepsZero += reps;
      countRepsZero++;
    }

    if (reps >= 4 && value != 0) {
      totalRepsNonZero += reps;
      countRepsNonZero++;
    }

    i += reps;
  }

  return (totalRepsNonZero > countRepsNonZero * 2, totalRepsZero > countRepsZero * 2);
}

/// Run-length encodes the depths `depth[offset:offset+length]`
/// (`BrotliWriteHuffmanTree`).
void _writeHuffmanTree(Uint8List depth, int offset, int length, _HuffmanTreeRle out) {
  var previousValue = _initialRepeatedCodeLength;
  var useRleForNonZero = false;
  var useRleForZero = false;

  // Throw away trailing zeros.
  var newLength = length;

  for (var i = 0; i < length; i++) {
    if (depth[offset + length - i - 1] == 0) {
      newLength--;
    } else {
      break;
    }
  }

  // Shorter codes seem not to benefit from run-length codes.
  if (length > 50) {
    (useRleForNonZero, useRleForZero) = _decideOverRleUse(depth, offset, newLength);
  }

  for (var i = 0; i < newLength;) {
    final value = depth[offset + i];
    var reps = 1;

    if ((value != 0 && useRleForNonZero) || (value == 0 && useRleForZero)) {
      for (var k = i + 1; k < newLength && depth[offset + k] == value; k++) {
        reps++;
      }
    }

    if (value == 0) {
      out.addZeroRepetitions(reps);
    } else {
      out.addRepetitions(previousValue, value, reps);
      previousValue = value;
    }

    i += reps;
  }
}

const _storageOrder = [
  1, 2, 3, 4, 0, 5, 17, 6, 16, 7, 8, 9, 10, 11, 12, 13, 14, 15, //
];
const _huffmanBitLengthHuffmanCodeSymbols = [0, 7, 3, 2, 1, 15];
const _huffmanBitLengthHuffmanCodeBitLengths = [2, 4, 3, 2, 2, 4];

void _storeHuffmanTreeOfHuffmanTreeToBitMask(int numCodes, Uint8List codeLengthBitDepth, BitWriter writer) {
  var skipSome = 0;
  var codesToStore = _codeLengthCodes;

  // Throw away trailing zeros.
  if (numCodes > 1) {
    for (; codesToStore > 0; codesToStore--) {
      if (codeLengthBitDepth[_storageOrder[codesToStore - 1]] != 0) {
        break;
      }
    }
  }

  if (codeLengthBitDepth[_storageOrder[0]] == 0 && codeLengthBitDepth[_storageOrder[1]] == 0) {
    skipSome = 2;

    if (codeLengthBitDepth[_storageOrder[2]] == 0) {
      skipSome = 3;
    }
  }

  writer.writeBits(2, skipSome);

  for (var i = skipSome; i < codesToStore; i++) {
    final l = codeLengthBitDepth[_storageOrder[i]];

    writer.writeBits(_huffmanBitLengthHuffmanCodeBitLengths[l], _huffmanBitLengthHuffmanCodeSymbols[l]);
  }
}

/// Stores the Huffman code of depths `depths[offset:offset+num]` in its
/// complex form (`BrotliStoreHuffmanTree`).
void storeHuffmanTree(Uint8List depths, int offset, int num, HuffmanTreePool tree, BitWriter writer) {
  final rle = _HuffmanTreeRle();
  final codeLengthBitDepth = Uint8List(_codeLengthCodes);
  final codeLengthBitDepthSymbols = Uint16List(_codeLengthCodes);
  final histogram = Uint32List(_codeLengthCodes);
  var numCodes = 0;
  var code = 0;

  _writeHuffmanTree(depths, offset, num, rle);

  for (var i = 0; i < rle.size; i++) {
    histogram[rle.tree[i]]++;
  }

  for (var i = 0; i < _codeLengthCodes; i++) {
    if (histogram[i] != 0) {
      if (numCodes == 0) {
        code = i;
        numCodes = 1;
      } else if (numCodes == 1) {
        numCodes = 2;
        break;
      }
    }
  }

  // A Huffman code for the run-length encoded code lengths.
  createHuffmanTree(histogram, 0, _codeLengthCodes, 5, tree, codeLengthBitDepth, 0);
  convertBitDepthsToSymbols(codeLengthBitDepth, 0, _codeLengthCodes, codeLengthBitDepthSymbols, 0);

  _storeHuffmanTreeOfHuffmanTreeToBitMask(numCodes, codeLengthBitDepth, writer);

  if (numCodes == 1) {
    codeLengthBitDepth[code] = 0;
  }

  // The actual code lengths.
  for (var i = 0; i < rle.size; i++) {
    final ix = rle.tree[i];

    writer.writeBits(codeLengthBitDepth[ix], codeLengthBitDepthSymbols[ix]);

    if (ix == _repeatPreviousCodeLength) {
      writer.writeBits(2, rle.extraBits[i]);
    } else if (ix == _repeatZeroCodeLength) {
      writer.writeBits(3, rle.extraBits[i]);
    }
  }
}

/// Builds a Huffman code for [histogram] into [depth] and [bits], and stores
/// it, using a static code for the code lengths
/// (`BrotliBuildAndStoreHuffmanTreeFast`).
void buildAndStoreHuffmanTreeFast(
  HuffmanTreePool tree,
  Uint32List histogram,
  int histogramTotal,
  int maxBits,
  Uint8List depth,
  Uint16List bits,
  BitWriter writer,
) {
  var count = 0;
  final symbols = Int32List(4);
  var length = 0;
  var total = histogramTotal;

  while (total != 0) {
    if (histogram[length] != 0) {
      if (count < 4) {
        symbols[count] = length;
      }

      count++;
      total -= histogram[length];
    }

    length++;
  }

  if (count <= 1) {
    writer
      ..writeBits(4, 1)
      ..writeBits(maxBits, symbols[0]);
    depth[symbols[0]] = 0;
    bits[symbols[0]] = 0;
    return;
  }

  depth.fillRange(0, length, 0);

  for (var countLimit = 1; ; countLimit *= 2) {
    var n = 0;

    for (var l = length; l != 0;) {
      l--;

      final h = histogram[l];

      if (h != 0) {
        tree._set(n++, h >= countLimit ? h : countLimit, -1, l);
      }
    }

    tree._sort(n, false);
    _buildTree(tree, n);

    // The code must fit in 14 bits; otherwise, add fake entities to the
    // lowest values and retry.
    if (_setDepth(2 * n - 1, tree, depth, 14)) {
      break;
    }
  }

  convertBitDepthsToSymbols(depth, 0, length, bits, 0);

  if (count <= 4) {
    // A simple Huffman code.
    writer
      ..writeBits(2, 1)
      ..writeBits(2, count - 1);

    for (var i = 0; i < count; i++) {
      for (var j = i + 1; j < count; j++) {
        if (depth[symbols[j]] < depth[symbols[i]]) {
          final t = symbols[j];
          symbols[j] = symbols[i];
          symbols[i] = t;
        }
      }
    }

    for (var i = 0; i < count; i++) {
      writer.writeBits(maxBits, symbols[i]);
    }

    if (count == 4) {
      // Tree select.
      writer.writeBits(1, depth[symbols[0]] == 1 ? 1 : 0);
    }

    return;
  }

  // A complex Huffman code, with a static code for the code lengths.
  writer
    ..writeBits(32, 0x55555554)
    ..writeBits(8, 0xFF);

  var previousValue = 8;

  for (var i = 0; i < length;) {
    final value = depth[i];
    var reps = 1;

    for (var k = i + 1; k < length && depth[k] == value; k++) {
      reps++;
    }

    i += reps;

    if (value == 0) {
      writer.writeBits(zeroRepsDepth[reps], zeroRepsBits[reps]);
    } else {
      if (previousValue != value) {
        writer.writeBits(codeLengthDepth[value], codeLengthBits[value]);
        reps--;
      }

      if (reps < 3) {
        while (reps != 0) {
          reps--;
          writer.writeBits(codeLengthDepth[value], codeLengthBits[value]);
        }
      } else {
        reps -= 3;
        writer.writeBits(nonZeroRepsDepth[reps], nonZeroRepsBits[reps]);
      }

      previousValue = value;
    }
  }
}

/// `BrotliOptimizeHuffmanCountsForRle`: changes the population counts of
/// `counts[0:length]` so that the code lengths of the Huffman code compress
/// better with run-length codes. [goodForRle] is a buffer of at least
/// [length] bytes.
void optimizeHuffmanCountsForRle(int length, Uint32List counts, Uint8List goodForRle) {
  const streakLimit = 1240;
  var nonzeroCount = 0;

  for (var i = 0; i < length; i++) {
    if (counts[i] != 0) {
      nonzeroCount++;
    }
  }

  if (nonzeroCount < 16) {
    return;
  }

  while (length != 0 && counts[length - 1] == 0) {
    length--;
  }

  if (length == 0) {
    // All zeros.
    return;
  }

  // Now counts[0:length] has no trailing zeros.
  var nonzeros = 0;
  var smallestNonzero = 1 << 30;

  for (var i = 0; i < length; i++) {
    if (counts[i] != 0) {
      nonzeros++;

      if (smallestNonzero > counts[i]) {
        smallestNonzero = counts[i];
      }
    }
  }

  if (nonzeros < 5) {
    // Small histograms are modeled well as they are.
    return;
  }

  if (smallestNonzero < 4) {
    final zeros = length - nonzeros;

    if (zeros < 6) {
      for (var i = 1; i < length - 1; i++) {
        if (counts[i - 1] != 0 && counts[i] == 0 && counts[i + 1] != 0) {
          counts[i] = 1;
        }
      }
    }
  }

  if (nonzeros < 28) {
    return;
  }

  // Mark the counts that can already be encoded with run-length codes: runs
  // of more than 5 zeros, or of more than 7 equal nonzero counts.
  goodForRle.fillRange(0, length, 0);

  var symbol = counts[0];
  var step = 0;

  for (var i = 0; i <= length; i++) {
    if (i == length || counts[i] != symbol) {
      if ((symbol == 0 && step >= 5) || (symbol != 0 && step >= 7)) {
        for (var k = 0; k < step; k++) {
          goodForRle[i - k - 1] = 1;
        }
      }

      step = 1;

      if (i != length) {
        symbol = counts[i];
      }
    } else {
      step++;
    }
  }

  // Replace the counts that lead to more run-length codes, in 24.8 fixed
  // point.
  var stride = 0;
  var limit = 256 * (counts[0] + counts[1] + counts[2]) ~/ 3 + 420;
  var sum = 0;

  for (var i = 0; i <= length; i++) {
    // `256 * counts[i] - limit + streakLimit >= 2 * streakLimit` with
    // unsigned arithmetic, where a negative value wraps around.
    final deviation = i == length ? 0 : 256 * counts[i] - limit + streakLimit;

    if (i == length ||
        goodForRle[i] != 0 ||
        (i != 0 && goodForRle[i - 1] != 0) ||
        deviation < 0 ||
        deviation >= 2 * streakLimit) {
      if (stride >= 4 || (stride >= 3 && sum == 0)) {
        // The stride must end: collapse it, if it's long enough.
        var count = (sum + stride ~/ 2) ~/ stride;

        if (count == 0) {
          count = 1;
        }

        if (sum == 0) {
          // Don't make a stride of zeros become ones.
          count = 0;
        }

        for (var k = 0; k < stride; k++) {
          // Not counts[i], which already belongs to the next stride.
          counts[i - k - 1] = count;
        }
      }

      stride = 0;
      sum = 0;

      if (i < length - 2) {
        // All interesting strides have a count of at least 4, at least when
        // non-zeros.
        limit = 256 * (counts[i] + counts[i + 1] + counts[i + 2]) ~/ 3 + 420;
      } else if (i < length) {
        limit = 256 * counts[i];
      } else {
        limit = 0;
      }
    }

    stride++;

    if (i != length) {
      sum += counts[i];

      if (stride >= 4) {
        limit = (256 * sum + stride ~/ 2) ~/ stride;
      }

      if (stride == 4) {
        limit += 120;
      }
    }
  }
}
