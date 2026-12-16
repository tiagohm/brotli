import 'dart:typed_data';

// ignore_for_file: public_member_api_docs

final Transforms rfcTransforms = Transforms(121, 167, 50)
  ..unpack(
    "# #s #, #e #.# the #.com/#\u00C2\u00A0# of # and # in # to #\"#\">#\n#]# for # a # that #. # with #'# from # by #. The # on # as # is #ing #\n\t#:#ed #(# at #ly #=\"# of the #. This #,# not #er #al #='#ful #ive #less #est #ize #ous #",
    "     !! ! ,  *!  &!  \" !  ) *   * -  ! # !  #!*!  +  ,\$ !  -  %  .  / #   0  1 .  \"   2  3!*   4%  ! # /   5  6  7  8 0  1 &   \$   9 +   :  ;  < '  !=  >  ?! 4  @ 4  2  &   A *# (   B  C& ) %  ) !*# *-% A +! *.  D! %'  & E *6  F  G% ! *A *%  H! D  I!+!  J!+   K +- *4! A  L!*4  M  N +6  O!*% +.! K *G  P +%(  ! G *D +D  Q +# *K!*G!+D!+# +G +A +4!+% +K!+4!*D!+K!*K",
  );

final class Transforms {
  final int numTransforms;
  final Int32List triplets;
  final Int16List params;
  final Int8List prefixSuffixStorage;
  final Int32List prefixSuffixHeads;

  Transforms(this.numTransforms, int prefixSuffixLen, int prefixSuffixCount)
    : triplets = Int32List(numTransforms * 3),
      params = Int16List(numTransforms),
      prefixSuffixStorage = Int8List(prefixSuffixLen),
      prefixSuffixHeads = Int32List(prefixSuffixCount + 1);

  void unpack(String prefixSuffixSrc, String transformsSrc) {
    final n = prefixSuffixSrc.length;
    var index = 1;
    var j = 0;

    for (var i = 0; i < n; ++i) {
      final c = prefixSuffixSrc.codeUnitAt(i);

      if (c == 35) {
        prefixSuffixHeads[index++] = j;
      } else {
        prefixSuffixStorage[j++] = c;
      }
    }

    for (var i = 0; i < 363; ++i) {
      triplets[i] = transformsSrc.codeUnitAt(i) - 32;
    }
  }
}

/// Writes the dictionary word `src[srcOffset, srcOffset + len)`, transformed
/// with the transform number [transformIndex], into [dst] at [dstOffset].
///
/// Returns the number of bytes written.
int transformDictionaryWord(
  Int8List dst,
  int dstOffset,
  Int8List src,
  int srcOffset,
  int len,
  Transforms transforms,
  int transformIndex,
) {
  var offset = dstOffset;
  final triplets = transforms.triplets;
  final prefixSuffixStorage = transforms.prefixSuffixStorage;
  final prefixSuffixHeads = transforms.prefixSuffixHeads;
  final transformOffset = 3 * transformIndex;
  final prefixIdx = triplets[transformOffset];
  final transformType = triplets[transformOffset + 1];
  final suffixIdx = triplets[transformOffset + 2];
  var prefix = prefixSuffixHeads[prefixIdx];
  final prefixEnd = prefixSuffixHeads[prefixIdx + 1];
  var suffix = prefixSuffixHeads[suffixIdx];
  final suffixEnd = prefixSuffixHeads[suffixIdx + 1];
  var omitFirst = transformType - 11;
  var omitLast = transformType - 0;

  if (omitFirst < 1 || omitFirst > 9) {
    omitFirst = 0;
  }

  if (omitLast < 1 || omitLast > 9) {
    omitLast = 0;
  }

  while (prefix != prefixEnd) {
    dst[offset++] = prefixSuffixStorage[prefix++];
  }

  if (omitFirst > len) {
    omitFirst = len;
  }

  srcOffset += omitFirst;
  len -= omitFirst;
  len -= omitLast;

  var i = len;

  while (i > 0) {
    dst[offset++] = src[srcOffset++];
    i--;
  }

  if (transformType == 10 || transformType == 11) {
    var uppercaseOffset = offset - len;

    if (transformType == 10) {
      len = 1;
    }

    while (len > 0) {
      final c0 = dst[uppercaseOffset] & 0xFF;

      if (c0 < 0xC0) {
        if (c0 >= 97 && c0 <= 122) {
          dst[uppercaseOffset] ^= 32;
        }
        uppercaseOffset += 1;
        len -= 1;
      } else if (c0 < 0xE0) {
        dst[uppercaseOffset + 1] ^= 32;
        uppercaseOffset += 2;
        len -= 2;
      } else {
        dst[uppercaseOffset + 2] ^= 5;
        uppercaseOffset += 3;
        len -= 3;
      }
    }
  } else if (transformType == 21 || transformType == 22) {
    var shiftOffset = offset - len;
    final param = transforms.params[transformIndex];
    var scalar = (param & 0x7FFF) + (0x1000000 - (param & 0x8000));

    while (len > 0) {
      var step = 1;
      final c0 = dst[shiftOffset] & 0xFF;

      if (c0 < 0x80) {
        scalar += c0;
        dst[shiftOffset] = scalar & 0x7F;
      } else if (c0 < 0xC0) {
      } else if (c0 < 0xE0) {
        if (len >= 2) {
          final c1 = dst[shiftOffset + 1];

          scalar += (c1 & 0x3F) | ((c0 & 0x1F) << 6);
          dst[shiftOffset] = 0xC0 | ((scalar >> 6) & 0x1F);
          dst[shiftOffset + 1] = (c1 & 0xC0) | (scalar & 0x3F);

          step = 2;
        } else {
          step = len;
        }
      } else if (c0 < 0xF0) {
        if (len >= 3) {
          final c1 = dst[shiftOffset + 1];
          final c2 = dst[shiftOffset + 2];

          scalar += (c2 & 0x3F) | ((c1 & 0x3F) << 6) | ((c0 & 0x0F) << 12);

          dst[shiftOffset] = 0xE0 | ((scalar >> 12) & 0x0F);
          dst[shiftOffset + 1] = (c1 & 0xC0) | ((scalar >> 6) & 0x3F);
          dst[shiftOffset + 2] = (c2 & 0xC0) | (scalar & 0x3F);

          step = 3;
        } else {
          step = len;
        }
      } else if (c0 < 0xF8) {
        if (len >= 4) {
          final c1 = dst[shiftOffset + 1];
          final c2 = dst[shiftOffset + 2];
          final c3 = dst[shiftOffset + 3];

          scalar +=
              (c3 & 0x3F) |
              ((c2 & 0x3F) << 6) |
              ((c1 & 0x3F) << 12) |
              ((c0 & 0x07) << 18);

          dst[shiftOffset] = 0xF0 | ((scalar >> 18) & 0x07);
          dst[shiftOffset + 1] = (c1 & 0xC0) | ((scalar >> 12) & 0x3F);
          dst[shiftOffset + 2] = (c2 & 0xC0) | ((scalar >> 6) & 0x3F);
          dst[shiftOffset + 3] = (c3 & 0xC0) | (scalar & 0x3F);

          step = 4;
        } else {
          step = len;
        }
      }

      shiftOffset += step;
      len -= step;

      if (transformType == 21) {
        len = 0;
      }
    }
  }

  while (suffix != suffixEnd) {
    dst[offset++] = prefixSuffixStorage[suffix++];
  }

  return offset - dstOffset;
}
