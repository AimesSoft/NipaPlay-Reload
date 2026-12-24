/// The saved format is either literal text or a named expression such as
/// "rule/pattern/". Slashes inside the pattern belong to the expression.
final class DanmakuBlockRules {
  DanmakuBlockRules(Iterable<String> words) {
    final literals = <String>[];
    final patterns = <String>[];
    for (final word in words.toSet()) {
      if (word.isEmpty) continue;
      final slash = word.indexOf('/');
      if (slash <= 0 || slash == word.length - 1 || !word.endsWith('/')) {
        literals.add(word);
        continue;
      }
      final pattern = word.substring(slash + 1, word.length - 1);
      if (pattern.isEmpty) continue;
      try {
        final expression = RegExp(pattern);
        // Captures and back-references must retain their original numbering.
        if (pattern.contains('(') || pattern.contains(r'\')) {
          _expressions.add(expression);
        } else {
          patterns.add(pattern);
        }
      } on FormatException {
        // A damaged saved rule must not hide every comment or break playback.
      }
    }
    if (patterns.isEmpty && literals.length <= 3) {
      _literals.addAll(literals);
      return;
    }
    // Search independent alternatives together, bounded for large blocklists.
    final alternatives = <String>[...literals.map(RegExp.escape), ...patterns];
    for (var i = 0; i < alternatives.length; i += 64) {
      final chunk = alternatives.skip(i).take(64);
      _expressions.add(RegExp(chunk.join('|')));
    }
  }

  final _literals = <String>[];
  final _expressions = <RegExp>[];

  bool get isEmpty => _literals.isEmpty && _expressions.isEmpty;

  bool matches(String content) {
    for (final word in _literals) {
      if (content.contains(word)) return true;
    }
    for (final regex in _expressions) {
      if (regex.hasMatch(content)) return true;
    }
    return false;
  }
}
