import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The setups are rule-based, so the app calls them strategies (owner,
/// 2026-12-24). "AI agents" / "AI analysts" described something that is not
/// there. Derived from the tree so a new screen is covered without a list.
void main() {
  test('no screen calls the strategies AI agents, analysts or specialists', () {
    final bad = <String>[];
    for (final f in Directory('lib').listSync(recursive: true)) {
      if (f is! File || !f.path.endsWith('.dart')) continue;
      final lines = f.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        final l = lines[i].trimLeft();
        if (l.startsWith('//')) continue;
        if (RegExp(r'\bAI (agent|analyst|specialist)s?\b',
                caseSensitive: false)
            .hasMatch(l)) {
          bad.add('${f.path}:${i + 1}');
        }
      }
    }
    expect(bad, isEmpty);
  });
}
