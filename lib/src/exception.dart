/// Thrown when Brotli-compressed data is invalid or corrupted.
///
/// It's a [FormatException], so it can be handled like the errors thrown by
/// other `dart:convert` codecs.
final class BrotliException extends FormatException {
  /// Creates a [BrotliException] with the given [message].
  const BrotliException(super.message);

  @override
  String toString() => 'BrotliException: $message';
}
