import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumin/features/trade/enable_live_dialog.dart';

/// The LIVE confirmation told users auto-trade pauses when the app is in the
/// background. Orders come from the server, so it does not (2026-12-24).
void main() {
  testWidgets('says trading continues with the app closed; Enable returns true',
      (tester) async {
    bool? result;
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () async => result = await showEnableLiveDialog(context),
          child: const Text('open'),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.textContaining('keeps running when the app'), findsOneWidget);
    expect(find.textContaining('does not close'), findsOneWidget);
    expect(find.textContaining('Binance'), findsNothing,
        reason: 'the user may be on CoinDCX');

    await tester.tap(find.text('Enable LIVE'));
    await tester.pumpAndSettle();
    expect(result, isTrue);
  });

  test('no screen says auto-trade stops with the app, or keeps its own dialog',
      () {
    final stale = RegExp(
        r"'[^']*(auto-trade pauses when|while the app is open)",
        caseSensitive: false);
    final titles = <String>[];
    for (final f in Directory('lib')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'))) {
      final src = f.readAsStringSync();
      expect(stale.hasMatch(src), isFalse, reason: f.path);
      if (src.contains("'Enable LIVE auto-trade?'")) titles.add(f.path);
    }
    expect(titles, ['lib/features/trade/enable_live_dialog.dart']);
  });
}
