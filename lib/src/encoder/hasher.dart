// The hashers of the general encoder, which find backward references, ported
// from c/enc/hash.h and the c/enc/hash_*_inc.h templates of the reference
// encoder.
//
// Positions and distances are `size_t` in C, and some subtractions there wrap
// around; here, the comparisons that depend on it are made explicit.
//
// ignore_for_file: public_member_api_docs

import 'dart:typed_data';

import 'fast_log.dart';
import 'hash.dart';
import 'static_dictionary.dart';

const literalByteScore = 135;
const distanceBitPenalty = 30;

/// `BROTLI_SCORE_BASE` with a 64-bit `size_t`, so that a score is positive
/// after the largest penalty.
const scoreBase = distanceBitPenalty * 8 * 8;

/// `BackwardReferenceScore`.
int backwardReferenceScore(int copyLength, int backwardReferenceOffset) =>
    scoreBase + literalByteScore * copyLength - distanceBitPenalty * log2FloorNonZero(backwardReferenceOffset);

/// `BackwardReferenceScoreUsingLastDistance`.
int backwardReferenceScoreUsingLastDistance(int copyLength) => literalByteScore * copyLength + scoreBase + 15;

/// `BackwardReferencePenaltyUsingLastDistance`.
int backwardReferencePenaltyUsingLastDistance(int distanceShortCode) =>
    39 + ((0x1CA10 >> (distanceShortCode & 0xE)) & 0xE);

/// The best match found so far (`HasherSearchResult`).
final class HasherSearchResult {
  int len = 0;
  int distance = 0;
  int score = 0;

  /// The length code minus [len], for dictionary words cut short.
  int lenCodeDelta = 0;

  void copyFrom(HasherSearchResult other) {
    len = other.len;
    distance = other.distance;
    score = other.score;
    lenCodeDelta = other.lenCodeDelta;
  }
}

/// The number of equal bytes at `s1[p1]` and `s2[p2]`, up to [limit].
int matchLength(Uint8List s1, int p1, Uint8List s2, int p2, int limit) {
  var matched = 0;

  while (matched < limit && s1[p1 + matched] == s2[p2 + matched]) {
    matched++;
  }

  return matched;
}

/// [matchLength] of two positions of [data], whose [view] compares 8 bytes at
/// once where [hasWideLoads] (`FindMatchLengthWithLimit`).
int matchLengthWithin(Uint8List data, ByteData view, int p1, int p2, int limit) {
  var matched = 0;

  if (hasWideLoads) {
    for (; matched + 8 <= limit; matched += 8) {
      final difference = view.getUint64(p1 + matched, Endian.little) ^ view.getUint64(p2 + matched, Endian.little);

      if (difference != 0) {
        // Its lowest bit set is in the first byte that differs.
        return matched + (((difference & -difference).bitLength - 1) >> 3);
      }
    }
  }

  while (matched < limit && data[p1 + matched] == data[p2 + matched]) {
    matched++;
  }

  return matched;
}

/// `PrepareDistanceCache`: adds variations of the last two distances after
/// the first four.
void extendDistanceCache(Int32List distanceCache, int numDistances) {
  if (numDistances > 4) {
    final lastDistance = distanceCache[0];

    distanceCache
      ..[4] = lastDistance - 1
      ..[5] = lastDistance + 1
      ..[6] = lastDistance - 2
      ..[7] = lastDistance + 2
      ..[8] = lastDistance - 3
      ..[9] = lastDistance + 3;

    if (numDistances > 10) {
      final nextLastDistance = distanceCache[1];

      distanceCache
        ..[10] = nextLastDistance - 1
        ..[11] = nextLastDistance + 1
        ..[12] = nextLastDistance - 2
        ..[13] = nextLastDistance + 2
        ..[14] = nextLastDistance - 3
        ..[15] = nextLastDistance + 3;
    }
  }
}

/// Whether a cached [distance] (an `int` in C, used as a `size_t`) refers to
/// a position before [position]: `position - distance < position` in C.
bool isBackwardDistance(int distance, int position) => distance > 0 && distance <= position;

/// A hasher (`Hasher` and its `HashLongestMatch*`/`HashForgetfulChain`
/// variants).
abstract base class Hasher {
  /// The number of bytes hashed.
  int get hashTypeLength;

  /// The number of bytes needed after a position to store it.
  int get storeLookahead;

  int dictNumLookups = 0;
  int dictNumMatches = 0;

  /// The data that [_view] is a view of.
  Uint8List? _viewed;
  ByteData _view = wideView(Uint8List(0));

  /// [wideView] of [data], which is the same list in most calls.
  ByteData viewOf(Uint8List data) {
    if (identical(data, _viewed)) {
      return _view;
    }

    _viewed = data;
    return _view = wideView(data);
  }

  void prepare(bool oneShot, int inputSize, Uint8List data);

  void store(Uint8List data, int mask, int ix);

  void storeRange(Uint8List data, int mask, int start, int end) {
    for (var i = start; i < end; i++) {
      store(data, mask, i);
    }
  }

  /// Stores the last three positions of the previous block, whose hashes
  /// needed the current block.
  void stitchToPreviousBlock(int numBytes, int position, Uint8List ringBuffer, int mask) {
    if (numBytes >= hashTypeLength - 1 && position >= 3) {
      store(ringBuffer, mask, position - 3);
      store(ringBuffer, mask, position - 2);
      store(ringBuffer, mask, position - 1);
    }
  }

  void prepareDistanceCache(Int32List distanceCache) {}

  /// Finds the longest match of `data[curIx & mask]`, up to [maxLength] bytes
  /// and [maxBackward] back, writes it to [out] if it scores better, and
  /// stores [curIx].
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
  );

  /// `TestStaticDictionaryItem`.
  bool _testStaticDictionaryItem(
    EncoderDictionary dictionary,
    int length,
    int wordIndex,
    Uint8List data,
    int position,
    int maxLength,
    int maxBackward,
    int maxDistance,
    HasherSearchResult out,
  ) {
    if (length > maxLength) {
      return false;
    }

    final offset = dictionary.offsetByLength(length) + length * wordIndex;
    final matched = matchLength(data, position, dictionary.data, offset, length);

    if (matched + EncoderDictionary.cutoffTransformsCount <= length || matched == 0) {
      return false;
    }

    final cut = length - matched;
    final transformId = (cut << 2) + EncoderDictionary.cutoffTransform(cut);
    final backward = maxBackward + 1 + wordIndex + (transformId << dictionary.sizeBitsByLength(length));

    if (backward > maxDistance) {
      return false;
    }

    final score = backwardReferenceScore(matched, backward);

    if (score < out.score) {
      return false;
    }

    out
      ..len = matched
      ..lenCodeDelta = length - matched
      ..distance = backward
      ..score = score;
    return true;
  }

  /// `SearchInStaticDictionary`.
  void searchInStaticDictionary(
    EncoderDictionary dictionary,
    Uint8List data,
    int position,
    int maxLength,
    int maxBackward,
    int maxDistance,
    HasherSearchResult out,
    bool shallow,
  ) {
    if (dictNumMatches < (dictNumLookups >> 7)) {
      return;
    }

    var key = hash32(data, position, 14) << 1;

    for (var i = 0; i < (shallow ? 1 : 2); i++, key++) {
      dictNumLookups++;

      final length = dictionary.hashTableLengths[key];

      if (length != 0 &&
          _testStaticDictionaryItem(
            dictionary,
            length,
            dictionary.hashTableWords[key],
            data,
            position,
            maxLength,
            maxBackward,
            maxDistance,
            out,
          )) {
        dictNumMatches++;
      }
    }
  }
}

/// `HashLongestMatchQuickly` (H2, H3, H4 and H54): a hash table of the
/// positions of the 5 or 7 bytes there, each in one of a few slots.
final class QuicklyHasher extends Hasher {
  QuicklyHasher({
    required this.bucketBits,
    required this.sweepBits,
    required this.hashLength,
    required this.useDictionary,
  }) : _buckets = Uint32List(1 << bucketBits);

  /// H2.
  QuicklyHasher.h2() : this(bucketBits: 16, sweepBits: 0, hashLength: 5, useDictionary: true);

  /// H3.
  QuicklyHasher.h3() : this(bucketBits: 16, sweepBits: 1, hashLength: 5, useDictionary: false);

  /// H4.
  QuicklyHasher.h4() : this(bucketBits: 17, sweepBits: 2, hashLength: 5, useDictionary: true);

  /// H54.
  QuicklyHasher.h54() : this(bucketBits: 20, sweepBits: 2, hashLength: 7, useDictionary: false);

  final int bucketBits;
  final int sweepBits;
  final int hashLength;
  final bool useDictionary;
  final Uint32List _buckets;

  int get _bucketMask => (1 << bucketBits) - 1;
  int get _sweep => 1 << sweepBits;
  int get _sweepMask => (_sweep - 1) << 3;

  @override
  int get hashTypeLength => 8;

  @override
  int get storeLookahead => 8;

  int _hashBytes(Uint8List data, int p) => hash64(data, p, hashLength, bucketBits);

  /// [_hashBytes], from the 8 bytes at [p] where [hasWideLoads]: positions
  /// are only hashed where 8 bytes follow ([hashTypeLength]).
  int _hash(Uint8List data, ByteData view, int p) => hasWideLoads
      ? ((view.getUint64(p, Endian.little) << (64 - 8 * hashLength)) * hashMul64) >>> (64 - bucketBits)
      : hash64(data, p, hashLength, bucketBits);

  @override
  void prepare(bool oneShot, int inputSize, Uint8List data) {
    // Partial preparation is 100 times slower (per socket).
    final partialPrepareThreshold = (1 << bucketBits) >> 5;

    if (oneShot && inputSize <= partialPrepareThreshold) {
      for (var i = 0; i < inputSize; i++) {
        final key = _hashBytes(data, i);

        if (_sweep == 1) {
          _buckets[key] = 0;
        } else {
          for (var j = 0; j < _sweep; j++) {
            _buckets[(key + (j << 3)) & _bucketMask] = 0;
          }
        }
      }
    } else {
      _buckets.fillRange(0, _buckets.length, 0);
    }
  }

  @override
  void store(Uint8List data, int mask, int ix) => storeRange(data, mask, ix, ix + 1);

  @override
  void storeRange(Uint8List data, int mask, int start, int end) {
    final view = viewOf(data);
    final buckets = _buckets;

    if (_sweep == 1) {
      for (var ix = start; ix < end; ix++) {
        buckets[_hash(data, view, ix & mask)] = ix;
      }
    } else {
      final sweepMask = _sweepMask;
      final bucketMask = _bucketMask;

      for (var ix = start; ix < end; ix++) {
        // Wiggle the value within the bucket sweep range.
        buckets[(_hash(data, view, ix & mask) + (ix & sweepMask)) & bucketMask] = ix;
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
  ) {
    final view = viewOf(data);
    final buckets = _buckets;
    final bestLenIn = out.len;
    final curIxMasked = curIx & mask;
    var compareChar = data[curIxMasked + bestLenIn];
    final key = _hash(data, view, curIxMasked);
    final minScore = out.score;
    var bestScore = out.score;
    var bestLen = bestLenIn;
    final cachedBackward = distanceCache[0];

    out.lenCodeDelta = 0;

    if (isBackwardDistance(cachedBackward, curIx)) {
      final prevIx = (curIx - cachedBackward) & mask;

      if (compareChar == data[prevIx + bestLen]) {
        final len = matchLengthWithin(data, view, prevIx, curIxMasked, maxLength);

        if (len >= 4) {
          final score = backwardReferenceScoreUsingLastDistance(len);

          if (bestScore < score) {
            out
              ..len = len
              ..distance = cachedBackward
              ..score = score;

            if (_sweep == 1) {
              buckets[key] = curIx;
              return;
            }

            bestLen = len;
            bestScore = score;
            compareChar = data[curIxMasked + len];
          }
        }
      }
    }

    if (_sweep == 1) {
      // A single slot to look at.
      var prevIx = buckets[key];
      buckets[key] = curIx;

      final backward = curIx - prevIx;

      prevIx &= mask;

      if (compareChar != data[prevIx + bestLenIn]) {
        return;
      }

      if (backward <= 0 || backward > maxBackward) {
        return;
      }

      final len = matchLengthWithin(data, view, prevIx, curIxMasked, maxLength);

      if (len >= 4) {
        final score = backwardReferenceScore(len, backward);

        if (bestScore < score) {
          out
            ..len = len
            ..distance = backward
            ..score = score;
          return;
        }
      }
    } else {
      final sweep = _sweep;
      final bucketMask = _bucketMask;
      final keyOut = (key + (((curIx & _sweepMask) >> 3) << 3)) & bucketMask;

      for (var i = 0; i < sweep; i++) {
        var prevIx = buckets[(key + (i << 3)) & bucketMask];
        final backward = curIx - prevIx;

        prevIx &= mask;

        if (compareChar != data[prevIx + bestLen]) {
          continue;
        }

        if (backward <= 0 || backward > maxBackward) {
          continue;
        }

        final len = matchLengthWithin(data, view, prevIx, curIxMasked, maxLength);

        if (len >= 4) {
          final score = backwardReferenceScore(len, backward);

          if (bestScore < score) {
            bestLen = len;
            out.len = len;
            compareChar = data[curIxMasked + len];
            bestScore = score;
            out
              ..score = score
              ..distance = backward;
          }
        }
      }

      if (useDictionary && minScore == out.score) {
        searchInStaticDictionary(dictionary, data, curIxMasked, maxLength, dictionaryDistance, maxDistance, out, true);
      }

      buckets[keyOut] = curIx;
      return;
    }

    if (useDictionary && minScore == out.score) {
      searchInStaticDictionary(dictionary, data, curIxMasked, maxLength, dictionaryDistance, maxDistance, out, true);
    }
  }
}

/// `HashLongestMatch` (H5), `HashLongestMatch64` (H6), and their variants with
/// tags (H58, H68: `hash_longest_match*_simd_inc.h`): for each hash bucket, a
/// ring buffer of the last `1 << blockBits` positions.
final class LongestMatchHasher extends Hasher {
  LongestMatchHasher({
    required this.bucketBits,
    required this.blockBits,
    required this.numLastDistancesToCheck,
    required this.is64,
    required this.hasTags,
  }) : _num = Uint16List(1 << bucketBits),
       _buckets = Uint32List((1 << bucketBits) << blockBits),
       _tags = hasTags ? Uint8List((1 << bucketBits) << blockBits) : Uint8List(0);

  final int bucketBits;
  final int blockBits;
  final int numLastDistancesToCheck;

  /// Whether the hash is of 5 bytes with a 64-bit multiplier (H6, H68),
  /// rather than of 4 bytes (H5, H58).
  final bool is64;

  /// Whether a tag of 8 more bits of the hash is kept with each position, to
  /// skip most candidates quickly (H58, H68). [_num] then counts down from
  /// 65535.
  final bool hasTags;

  final Uint16List _num;
  final Uint32List _buckets;
  final Uint8List _tags;

  int get _blockSize => 1 << blockBits;
  int get _blockMask => _blockSize - 1;

  @override
  int get hashTypeLength => is64 ? 8 : 4;

  @override
  int get storeLookahead => is64 ? 8 : 4;

  /// The hash, with the tag in its low 8 bits for [hasTags].
  int _hashBytes(Uint8List data, int p) {
    final bits = hasTags ? bucketBits + 8 : bucketBits;
    return is64 ? hash64(data, p, 5, bits) : hash32(data, p, bits);
  }

  /// [_hashBytes], given the 4 bytes at [p].
  int _hashFrom(Uint8List data, int p, int first4) {
    final bits = hasTags ? bucketBits + 8 : bucketBits;

    if (!is64) {
      return mul32(first4, hashMul32) >>> (32 - bits);
    }

    if (hasWideLoads) {
      return (((first4 | (data[p + 4] << 32)) << 24) * hashMul64) >>> (64 - bits);
    }

    return hash64(data, p, 5, bits);
  }

  @override
  void prepare(bool oneShot, int inputSize, Uint8List data) {
    final empty = hasTags ? 65535 : 0;
    // Partial preparation is 100 times slower (per socket).
    final partialPrepareThreshold = (1 << bucketBits) >> 6;

    if (oneShot && inputSize <= partialPrepareThreshold) {
      for (var i = 0; i < inputSize; i++) {
        final hash = _hashBytes(data, i);
        _num[hasTags ? hash >> 8 : hash] = empty;
      }
    } else {
      _num.fillRange(0, _num.length, empty);
    }
  }

  @override
  void store(Uint8List data, int mask, int ix) => storeRange(data, mask, ix, ix + 1);

  @override
  void storeRange(Uint8List data, int mask, int start, int end) {
    final view = viewOf(data);
    final num = _num;
    final buckets = _buckets;
    final blockBits = this.blockBits;
    final blockMask = _blockMask;

    if (hasTags) {
      final tags = _tags;

      for (var ix = start; ix < end; ix++) {
        final p = ix & mask;
        final hash = _hashFrom(data, p, wideLoad32(data, view, p));
        final key = hash >> 8;
        final count = num[key];
        final offset = (count & blockMask) + (key << blockBits);

        num[key] = count - 1;
        buckets[offset] = ix;
        tags[offset] = hash & 0xFF;
      }
    } else {
      for (var ix = start; ix < end; ix++) {
        final p = ix & mask;
        final hash = _hashFrom(data, p, wideLoad32(data, view, p));
        final count = num[hash];

        num[hash] = count + 1;
        buckets[(count & blockMask) + (hash << blockBits)] = ix;
      }
    }
  }

  @override
  void prepareDistanceCache(Int32List distanceCache) => extendDistanceCache(distanceCache, numLastDistancesToCheck);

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
  ) {
    final view = viewOf(data);
    final hasTags = this.hasTags;
    final is64 = this.is64;
    final curIxMasked = curIx & mask;
    // Don't accept a short copy from far away.
    final minScore = out.score;
    var bestScore = out.score;
    var bestLen = out.len;
    final first4 = wideLoad32(data, view, curIxMasked);
    final hash = _hashFrom(data, curIxMasked, first4);
    final key = hasTags ? hash >> 8 : hash;
    final bucket = key << blockBits;

    out
      ..len = 0
      ..lenCodeDelta = 0;

    // Try the last distances first.
    for (var i = 0; i < numLastDistancesToCheck; i++) {
      final backward = distanceCache[i];

      if (!isBackwardDistance(backward, curIx) || backward > maxBackward) {
        continue;
      }

      final prevIx = (curIx - backward) & mask;

      if (curIxMasked + bestLen > mask) {
        break;
      }

      if (prevIx + bestLen > mask || data[curIxMasked + bestLen] != data[prevIx + bestLen]) {
        continue;
      }

      final len = matchLengthWithin(data, view, prevIx, curIxMasked, maxLength);

      if (len >= 3 || (len == 2 && i < 2)) {
        var score = backwardReferenceScoreUsingLastDistance(len);

        if (bestScore < score) {
          if (i != 0) {
            score -= backwardReferencePenaltyUsingLastDistance(i);
          }

          if (bestScore < score) {
            bestScore = score;
            bestLen = len;
            out
              ..len = bestLen
              ..distance = backward
              ..score = bestScore;
          }
        }
      }
    }

    // Matches of at least 4 bytes: compare 4 bytes ending at bestLen + 1.
    if (bestLen < 3) {
      bestLen = 3;
    }

    final nums = _num;
    final num = nums[key];
    final blockMask = _blockMask;
    final buckets = _buckets;
    final tags = _tags;
    final tag = hash & 0xFF;
    // The slots are visited from the newest: with tags, only the `65535 - num`
    // that were set, in the bit order of `GetMatchingTagMask`.
    final used = hasTags ? (65535 - num) & 0xFFFF : num;
    final count = _blockSize < used ? _blockSize : used;
    final head = hasTags ? num + 1 : num - 1;

    // Nothing is compared past the end of the data.
    if (curIxMasked + bestLen <= mask) {
      // The 4 bytes that a longer match must have, ending after `bestLen`.
      var last4 = wideLoad32(data, view, curIxMasked + bestLen - 3);

      for (var k = 0; k < count; k++) {
        final slot = bucket + ((hasTags ? head + k : head - k) & blockMask);

        if (hasTags && tags[slot] != tag) {
          continue;
        }

        var prevIx = buckets[slot];
        final backward = curIx - prevIx;

        if (backward < 0 || backward > maxBackward) {
          break;
        }

        prevIx &= mask;

        if (prevIx + bestLen > mask || last4 != wideLoad32(data, view, prevIx + bestLen - 3)) {
          continue;
        }

        int len;

        if (is64) {
          if (first4 != wideLoad32(data, view, prevIx)) {
            continue;
          }

          len = matchLengthWithin(data, view, prevIx + 4, curIxMasked + 4, maxLength - 4) + 4;
        } else {
          len = matchLengthWithin(data, view, prevIx, curIxMasked, maxLength);

          if (len < 4) {
            continue;
          }
        }

        final score = backwardReferenceScore(len, backward);

        if (bestScore < score) {
          bestScore = score;
          bestLen = len;
          out
            ..len = bestLen
            ..distance = backward
            ..score = bestScore;

          if (curIxMasked + bestLen > mask) {
            break;
          }

          last4 = wideLoad32(data, view, curIxMasked + bestLen - 3);
        }
      }
    }

    buckets[bucket + (num & blockMask)] = curIx;

    if (hasTags) {
      tags[bucket + (num & blockMask)] = tag;
      nums[key] = num - 1;
    } else {
      nums[key] = num + 1;
    }

    if (minScore == out.score) {
      searchInStaticDictionary(dictionary, data, curIxMasked, maxLength, dictionaryDistance, maxDistance, out, false);
    }
  }
}

/// `HashForgetfulChain` (H40, H41, H42): chains of positions with the same
/// hash, sharing banks of slots where the oldest are replaced.
final class ForgetfulChainHasher extends Hasher {
  ForgetfulChainHasher({
    required int quality,
    required this.numBanks,
    required this.bankBits,
    required this.numLastDistancesToCheck,
  }) : _maxHops = (quality > 6 ? 7 : 8) << (quality - 4),
       _slotDelta = Uint16List(numBanks << bankBits),
       _slotNext = Uint16List(numBanks << bankBits),
       _freeSlotIndex = Uint16List(numBanks);

  static const _bucketBits = 15;
  static const _bucketSize = 1 << _bucketBits;

  final int numBanks;
  final int bankBits;
  final int numLastDistancesToCheck;
  final int _maxHops;

  /// For each bucket, the last position, and the slot of the chain.
  final _addr = Uint32List(_bucketSize);
  final _head = Uint16List(_bucketSize);

  /// A truncated hash for each position, to reject "distance cache"
  /// candidates quickly.
  final _tinyHash = Uint8List(65536);
  final Uint16List _slotDelta;
  final Uint16List _slotNext;
  final Uint16List _freeSlotIndex;

  @override
  int get hashTypeLength => 4;

  @override
  int get storeLookahead => 4;

  int _hashBytes(Uint8List data, int p) => hash32(data, p, _bucketBits);

  @override
  void prepare(bool oneShot, int inputSize, Uint8List data) {
    // Partial preparation is 100 times slower (per socket).
    const partialPrepareThreshold = _bucketSize >> 6;

    if (oneShot && inputSize <= partialPrepareThreshold) {
      for (var i = 0; i < inputSize; i++) {
        final bucket = _hashBytes(data, i);
        // Never reached by positions (which wrap): chains end there.
        _addr[bucket] = 0xCCCCCCCC;
        _head[bucket] = 0xCCCC;
      }
    } else {
      _addr.fillRange(0, _bucketSize, 0xCCCCCCCC);
      _head.fillRange(0, _bucketSize, 0);
    }

    _tinyHash.fillRange(0, _tinyHash.length, 0);
    _freeSlotIndex.fillRange(0, numBanks, 0);
  }

  @override
  void store(Uint8List data, int mask, int ix) {
    final key = _hashBytes(data, ix & mask);
    final bank = key & (numBanks - 1);
    final index = _freeSlotIndex[bank]++ & ((1 << bankBits) - 1);
    var delta = ix - _addr[key];

    _tinyHash[ix & 0xFFFF] = key;

    // Negative in C is a huge unsigned value.
    if (delta < 0 || delta > 0xFFFF) {
      delta = 0xFFFF;
    }

    final slot = (bank << bankBits) + index;

    _slotDelta[slot] = delta;
    _slotNext[slot] = _head[key];
    _addr[key] = ix;
    _head[key] = index;
  }

  @override
  void prepareDistanceCache(Int32List distanceCache) => extendDistanceCache(distanceCache, numLastDistancesToCheck);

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
  ) {
    final view = viewOf(data);
    final curIxMasked = curIx & mask;
    // Don't accept a short copy from far away.
    final minScore = out.score;
    var bestScore = out.score;
    var bestLen = out.len;
    final key = _hashBytes(data, curIxMasked);
    final tinyHash = key & 0xFF;

    out
      ..len = 0
      ..lenCodeDelta = 0;

    // Try the last distances first.
    for (var i = 0; i < numLastDistancesToCheck; i++) {
      final backward = distanceCache[i];

      // For distance code 0, 2-byte matches are considered too.
      if (i > 0 && _tinyHash[(curIx - backward) & 0xFFFF] != tinyHash) {
        continue;
      }

      if (!isBackwardDistance(backward, curIx) || backward > maxBackward) {
        continue;
      }

      final prevIx = (curIx - backward) & mask;
      final len = matchLengthWithin(data, view, prevIx, curIxMasked, maxLength);

      if (len >= 2) {
        var score = backwardReferenceScoreUsingLastDistance(len);

        if (bestScore < score) {
          if (i != 0) {
            score -= backwardReferencePenaltyUsingLastDistance(i);
          }

          if (bestScore < score) {
            bestScore = score;
            bestLen = len;
            out
              ..len = bestLen
              ..distance = backward
              ..score = bestScore;
          }
        }
      }
    }

    // Matches of at least 4 bytes: compare 4 bytes ending at bestLen + 1.
    if (bestLen < 3) {
      bestLen = 3;
    }

    final bankOffset = (key & (numBanks - 1)) << bankBits;
    var backward = 0;
    var delta = curIx - _addr[key];
    var slot = _head[key];

    for (var hops = _maxHops; hops > 0; hops--) {
      final last = slot;

      // A negative delta is a huge unsigned one in C.
      if (delta < 0) {
        break;
      }

      backward += delta;

      if (backward > maxBackward) {
        break;
      }

      final prevIx = (curIx - backward) & mask;

      slot = _slotNext[bankOffset + last];
      delta = _slotDelta[bankOffset + last];

      if (curIxMasked + bestLen > mask ||
          prevIx + bestLen > mask ||
          load32(data, curIxMasked + bestLen - 3) != load32(data, prevIx + bestLen - 3)) {
        continue;
      }

      final len = matchLengthWithin(data, view, prevIx, curIxMasked, maxLength);

      if (len >= 4) {
        final score = backwardReferenceScore(len, backward);

        if (bestScore < score) {
          bestScore = score;
          bestLen = len;
          out
            ..len = bestLen
            ..distance = backward
            ..score = bestScore;
        }
      }
    }

    store(data, mask, curIx);

    if (out.score == minScore) {
      searchInStaticDictionary(dictionary, data, curIxMasked, maxLength, dictionaryDistance, maxDistance, out, false);
    }
  }
}
