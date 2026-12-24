/// One inclusive byte interval from a 206 response. The body length is the
/// fragment's size, while [total] is the size of the entire representation.
final class HttpByteRange {
  const HttpByteRange._(this.start, this.end, this.total);

  final int start;
  final int end;
  final int? total;
  int get length => end - start + 1;

  static final _pattern = RegExp(
    r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$',
    caseSensitive: false,
  );

  static HttpByteRange? parse(String? value, {int? contentLength}) {
    if (value == null) return null;
    final match = _pattern.firstMatch(value.trim());
    if (match == null) return null;
    final start = int.tryParse(match[1]!);
    final end = int.tryParse(match[2]!);
    final total = int.tryParse(match[3]!);
    if (start == null ||
        end == null ||
        end < start ||
        end + 1 <= 0 ||
        (match[3] != '*' && (total == null || total <= end))) {
      return null;
    }
    final range = HttpByteRange._(start, end, total);
    if (contentLength != null &&
        contentLength >= 0 &&
        contentLength != range.length) {
      return null;
    }
    return range;
  }
}
