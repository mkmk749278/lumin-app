/// The real-money confirmation shown before auto-trade is switched to LIVE.
///
/// One dialog for both places that can switch it on (Execution → Live and
/// Auto-trade settings). They used to carry their own copies, and the copies
/// went stale (found 2026-12-24): the Execution one still said orders are
/// placed "while the app is open" and that auto-trade "pauses when the app
/// backgrounds". That described the phone-side watcher, which no longer
/// exists. Orders are placed by Lumin's server, so a user who closed the app
/// believing it had paused would have kept trading.
///
/// Sizing: the engine sizes at a fixed notional (`qty = notional / entry`),
/// so leverage changes the margin used and never the order size.
library;

import 'package:flutter/material.dart';

import '../../shared/tokens.dart';

const String kEnableLiveSummary =
    'Lumin will place real futures orders on your connected exchange for '
    'every eligible signal, without asking you each time.';

const String kEnableLiveDetails =
    '• Orders come from Lumin\'s server, so this keeps running when the app '
    'is closed or your phone is off\n'
    '• Each order uses the position size you set. Leverage changes the '
    'margin used, not the order size\n'
    '• One entry per signal\n'
    '• To stop new orders, turn the LIVE switch off. That does not close '
    'positions already open';

/// Returns true only when the user taps "Enable LIVE".
Future<bool?> showEnableLiveDialog(BuildContext context) {
  return showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: LuminColors.bgCard,
      title: const Row(
        children: [
          Icon(Icons.warning_amber_rounded, color: LuminColors.loss, size: 20),
          SizedBox(width: LuminSpacing.sm),
          Expanded(
            child: Text(
              'Enable LIVE auto-trade?',
              style: TextStyle(
                color: LuminColors.textPrimary,
                fontSize: 16,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
      content: const SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              kEnableLiveSummary,
              style: TextStyle(
                color: LuminColors.textPrimary,
                fontSize: 13,
                height: 1.4,
              ),
            ),
            SizedBox(height: LuminSpacing.sm),
            Text(
              kEnableLiveDetails,
              style: TextStyle(
                color: LuminColors.textSecondary,
                fontSize: 12,
                height: 1.5,
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(false),
          child: const Text(
            'Cancel',
            style: TextStyle(color: LuminColors.textSecondary),
          ),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: LuminColors.loss,
            foregroundColor: LuminColors.bgDeep,
          ),
          onPressed: () => Navigator.of(ctx).pop(true),
          child: const Text(
            'Enable LIVE',
            style: TextStyle(fontWeight: FontWeight.w700),
          ),
        ),
      ],
    ),
  );
}
