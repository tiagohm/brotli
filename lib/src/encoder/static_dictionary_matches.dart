// All the matches of the input with the static dictionary and its transforms,
// for the Zopfli search of qualities 10 and 11, ported from
// c/enc/static_dict.c and c/enc/static_dict_lut.c of the reference encoder.
//
// ignore_for_file: public_member_api_docs

import 'dart:math';
import 'dart:typed_data';

import '../decoder/dictionary.dart';
import 'hash.dart';
import 'hasher.dart';
import 'static_dictionary.dart';

/// The longest match with a dictionary word and its transforms
/// (`BROTLI_MAX_STATIC_DICTIONARY_MATCH_LEN`).
const maxStaticDictionaryMatchLength = 37;

/// No match of a length (`kInvalidMatch`).
const invalidMatch = 0xFFFFFFF;

const _numBuckets = 32768;
const _numItems = 31705;
const _transformIdentity = 0;
const _transformUppercaseFirst = 10;
const _transformUppercaseAll = 11;

/// The words of the static dictionary and their uppercase variants, by
/// bucket of the hash of their first 4 bytes.
final class StaticDictionaryLut {
  StaticDictionaryLut._();

  /// For each bucket, the first of its words, or 0 (`kStaticDictionaryBuckets`).
  final buckets = Uint16List(_numBuckets);

  /// The words (`kStaticDictionaryWords`): their length, with bit 7 for the
  /// last of a bucket, transform and index.
  final wordLengths = Uint8List(_numItems);
  final wordTransforms = Uint8List(_numItems);
  final wordIndices = Uint16List(_numItems);

  /// The table, built once.
  static final StaticDictionaryLut instance = _buildLookupTable();
}

Uint8List get _words => EncoderDictionary.instance.data;

int _hash15(Uint8List data, int p) => hash32(data, p, 15);

/// `BrotliEncoderInitStaticDictionaryLut`: each word, then its uppercase
/// first and uppercase all variants when they're not words already.
StaticDictionaryLut _buildLookupTable() {
  final words = _words;
  final lut = StaticDictionaryLut._();
  final slotLengths = Uint8List(_numItems);
  final slotTransforms = Uint8List(_numItems);
  final slotIndices = Uint16List(_numItems);
  final heads = Uint16List(_numBuckets);
  final counts = Uint16List(_numBuckets);
  final prev = Uint16List(_numItems);
  final transformed = Uint8List(24 + 4);
  final transformedOther = Uint8List(24);
  var nextSlot = 0;

  void addSlot(int length, int transform, int index, int key) {
    slotLengths[nextSlot] = length;
    slotTransforms[nextSlot] = transform;
    slotIndices[nextSlot] = index;
    prev[nextSlot] = heads[key];
    heads[key] = nextSlot;
    counts[key]++;
    nextSlot++;
  }

  bool equals(Uint8List a, int aStart, Uint8List b, int bStart, int length) {
    for (var k = 0; k < length; k++) {
      if (a[aStart + k] != b[bStart + k]) {
        return false;
      }
    }

    return true;
  }

  // The first 4 bytes, except for the case bit of ASCII letters.
  int prefixOf(Uint8List data, int p) => load32(data, p) & 0xDFDFDFDF;

  for (var l = 4; l <= 24; l++) {
    final n = 1 << dictionarySizeBits[l];
    final offset = dictionaryOffsets[l];

    for (var i = 0; i < n; i++) {
      addSlot(l, _transformIdentity, i, _hash15(words, offset + l * i));
    }

    for (var i = 0; i < n; i++) {
      final word = offset + l * i;

      if (words[word] < 0x61 || words[word] > 0x7A) {
        continue;
      }

      transformed.setRange(0, l, words, word);
      transformed[0] -= 32;

      final key = _hash15(transformed, 0);
      final prefix = prefixOf(transformed, 0);
      var found = false;

      for (var curr = heads[key]; curr != 0; curr = prev[curr]) {
        if (slotLengths[curr] != l) {
          break;
        }

        final other = offset + l * slotIndices[curr];

        if (prefix == prefixOf(words, other) && equals(transformed, 0, words, other, l)) {
          found = true;
          break;
        }
      }

      if (!found) {
        addSlot(l, _transformUppercaseFirst, i, key);
      }
    }

    for (var i = 0; i < n; i++) {
      final word = offset + l * i;
      var isAscii = true;
      var hasLower = false;

      for (var k = 0; k < l; k++) {
        final c = words[word + k];

        if (c >= 128) {
          isAscii = false;
        }

        if (k > 0 && c >= 0x61 && c <= 0x7A) {
          hasLower = true;
        }
      }

      if (!isAscii || !hasLower) {
        continue;
      }

      transformed.setRange(0, l, words, word);

      final prefix = prefixOf(transformed, 0);

      for (var k = 0; k < l; k++) {
        if (transformed[k] >= 0x61 && transformed[k] <= 0x7A) {
          transformed[k] -= 32;
        }
      }

      final key = _hash15(transformed, 0);
      var found = false;

      for (var curr = heads[key]; curr != 0; curr = prev[curr]) {
        if (slotLengths[curr] != l) {
          break;
        }

        final other = offset + l * slotIndices[curr];

        if (prefix != prefixOf(words, other)) {
          continue;
        }

        if (slotTransforms[curr] == _transformIdentity) {
          found = equals(transformed, 0, words, other, l);
        } else if (slotTransforms[curr] == _transformUppercaseFirst) {
          found = transformed[0] == words[other] - 32 && equals(transformed, 1, words, other + 1, l - 1);
        } else {
          for (var k = 0; k < l; k++) {
            final c = words[other + k];
            transformedOther[k] = c >= 0x61 && c <= 0x7A ? c - 32 : c;
          }

          found = equals(transformed, 0, transformedOther, 0, l);
        }

        if (found) {
          break;
        }
      }

      if (!found) {
        addSlot(l, _transformUppercaseAll, i, key);
      }
    }
  }

  if (nextSlot != _numItems - 1) {
    throw StateError('Unexpected static dictionary lookup table');
  }

  // Item 0 is unused: offsets start from 1.
  var pos = 1;

  for (var i = 0; i < _numBuckets; i++) {
    final numWords = counts[i];

    if (numWords == 0) {
      lut.buckets[i] = 0;
      continue;
    }

    lut.buckets[i] = pos;
    pos += numWords;

    var curr = heads[i];

    for (var k = 0; k < numWords; k++) {
      lut.wordLengths[pos - 1 - k] = slotLengths[curr];
      lut.wordTransforms[pos - 1 - k] = slotTransforms[curr];
      lut.wordIndices[pos - 1 - k] = slotIndices[curr];
      curr = prev[curr];
    }

    lut.wordLengths[pos - 1] |= 0x80;
  }

  return lut;
}

void _addMatch(int distance, int length, int lengthCode, Uint32List matches) {
  final match = (distance << 5) + lengthCode;

  if (match < matches[length]) {
    matches[length] = match;
  }
}

int _dictMatchLength(Uint8List data, int p, int id, int length, int maxLength) {
  final offset = dictionaryOffsets[length] + length * id;
  return matchLength(_words, offset, data, p, min(length, maxLength));
}

bool _isMatch(int length, int transform, int id, Uint8List data, int p, int maxLength) {
  if (length > maxLength) {
    return false;
  }

  final dict = dictionaryOffsets[length] + length * id;
  final words = _words;

  if (transform == _transformIdentity) {
    // Against the word itself.
    return matchLength(words, dict, data, p, length) == length;
  } else if (transform == _transformUppercaseFirst) {
    // Against its first letter in uppercase: only ASCII words are in the
    // table with this transform.
    return words[dict] >= 0x61 &&
        words[dict] <= 0x7A &&
        (words[dict] ^ 32) == data[p] &&
        matchLength(words, dict + 1, data, p + 1, length - 1) == length - 1;
  }

  // Against all of it in uppercase.
  for (var i = 0; i < length; i++) {
    final c = words[dict + i];

    if (c >= 0x61 && c <= 0x7A) {
      if ((c ^ 32) != data[p + i]) {
        return false;
      }
    } else if (c != data[p + i]) {
      return false;
    }
  }

  return true;
}

/// `BrotliFindAllStaticDictionaryMatches`: for each length from [minLength]
/// to [maxLength], the best match of `data[p:]` with a transformed word, as
/// `distance << 5 | word length`, in [matches] (which holds [invalidMatch]
/// for no match). Returns whether a match was found.
bool findAllStaticDictionaryMatches(Uint8List data, int p, int minLength, int maxLength, Uint32List matches) {
  final lut = StaticDictionaryLut.instance;
  var hasFoundMatch = false;

  {
    var offset = lut.buckets[_hash15(data, p)];
    var end = offset == 0;
    while (!end) {
      final wordLength = lut.wordLengths[offset];
      final transform = lut.wordTransforms[offset];
      final id = lut.wordIndices[offset++];
      final l = wordLength & 0x1F;
      final n = 1 << dictionarySizeBits[l];
      end = (wordLength & 0x80) != 0;
      if (transform == 0) {
        final matchlen = _dictMatchLength(data, p, id, l, maxLength);
        int s;
        // Transform "" + BROTLI_TRANSFORM_IDENTITY + ""
        if (matchlen == l) {
          _addMatch(id, l, l, matches);
          hasFoundMatch = true;
        }
        // Transforms "" + BROTLI_TRANSFORM_OMIT_LAST_1 + "" and
        // "" + BROTLI_TRANSFORM_OMIT_LAST_1 + "ing "
        if (matchlen >= l - 1) {
          _addMatch(id + 12 * n, l - 1, l, matches);
          if (l + 2 < maxLength &&
              data[p + l - 1] == 105 &&
              data[p + l] == 110 &&
              data[p + l + 1] == 103 &&
              data[p + l + 2] == 32) {
            _addMatch(id + 49 * n, l + 3, l, matches);
          }
          hasFoundMatch = true;
        }
        // Transform "" + BROTLI_TRANSFORM_OMIT_LAST_# + "" (# = 2 .. 9)
        var minlen = minLength;
        if (l > 9) {
          minlen = max(minlen, l - 9);
        }
        final maxlen = min(matchlen, l - 2);
        for (var len = minlen; len <= maxlen; len++) {
          final cut = l - len;
          final transformId = (cut << 2) + EncoderDictionary.cutoffTransform(cut);
          _addMatch(id + transformId * n, len, l, matches);
          hasFoundMatch = true;
        }
        if (matchlen < l || l + 6 >= maxLength) {
          continue;
        }
        s = p + l;
        // Transforms "" + BROTLI_TRANSFORM_IDENTITY + <suffix>
        if (data[s + 0] == 32) {
          _addMatch(id + n, l + 1, l, matches);
          if (data[s + 1] == 97) {
            if (data[s + 2] == 32) {
              _addMatch(id + 28 * n, l + 3, l, matches);
            } else if (data[s + 2] == 115) {
              if (data[s + 3] == 32) {
                _addMatch(id + 46 * n, l + 4, l, matches);
              }
            } else if (data[s + 2] == 116) {
              if (data[s + 3] == 32) {
                _addMatch(id + 60 * n, l + 4, l, matches);
              }
            } else if (data[s + 2] == 110) {
              if (data[s + 3] == 100 && data[s + 4] == 32) {
                _addMatch(id + 10 * n, l + 5, l, matches);
              }
            }
          } else if (data[s + 1] == 98) {
            if (data[s + 2] == 121 && data[s + 3] == 32) {
              _addMatch(id + 38 * n, l + 4, l, matches);
            }
          } else if (data[s + 1] == 105) {
            if (data[s + 2] == 110) {
              if (data[s + 3] == 32) {
                _addMatch(id + 16 * n, l + 4, l, matches);
              }
            } else if (data[s + 2] == 115) {
              if (data[s + 3] == 32) {
                _addMatch(id + 47 * n, l + 4, l, matches);
              }
            }
          } else if (data[s + 1] == 102) {
            if (data[s + 2] == 111) {
              if (data[s + 3] == 114 && data[s + 4] == 32) {
                _addMatch(id + 25 * n, l + 5, l, matches);
              }
            } else if (data[s + 2] == 114) {
              if (data[s + 3] == 111 && data[s + 4] == 109 && data[s + 5] == 32) {
                _addMatch(id + 37 * n, l + 6, l, matches);
              }
            }
          } else if (data[s + 1] == 111) {
            if (data[s + 2] == 102) {
              if (data[s + 3] == 32) {
                _addMatch(id + 8 * n, l + 4, l, matches);
              }
            } else if (data[s + 2] == 110) {
              if (data[s + 3] == 32) {
                _addMatch(id + 45 * n, l + 4, l, matches);
              }
            }
          } else if (data[s + 1] == 110) {
            if (data[s + 2] == 111 && data[s + 3] == 116 && data[s + 4] == 32) {
              _addMatch(id + 80 * n, l + 5, l, matches);
            }
          } else if (data[s + 1] == 116) {
            if (data[s + 2] == 104) {
              if (data[s + 3] == 101) {
                if (data[s + 4] == 32) {
                  _addMatch(id + 5 * n, l + 5, l, matches);
                }
              } else if (data[s + 3] == 97) {
                if (data[s + 4] == 116 && data[s + 5] == 32) {
                  _addMatch(id + 29 * n, l + 6, l, matches);
                }
              }
            } else if (data[s + 2] == 111) {
              if (data[s + 3] == 32) {
                _addMatch(id + 17 * n, l + 4, l, matches);
              }
            }
          } else if (data[s + 1] == 119) {
            if (data[s + 2] == 105 && data[s + 3] == 116 && data[s + 4] == 104 && data[s + 5] == 32) {
              _addMatch(id + 35 * n, l + 6, l, matches);
            }
          }
        } else if (data[s + 0] == 34) {
          _addMatch(id + 19 * n, l + 1, l, matches);
          if (data[s + 1] == 62) {
            _addMatch(id + 21 * n, l + 2, l, matches);
          }
        } else if (data[s + 0] == 46) {
          _addMatch(id + 20 * n, l + 1, l, matches);
          if (data[s + 1] == 32) {
            _addMatch(id + 31 * n, l + 2, l, matches);
            if (data[s + 2] == 84 && data[s + 3] == 104) {
              if (data[s + 4] == 101) {
                if (data[s + 5] == 32) {
                  _addMatch(id + 43 * n, l + 6, l, matches);
                }
              } else if (data[s + 4] == 105) {
                if (data[s + 5] == 115 && data[s + 6] == 32) {
                  _addMatch(id + 75 * n, l + 7, l, matches);
                }
              }
            }
          }
        } else if (data[s + 0] == 44) {
          _addMatch(id + 76 * n, l + 1, l, matches);
          if (data[s + 1] == 32) {
            _addMatch(id + 14 * n, l + 2, l, matches);
          }
        } else if (data[s + 0] == 10) {
          _addMatch(id + 22 * n, l + 1, l, matches);
          if (data[s + 1] == 9) {
            _addMatch(id + 50 * n, l + 2, l, matches);
          }
        } else if (data[s + 0] == 93) {
          _addMatch(id + 24 * n, l + 1, l, matches);
        } else if (data[s + 0] == 39) {
          _addMatch(id + 36 * n, l + 1, l, matches);
        } else if (data[s + 0] == 58) {
          _addMatch(id + 51 * n, l + 1, l, matches);
        } else if (data[s + 0] == 40) {
          _addMatch(id + 57 * n, l + 1, l, matches);
        } else if (data[s + 0] == 61) {
          if (data[s + 1] == 34) {
            _addMatch(id + 70 * n, l + 2, l, matches);
          } else if (data[s + 1] == 39) {
            _addMatch(id + 86 * n, l + 2, l, matches);
          }
        } else if (data[s + 0] == 97) {
          if (data[s + 1] == 108 && data[s + 2] == 32) {
            _addMatch(id + 84 * n, l + 3, l, matches);
          }
        } else if (data[s + 0] == 101) {
          if (data[s + 1] == 100) {
            if (data[s + 2] == 32) {
              _addMatch(id + 53 * n, l + 3, l, matches);
            }
          } else if (data[s + 1] == 114) {
            if (data[s + 2] == 32) {
              _addMatch(id + 82 * n, l + 3, l, matches);
            }
          } else if (data[s + 1] == 115) {
            if (data[s + 2] == 116 && data[s + 3] == 32) {
              _addMatch(id + 95 * n, l + 4, l, matches);
            }
          }
        } else if (data[s + 0] == 102) {
          if (data[s + 1] == 117 && data[s + 2] == 108 && data[s + 3] == 32) {
            _addMatch(id + 90 * n, l + 4, l, matches);
          }
        } else if (data[s + 0] == 105) {
          if (data[s + 1] == 118) {
            if (data[s + 2] == 101 && data[s + 3] == 32) {
              _addMatch(id + 92 * n, l + 4, l, matches);
            }
          } else if (data[s + 1] == 122) {
            if (data[s + 2] == 101 && data[s + 3] == 32) {
              _addMatch(id + 100 * n, l + 4, l, matches);
            }
          }
        } else if (data[s + 0] == 108) {
          if (data[s + 1] == 101) {
            if (data[s + 2] == 115 && data[s + 3] == 115 && data[s + 4] == 32) {
              _addMatch(id + 93 * n, l + 5, l, matches);
            }
          } else if (data[s + 1] == 121) {
            if (data[s + 2] == 32) {
              _addMatch(id + 61 * n, l + 3, l, matches);
            }
          }
        } else if (data[s + 0] == 111) {
          if (data[s + 1] == 117 && data[s + 2] == 115 && data[s + 3] == 32) {
            _addMatch(id + 106 * n, l + 4, l, matches);
          }
        }
      } else {
        // Set isAllCaps=0 for _transformUppercaseFirst and
        // isAllCaps=1 otherwise (BROTLI_TRANSFORM_UPPERCASE_ALL)
        // transform.
        final isAllCaps = (transform != _transformUppercaseFirst);
        int s;
        if (!_isMatch(l, transform, id, data, p, maxLength)) {
          continue;
        }
        // Transform "" + kUppercase{First,All} + ""
        _addMatch(id + (isAllCaps ? 44 : 9) * n, l, l, matches);
        hasFoundMatch = true;
        if (l + 1 >= maxLength) {
          continue;
        }
        // Transforms "" + kUppercase{First,All} + <suffix>
        s = p + l;
        if (data[s + 0] == 32) {
          _addMatch(id + (isAllCaps ? 68 : 4) * n, l + 1, l, matches);
        } else if (data[s + 0] == 34) {
          _addMatch(id + (isAllCaps ? 87 : 66) * n, l + 1, l, matches);
          if (data[s + 1] == 62) {
            _addMatch(id + (isAllCaps ? 97 : 69) * n, l + 2, l, matches);
          }
        } else if (data[s + 0] == 46) {
          _addMatch(id + (isAllCaps ? 101 : 79) * n, l + 1, l, matches);
          if (data[s + 1] == 32) {
            _addMatch(id + (isAllCaps ? 114 : 88) * n, l + 2, l, matches);
          }
        } else if (data[s + 0] == 44) {
          _addMatch(id + (isAllCaps ? 112 : 99) * n, l + 1, l, matches);
          if (data[s + 1] == 32) {
            _addMatch(id + (isAllCaps ? 107 : 58) * n, l + 2, l, matches);
          }
        } else if (data[s + 0] == 39) {
          _addMatch(id + (isAllCaps ? 94 : 74) * n, l + 1, l, matches);
        } else if (data[s + 0] == 40) {
          _addMatch(id + (isAllCaps ? 113 : 78) * n, l + 1, l, matches);
        } else if (data[s + 0] == 61) {
          if (data[s + 1] == 34) {
            _addMatch(id + (isAllCaps ? 105 : 104) * n, l + 2, l, matches);
          } else if (data[s + 1] == 39) {
            _addMatch(id + (isAllCaps ? 116 : 108) * n, l + 2, l, matches);
          }
        }
      }
    }
  }
  // Transforms with prefixes " " and "."
  if (maxLength >= 5 && (data[p + 0] == 32 || data[p + 0] == 46)) {
    final isSpace = data[p] == 32;
    var offset = lut.buckets[_hash15(data, p + 1)];
    var end = offset == 0;
    while (!end) {
      final wordLength = lut.wordLengths[offset];
      final transform = lut.wordTransforms[offset];
      final id = lut.wordIndices[offset++];
      final l = wordLength & 0x1F;
      final n = 1 << dictionarySizeBits[l];
      end = (wordLength & 0x80) != 0;
      if (transform == 0) {
        int s;
        if (!_isMatch(l, transform, id, data, p + 1, maxLength - 1)) {
          continue;
        }
        // Transforms " " + BROTLI_TRANSFORM_IDENTITY + "" and
        // "." + BROTLI_TRANSFORM_IDENTITY + ""
        _addMatch(id + (isSpace ? 6 : 32) * n, l + 1, l, matches);
        hasFoundMatch = true;
        if (l + 2 >= maxLength) {
          continue;
        }
        // Transforms " " + BROTLI_TRANSFORM_IDENTITY + <suffix> and
        // "." + BROTLI_TRANSFORM_IDENTITY + <suffix>
        //
        s = p + l + 1;
        if (data[s + 0] == 32) {
          _addMatch(id + (isSpace ? 2 : 77) * n, l + 2, l, matches);
        } else if (data[s + 0] == 40) {
          _addMatch(id + (isSpace ? 89 : 67) * n, l + 2, l, matches);
        } else if (isSpace) {
          if (data[s + 0] == 44) {
            _addMatch(id + 103 * n, l + 2, l, matches);
            if (data[s + 1] == 32) {
              _addMatch(id + 33 * n, l + 3, l, matches);
            }
          } else if (data[s + 0] == 46) {
            _addMatch(id + 71 * n, l + 2, l, matches);
            if (data[s + 1] == 32) {
              _addMatch(id + 52 * n, l + 3, l, matches);
            }
          } else if (data[s + 0] == 61) {
            if (data[s + 1] == 34) {
              _addMatch(id + 81 * n, l + 3, l, matches);
            } else if (data[s + 1] == 39) {
              _addMatch(id + 98 * n, l + 3, l, matches);
            }
          }
        }
      } else if (isSpace) {
        // Set isAllCaps=0 for _transformUppercaseFirst and
        // isAllCaps=1 otherwise (BROTLI_TRANSFORM_UPPERCASE_ALL)
        // transform.
        final isAllCaps = (transform != _transformUppercaseFirst);
        int s;
        if (!_isMatch(l, transform, id, data, p + 1, maxLength - 1)) {
          continue;
        }
        // Transforms " " + kUppercase{First,All} + ""
        _addMatch(id + (isAllCaps ? 85 : 30) * n, l + 1, l, matches);
        hasFoundMatch = true;
        if (l + 2 >= maxLength) {
          continue;
        }
        // Transforms " " + kUppercase{First,All} + <suffix>
        s = p + l + 1;
        if (data[s + 0] == 32) {
          _addMatch(id + (isAllCaps ? 83 : 15) * n, l + 2, l, matches);
        } else if (data[s + 0] == 44) {
          if (!isAllCaps) {
            _addMatch(id + 109 * n, l + 2, l, matches);
          }
          if (data[s + 1] == 32) {
            _addMatch(id + (isAllCaps ? 111 : 65) * n, l + 3, l, matches);
          }
        } else if (data[s + 0] == 46) {
          _addMatch(id + (isAllCaps ? 115 : 96) * n, l + 2, l, matches);
          if (data[s + 1] == 32) {
            _addMatch(id + (isAllCaps ? 117 : 91) * n, l + 3, l, matches);
          }
        } else if (data[s + 0] == 61) {
          if (data[s + 1] == 34) {
            _addMatch(id + (isAllCaps ? 110 : 118) * n, l + 3, l, matches);
          } else if (data[s + 1] == 39) {
            _addMatch(id + (isAllCaps ? 119 : 120) * n, l + 3, l, matches);
          }
        }
      }
    }
  }
  if (maxLength >= 6) {
    // Transforms with prefixes "e ", "s ", ", " and "\xC2\xA0"
    if ((data[p + 1] == 32 && (data[p + 0] == 101 || data[p + 0] == 115 || data[p + 0] == 44)) ||
        (data[p + 0] == 0xC2 && data[p + 1] == 0xA0)) {
      var offset = lut.buckets[_hash15(data, p + 2)];
      var end = offset == 0;
      while (!end) {
        final wordLength = lut.wordLengths[offset];
        final transform = lut.wordTransforms[offset];
        final id = lut.wordIndices[offset++];
        final l = wordLength & 0x1F;
        final n = 1 << dictionarySizeBits[l];
        end = (wordLength & 0x80) != 0;
        if (transform == 0 && _isMatch(l, transform, id, data, p + 2, maxLength - 2)) {
          if (data[p + 0] == 0xC2) {
            _addMatch(id + 102 * n, l + 2, l, matches);
            hasFoundMatch = true;
          } else if (l + 2 < maxLength && data[p + l + 2] == 32) {
            final t = data[p + 0] == 101 ? 18 : (data[p + 0] == 115 ? 7 : 13);
            _addMatch(id + t * n, l + 3, l, matches);
            hasFoundMatch = true;
          }
        }
      }
    }
  }
  if (maxLength >= 9) {
    // Transforms with prefixes " the " and ".com/"
    if ((data[p + 0] == 32 && data[p + 1] == 116 && data[p + 2] == 104 && data[p + 3] == 101 && data[p + 4] == 32) ||
        (data[p + 0] == 46 && data[p + 1] == 99 && data[p + 2] == 111 && data[p + 3] == 109 && data[p + 4] == 47)) {
      var offset = lut.buckets[_hash15(data, p + 5)];
      var end = offset == 0;
      while (!end) {
        final wordLength = lut.wordLengths[offset];
        final transform = lut.wordTransforms[offset];
        final id = lut.wordIndices[offset++];
        final l = wordLength & 0x1F;
        final n = 1 << dictionarySizeBits[l];
        end = (wordLength & 0x80) != 0;
        if (transform == 0 && _isMatch(l, transform, id, data, p + 5, maxLength - 5)) {
          _addMatch(id + (data[p + 0] == 32 ? 41 : 72) * n, l + 5, l, matches);
          hasFoundMatch = true;
          if (l + 5 < maxLength) {
            final s = p + l + 5;
            if (data[p + 0] == 32) {
              if (l + 8 < maxLength &&
                  data[s + 0] == 32 &&
                  data[s + 1] == 111 &&
                  data[s + 2] == 102 &&
                  data[s + 3] == 32) {
                _addMatch(id + 62 * n, l + 9, l, matches);
                if (l + 12 < maxLength &&
                    data[s + 4] == 116 &&
                    data[s + 5] == 104 &&
                    data[s + 6] == 101 &&
                    data[s + 7] == 32) {
                  _addMatch(id + 73 * n, l + 13, l, matches);
                }
              }
            }
          }
        }
      }
    }
  }
  return hasFoundMatch;
}
