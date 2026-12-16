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

/// `PrepareDistanceCache`: adds variations of the last two distances after
/// the first four.
void prepareDistanceCache(Int32List distanceCache, int numDistances) {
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
  void store(Uint8List data, int mask, int ix) {
    final key = _hashBytes(data, ix & mask);

    if (_sweep == 1) {
      _buckets[key] = ix;
    } else {
      // Wiggle the value within the bucket sweep range.
      final offset = ix & _sweepMask;
      _buckets[(key + offset) & _bucketMask] = ix;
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
    final buckets = _buckets;
    final bestLenIn = out.len;
    final curIxMasked = curIx & mask;
    var compareChar = data[curIxMasked + bestLenIn];
    final key = _hashBytes(data, curIxMasked);
    final minScore = out.score;
    var bestScore = out.score;
    var bestLen = bestLenIn;
    final cachedBackward = distanceCache[0];

    out.lenCodeDelta = 0;

    if (isBackwardDistance(cachedBackward, curIx)) {
      final prevIx = (curIx - cachedBackward) & mask;

      if (compareChar == data[prevIx + bestLen]) {
        final len = matchLength(data, prevIx, data, curIxMasked, maxLength);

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

      final len = matchLength(data, prevIx, data, curIxMasked, maxLength);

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
      final keyOut = (key + (((curIx & _sweepMask) >> 3) << 3)) & _bucketMask;

      for (var i = 0; i < sweep; i++) {
        var prevIx = buckets[(key + (i << 3)) & _bucketMask];
        final backward = curIx - prevIx;

        prevIx &= mask;

        if (compareChar != data[prevIx + bestLen]) {
          continue;
        }

        if (backward <= 0 || backward > maxBackward) {
          continue;
        }

        final len = matchLength(data, prevIx, data, curIxMasked, maxLength);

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
