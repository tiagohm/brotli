// ignore_for_file: public_member_api_docs

/// A cursor over the compressed input bytes.
final class InputStream {
  final List<int> data;
  int offset;

  InputStream(this.data, {this.offset = 0});
}
