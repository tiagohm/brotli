// The compound dictionary of the encoder, a raw dictionary (an LZ77 prefix)
// that copies can reach beyond the window, ported from
// c/enc/compound_dictionary.c and from `FindCompoundDictionaryMatch`,
// `FindAllCompoundDictionaryMatches` and their `Lookup*` callers in c/enc/hash.h
// of the reference encoder.
//
// The reference encoder accepts up to 15 of them, attached with
// `BrotliEncoderPrepareDictionary(BROTLI_SHARED_DICTIONARY_RAW, ...)` and
// `BrotliEncoderAttachPreparedDictionary`; here there is one, as the public
// API of the decoder takes (its state can hold 15). A copy from the
// dictionary has a distance from `dictionary_start + 1` (its last byte) to
// `dictionary_start + size` (its first one), where `dictionary_start` is the
// largest distance in the window at that point; static dictionary references
// start after it, shifted by its size (the `gap`).
//
// ignore_for_file: public_member_api_docs

import 'dart:typed_data';

import 'hash.dart';
import 'hasher.dart';
import 'zopfli.dart';

/// The largest number of matches of [CompoundDictionary.findAllMatches], for
/// the shortest path search.
const maxCompoundDictionaryMatches = 64;

/// The `min_length` of [CompoundDictionary.findAllMatches] for the shortest
/// path search: its matches are longer.
const compoundDictionaryMinLength = 3;

/// A raw dictionary attached to the encoder (`CompoundDictionary`, with one
/// chunk).
final class CompoundDictionary {
  CompoundDictionary(this.source) : assert(source.isNotEmpty);

  /// The content of the dictionary.
  final Uint8List source;

  /// The size of the dictionary (`total_size`): what the distances of the
  /// static dictionary are shifted by.
  int get size => source.length;

  /// Its hash table (`PreparedDictionary`), built when first searched: from
  /// quality 5, as only those qualities look for matches in it.
  late final _PreparedDictionary _prepared = _PreparedDictionary(source);

  /// `LookupCompoundDictionaryMatch`, then `FindCompoundDictionaryMatch`: the
  /// longest match of `data[curIx & mask]` in the dictionary, up to
  /// [maxLength] bytes and [maxDistance] back, with the last distances first.
  /// It's written to [out] if it scores better.
  ///
  /// [dictionaryStart] is the largest distance in the window at [curIx].
  void findMatch(
    Uint8List data,
    int mask,
    Int32List distanceCache,
    int curIx,
    int maxLength,
    int dictionaryStart,
    int maxDistance,
    HasherSearchResult out,
  ) {
    final prepared = _prepared;
    final source = this.source;
    final sourceSize = source.length;
    // The distance of the first byte, and the one before the last byte.
    final distanceOffset = dictionaryStart + sourceSize;
    final boundary = dictionaryStart;
    final curIxMasked = curIx & mask;
    var bestScore = out.score;
    var bestLen = out.len;

    for (var i = 0; i < 4; i++) {
      final distance = distanceCache[i];

      // Negative distances are huge unsigned ones in C.
      if (distance <= boundary || distance > distanceOffset) {
        continue;
      }

      final offset = distanceOffset - distance;
      final limit = sourceSize - offset < maxLength ? sourceSize - offset : maxLength;
      final len = matchLength(source, offset, data, curIxMasked, limit);

      if (len >= 2) {
        var score = backwardReferenceScoreUsingLastDistance(len);

        if (bestScore < score) {
          if (i != 0) {
            score -= backwardReferencePenaltyUsingLastDistance(i);
          }

          if (bestScore < score) {
            bestScore = score;

            if (len > bestLen) {
              bestLen = len;
            }

            out
              ..len = len
              ..lenCodeDelta = 0
              ..distance = distance
              ..score = bestScore;
          }
        }
      }
    }

    // Matches of at least 4 bytes: compare 4 bytes ending at bestLen + 1.
    if (bestLen < 3) {
      bestLen = 3;
    }

    final items = prepared.items;
    final key = hash40(data, curIxMasked, prepared.bucketBits);
    final head = prepared.heads[key];
    var chain = prepared.slotOffsets[key & prepared.slotMask] + head;
    // The last item of a chain has its top bit set.
    var isLast = head == 0xFFFF;

    while (!isLast) {
      final item = items[chain++];
      final offset = item & 0x7FFFFFFF;

      isLast = item != offset;

      final distance = distanceOffset - offset;
      final limit = sourceSize - offset < maxLength ? sourceSize - offset : maxLength;

      if (distance > maxDistance) {
        continue;
      }

      if (curIxMasked + bestLen > mask ||
          bestLen >= limit ||
          load32(data, curIxMasked + bestLen - 3) != load32(source, offset + bestLen - 3)) {
        continue;
      }

      final len = matchLength(source, offset, data, curIxMasked, limit);

      if (len >= 4) {
        final score = backwardReferenceScore(len, distance);

        if (bestScore < score) {
          bestScore = score;
          bestLen = len;
          out
            ..len = bestLen
            ..lenCodeDelta = 0
            ..distance = distance
            ..score = bestScore;
        }
      }
    }
  }

  /// `LookupAllCompoundDictionaryMatches`, then
  /// `FindAllCompoundDictionaryMatches`: the matches of `data[curIx & mask]`
  /// in the dictionary longer than [minLength], up to [maxLength] bytes and
  /// [maxDistance] back, each longer than the previous one, written to
  /// [matches] from [start]. Returns their number, at most [matchLimit].
  ///
  /// [dictionaryStart] is the largest distance in the window at [curIx].
  int findAllMatches(
    Uint8List data,
    int mask,
    int curIx,
    int minLength,
    int maxLength,
    int dictionaryStart,
    int maxDistance,
    MatchBuffer matches,
    int start,
    int matchLimit,
  ) {
    final prepared = _prepared;
    final source = this.source;
    final sourceSize = source.length;
    final distanceOffset = dictionaryStart + sourceSize;
    final curIxMasked = curIx & mask;
    final items = prepared.items;
    final key = hash40(data, curIxMasked, prepared.bucketBits);
    final head = prepared.heads[key];
    var chain = prepared.slotOffsets[key & prepared.slotMask] + head;
    var isLast = head == 0xFFFF;
    var bestLen = minLength;
    var found = 0;

    while (!isLast) {
      final item = items[chain++];
      final offset = item & 0x7FFFFFFF;

      isLast = item != offset;

      final distance = distanceOffset - offset;
      final limit = sourceSize - offset < maxLength ? sourceSize - offset : maxLength;

      if (distance > maxDistance) {
        continue;
      }

      if (curIxMasked + bestLen > mask || bestLen >= limit || data[curIxMasked + bestLen] != source[offset + bestLen]) {
        continue;
      }

      final len = matchLength(source, offset, data, curIxMasked, limit);

      if (len > bestLen) {
        bestLen = len;
        matches.set(start + found++, distance, len << 5);

        if (found == matchLimit) {
          break;
        }
      }
    }

    return found;
  }
}

/// The hash table of a dictionary (a "lean" `PreparedDictionary`): for each
/// hash of 5 bytes, a chain of up to 32 of the last positions with it, in
/// [items] from [heads], among the items of its slot.
final class _PreparedDictionary {
  _PreparedDictionary._(this.bucketBits, this.slotBits, this.slotOffsets, this.heads, this.items);

  /// `CreatePreparedDictionary`.
  factory _PreparedDictionary(Uint8List source) {
    const bucketLimit = 32;
    var bucketBits = 17;
    var slotBits = 7;
    var volume = 16 << bucketBits;

    // Tune the parameters to the size of the dictionary.
    while (volume < source.length && bucketBits < 22) {
      bucketBits++;
      slotBits++;
      volume <<= 1;
    }

    // `CreatePreparedDictionaryWithParams`. Step 1: a "bloated" hasher, with
    // the chains of all the positions and the number of each (up to the
    // limit).
    final numSlots = 1 << slotBits;
    final numBuckets = 1 << bucketBits;
    final slotMask = numSlots - 1;
    final num = Uint16List(numBuckets);
    final bucketHeads = Uint32List(numBuckets);
    final nextBucket = Uint32List(source.length);

    for (var i = 0; i + 7 < source.length; i++) {
      final key = hash40(source, i, bucketBits);
      final count = num[key];

      nextBucket[i] = count == 0 ? 0xFFFFFFFF : bucketHeads[key];
      bucketHeads[key] = i;
      num[key] = count < bucketLimit ? count + 1 : bucketLimit;
    }

    // Step 2: the limits of the slots, so that each has fewer than 64 Ki
    // items.
    final slotSize = Uint32List(numSlots);
    final slotLimit = Uint32List(numSlots);
    var totalItems = 0;

    for (var i = 0; i < numSlots; i++) {
      slotLimit[i] = bucketLimit;

      while (true) {
        final limit = slotLimit[i];
        var count = 0;
        var overflow = false;

        for (var j = i; j < numBuckets; j += numSlots) {
          var size = num[j];

          // The last chain may span past the 64 Ki limit: an overflow only
          // happens when an item offset would be 0xFFFF or more.
          if (count >= 0xFFFF) {
            overflow = true;
            break;
          }

          if (size > limit) {
            size = limit;
          }

          count += size;
        }

        if (!overflow) {
          slotSize[i] = count;
          totalItems += count;
          break;
        }

        slotLimit[i]--;
      }
    }

    // Step 3: the "slim" hasher.
    final slotOffsets = Uint32List(numSlots);
    final heads = Uint16List(numBuckets);
    final items = Uint32List(totalItems);

    totalItems = 0;

    for (var i = 0; i < numSlots; i++) {
      slotOffsets[i] = totalItems;
      totalItems += slotSize[i];
      slotSize[i] = 0;
    }

    for (var i = 0; i < numBuckets; i++) {
      final slot = i & slotMask;
      var count = num[i];

      if (count > slotLimit[slot]) {
        count = slotLimit[slot];
      }

      if (count == 0) {
        heads[i] = 0xFFFF;
        continue;
      }

      var cursor = slotSize[slot];

      heads[i] = cursor;
      cursor += slotOffsets[slot];
      slotSize[slot] += count;

      var pos = bucketHeads[i];

      for (var j = 0; j < count; j++) {
        items[cursor++] = pos;
        pos = nextBucket[pos];
      }

      items[cursor - 1] |= 0x80000000;
    }

    return _PreparedDictionary._(bucketBits, slotBits, slotOffsets, heads, items);
  }

  final int bucketBits;
  final int slotBits;

  /// The start of the items of each slot.
  final Uint32List slotOffsets;

  /// The start of the chain of each hash, among the items of its slot
  /// (`hash & slotMask`), or 0xFFFF for none.
  final Uint16List heads;

  /// The positions of the chains, the last one of each with its top bit set.
  final Uint32List items;

  int get slotMask => (1 << slotBits) - 1;
}
