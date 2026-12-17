// The optimal parsing of qualities 10 and 11 ("Zopfli"), with its binary tree
// hasher, ported from c/enc/backward_references_hq.c,
// c/enc/hash_to_binary_tree_inc.h, c/enc/literal_cost.c and
// c/enc/utf8_util.c of the reference encoder.
//
// Costs are `float` in C, computed in single precision: [_f32] rounds each
// operation the same way.
//
// ignore_for_file: public_member_api_docs

import 'dart:math';
import 'dart:typed_data';

import 'backward_references.dart';
import 'command.dart';
import 'compound_dictionary.dart';
import 'entropy_encode.dart';
import 'fast_log.dart';
import 'hash.dart';
import 'hasher.dart';
import 'static_dictionary.dart';
import 'static_dictionary_matches.dart';

const _windowGap = 16;

/// The H10 parameters.
const _bucketBits = 17;
const _maxTreeSearchDepth = 64;
const maxTreeCompLength = 128;
const _maxNumMatchesH10 = 128;

const _maxZopfliLenQuality10 = 150;
const _maxZopfliLenQuality11 = 325;

/// Don't search thoroughly after a long copy (`BROTLI_LONG_COPY_QUICK_STEP`).
const _longCopyQuickStep = 16384;

const _uint32Max = 0xFFFFFFFF;

/// The fraction of UTF-8 for text (`kMinUTF8Ratio`).
const minUtf8Ratio = 0.75;

final _f32Scratch = Float32List(1);

/// [x] rounded to single precision.
///
/// On the Dart VM, through a SIMD value, which stays in a register: a list
/// would take it through memory. On the web, those values are objects.
double _f32(double x) {
  if (hasWideLoads) {
    return Float32x4.splat(x).x;
  }

  _f32Scratch[0] = x;
  return _f32Scratch[0];
}

/// `kInfinity` (1.7e38f).
final double _infinity = _f32(1.7e38);

const _distanceCacheIndex = [0, 1, 2, 3, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1];
const _distanceCacheOffset = [0, 0, 0, 0, -1, 1, -2, 2, -3, 3, -1, 1, -2, 2, -3, 3];

/// `BrotliIsMostlyUTF8`: whether at least [minFraction] of
/// `data[pos:pos+length]` (masked) is valid UTF-8, NUL bytes excluded.
bool isMostlyUtf8(Uint8List data, int pos, int mask, int length, double minFraction) {
  var sizeUtf8 = 0;
  var i = 0;

  while (i < length) {
    final p = (pos + i) & mask;
    final size = length - i;
    final b0 = data[p];
    var bytesRead = 1;
    var isUtf8 = false;

    // `BrotliParseAsUTF8`.
    if ((b0 & 0x80) == 0 && b0 > 0) {
      isUtf8 = true;
    } else if (size > 1 &&
        (b0 & 0xE0) == 0xC0 &&
        (data[p + 1] & 0xC0) == 0x80 &&
        ((b0 & 0x1F) << 6 | (data[p + 1] & 0x3F)) > 0x7F) {
      bytesRead = 2;
      isUtf8 = true;
    } else if (size > 2 &&
        (b0 & 0xF0) == 0xE0 &&
        (data[p + 1] & 0xC0) == 0x80 &&
        (data[p + 2] & 0xC0) == 0x80 &&
        ((b0 & 0x0F) << 12 | (data[p + 1] & 0x3F) << 6 | (data[p + 2] & 0x3F)) > 0x7FF) {
      bytesRead = 3;
      isUtf8 = true;
    } else if (size > 3 &&
        (b0 & 0xF8) == 0xF0 &&
        (data[p + 1] & 0xC0) == 0x80 &&
        (data[p + 2] & 0xC0) == 0x80 &&
        (data[p + 3] & 0xC0) == 0x80) {
      final symbol = (b0 & 0x07) << 18 | (data[p + 1] & 0x3F) << 12 | (data[p + 2] & 0x3F) << 6 | (data[p + 3] & 0x3F);

      if (symbol > 0xFFFF && symbol <= 0x10FFFF) {
        bytesRead = 4;
        isUtf8 = true;
      }
    }

    i += bytesRead;

    if (isUtf8) {
      sizeUtf8 += bytesRead;
    }
  }

  return sizeUtf8 > minFraction * length;
}

/// `UTF8Position`.
int _utf8Position(int last, int c, int clamp) {
  if (c < 128) {
    // The next one is a first byte again.
    return 0;
  } else if (c >= 192) {
    // The next one is a second byte.
    return clamp < 1 ? clamp : 1;
  } else if (last < 0xE0) {
    // A sequence of two or three bytes is complete.
    return 0;
  }

  // The next one is a third byte.
  return clamp < 2 ? clamp : 2;
}

/// `DecideMultiByteStatsLevel`.
int _decideMultiByteStatsLevel(int pos, int length, int mask, Uint8List data) {
  final counts = [0, 0, 0];
  var maxUtf8 = 1;
  var lastC = 0;

  for (var i = 0; i < length; i++) {
    final c = data[(pos + i) & mask];
    counts[_utf8Position(lastC, c, 2)]++;
    lastC = c;
  }

  if (counts[2] < 500) {
    maxUtf8 = 1;
  }

  if (counts[1] + counts[2] < 25) {
    maxUtf8 = 0;
  }

  return maxUtf8;
}

/// `EstimateBitCostsForLiteralsUTF8`.
void _estimateBitCostsForLiteralsUtf8(int pos, int length, int mask, Uint8List data, Float32List cost, int costStart) {
  // 0 for single bytes, 1 for 2-byte UTF-8 and 2 for 3-byte UTF-8.
  final maxUtf8 = _decideMultiByteStatsLevel(pos, length, mask, data);
  const windowHalf = 495;
  final inWindow = min(windowHalf, length);
  final inWindowUtf8 = Int32List(3);
  final histogram = Int32List(3 * 256);

  // Bootstrap the histograms.
  var lastC = 0;
  var utf8Pos = 0;

  for (var i = 0; i < inWindow; i++) {
    final c = data[(pos + i) & mask];

    histogram[256 * utf8Pos + c]++;
    inWindowUtf8[utf8Pos]++;
    utf8Pos = _utf8Position(lastC, c, maxUtf8);
    lastC = c;
  }

  // The costs, with a sliding window.
  for (var i = 0; i < length; i++) {
    if (i >= windowHalf) {
      // Remove a byte in the past.
      final c = i < windowHalf + 1 ? 0 : data[(pos + i - windowHalf - 1) & mask];
      final lastC = i < windowHalf + 2 ? 0 : data[(pos + i - windowHalf - 2) & mask];
      final utf8Pos2 = _utf8Position(lastC, c, maxUtf8);

      histogram[256 * utf8Pos2 + data[(pos + i - windowHalf) & mask]]--;
      inWindowUtf8[utf8Pos2]--;
    }

    if (i + windowHalf < length) {
      // Add a byte in the future.
      final c = data[(pos + i + windowHalf - 1) & mask];
      final lastC = data[(pos + i + windowHalf - 2) & mask];
      final utf8Pos2 = _utf8Position(lastC, c, maxUtf8);

      histogram[256 * utf8Pos2 + data[(pos + i + windowHalf) & mask]]++;
      inWindowUtf8[utf8Pos2]++;
    }

    final c = i < 1 ? 0 : data[(pos + i - 1) & mask];
    final lastC = i < 2 ? 0 : data[(pos + i - 2) & mask];
    final utf8Pos = _utf8Position(lastC, c, maxUtf8);
    var histo = histogram[256 * utf8Pos + data[(pos + i) & mask]];
    const prologueLength = 2000;
    const multiplier = 0.35 / 2000;

    if (histo == 0) {
      histo = 1;
    }

    var litCost = fastLog2(inWindowUtf8[utf8Pos]) - fastLog2(histo);
    litCost += 0.02905;

    if (litCost < 1.0) {
      litCost *= 0.5;
      litCost += 0.5;
    }

    // The first bytes are made more expensive: it seems to help.
    if (i < prologueLength) {
      litCost += 0.35 + multiplier * i;
    }

    cost[costStart + i] = litCost;
  }
}

/// `BrotliEstimateBitCostsForLiterals`: the cost in bits of each literal of
/// `data[pos:pos+length]` (masked), from the histogram of the bytes around
/// it, in `cost[costStart:]`.
void estimateBitCostsForLiterals(int pos, int length, int mask, Uint8List data, Float32List cost, int costStart) {
  if (isMostlyUtf8(data, pos, mask, length, minUtf8Ratio)) {
    _estimateBitCostsForLiteralsUtf8(pos, length, mask, data, cost, costStart);
    return;
  }

  const windowHalf = 2000;
  var inWindow = min(windowHalf, length);
  final histogram = Int32List(256);

  // Bootstrap the histogram.
  for (var i = 0; i < inWindow; i++) {
    histogram[data[(pos + i) & mask]]++;
  }

  // The costs, with a sliding window.
  for (var i = 0; i < length; i++) {
    if (i >= windowHalf) {
      // Remove a byte in the past.
      histogram[data[(pos + i - windowHalf) & mask]]--;
      inWindow--;
    }

    if (i + windowHalf < length) {
      // Add a byte in the future.
      histogram[data[(pos + i + windowHalf) & mask]]++;
      inWindow++;
    }

    var histo = histogram[data[(pos + i) & mask]];

    if (histo == 0) {
      histo = 1;
    }

    var litCost = fastLog2(inWindow) - fastLog2(histo);
    litCost += 0.029;

    if (litCost < 1.0) {
      litCost *= 0.5;
      litCost += 0.5;
    }

    cost[costStart + i] = litCost;
  }
}

/// The matches of a position (`BackwardMatch`), as pairs of a distance and
/// `length << 5 | length code` (0 for the length itself).
final class MatchBuffer {
  MatchBuffer(int capacity) : data = Uint32List(2 * capacity);

  Uint32List data;

  /// Makes room for [count] matches.
  void ensureCapacity(int count) {
    if (data.length < 2 * count) {
      var capacity = data.length;

      while (capacity < 2 * count) {
        capacity *= 2;
      }

      data = Uint32List(capacity)..setAll(0, data);
    }
  }

  int distanceAt(int i) => data[2 * i];

  /// `BackwardMatchLength`.
  int lengthAt(int i) => data[2 * i + 1] >>> 5;

  /// `BackwardMatchLengthCode`.
  int lengthCodeAt(int i) {
    final code = data[2 * i + 1] & 31;
    return code != 0 ? code : lengthAt(i);
  }

  void set(int i, int distance, int lengthAndCode) {
    data[2 * i] = distance;
    data[2 * i + 1] = lengthAndCode;
  }

  void copy(int to, int from) => set(to, data[2 * from], data[2 * from + 1]);

  /// Copies the match at [from] in [other] to [to].
  void copyFrom(int to, MatchBuffer other, int from) => set(to, other.data[2 * from], other.data[2 * from + 1]);
}

/// `MergeMatches`: the [length1] matches of [source1] and the [length2] of
/// [source2], each sorted by length, written to [destination] from [start]
/// by length, then distance.
void _mergeMatches(
  MatchBuffer destination,
  int start,
  MatchBuffer source1,
  int length1,
  MatchBuffer source2,
  int length2,
) {
  var i1 = 0;
  var i2 = 0;
  var d = start;

  while (i1 < length1 && i2 < length2) {
    final l1 = source1.lengthAt(i1);
    final l2 = source2.lengthAt(i2);

    if (l1 < l2 || (l1 == l2 && source1.distanceAt(i1) < source2.distanceAt(i2))) {
      destination.copyFrom(d++, source1, i1++);
    } else {
      destination.copyFrom(d++, source2, i2++);
    }
  }

  while (i1 < length1) {
    destination.copyFrom(d++, source1, i1++);
  }

  while (i2 < length2) {
    destination.copyFrom(d++, source2, i2++);
  }
}

/// `HashToBinaryTree` (H10): for each hash of 4 bytes, a binary tree of the
/// positions whose next 128 bytes have that hash, sorted by those bytes,
/// and a max-heap of the positions.
final class BinaryTreeHasher extends Hasher {
  BinaryTreeHasher(int windowBits)
    : _windowMask = (1 << windowBits) - 1,
      _invalidPosition = 0x100000000 - ((1 << windowBits) - 1),
      _windowBits = windowBits;

  final int _windowMask;
  final int _windowBits;

  /// A position that marks no sequence (`invalid_pos_`).
  final int _invalidPosition;

  /// The last position of each hash: the root of its tree.
  final _buckets = Uint32List(1 << _bucketBits);

  /// The left and right children of each position (masked by the window).
  Uint32List? _forest;
  final _dictionaryMatches = Uint32List(maxStaticDictionaryMatchLength + 1);

  @override
  int get hashTypeLength => 4;

  @override
  int get storeLookahead => maxTreeCompLength;

  @override
  void prepare(bool oneShot, int inputSize, Uint8List data) {
    // As `HashMemAllocInBytes`, when the hasher is set up.
    if (_forest == null) {
      var numNodes = 1 << _windowBits;

      if (oneShot && inputSize < numNodes) {
        numNodes = inputSize;
      }

      _forest = Uint32List(2 * numNodes);
    }

    _buckets.fillRange(0, _buckets.length, _invalidPosition);
  }

  /// The longest match found by [_storeAndFindMatches].
  var _bestLength = 0;

  /// `StoreAndFindMatches`: stores [curIx] (when the 128 bytes after it are
  /// known), and appends to [matches], from [numMatches], the matches longer
  /// than [bestLength] found on the way, each longer than the previous one,
  /// and sets [_bestLength]. Returns the new number of matches.
  int _storeAndFindMatches(
    Uint8List data,
    int curIx,
    int mask,
    int maxLength,
    int maxBackward,
    int bestLength,
    MatchBuffer? matches,
    int numMatches,
  ) {
    final view = viewOf(data);
    final curIxMasked = curIx & mask;
    final maxCompLength = maxLength < maxTreeCompLength ? maxLength : maxTreeCompLength;
    final shouldRerootTree = maxLength >= maxTreeCompLength;
    final key = hash32(data, curIxMasked, _bucketBits);
    final buckets = _buckets;
    final forest = _forest!;
    final windowMask = _windowMask;
    var prevIx = buckets[key];
    // The forest index of the rightmost node of the left subtree of the new
    // root, and of the leftmost node of its right subtree.
    var nodeLeft = 2 * (curIx & windowMask);
    var nodeRight = nodeLeft + 1;
    // The match lengths of those nodes.
    var bestLengthLeft = 0;
    var bestLengthRight = 0;

    if (shouldRerootTree) {
      buckets[key] = curIx;
    }

    for (var depthRemaining = _maxTreeSearchDepth; ; depthRemaining--) {
      final backward = curIx - prevIx;
      final prevIxMasked = prevIx & mask;

      // A negative backward is a huge unsigned one in C.
      if (backward <= 0 || backward > maxBackward || depthRemaining == 0) {
        if (shouldRerootTree) {
          forest[nodeLeft] = _invalidPosition;
          forest[nodeRight] = _invalidPosition;
        }

        break;
      }

      final curLength = bestLengthLeft < bestLengthRight ? bestLengthLeft : bestLengthRight;
      final length =
          curLength +
          matchLengthWithin(data, view, curIxMasked + curLength, prevIxMasked + curLength, maxLength - curLength);

      if (matches != null && length > bestLength) {
        bestLength = length;
        matches.set(numMatches++, backward, length << 5);
      }

      if (length >= maxCompLength) {
        if (shouldRerootTree) {
          forest[nodeLeft] = forest[2 * (prevIx & windowMask)];
          forest[nodeRight] = forest[2 * (prevIx & windowMask) + 1];
        }

        break;
      }

      if (data[curIxMasked + length] > data[prevIxMasked + length]) {
        bestLengthLeft = length;

        if (shouldRerootTree) {
          forest[nodeLeft] = prevIx;
        }

        nodeLeft = 2 * (prevIx & windowMask) + 1;
        prevIx = forest[nodeLeft];
      } else {
        bestLengthRight = length;

        if (shouldRerootTree) {
          forest[nodeRight] = prevIx;
        }

        nodeRight = 2 * (prevIx & windowMask);
        prevIx = forest[nodeRight];
      }
    }

    _bestLength = bestLength;
    return numMatches;
  }

  /// `FindAllMatches`: the matches at [curIx], by increasing length, from
  /// the last bytes, the tree and the static dictionary, written to
  /// [matches] from [start]. Returns their number.
  int findAllMatches(
    Uint8List data,
    int mask,
    int curIx,
    int maxLength,
    int maxBackward,
    int dictionaryDistance,
    int maxDistance,
    int quality,
    MatchBuffer matches,
    int start,
  ) {
    final view = viewOf(data);
    final curIxMasked = curIx & mask;
    var numMatches = start;
    var bestLength = 1;
    final shortMatchMaxBackward = quality != 11 ? 16 : 64;
    final stop = curIx < shortMatchMaxBackward ? 0 : curIx - shortMatchMaxBackward;

    for (var i = curIx - 1; i > stop && bestLength <= 2; i--) {
      final backward = curIx - i;

      if (backward > maxBackward) {
        break;
      }

      final prevIx = i & mask;

      if (data[curIxMasked] != data[prevIx] || data[curIxMasked + 1] != data[prevIx + 1]) {
        continue;
      }

      final length = matchLengthWithin(data, view, prevIx, curIxMasked, maxLength);

      if (length > bestLength) {
        bestLength = length;
        matches.set(numMatches++, backward, length << 5);
      }
    }

    if (bestLength < maxLength) {
      numMatches = _storeAndFindMatches(data, curIx, mask, maxLength, maxBackward, bestLength, matches, numMatches);
      bestLength = _bestLength;
    }

    final dictionaryMatches = _dictionaryMatches..fillRange(0, maxStaticDictionaryMatchLength + 1, invalidMatch);
    final minLength = max(4, bestLength + 1);

    if (findAllStaticDictionaryMatches(data, curIxMasked, minLength, maxLength, dictionaryMatches)) {
      final maxLengthOfWords = min(maxStaticDictionaryMatchLength, maxLength);

      for (var l = minLength; l <= maxLengthOfWords; l++) {
        final dictionaryId = dictionaryMatches[l];

        if (dictionaryId < invalidMatch) {
          final distance = dictionaryDistance + (dictionaryId >>> 5) + 1;

          if (distance <= maxDistance) {
            final lengthCode = dictionaryId & 31;
            matches.set(numMatches++, distance, l << 5 | (l == lengthCode ? 0 : lengthCode));
          }
        }
      }
    }

    return numMatches - start;
  }

  @override
  void store(Uint8List data, int mask, int ix) {
    // The largest distance is the window size minus 16.
    _storeAndFindMatches(data, ix, mask, maxTreeCompLength, _windowMask - _windowGap + 1, 0, null, 0);
  }

  @override
  void storeRange(Uint8List data, int mask, int start, int end) {
    var i = start;
    var j = start;

    if (start + 63 <= end) {
      i = end - 63;
    }

    if (start + 512 <= i) {
      for (; j < i; j += 8) {
        store(data, mask, j);
      }
    }

    for (; i < end; i++) {
      store(data, mask, i);
    }
  }

  @override
  void stitchToPreviousBlock(int numBytes, int position, Uint8List ringBuffer, int mask) {
    if (numBytes >= hashTypeLength - 1 && position >= maxTreeCompLength) {
      // The last 127 positions of the previous block, whose 128 bytes needed
      // the current block.
      final iStart = position - maxTreeCompLength + 1;
      final iEnd = min(position, iStart + numBytes);

      for (var i = iStart; i < iEnd; i++) {
        // Not further back from the start of the next block than the window,
        // where the ring buffer may be overwritten.
        final gap = position - i > _windowGap - 1 ? position - i : _windowGap - 1;
        final maxBackward = _windowMask - gap;
        _storeAndFindMatches(ringBuffer, i, mask, maxTreeCompLength, maxBackward, 0, null, 0);
      }
    }
  }

  @override
  void findLongestMatch(
    EncoderDictionary dictionary,
    Uint8List data,
    int mask,
    Int32List distanceCache,
    int curIx,
    int maxLength,
    int maxBackward,
    int dictionaryDistance,
    int maxDistance,
    HasherSearchResult out,
  ) => throw UnsupportedError('H10 only finds all matches');
}

/// The nodes of the shortest path (`ZopfliNode`), as parallel arrays.
final class _Nodes {
  _Nodes(int size)
    : length = Uint32List(size),
      distance = Uint32List(size),
      dcodeInsertLength = Uint32List(size),
      cost = Float32List(size) {
    next = Uint32List.view(cost.buffer);
  }

  /// The copy length to get to the byte, and in the high 7 bits, how to
  /// rebuild its length code.
  final Uint32List length;
  final Uint32List distance;

  /// The number of literals before the copy, and in the high 5 bits, the
  /// distance short code plus 1 (or 0).
  final Uint32List dcodeInsertLength;

  /// A union in C: the smallest cost to get to the byte so far, then the
  /// node that gives the next distance of the cache (`shortcut`), then the
  /// offset to the next node of the path ([next]).
  final Float32List cost;
  late final Uint32List next;

  /// `BrotliInitZopfliNodes`.
  void init() {
    length.fillRange(0, length.length, 1);
    distance.fillRange(0, distance.length, 0);
    dcodeInsertLength.fillRange(0, dcodeInsertLength.length, 0);
    cost.fillRange(0, cost.length, _infinity);
  }

  int copyLength(int i) => length[i] & 0x1FFFFFF;

  int lengthCode(int i) => copyLength(i) + 9 - (length[i] >>> 25);

  int distanceCode(int i) {
    final shortCode = dcodeInsertLength[i] >>> 27;
    return shortCode == 0 ? distance[i] + numDistanceShortCodes - 1 : shortCode - 1;
  }

  int insertLength(int i) => dcodeInsertLength[i] & 0x7FFFFFF;

  int commandLength(int i) => copyLength(i) + insertLength(i);

  /// `UpdateZopfliNode`.
  void update(int pos, int startPos, int len, int lenCode, int dist, int shortCode, double nodeCost) {
    final i = pos + len;

    length[i] = len + (len + 9 - lenCode) * 0x2000000;
    distance[i] = dist;
    dcodeInsertLength[i] = shortCode * 0x8000000 + (pos - startPos);
    cost[i] = nodeCost;
  }
}

/// The cost model of the shortest path, from histograms (`ZopfliCostModel`).
final class _CostModel {
  _CostModel(this._distanceHistogramSize, this._numBytes)
    : _costDist = Float32List(_distanceHistogramSize),
      _literalCosts = Float32List(_numBytes + 2);

  final _costCmd = Float32List(numCommandSymbols);
  final Float32List _costDist;
  final int _distanceHistogramSize;

  /// The cumulative costs of the literals.
  final Float32List _literalCosts;
  double _minCostCmd = 0;
  final int _numBytes;

  /// `SetCost`: Shannon bits of each symbol, at least 1.
  static void _setCost(Uint32List histogram, int histogramSize, bool isLiteralHistogram, Float32List cost) {
    var sum = 0;

    for (var i = 0; i < histogramSize; i++) {
      sum += histogram[i];
    }

    final log2sum = _f32(fastLog2(sum));
    var missingSymbolSum = sum;

    if (!isLiteralHistogram) {
      for (var i = 0; i < histogramSize; i++) {
        if (histogram[i] == 0) {
          missingSymbolSum++;
        }
      }
    }

    final missingSymbolCost = _f32(_f32(fastLog2(missingSymbolSum)) + 2);

    for (var i = 0; i < histogramSize; i++) {
      if (histogram[i] == 0) {
        cost[i] = missingSymbolCost;
        continue;
      }

      cost[i] = log2sum - _f32(fastLog2(histogram[i]));

      if (cost[i] < 1) {
        cost[i] = 1;
      }
    }
  }

  /// The cumulative costs of the literals at [position], with the cost of
  /// each byte value in [costs], or of each literal if [ringBuffer] is null,
  /// with Kahan summation in single precision.
  void _accumulateLiteralCosts(Float32List costs, Uint8List? ringBuffer, int position, int mask) {
    final literalCosts = _literalCosts;
    var literalCarry = 0.0;

    literalCosts[0] = 0;

    for (var i = 0; i < _numBytes; i++) {
      final cost = ringBuffer == null ? costs[i] : costs[ringBuffer[(position + i) & mask]];

      literalCarry = _f32(literalCarry + cost);
      literalCosts[i + 1] = literalCosts[i] + literalCarry;
      literalCarry = _f32(literalCarry - _f32(literalCosts[i + 1] - literalCosts[i]));
    }
  }

  /// `ZopfliCostModelSetFromCommands`.
  void setFromCommands(
    int position,
    Uint8List ringBuffer,
    int mask,
    Commands commands,
    int start,
    int numCommands,
    int lastInsertLength,
  ) {
    final histogramLiteral = Uint32List(256);
    final histogramCmd = Uint32List(numCommandSymbols);
    final histogramDist = Uint32List(544);
    final costLiteral = Float32List(256);
    var pos = position - lastInsertLength;

    for (var i = start; i < start + numCommands; i++) {
      final insertLength = commands.insertLen[i];
      final copyLength = commands.copyLength(i);
      final distCode = commands.distPrefix[i] & 0x3FF;
      final cmdCode = commands.cmdPrefix[i];

      histogramCmd[cmdCode]++;

      if (cmdCode >= 128) {
        histogramDist[distCode]++;
      }

      for (var j = 0; j < insertLength; j++) {
        histogramLiteral[ringBuffer[(pos + j) & mask]]++;
      }

      pos += insertLength + copyLength;
    }

    _setCost(histogramLiteral, 256, true, costLiteral);
    _setCost(histogramCmd, numCommandSymbols, false, _costCmd);
    _setCost(histogramDist, _distanceHistogramSize, false, _costDist);

    var minCostCmd = _infinity;

    for (var i = 0; i < numCommandSymbols; i++) {
      if (_costCmd[i] < minCostCmd) {
        minCostCmd = _costCmd[i];
      }
    }

    _minCostCmd = minCostCmd;
    _accumulateLiteralCosts(costLiteral, ringBuffer, position, mask);
  }

  /// `ZopfliCostModelSetFromLiteralCosts`.
  void setFromLiteralCosts(int position, Uint8List ringBuffer, int mask) {
    final costs = Float32List(_numBytes);

    estimateBitCostsForLiterals(position, _numBytes, mask, ringBuffer, costs, 0);
    _accumulateLiteralCosts(costs, null, position, mask);

    for (var i = 0; i < numCommandSymbols; i++) {
      _costCmd[i] = fastLog2(11 + i);
    }

    for (var i = 0; i < _distanceHistogramSize; i++) {
      _costDist[i] = fastLog2(20 + i);
    }

    _minCostCmd = _f32(fastLog2(11));
  }

  /// `ZopfliCostModelGetLiteralCosts`.
  double literalCosts(int from, int to) => _f32(_literalCosts[to] - _literalCosts[from]);
}

/// The last copy length that has [copyCode], or [limit] if it is smaller.
int _lastLengthOfCopyCode(int copyCode, int limit) {
  if (copyCode >= copyBase.length - 1) {
    return limit;
  }

  final last = copyBase[copyCode + 1] - 1;

  return last < limit ? last : limit;
}

/// The 8 start positions of the smallest cost difference (`StartPosQueue`).
final class _StartPosQueue {
  final _pos = List<int>.filled(8, 0);
  final _distanceCache = Int32List(32);
  final _costdiff = Float32List(8);
  final _cost = Float32List(8);
  var _idx = 0;

  int get size => _idx < 8 ? _idx : 8;

  /// The slot of the [k]-th position.
  int slotAt(int k) => (k - _idx) & 7;

  void _swap(int a, int b) {
    final pos = _pos[a];
    final costdiff = _costdiff[a];
    final cost = _cost[a];

    _pos[a] = _pos[b];
    _costdiff[a] = _costdiff[b];
    _cost[a] = _cost[b];
    _pos[b] = pos;
    _costdiff[b] = costdiff;
    _cost[b] = cost;

    for (var i = 0; i < 4; i++) {
      final d = _distanceCache[4 * a + i];
      _distanceCache[4 * a + i] = _distanceCache[4 * b + i];
      _distanceCache[4 * b + i] = d;
    }
  }

  /// `StartPosQueuePush`.
  void push(int pos, Int32List distanceCache, double costdiff, double cost) {
    var offset = ~_idx & 7;

    _idx++;
    final length = size;

    _pos[offset] = pos;
    _costdiff[offset] = costdiff;
    _cost[offset] = cost;
    _distanceCache.setRange(4 * offset, 4 * offset + 4, distanceCache);

    // Restore the order: at most `length - 1` swaps.
    for (var i = 1; i < length; i++) {
      if (_costdiff[offset & 7] > _costdiff[(offset + 1) & 7]) {
        _swap(offset & 7, (offset + 1) & 7);
      }

      offset++;
    }
  }
}

/// The state of a shortest path search.
final class _Zopfli {
  _Zopfli({
    required this.quality,
    required this.windowBits,
    required this.dist,
    required this.ringBuffer,
    required this.mask,
    required this.blockStart,
    required this.numBytes,
    required this.startingDistanceCache,
    required this.nodes,
    required this.compoundDictionary,
  }) : maxBackwardLimit = (1 << windowBits) - _windowGap,
       gap = compoundDictionary?.size ?? 0,
       maxZopfliLength = quality <= 10 ? _maxZopfliLenQuality10 : _maxZopfliLenQuality11,
       maxIterations = quality <= 10 ? 1 : 5;

  final int quality;
  final int windowBits;
  final DistanceParams dist;
  final Uint8List ringBuffer;
  final int mask;

  /// The position of the first byte (`block_start` or `position` in C).
  final int blockStart;
  final int numBytes;
  final Int32List startingDistanceCache;
  final _Nodes nodes;

  /// The compound dictionary, and its size (`gap`), or 0 without one.
  final CompoundDictionary? compoundDictionary;
  final int gap;
  final int maxBackwardLimit;
  final int maxZopfliLength;
  final int maxIterations;
  late _CostModel model;
  late final ByteData _view = wideView(ringBuffer);
  final queue = _StartPosQueue();
  final _scratchCache = Int32List(4);

  /// `ComputeMinimumCopyLength`: the shortest copy that may improve the cost
  /// of a later position.
  int _computeMinimumCopyLength(double startCost, int pos) {
    // The smallest possible cost of reaching a later position.
    var minCost = startCost;
    var length = 2;
    var nextLengthBucket = 4;
    var nextLengthOffset = 10;
    final cost = nodes.cost;

    while (pos + length <= numBytes && cost[pos + length] <= minCost) {
      // Already reached at no more cost: no point in looking for lengths up
      // to this one.
      length++;

      if (length == nextLengthOffset) {
        // The next copy length code: one more extra bit.
        minCost = _f32(minCost + 1);
        nextLengthOffset += nextLengthBucket;
        nextLengthBucket *= 2;
      }
    }

    return length;
  }

  /// `ComputeDistanceShortcut`.
  int _computeDistanceShortcut(int pos) {
    final cLength = nodes.copyLength(pos);
    final iLength = nodes.insertLength(pos);
    final distance = nodes.distance[pos];

    // Distances past the start of the copy, or beyond the limit, plus the
    // size of the compound dictionary, are static dictionary references,
    // which don't change the last distances; nor does distance code 0.
    if (pos == 0) {
      return 0;
    } else if (distance + cLength <= blockStart + pos + gap &&
        distance <= maxBackwardLimit + gap &&
        nodes.distanceCode(pos) > 0) {
      return pos;
    }

    return nodes.next[pos - cLength - iLength];
  }

  /// `ComputeDistanceCache`: the last 4 distances at [pos], on the shortest
  /// path, into [_scratchCache].
  void _computeDistanceCache(int pos) {
    final out = _scratchCache;
    var idx = 0;
    var p = nodes.next[pos];

    while (idx < 4 && p > 0) {
      final iLength = nodes.insertLength(p);
      final cLength = nodes.copyLength(p);

      out[idx++] = nodes.distance[p];
      p = nodes.next[p - cLength - iLength];
    }

    for (var k = 0; idx < 4; idx++, k++) {
      out[idx] = startingDistanceCache[k];
    }
  }

  /// `EvaluateNode`: sets the shortcut of [pos], and queues it as a start
  /// position if it is eligible.
  void evaluateNode(int pos) {
    // Read first: the shortcut overwrites it.
    final nodeCost = nodes.cost[pos];

    nodes.next[pos] = _computeDistanceShortcut(pos);

    if (nodeCost <= model.literalCosts(0, pos)) {
      _computeDistanceCache(pos);
      queue.push(pos, _scratchCache, _f32(nodeCost - model.literalCosts(0, pos)), nodeCost);
    }
  }

  /// `UpdateNodes`: the costs of the copies from [pos], with the last
  /// distances and [numMatches] matches from [matchStart]. Returns the
  /// longest copy length.
  int updateNodes(int pos, int numMatches, MatchBuffer matches, int matchStart) {
    final ringBuffer = this.ringBuffer;
    final curIx = blockStart + pos;
    final curIxMasked = curIx & mask;
    final maxDistance = min(curIx, maxBackwardLimit);
    final dictionaryStart = min(curIx, maxBackwardLimit);
    final maxLength = numBytes - pos;
    final costCmd = model._costCmd;
    final costDist = model._costDist;
    final nodeCosts = nodes.cost;
    final queueDistanceCache = queue._distanceCache;
    final dictionaryLimit = dictionaryStart + gap;
    var result = 0;

    evaluateNode(pos);

    final slot0 = queue.slotAt(0);
    final minCost = _f32(_f32(queue._cost[slot0] + model._minCostCmd) + model.literalCosts(queue._pos[slot0], pos));
    final minLength = _computeMinimumCopyLength(minCost, pos);

    // The command start positions, by increasing cost difference.
    for (var k = 0; k < maxIterations && k < queue.size; k++) {
      final slot = queue.slotAt(k);
      final start = queue._pos[slot];
      final insCode = insertLengthCode(pos - start);
      final startCostdiff = queue._costdiff[slot];
      final baseCost = _f32(_f32(startCostdiff + insertExtra[insCode]) + model.literalCosts(0, pos));
      // Matches with the last distances from this start position.
      var bestLength = minLength - 1;

      // This loop runs 16 times for each start position, at every byte: what
      // doesn't change with `j` is taken out of it.
      final slotCache = 4 * slot;
      // The byte after the best length so far, and that length.
      var continuation = 0;
      var continuationLength = -1;

      for (var j = 0; j < numDistanceShortCodes && bestLength < maxLength; j++) {
        if (curIxMasked + bestLength > mask) {
          break;
        }

        final backward = queueDistanceCache[slotCache + _distanceCacheIndex[j]] + _distanceCacheOffset[j];
        var length = 0;

        // A negative backward is a huge unsigned one in C: a static
        // dictionary word to ignore.
        if (backward < 0 || backward > dictionaryLimit) {
          continue;
        }

        if (continuationLength != bestLength) {
          continuationLength = bestLength;
          continuation = ringBuffer[curIxMasked + bestLength];
        }

        if (backward <= maxDistance) {
          // Not 0: the position itself.
          if (backward == 0) {
            continue;
          }

          final prevIx = (curIx - backward) & mask;

          if (prevIx + bestLength > mask || continuation != ringBuffer[prevIx + bestLength]) {
            continue;
          }

          length = matchLengthWithin(ringBuffer, _view, prevIx, curIxMasked, maxLength);
        } else if (backward > dictionaryStart) {
          // In the compound dictionary, of size `gap`.
          final source = compoundDictionary!.source;
          final offset = dictionaryStart + gap - backward;
          final limit = gap - offset < maxLength ? gap - offset : maxLength;

          if (bestLength >= limit || continuation != source[offset + bestLength]) {
            continue;
          }

          length = matchLength(source, offset, ringBuffer, curIxMasked, limit);
        } else {
          // Addressable by a decoder, but not known here (only with a stream
          // offset, in C).
          continue;
        }

        final distCost = _f32(baseCost + costDist[j]);

        for (var l = bestLength + 1; l <= length;) {
          // The cost is the same for all the lengths of a copy length code.
          final copyCode = copyLengthCode(l);
          final cmdCode = combineLengthCodes(insCode, copyCode, j == 0);
          final cost = _f32(_f32((cmdCode < 128 ? baseCost : distCost) + copyExtra[copyCode]) + costCmd[cmdCode]);
          final last = _lastLengthOfCopyCode(copyCode, length);

          for (; l <= last; l++) {
            if (cost < nodeCosts[pos + l]) {
              nodes.update(pos, start, l, l, backward, j + 1, cost);
              result = max(result, l);
            }
          }

          bestLength = last;
        }
      }

      // Later on, only new last distance matches: the same distances from
      // other start positions help little.
      if (k >= 2) {
        continue;
      }

      // All the copy lengths at this position.
      var length = minLength;

      for (var j = 0; j < numMatches; j++) {
        final m = matchStart + j;
        final distance = matches.distanceAt(m);
        final isDictionaryMatch = distance > dictionaryStart + gap;
        // The last distances were all tried: the normal distance code.
        final distCode = distance + numDistanceShortCodes - 1;
        final distSymbol = distancePrefix(distCode, dist.numDirectCodes, dist.postfixBits);
        final distNumExtra = distSymbol >> 10;
        final distCost = _f32(_f32(baseCost + distNumExtra) + costDist[distSymbol & 0x3FF]);
        // All the copy lengths up to the longest one of this distance; only
        // the longest one for a dictionary word or a long enough match.
        final maxMatchLength = matches.lengthAt(m);

        if (length < maxMatchLength && (isDictionaryMatch || maxMatchLength > maxZopfliLength)) {
          length = maxMatchLength;
        }

        while (length <= maxMatchLength) {
          // The cost is the same for all the lengths of a copy length code,
          // and for those of a dictionary word, which has a single one.
          final lengthCode = isDictionaryMatch ? matches.lengthCodeAt(m) : length;
          final copyCode = copyLengthCode(lengthCode);
          final cmdCode = combineLengthCodes(insCode, copyCode, false);
          final cost = _f32(_f32(distCost + copyExtra[copyCode]) + costCmd[cmdCode]);
          final last = isDictionaryMatch ? maxMatchLength : _lastLengthOfCopyCode(copyCode, maxMatchLength);

          for (; length <= last; length++) {
            if (cost < nodeCosts[pos + length]) {
              nodes.update(pos, start, length, isDictionaryMatch ? lengthCode : length, distance, 0, cost);
              result = max(result, length);
            }
          }
        }
      }
    }

    return result;
  }

  /// `ComputeShortestPathFromNodes`: links the nodes of the shortest path,
  /// and returns its number of commands.
  int computeShortestPathFromNodes() {
    var index = numBytes;
    var numCommands = 0;

    while (nodes.insertLength(index) == 0 && nodes.length[index] == 1) {
      index--;
    }

    nodes.next[index] = _uint32Max;

    while (index != 0) {
      final length = nodes.commandLength(index);

      index -= length;
      nodes.next[index] = length;
      numCommands++;
    }

    return numCommands;
  }

  /// `BrotliZopfliCreateCommands`: the commands of the shortest path, from
  /// [start] in [commands].
  void createCommands(Int32List distanceCache, BackwardReferencesState state, Commands commands, int start) {
    var pos = 0;
    var offset = nodes.next[0];

    for (var i = 0; offset != _uint32Max; i++) {
      final next = pos + offset;
      final copyLength = nodes.copyLength(next);
      var insertLength = nodes.insertLength(next);

      pos += insertLength;
      offset = nodes.next[next];

      if (i == 0) {
        insertLength += state.lastInsertLength;
        state.lastInsertLength = 0;
      }

      final distance = nodes.distance[next];
      final lengthCode = nodes.lengthCode(next);
      final dictionaryStart = min(blockStart + pos, maxBackwardLimit);
      final isDictionary = distance > dictionaryStart + gap;
      final distCode = nodes.distanceCode(next);

      commands.init(start + i, dist, insertLength, copyLength, lengthCode - copyLength, distCode);

      if (!isDictionary && distCode > 0) {
        distanceCache
          ..[3] = distanceCache[2]
          ..[2] = distanceCache[1]
          ..[1] = distanceCache[0]
          ..[0] = distance;
      }

      state.numLiterals += insertLength;
      pos += copyLength;
    }

    state.lastInsertLength += numBytes - pos;
  }
}

/// `BrotliCreateZopfliBackwardReferences` (quality 10): the commands of the
/// shortest path of `ringBuffer[position:position+numBytes]`, appended to
/// [commands], with copies from the [compoundDictionary] too.
void createZopfliBackwardReferences(
  int numBytes,
  int position,
  Uint8List ringBuffer,
  int mask,
  int quality,
  int windowBits,
  DistanceParams dist,
  BinaryTreeHasher hasher,
  Int32List distanceCache,
  Commands commands,
  BackwardReferencesState state, {
  CompoundDictionary? compoundDictionary,
}) {
  final nodes = _Nodes(numBytes + 1)..init();
  final z = _Zopfli(
    quality: quality,
    windowBits: windowBits,
    dist: dist,
    ringBuffer: ringBuffer,
    mask: mask,
    blockStart: position,
    numBytes: numBytes,
    startingDistanceCache: distanceCache,
    nodes: nodes,
    compoundDictionary: compoundDictionary,
  );
  final start = state.numCommands;

  state.numCommands += _computeShortestPath(z, hasher);
  z.createCommands(distanceCache, state, commands, start);
}

/// `BrotliZopfliComputeShortestPath`.
int _computeShortestPath(_Zopfli z, BinaryTreeHasher hasher) {
  final numBytes = z.numBytes;
  final position = z.blockStart;
  final ringBuffer = z.ringBuffer;
  final mask = z.mask;
  final maxBackwardLimit = z.maxBackwardLimit;
  final maxZopfliLength = z.maxZopfliLength;
  final matches = MatchBuffer(2 * (_maxNumMatchesH10 + 64));
  final storeEnd = numBytes >= maxTreeCompLength ? position + numBytes - maxTreeCompLength + 1 : position;
  final nodes = z.nodes;
  final compoundDictionary = z.compoundDictionary;
  final gap = z.gap;
  // With a compound dictionary, the matches of the hasher and of the
  // dictionary are merged.
  final lzMatches = compoundDictionary == null ? matches : MatchBuffer(2 * (_maxNumMatchesH10 + 64));
  final cdMatches = MatchBuffer(compoundDictionary == null ? 0 : maxCompoundDictionaryMatches);

  nodes.length[0] = 0;
  nodes.cost[0] = 0;
  z.model = _CostModel(z.dist.alphabetSizeLimit, numBytes)..setFromLiteralCosts(position, ringBuffer, mask);

  for (var i = 0; i + hasher.hashTypeLength - 1 < numBytes; i++) {
    final pos = position + i;
    final maxDistance = min(pos, maxBackwardLimit);
    final dictionaryStart = min(pos, maxBackwardLimit);
    var numMatches = hasher.findAllMatches(
      ringBuffer,
      mask,
      pos,
      numBytes - i,
      maxDistance,
      dictionaryStart + gap,
      z.dist.maxDistance,
      z.quality,
      lzMatches,
      0,
    );

    if (compoundDictionary != null) {
      final cdCount = compoundDictionary.findAllMatches(
        ringBuffer,
        mask,
        pos,
        compoundDictionaryMinLength,
        numBytes - i,
        dictionaryStart,
        z.dist.maxDistance,
        cdMatches,
        0,
        maxCompoundDictionaryMatches,
      );

      _mergeMatches(matches, 0, cdMatches, cdCount, lzMatches, numMatches);
      numMatches += cdCount;
    }

    if (numMatches > 0 && matches.lengthAt(numMatches - 1) > maxZopfliLength) {
      matches.copy(0, numMatches - 1);
      numMatches = 1;
    }

    var skip = z.updateNodes(i, numMatches, matches, 0);

    if (skip < _longCopyQuickStep) {
      skip = 0;
    }

    if (numMatches == 1 && matches.lengthAt(0) > maxZopfliLength) {
      skip = max(matches.lengthAt(0), skip);
    }

    if (skip > 1) {
      // Add the end of the copy to the hasher.
      hasher.storeRange(ringBuffer, mask, pos + 1, min(pos + skip, storeEnd));
      skip--;

      while (skip > 0) {
        i++;

        if (i + hasher.hashTypeLength - 1 >= numBytes) {
          break;
        }

        z.evaluateNode(i);
        skip--;
      }
    }
  }

  return z.computeShortestPathFromNodes();
}

/// `ZopfliIterate`: a shortest path search with the matches found already.
int _iterate(_Zopfli z, Uint32List numMatches, MatchBuffer matches) {
  final numBytes = z.numBytes;
  final nodes = z.nodes;
  var curMatchPos = 0;

  nodes.length[0] = 0;
  nodes.cost[0] = 0;

  for (var i = 0; i + 3 < numBytes; i++) {
    var skip = z.updateNodes(i, numMatches[i], matches, curMatchPos);

    if (skip < _longCopyQuickStep) {
      skip = 0;
    }

    curMatchPos += numMatches[i];

    if (numMatches[i] == 1 && matches.lengthAt(curMatchPos - 1) > z.maxZopfliLength) {
      skip = max(matches.lengthAt(curMatchPos - 1), skip);
    }

    if (skip > 1) {
      skip--;

      while (skip > 0) {
        i++;

        if (i + 3 >= numBytes) {
          break;
        }

        z.evaluateNode(i);
        curMatchPos += numMatches[i];
        skip--;
      }
    }
  }

  return z.computeShortestPathFromNodes();
}

/// `BrotliCreateHqZopfliBackwardReferences` (quality 11): two shortest path
/// searches, the second with the costs of the commands of the first, with
/// copies from the [compoundDictionary] too.
void createHqZopfliBackwardReferences(
  int numBytes,
  int position,
  Uint8List ringBuffer,
  int mask,
  int windowBits,
  DistanceParams dist,
  BinaryTreeHasher hasher,
  Int32List distanceCache,
  Commands commands,
  BackwardReferencesState state, {
  CompoundDictionary? compoundDictionary,
}) {
  const quality = 11;
  final maxBackwardLimit = (1 << windowBits) - _windowGap;
  final numMatches = Uint32List(numBytes);
  final matches = MatchBuffer(4 * numBytes > 16 ? 4 * numBytes : 16);
  final storeEnd = numBytes >= maxTreeCompLength ? position + numBytes - maxTreeCompLength + 1 : position;
  var curMatchPos = 0;
  final gap = compoundDictionary?.size ?? 0;
  // With a compound dictionary, the matches of the hasher and of the
  // dictionary are merged.
  final lzMatches = MatchBuffer(compoundDictionary == null ? 0 : 2 * (_maxNumMatchesH10 + 64));
  final cdMatches = MatchBuffer(compoundDictionary == null ? 0 : maxCompoundDictionaryMatches);

  for (var i = 0; i + hasher.hashTypeLength - 1 < numBytes; i++) {
    final pos = position + i;
    final maxDistance = min(pos, maxBackwardLimit);
    final dictionaryStart = min(pos, maxBackwardLimit);
    final maxLength = numBytes - i;

    // Enough free slots.
    matches.ensureCapacity(
      curMatchPos + _maxNumMatchesH10 + (compoundDictionary == null ? 0 : maxCompoundDictionaryMatches),
    );

    var numFoundMatches = hasher.findAllMatches(
      ringBuffer,
      mask,
      pos,
      maxLength,
      maxDistance,
      dictionaryStart + gap,
      dist.maxDistance,
      quality,
      compoundDictionary == null ? matches : lzMatches,
      compoundDictionary == null ? curMatchPos : 0,
    );

    if (compoundDictionary != null) {
      final cdCount = compoundDictionary.findAllMatches(
        ringBuffer,
        mask,
        pos,
        compoundDictionaryMinLength,
        maxLength,
        dictionaryStart,
        dist.maxDistance,
        cdMatches,
        0,
        maxCompoundDictionaryMatches,
      );

      _mergeMatches(matches, curMatchPos, cdMatches, cdCount, lzMatches, numFoundMatches);
      numFoundMatches += cdCount;
    }

    final curMatchEnd = curMatchPos + numFoundMatches;

    numMatches[i] = numFoundMatches;

    if (numFoundMatches > 0) {
      final matchLength = matches.lengthAt(curMatchEnd - 1);

      if (matchLength > _maxZopfliLenQuality11) {
        final skip = matchLength - 1;

        matches.copy(curMatchPos++, curMatchEnd - 1);
        numMatches[i] = 1;
        // Add the end of the copy to the hasher.
        hasher.storeRange(ringBuffer, mask, pos + 1, min(pos + matchLength, storeEnd));
        numMatches.fillRange(i + 1, i + 1 + skip, 0);
        i += skip;
      } else {
        curMatchPos = curMatchEnd;
      }
    }
  }

  final origNumLiterals = state.numLiterals;
  final origLastInsertLength = state.lastInsertLength;
  final origDistanceCache = Int32List.fromList(distanceCache.sublist(0, 4));
  final origNumCommands = state.numCommands;
  final nodes = _Nodes(numBytes + 1);
  final z = _Zopfli(
    quality: quality,
    windowBits: windowBits,
    dist: dist,
    ringBuffer: ringBuffer,
    mask: mask,
    blockStart: position,
    numBytes: numBytes,
    startingDistanceCache: distanceCache,
    nodes: nodes,
    compoundDictionary: compoundDictionary,
  )..model = _CostModel(dist.alphabetSizeLimit, numBytes);

  for (var i = 0; i < 2; i++) {
    nodes.init();

    if (i == 0) {
      z.model.setFromLiteralCosts(position, ringBuffer, mask);
    } else {
      z.model.setFromCommands(
        position,
        ringBuffer,
        mask,
        commands,
        origNumCommands,
        state.numCommands - origNumCommands,
        origLastInsertLength,
      );
    }

    state
      ..numCommands = origNumCommands
      ..numLiterals = origNumLiterals
      ..lastInsertLength = origLastInsertLength;
    distanceCache.setRange(0, 4, origDistanceCache);
    z.queue._idx = 0;
    state.numCommands += _iterate(z, numMatches, matches);
    z.createCommands(distanceCache, state, commands, origNumCommands);
  }
}
