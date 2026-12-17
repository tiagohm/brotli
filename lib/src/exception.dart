/// Thrown when Brotli-compressed data is invalid or corrupted.
///
/// It's a [FormatException], so it can be handled like the errors thrown by
/// other `dart:convert` codecs.
///
/// A [BrotliLimitException], thrown when the decompressed data would exceed
/// a size limit, is a [BrotliException] too.
final class BrotliException extends FormatException {
  /// Creates a [BrotliException] with the given [message].
  const BrotliException(super.message);

  @override
  String toString() => 'BrotliException: $message';
}

/// Thrown when the decompressed data would be larger than the limit set with
/// `maxDecodedLength`.
///
/// The limit protects against "decompression bombs": small inputs that
/// decompress to gigabytes. It's checked against the length that each part of
/// the stream declares before it's decoded, so such an input is rejected
/// before its data is decompressed.
///
/// It's a [BrotliException], so code that rejects invalid data also rejects
/// data that is too large; catch it first to tell them apart.
final class BrotliLimitException extends BrotliException {
  /// Creates a [BrotliLimitException] for a [limit] of decompressed bytes.
  const BrotliLimitException(this.limit) : super('Decompressed data exceeds the limit of $limit bytes');

  /// The largest number of decompressed bytes that were allowed.
  final int limit;

  @override
  String toString() => 'BrotliLimitException: $message';
}
