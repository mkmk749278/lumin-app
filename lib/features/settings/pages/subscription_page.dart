/// Subscription page — the paid plans via Google Play Billing.
///
/// Closed signals are FREE.  2026-09-25 (owner): LIVE signals need an
/// account plus a plan, after 3 free days from sign-up:
///   * Signals (₹499/mo)  — the live signal feed.
///   * Assist  (₹1000/mo) — live signals + one-tap "take trade".
///   * Auto    (₹2000/mo) — live signals + hands-off auto-execution.
/// Each
/// purchase is verified server-side by the engine
/// (`POST /api/billing/play/verify`), the entitlement source of truth.  The
/// paid feature is automation *software functionality* run on the user's own
/// exchange keys (Lumin never custodies funds) — not investment advice.
///
/// Product IDs MUST match the Play Console products AND the engine's
/// GOOGLE_PLAY_ASSIST/AUTO_PRODUCT_IDS env.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../data/app_config.dart';
import '../../../data/auth_service.dart';
import '../../../data/play_billing_service.dart';
import '../../../data/repository.dart';
import '../../../shared/format.dart';
import '../../../shared/tokens.dart';
import '../../../shared/widgets/free_tier_gate.dart';
import '../../../shared/widgets/lumin_card.dart';
import '../../trial/trial_offer_tile.dart';
import '../../../shared/widgets/page_skeleton.dart';
import '../../../shared/entitlement_copy.dart';

/// Play Console subscription product ids.  Keep in lockstep with the
/// engine's GOOGLE_PLAY_{SIGNALS,ASSIST,AUTO}_PRODUCT_IDS env.
///   * Signals (₹499/mo)  — the live signal feed (owner, 2026-09-25).
///   * Assist  (₹1000/mo) — live signals + one-tap "take trade".
///   * Auto    (₹2000/mo) — live signals + hands-off auto-execution.
/// A product missing from Play Console is simply not returned by the store
/// query, so its tile does not render; nothing here assumes it exists.
const String kSignalsMonthlyId = 'lumin_signals_monthly';
const String kAssistMonthlyId = 'lumin_assist_monthly';
const String kAutoMonthlyId = 'lumin_auto_monthly';
const Set<String> kSubscriptionProductIds = {
  kSignalsMonthlyId,
  kAssistMonthlyId,
  kAutoMonthlyId,
};

class SubscriptionPage extends StatefulWidget {
  const SubscriptionPage({super.key});

  @override
  State<SubscriptionPage> createState() => _SubscriptionPageState();
}

class _SubscriptionPageState extends State<SubscriptionPage> {
  PlayBillingService? _billing;
  StreamSubscription<PlayBillingEvent>? _eventSub;

  bool _initialised = false;
  bool _available = false;
  bool _loading = true;
  bool _purchaseInFlight = false;
  String? _loadError;
  List<ProductDetails> _products = const [];

  /// Referral state (Phase 2, 2026-07-21) — when the ENGINE says this
  /// user holds the one-time referral discount, the tiles sell the
  /// `referral50` Play offer instead of the base plan.  Engine-gated:
  /// the offer is developer-determined in Play Console, so surfacing it
  /// only on `discountEligible` IS the eligibility enforcement.
  ReferralStats? _referral;
  final Set<String> _discountedIds = <String>{};
  final Map<String, String> _basePriceById = <String, String>{};

  /// Current plan, rendered persistently (2026-07-17 — before this the
  /// page showed the identical marketing pitch to a paying Auto
  /// subscriber; the only status signal was a purchase-time snackbar).
  /// Seeded from the cached tier for an instant first frame, then
  /// refreshed from `GET /api/profile` — the engine's truth wins.
  String? _tier;
  String? _paidUntil;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_initialised) return;
    _initialised = true;
    final scope = AppConfigScope.of(context);
    final auth = scope.auth;
    _tier = scope.tier;
    _paidUntil = auth?.currentPaidUntil();
    if (auth == null) {
      // Mock/preview mode (no live auth) — nothing to purchase against.
      setState(() {
        _loading = false;
        _available = false;
        _loadError = 'Billing is unavailable in preview mode.';
      });
      return;
    }
    final billing = PlayBillingService(repo: scope.repo, auth: auth);
    _billing = billing;
    _eventSub = billing.events.listen(_onBillingEvent);
    billing.start();
    _bootstrap();
    _refreshCurrentPlan(scope.repo, auth);
  }

  /// Engine-truth refresh of the current plan.  Also feeds the
  /// AuthService cache so the Menu subtitle / tier gates update in
  /// lockstep with what this page shows.
  Future<void> _refreshCurrentPlan(LuminRepository repo, AuthService auth) async {
    try {
      final p = await repo.fetchProfile();
      auth.cacheEngineMetadata(
        userId: p.userId,
        tier: p.tier,
        paidUntil: p.paidUntil,
        needsOnboarding: p.needsOnboarding,
        displayName: p.displayName,
      );
      if (mounted) {
        setState(() {
          _tier = p.tier;
          _paidUntil = p.paidUntil;
        });
      }
    } catch (_) {
      // Offline — keep the cached tier already seeded.
    }
  }

  void _retry() {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    _bootstrap();
  }

  Future<void> _bootstrap() async {
    final billing = _billing!;
    try {
      final available = await billing.isAvailable();
      if (!available) {
        if (mounted) {
          setState(() {
            _available = false;
            _loading = false;
            _loadError = 'Google Play Billing is not available on this device.';
          });
        }
        return;
      }
      // Referral discount state — best-effort: an offline referral read
      // must never block the paywall (the user just sees base prices).
      ReferralStats? referral;
      try {
        referral = await AppConfigScope.of(context).repo.getReferralStats();
      } catch (_) {}
      final all = await billing.loadProducts(kSubscriptionProductIds);
      final eligible = referral != null &&
          referral.rewardsEnabled &&
          referral.discountEligible;
      final offerId = referral?.discountOfferId;
      // One tile per product: the referral offer entry for an eligible
      // referee (when the owner has created it in Play Console), the
      // base-plan entry for everyone else.
      final products = <ProductDetails>[];
      final discountedIds = <String>{};
      final basePriceById = <String, String>{};
      for (final id in kSubscriptionProductIds) {
        final base = pickPlanOffer(
          products: all,
          productId: id,
          discountEligible: false,
        );
        if (base != null) basePriceById[id] = base.price;
        final pick = pickPlanOffer(
          products: all,
          productId: id,
          discountEligible: eligible,
          discountOfferId: offerId,
        );
        if (pick == null) continue;
        if (eligible &&
            offerId != null &&
            googlePlayOfferIdOf(pick) == offerId) {
          discountedIds.add(id);
        }
        products.add(pick);
      }
      // Cheapest first: Signals (₹499), Assist (₹1000), Auto (₹2000).
      products.sort((a, b) => a.rawPrice.compareTo(b.rawPrice));
      if (mounted) {
        setState(() {
          _available = true;
          _products = products;
          _referral = referral;
          _discountedIds
            ..clear()
            ..addAll(discountedIds);
          _basePriceById
            ..clear()
            ..addAll(basePriceById);
          _loading = false;
          _loadError = products.isEmpty
              ? 'No subscription plans are available right now.'
              : null;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _loadError = e is TimeoutException
              ? 'Google Play did not answer in time. Check your connection '
                  'and try again.'
              : 'Could not load plans — check your connection and try again.';
        });
      }
    }
  }

  void _onBillingEvent(PlayBillingEvent event) {
    if (!mounted) return;
    switch (event.status) {
      case PlayBillingStatus.pending:
        setState(() => _purchaseInFlight = true);
        _snack('Purchase pending…');
        break;
      case PlayBillingStatus.entitled:
        // Stay on the page and flip it into its subscribed state —
        // popping away used to be the only confirmation the user ever
        // saw, which is how "am I even subscribed?" support screenshots
        // happened.
        setState(() {
          _purchaseInFlight = false;
          _tier = event.result?.tier ?? _tier;
          _paidUntil = event.result?.paidUntil ?? _paidUntil;
        });
        final t = tierDisplayName(event.result?.tier);
        _snack('$t plan active — automation unlocked.');
        break;
      case PlayBillingStatus.notEntitled:
        setState(() => _purchaseInFlight = false);
        _snack('Subscription not active (${event.message ?? 'unknown'}).');
        break;
      case PlayBillingStatus.canceled:
        setState(() => _purchaseInFlight = false);
        break;
      case PlayBillingStatus.error:
        setState(() => _purchaseInFlight = false);
        _snack(event.message ?? 'Purchase failed.');
        break;
    }
  }

  void _snack(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 3)),
    );
  }

  Future<void> _buy(ProductDetails product) async {
    if (_purchaseInFlight) return;
    setState(() => _purchaseInFlight = true);
    try {
      await _billing!.buy(product);
    } catch (_) {
      if (mounted) {
        setState(() => _purchaseInFlight = false);
        _snack('Could not start the purchase. Please try again.');
      }
    }
  }

  Future<void> _restore() async {
    try {
      await _billing?.restore();
      _snack('Checking for previous purchases…');
    } catch (_) {
      _snack('Restore did not complete. Please try again.');
    }
  }

  Future<void> _openPlayManage() async {
    final uri = Uri.parse(playManageSubscriptionUrl(_tier));
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      _snack('Open Google Play › Subscriptions to manage your plan.');
    }
  }

  @override
  void dispose() {
    _eventSub?.cancel();
    _billing?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Subscription')),
      body: ListView(
        physics: const BouncingScrollPhysics(),
        children: [
          const SizedBox(height: LuminSpacing.md),
          // Free-trial offer, if this user still has one. Above the plans on
          // purpose: someone weighing a subscription deserves to know they
          // can have it free for a week first. Invisible unless the engine
          // says the offer is available.
          TrialOfferBanner(
            onClaimed: (trial) => setState(() {
              _tier = trial.tier ?? _tier;
              _paidUntil = trial.expiresAt ?? _paidUntil;
            }),
          ),
          if (isPaidTier(_tier))
            Padding(
              padding:
                  const EdgeInsets.symmetric(horizontal: LuminSpacing.lg),
              child: CurrentPlanCard(
                tier: _tier,
                paidUntil: _paidUntil,
                onManage: _openPlayManage,
              ),
            )
          else
            _heroCard(),
          const SizedBox(height: LuminSpacing.md),
          _tierComparison(),
          const SizedBox(height: LuminSpacing.md),
          _plans(),
          const SizedBox(height: LuminSpacing.sm),
          _restoreButton(),
          const SizedBox(height: LuminSpacing.md),
          _disclaimer(),
          const SizedBox(height: LuminSpacing.xl),
        ],
      ),
    );
  }

  Widget _heroCard() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: LuminSpacing.lg),
      child: Container(
        padding: const EdgeInsets.all(LuminSpacing.lg),
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: [
              LuminColors.accent.withValues(alpha: 0.18),
              LuminColors.accent.withValues(alpha: 0.05),
            ],
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
          ),
          borderRadius: BorderRadius.circular(LuminRadii.lg),
          border: Border.all(color: LuminColors.accent.withValues(alpha: 0.30)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: const [
            Icon(Icons.workspace_premium, color: LuminColors.accent, size: 32),
            SizedBox(height: LuminSpacing.sm),
            Text(
              'Lumin Pro',
              style: TextStyle(
                color: LuminColors.textPrimary,
                fontSize: 22,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.5,
              ),
            ),
            SizedBox(height: LuminSpacing.xs),
            Text(
              'Closed signals and their results are free. Live signals '
              'need the Signals plan, and come with Assist and Auto too. '
              'Assist adds one-tap trades; Auto trades hands-off on your '
              'own exchange keys.',
              style: TextStyle(
                color: LuminColors.textSecondary,
                fontSize: 13,
                height: 1.4,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _tierComparison() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: LuminSpacing.lg),
      child: LuminCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Header row — Free / Signals / Assist / Auto column labels.
            Row(
              children: const [
                Expanded(flex: 5, child: SizedBox()),
                Expanded(child: Center(child: _ColHead('FREE'))),
                Expanded(child: Center(child: _ColHead('SIGNALS'))),
                Expanded(child: Center(child: _ColHead('ASSIST'))),
                Expanded(child: Center(child: _ColHead('AUTO'))),
              ],
            ),
            const SizedBox(height: LuminSpacing.sm),
            _featureRow('Closed signals + results', true, true, true, true),
            _featureRow('Live signals + entry / SL / TP', false, true, true, true),
            _featureRow('Paper trading on live signals', false, true, true, true),
            _featureRow('One-tap "take trade"', false, false, true, true),
            _featureRow('Hands-off auto-execution', false, false, false, true),
            _featureRow('Per-strategy & risk controls', false, false, false, true),
            const SizedBox(height: LuminSpacing.xs),
            const Text(
              EntitlementCopy.newAccount,
              style: TextStyle(color: LuminColors.textMuted, fontSize: 11),
            ),
          ],
        ),
      ),
    );
  }

  Widget _featureRow(
    String label,
    bool free,
    bool signals,
    bool assist,
    bool auto,
  ) {
    Widget mark(bool on, Color onColor) => Center(
          child: Icon(
            on ? Icons.check_circle : Icons.remove_circle_outline,
            color: on ? onColor : LuminColors.textMuted,
            size: 15,
          ),
        );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: LuminSpacing.xs),
      child: Row(
        children: [
          Expanded(
            flex: 5,
            child: Text(
              label,
              style: const TextStyle(
                color: LuminColors.textPrimary,
                fontSize: 12,
              ),
            ),
          ),
          Expanded(child: mark(free, LuminColors.success)),
          Expanded(child: mark(signals, LuminColors.accent)),
          Expanded(child: mark(assist, LuminColors.accent)),
          Expanded(child: mark(auto, LuminColors.accent)),
        ],
      ),
    );
  }

  Widget _plans() {
    if (_loading) {
      return const PageSkeleton(inline: true, cards: 2);
    }
    if (!_available || _products.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: LuminSpacing.lg),
        child: LuminCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _loadError ?? 'Subscription plans are unavailable right now.',
                style: const TextStyle(
                  color: LuminColors.textSecondary,
                  fontSize: 13,
                  height: 1.4,
                ),
              ),
              if (_billing != null) ...[
                const SizedBox(height: LuminSpacing.sm),
                TextButton(
                  key: const Key('subscription.retry'),
                  onPressed: _retry,
                  child: const Text('Try again'),
                ),
              ],
            ],
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: LuminSpacing.lg),
      child: Column(
        children: [
          for (final p in _products) ...[
            _planTile(p),
            const SizedBox(height: LuminSpacing.sm),
          ],
        ],
      ),
    );
  }

  Widget _planTile(ProductDetails product) {
    final isAuto = product.id == kAutoMonthlyId;
    final label = switch (product.id) {
      kAutoMonthlyId => 'Auto',
      kSignalsMonthlyId => 'Signals',
      _ => 'Assist',
    };
    const unit = '/ month';
    final note = switch (product.id) {
      kAutoMonthlyId => 'Hands-off — every eligible signal auto-executed',
      kSignalsMonthlyId => 'Live signals — entry, stop-loss and target as they fire',
      _ => 'One-tap — take any signal in a tap',
    };
    // Referral discount tile state: the price on `product` IS the offer's
    // first-phase (discounted) price straight from Play; the struck-out
    // base price gives the discount its reference point.
    final hasDiscount = _discountedIds.contains(product.id);
    final basePrice = _basePriceById[product.id];
    final discountPct = _referral?.discountPercent ?? 0;
    // Subscribed users never re-buy from this page: the owned tile is
    // labelled CURRENT PLAN, and switching plans routes through Google
    // Play's manage screen (a plain buy() would open a second parallel
    // subscription — plan changes need Play-side proration).
    final subscribed = isPaidTier(_tier);
    final ownedProductId = switch ((_tier ?? '').toLowerCase()) {
      'signals' => kSignalsMonthlyId,
      'assist' => kAssistMonthlyId,
      'auto' || 'paid' => kAutoMonthlyId,
      _ => null,
    };
    final owned = product.id == ownedProductId;
    return Opacity(
      opacity: _purchaseInFlight ? 0.6 : 1.0,
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(LuminRadii.md),
        child: InkWell(
          borderRadius: BorderRadius.circular(LuminRadii.md),
          onTap: _purchaseInFlight
              ? null
              : subscribed
                  ? _openPlayManage
                  : () => _buy(product),
          child: Container(
            padding: const EdgeInsets.all(LuminSpacing.md),
            decoration: BoxDecoration(
              color: owned
                  ? LuminColors.success.withValues(alpha: 0.08)
                  : isAuto
                      ? LuminColors.accent.withValues(alpha: 0.10)
                      : LuminColors.bgCard,
              borderRadius: BorderRadius.circular(LuminRadii.md),
              border: Border.all(
                color: owned
                    ? LuminColors.success.withValues(alpha: 0.55)
                    : isAuto
                        ? LuminColors.accent.withValues(alpha: 0.50)
                        : LuminColors.cardBorder,
                width: (owned || isAuto) ? 1.5 : 1,
              ),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Text(
                            label,
                            style: const TextStyle(
                              color: LuminColors.textPrimary,
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          if (owned) ...[
                            const SizedBox(width: LuminSpacing.sm),
                            _pill('CURRENT PLAN', LuminColors.success),
                          ] else if (hasDiscount && !subscribed) ...[
                            const SizedBox(width: LuminSpacing.sm),
                            _pill(
                              '$discountPct% OFF 1ST MONTH',
                              LuminColors.success,
                            ),
                          ] else if (isAuto && !subscribed) ...[
                            const SizedBox(width: LuminSpacing.sm),
                            _pill('RECOMMENDED', LuminColors.accent),
                          ],
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        owned
                            ? 'Your active plan — tap to manage in Google Play'
                            : subscribed
                                ? 'Switch plans in Google Play'
                                : note,
                        style: const TextStyle(
                          color: LuminColors.textSecondary,
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ),
                ),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    if (hasDiscount &&
                        basePrice != null &&
                        basePrice != product.price)
                      Text(
                        basePrice,
                        style: const TextStyle(
                          color: LuminColors.textMuted,
                          fontSize: 12,
                          decoration: TextDecoration.lineThrough,
                        ),
                      ),
                    Text(
                      product.price, // Play-formatted, localised currency
                      style: const TextStyle(
                        color: LuminColors.textPrimary,
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.3,
                      ),
                    ),
                    Text(
                      hasDiscount ? 'first month' : unit,
                      style: const TextStyle(
                        color: LuminColors.textMuted,
                        fontSize: 11,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _restoreButton() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: LuminSpacing.lg),
      child: SizedBox(
        width: double.infinity,
        child: TextButton(
          onPressed: _available ? _restore : null,
          child: const Text(
            'Restore purchases',
            style: TextStyle(color: LuminColors.textSecondary),
          ),
        ),
      ),
    );
  }

  Widget _disclaimer() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: LuminSpacing.lg),
      child: Text(
        'Crypto trading carries substantial risk of loss. Signals are '
        'information, not financial advice. Assist and Auto '
        'are trade-automation tools that act on your own connected exchange '
        'account with your own keys, and past results '
        'do not guarantee future performance. You are responsible for your '
        'trades. Subscriptions are billed through Google Play and renew '
        'automatically until cancelled; manage or cancel anytime in Google '
        'Play › Subscriptions.',
        style: TextStyle(
          color: LuminColors.textMuted.withValues(alpha: 0.85),
          fontSize: 12,
          height: 1.5,
        ),
      ),
    );
  }
}

Widget _pill(String text, Color color) => Container(
      padding: const EdgeInsets.symmetric(
        horizontal: LuminSpacing.sm,
        vertical: 2,
      ),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(LuminRadii.pill),
      ),
      child: Text(
        text,
        style: const TextStyle(
          color: LuminColors.bgDeep,
          fontSize: 11,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.6,
        ),
      ),
    );

/// Persistent "you are subscribed" card shown at the top of the
/// Subscription page (and pumped directly in widget tests).  Public so
/// tests don't need billing / scope plumbing.
class CurrentPlanCard extends StatelessWidget {
  const CurrentPlanCard({
    super.key,
    required this.tier,
    required this.paidUntil,
    required this.onManage,
  });

  final String? tier;
  final String? paidUntil;
  final VoidCallback onManage;

  @override
  Widget build(BuildContext context) {
    final renewal = formatPaidUntil(paidUntil);
    return Container(
      padding: const EdgeInsets.all(LuminSpacing.lg),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [
            LuminColors.success.withValues(alpha: 0.16),
            LuminColors.success.withValues(alpha: 0.04),
          ],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(LuminRadii.lg),
        border: Border.all(color: LuminColors.success.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.verified_rounded,
                  color: LuminColors.success, size: 22),
              const SizedBox(width: LuminSpacing.sm),
              const Text(
                'CURRENT PLAN',
                style: TextStyle(
                  color: LuminColors.success,
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.0,
                ),
              ),
            ],
          ),
          const SizedBox(height: LuminSpacing.sm),
          Text(
            '${tierDisplayName(tier)} plan',
            style: const TextStyle(
              color: LuminColors.textPrimary,
              fontSize: 22,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.5,
            ),
          ),
          const SizedBox(height: LuminSpacing.xs),
          Text(
            renewal != null
                ? 'Active — renews via Google Play · paid until $renewal'
                : 'Active — renews via Google Play',
            style: const TextStyle(
              color: LuminColors.textSecondary,
              fontSize: 13,
              height: 1.4,
            ),
          ),
          const SizedBox(height: LuminSpacing.md),
          OutlinedButton.icon(
            onPressed: onManage,
            style: OutlinedButton.styleFrom(
              foregroundColor: LuminColors.textPrimary,
              side: BorderSide(
                color: LuminColors.success.withValues(alpha: 0.45),
              ),
              padding: const EdgeInsets.symmetric(
                horizontal: LuminSpacing.lg,
                vertical: LuminSpacing.sm,
              ),
            ),
            icon: const Icon(Icons.open_in_new_rounded, size: 15),
            label: const Text(
              'Manage in Google Play',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }
}

/// Small column header used in the Free / Assist / Auto comparison table.
class _ColHead extends StatelessWidget {
  const _ColHead(this.label);
  final String label;

  @override
  Widget build(BuildContext context) {
    // One line, scaled down to fit: on a narrow phone 'SIGNALS' and
    // 'ASSIST' used to wrap mid-word in their quarter-width column.
    return FittedBox(
      fit: BoxFit.scaleDown,
      child: Text(
        label,
        maxLines: 1,
        softWrap: false,
        style: const TextStyle(
          color: LuminColors.textMuted,
          fontSize: 11,
          letterSpacing: 0.8,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}
