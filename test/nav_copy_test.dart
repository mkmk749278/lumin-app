import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Directions must name a tab the app has.
///
/// The five tabs were renamed on 2026-11-26 and about twenty sentences kept
/// sending people to "the Trade tab", "Menu → Subscription" and a
/// "Settings → API keys" screen that had been deleted. Most of them are
/// refusals: the user is already stuck when they read one. The live names are
/// read from the navigation bar itself, so the next rename fails here.
void main() {
  test('no user-visible direction names a tab that does not exist', () {
    final live = RegExp(r"NavigationDestination\(.*label: '([^']+)'")
        .allMatches(File('lib/app/nav_shell.dart').readAsStringSync())
        .map((m) => m.group(1)!)
        .toSet();
    expect(live, hasLength(5));

    final direction = RegExp(
        r'\b(Trade|Pulse|Signals|Charts|Menu|Settings|Desk|Setups|Markets|'
        r'Execution|Account)\s*(?:→|tabs?\b)');
    final offenders = <String>[];
    for (final f in Directory('lib')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'))) {
      final code = f
          .readAsLinesSync()
          .where((l) => !l.trimLeft().startsWith('//'))
          .join('\n')
          // A sentence wrapped over adjacent literals is one sentence.
          .replaceAll(RegExp(r"'\s*\n\s*'"), '');
      for (final lit in RegExp(r"'[^'\n]*'|" r'"[^"\n]*"').allMatches(code)) {
        for (final m in direction.allMatches(lit.group(0)!)) {
          if (!live.contains(m.group(1))) {
            offenders.add('${f.path}: ${m.group(0)} in ${lit.group(0)}');
          }
        }
      }
    }
    expect(offenders, isEmpty);
  });

  test('signed dollars are never assembled by hand', () {
    // `'${v >= 0 ? '+' : ''}\$${v...}'` prints a loss as "$-0.07".
    final handBuilt = RegExp(r"\?\s*'\+'\s*:\s*''\}'?\s*'?\\\$");
    final offenders = [
      for (final f in Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart')))
        if (handBuilt.hasMatch(f.readAsStringSync())) f.path,
    ];
    expect(offenders, isEmpty, reason: 'use formatPnl');
  });
}
