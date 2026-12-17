// The search for backward references of qualities 2 to 9, ported from
// c/enc/backward_references.c and c/enc/backward_references_inc.h of the
// reference encoder.
//
// ignore_for_file: public_member_api_docs

import 'dart:typed_data';

import 'command.dart';
import 'compound_dictionary.dart';
import 'hasher.dart';
import 'static_dictionary.dart';

const _windowGap = 16;

// `min` and `max` of integers: those of `dart:math` also take doubles.
int _min(int a, int b) => a < b ? a : b;
int _max(int a, int b) => a > b ? a : b;

/// `ComputeDistanceCode`: the distance short code of [distance] if it is one
/// of the cached ones, or `distance + 15`.
int computeDistanceCode(int distance, int maxDistance, Int32List distanceCache) {
  if (distance <= maxDistance) {
    final distancePlus3 = distance + 3;
    final offset0 = distancePlus3 - distanceCache[0];
    final offset1 = distancePlus3 - distanceCache[1];

    if (distance == distanceCache[0]) {
      return 0;
    } else if (distance == distanceCache[1]) {
      return 1;
    } else if (offset0 >= 0 && offset0 < 7) {
      return (0x9750468 >> (4 * offset0)) & 0xF;
    } else if (offset1 >= 0 && offset1 < 7) {
      return (0xFDB1ACE >> (4 * offset1)) & 0xF;
    } else if (distance == distanceCache[2]) {
      return 2;
    } else if (distance == distanceCache[3]) {
      return 3;
    }
  }

  return distance + numDistanceShortCodes - 1;
}

/// The state of [createBackwardReferences] kept between blocks.
final class BackwardReferencesState {
  /// The literals not yet in a command.
  int lastInsertLength = 0;
  int numCommands = 0;
  int numLiterals = 0;
}

/// Finds the commands of `ringBuffer[position:position+numBytes]`
/// (`CreateBackwardReferences`), appending them to [commands].
///
/// With a [compoundDictionary], the distances of the static dictionary are
/// shifted by its size, and from quality 5 matches are also looked for in it
/// (`CreateBackwardReferencesD*`): the hashers of qualities 2 to 4
/// (`HashLongestMatchQuickly`) have no such variant in C, which falls back to
/// the one without the dictionary.
void createBackwardReferences(
  int numBytes,
  int position,
  Uint8List ringBuffer,
  int ringBufferMask,
  int quality,
  int windowBits,
  DistanceParams dist,
  Hasher hasher,
  Int32List distanceCache,
  Commands commands,
  BackwardReferencesState state, {
  CompoundDictionary? compoundDictionary,
}) {
  final dictionary = EncoderDictionary.instance;
  final gap = compoundDictionary?.size ?? 0;
  final compound = hasher is QuicklyHasher ? null : compoundDictionary;
  final maxBackwardLimit = (1 << windowBits) - _windowGap;
  var insertLength = state.lastInsertLength;
  final posEnd = position + numBytes;
  final storeEnd = numBytes >= hasher.storeLookahead ? position + numBytes - hasher.storeLookahead + 1 : position;
  // For the "random data" speed up.
  final randomHeuristicsWindowSize = quality < 9 ? 64 : 512;
  var applyRandomHeuristics = position + randomHeuristicsWindowSize;
  // The minimum score of a backward reference.
  const minScore = scoreBase + 100;
  var commandIndex = state.numCommands;
  final sr = HasherSearchResult();
  final sr2 = HasherSearchResult();

  hasher.prepareDistanceCache(distanceCache);

  while (position + hasher.hashTypeLength < posEnd) {
    var maxLength = posEnd - position;
    var maxDistance = _min(position, maxBackwardLimit);
    var dictionaryStart = _min(position, maxBackwardLimit);

    sr
      ..len = 0
      ..lenCodeDelta = 0
      ..distance = 0
      ..score = minScore;
    hasher.findLongestMatch(
      dictionary,
      ringBuffer,
      ringBufferMask,
      distanceCache,
      position,
      maxLength,
      maxDistance,
      dictionaryStart + gap,
      dist.maxDistance,
      sr,
    );
    compound?.findMatch(
      ringBuffer,
      ringBufferMask,
      distanceCache,
      position,
      maxLength,
      dictionaryStart,
      dist.maxDistance,
      sr,
    );

    if (sr.score > minScore) {
      // A match: look for an even better one ahead.
      var delayedBackwardReferencesInRow = 0;

      maxLength--;

      for (; ; maxLength--) {
        const costDiffLazy = 175;

        sr2
          ..len = quality < 5 ? _min(sr.len - 1, maxLength) : 0
          ..lenCodeDelta = 0
          ..distance = 0
          ..score = minScore;
        maxDistance = _min(position + 1, maxBackwardLimit);
        dictionaryStart = _min(position + 1, maxBackwardLimit);
        hasher.findLongestMatch(
          dictionary,
          ringBuffer,
          ringBufferMask,
          distanceCache,
          position + 1,
          maxLength,
          maxDistance,
          dictionaryStart + gap,
          dist.maxDistance,
          sr2,
        );
        compound?.findMatch(
          ringBuffer,
          ringBufferMask,
          distanceCache,
          position + 1,
          maxLength,
          dictionaryStart,
          dist.maxDistance,
          sr2,
        );

        if (sr2.score >= sr.score + costDiffLazy) {
          // Write one byte for now, and start the match from the next one.
          position++;
          insertLength++;
          sr.copyFrom(sr2);

          if (++delayedBackwardReferencesInRow < 4 && position + hasher.hashTypeLength < posEnd) {
            continue;
          }
        }

        break;
      }

      applyRandomHeuristics = position + 2 * sr.len + randomHeuristicsWindowSize;
      dictionaryStart = _min(position, maxBackwardLimit);

      // The first 16 codes are special short codes, and the smallest offset
      // is 1.
      final distanceCode = computeDistanceCode(sr.distance, dictionaryStart + gap, distanceCache);

      if (sr.distance <= dictionaryStart + gap && distanceCode > 0) {
        distanceCache
          ..[3] = distanceCache[2]
          ..[2] = distanceCache[1]
          ..[1] = distanceCache[0]
          ..[0] = sr.distance;
        hasher.prepareDistanceCache(distanceCache);
      }

      commands.init(commandIndex++, dist, insertLength, sr.len, sr.lenCodeDelta, distanceCode);
      state.numLiterals += insertLength;
      insertLength = 0;

      // Store the hashes of the copied bytes, as far as there are enough bytes
      // left, and not all of them for runs.
      var rangeStart = position + 2;
      final rangeEnd = _min(position + sr.len, storeEnd);

      if (sr.distance < (sr.len >> 2)) {
        rangeStart = _min(rangeEnd, _max(rangeStart, position + sr.len - (sr.distance << 2)));
      }

      hasher.storeRange(ringBuffer, ringBufferMask, rangeStart, rangeEnd);
      position += sr.len;
    } else {
      insertLength++;
      position++;

      // Without matches for a long time, skip some lookups: unsuccessful ones
      // are very expensive.
      if (position > applyRandomHeuristics) {
        // Going through uncompressible data: jump.
        if (position > applyRandomHeuristics + 4 * randomHeuristicsWindowSize) {
          // Not compressible for long: store fewer hashes, which are less
          // likely to be useful.
          final margin = _max(hasher.storeLookahead - 1, 4);
          final positionJump = _min(position + 16, posEnd - margin);

          for (; position < positionJump; position += 4) {
            hasher.store(ringBuffer, ringBufferMask, position);
            insertLength += 4;
          }
        } else {
          final margin = _max(hasher.storeLookahead - 1, 2);
          final positionJump = _min(position + 8, posEnd - margin);

          for (; position < positionJump; position += 2) {
            hasher.store(ringBuffer, ringBufferMask, position);
            insertLength += 2;
          }
        }
      }
    }
  }

  insertLength += posEnd - position;
  state
    ..lastInsertLength = insertLength
    ..numCommands = commandIndex;
}
