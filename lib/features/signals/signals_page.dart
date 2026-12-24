/// Signals — live + closed feed.
///
/// Filter chips trigger a re-fetch via the repository.  When the
/// "Closed" filter is active, a second row of sub-filter chips appears
/// (All / TP / SL / Invalidated / Expired) and is applied client-side
/// so we don't multiply API requests for what is essentially a status
/// projection of the same closed-pool.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../auth/widgets/account_required.dart';
import 'live_signals_banner.dart';
import 'package:http/http.dart' as http;

import '../../app/foreground_refresh.dart';
import '../../app/scroll_to_top.dart';
import '../charts/chart_page.dart';
import '../../data/app_config.dart';
import '../../data/mock_data.dart';
import '../../data/repository.dart';
import '../../data/server_side_execution_models.dart';
import '../../shared/format.dart';
import '../../shared/tokens.dart';
import '../../shared/widgets/free_tier_gate.dart';
import '../../shared/widgets/lumin_card.dart';
import '../../shared/widgets/preview_badge.dart';
import '../../shared/widgets/shimmer.dart';
import '../../shared/widgets/upsell_banners.dart';
import 'signal_language.dart';
import 'signal_snap.dart';
import 'take_signal_sheet.dart';
import '../../shared/friendly_error.dart';
import '../../shared/haptics.dart';
import '../../shared/widgets/arrival_entrance.dart';

/// Fetch mark prices for a batch of symbols from Binance's public
/// premiumIndex endpoint.  Fires requests concurrently; any individual
/// failure is silently dropped so a single bad symbol can't block the
/// rest.  Returns a map of symbol → mark price for every symbol that
/// responded successfully.
///
/// [client] is a long-lived connection pool owned by the caller
/// (_SignalsPageState) so TCP connections are reused across 5 s polls
/// instead of being torn down and re-established every tick.
Future<Map<String, double>> _fetchMarkPrices(
  List<String> symbols,
  http.Client client,
) async {
  if (symbols.isEmpty) return const {};
  final results = await Future.wait(
    symbols.map((sym) async {
      try {
        final uri = Uri.parse(
            'https://fapi.binance.com/fapi/v1/premiumIndex?symbol=$sym');
        final resp = await client.get(uri).timeout(const Duration(seconds: 8));
        if (resp.statusCode != 200) return MapEntry(sym, 0.0);
        final j = jsonDecode(resp.body);
        if (j is Map<String, dynamic> && j['markPrice'] != null) {
          final price = double.tryParse(j['markPrice'].toString()) ?? 0.0;
          return MapEntry(sym, price);
        }
        return MapEntry(sym, 0.0);
      } catch (_) {
        return MapEntry(sym, 0.0);
      }
    }),
    eagerError: false,
  );
  final out = <String, double>{};
  for (final e in results) {
    if (e.value > 0) out[e.key] = e.value;
  }
  return out;
}

enum _SignalFilter { all, open, closed }

extension _FilterStr on _SignalFilter {
  String get apiValue {
    switch (this) {
      case _SignalFilter.open:
        return 'open';
      case _SignalFilter.closed:
        return 'closed';
      case _SignalFilter.all:
        return 'all';
    }
  }

  String get label =>
      '${name[0].toUpperCase()}${name.substring(1)}';
}

enum _ClosedSubFilter { all, tp, sl, invalidated, expired }

extension _SubFilterStr on _ClosedSubFilter {
  String get label {
    switch (this) {
      case _ClosedSubFilter.all:
        return 'All';
      case _ClosedSubFilter.tp:
        return 'TP';
      case _ClosedSubFilter.sl:
        return 'SL';
      case _ClosedSubFilter.invalidated:
        return 'Invalidated';
      case _ClosedSubFilter.expired:
        return 'Expired';
    }
  }
}

/// Detect post-pre-TP-grab BE-ratchet state.  The engine moves
/// ``stop_loss`` to ``entry`` after pre-TP fires (per OWNER_BRIEF
/// §3.2a capital-preservation doctrine) so subscribers can recognise
/// "this signal is now risk-free; residual riding for TP1".  Both
/// signals — the explicit ``preTpHit`` flag and the numeric SL==entry
/// equivalence — are honoured so the badge still surfaces if a
/// pre-PR-411 cached signal didn't get the flag set.
bool _isBreakeven(MockSignal s) {
  if (s.preTpHit) return true;
  if (s.entry <= 0) return false;
  // Allow for float-precision wobble within 1e-9 of full equality.
  return (s.sl - s.entry).abs() / s.entry < 1e-6;
}

bool _matchesSubFilter(MockSignal s, _ClosedSubFilter f) {
  switch (f) {
    case _ClosedSubFilter.all:
      return true;
    case _ClosedSubFilter.tp:
      return s.status == 'TP1_HIT' ||
          s.status == 'TP2_HIT' ||
          s.status == 'TP3_HIT' ||
          s.status == 'FULL_TP_HIT';
    case _ClosedSubFilter.sl:
      return s.status == 'SL_HIT';
    case _ClosedSubFilter.invalidated:
      return s.status == 'INVALIDATED' || s.status == 'CANCELLED';
    case _ClosedSubFilter.expired:
      return s.status == 'EXPIRED';
  }
}

class SignalsPage extends StatefulWidget {
  const SignalsPage({super.key});

  @override
  State<SignalsPage> createState() => _SignalsPageState();
}

class _SignalsPageState extends State<SignalsPage>
    with WidgetsBindingObserver
    implements ForegroundRefreshable, ScrollToTop {
  /// Drives the feed list so a tap on the already-active Signals tab returns
  /// it to the newest signal. Attached to the POPULATED list only — the
  /// skeleton, empty and error views are each their own short scroll view and
  /// a controller shared across the AnimatedSwitcher's cross-fade would be
  /// attached to two positions at once.
  final ScrollController _listController = ScrollController();
  _SignalFilter _filter = _SignalFilter.all;
  _ClosedSubFilter _subFilter = _ClosedSubFilter.all;
  // Stream-based load (Phase 2a perf push) — yields cached signals
  // synchronously on subscribe when ``HttpRepository`` has a fresh SWR
  // entry, then yields fresh data when the network round-trip
  // completes.  We listen directly (instead of feeding StreamBuilder)
  // so pull-to-refresh's Completer can signal off the same emit that
  // drives the UI — matching the Trade tab's spinner-holds-until-done
  // pattern.
  StreamSubscription<List<MockSignal>>? _sub;
  /// Per-filter data cache — retains the last-loaded list for each
  /// filter so switching Active ↔ Closed ↔ All is instant: the cached
  /// list is shown immediately while the background SWR refresh runs.
  /// The skeleton only appears on the very first load of a given filter
  /// within this page session.  Cleared on repo change (Live↔Mock).
  final Map<_SignalFilter, List<MockSignal>?> _dataByFilter = {};
  final Map<_SignalFilter, Object?> _errorByFilter = {};
  LuminRepository? _lastRepo;

  /// Completed by the stream listener on the post-invalidate emit so
  /// [_refresh] can hold the RefreshIndicator spinner until fresh
  /// data lands.  Same pattern as PulsePage / TradePage.
  Completer<void>? _refreshDone;

  /// Per-symbol live price notifiers — polled every 5 s for ACTIVE signals.
  /// Each card subscribes to its own notifier so only price-bearing rows
  /// rebuild on each tick, not the entire ListView.
  /// Only populated when ``isLive == true`` and at least one ACTIVE
  /// signal is visible.  Disposed in [dispose] + on filter change.
  final Map<String, ValueNotifier<double>> _priceNotifiers = {};
  Timer? _priceTimer;

  /// What THIS account did with each signal, keyed by signal id
  /// (``GET /api/auto-trade/signal-outcomes``).
  ///
  /// Owner, 2026-08-31: *"why don't we show actually same like signal
  /// it's outcome, actually what traded in binance"*.  Until now this
  /// page rendered the engine's object and nothing else, and said so in
  /// its own subtitle — *"All Lumin signals · Your own trades → Trade
  /// tab"*.  So a subscriber could read a card and had no way to learn
  /// whether their own account took it, at what price, or what it made.
  ///
  /// Loaded best-effort and strictly beside the signal list: a failure
  /// here leaves the strip off the cards and never touches the feed.
  /// Null = not loaded yet (or unavailable), which is NOT the same as
  /// loaded-and-empty and must not render as "nothing traded".
  SignalOutcomes? _outcomes;

  /// Persistent HTTP connection pool for Binance mark-price polls.
  /// Reused across every 5 s tick so TCP connections are kept alive
  /// instead of torn down and re-established on every poll.
  /// Closed in [dispose] when the page leaves the tree.
  final http.Client _markPriceClient = http.Client();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = TickerMode.valuesOf(context).enabled;
    if (visible != _tabVisible) {
      _tabVisible = visible;
      _applyPollingGate();
    }
    final repo = AppConfigScope.of(context).repo;
    if (repo != _lastRepo) {
      _lastRepo = repo;
      // Repo switched (Live↔Mock toggle or sign-out) — stale data for
      // the old identity must not bleed into the new session.
      _dataByFilter.clear();
      _errorByFilter.clear();
      _resubscribe();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _listController.dispose();
    _sub?.cancel();
    _priceTimer?.cancel();
    _markPriceClient.close();
    for (final n in _priceNotifiers.values) {
      n.dispose();
    }
    super.dispose();
  }

  /// Returns the unique set of symbols for ACTIVE signals in the current
  /// list.  Used to decide which symbols need live price polling.
  List<String> _activeSymbols() {
    final data = _dataByFilter[_filter];
    if (data == null) return const [];
    final seen = <String>{};
    for (final s in data) {
      // Open runner movers (TP1_HIT/TP2_HIT, is_open) need live prices too.
      if (s.effectiveIsOpen) seen.add(s.symbol);
    }
    return seen.toList();
  }

  /// Starts or restarts the live-price polling timer.  Cancels any
  /// existing timer first, then fires immediately and every 5 s.
  /// No-op when in mock/preview mode or when no ACTIVE signals are
  /// visible — avoids redundant Binance requests.
  /// Whether live-price polling may run at all: this tab is the visible one
  /// ([TickerMode], set per tab by NavShell) and the app is in the
  /// foreground. Until 2026-09-23 the 5s Binance poll ran regardless — on
  /// a hidden tab and with the phone locked — costing battery and data for
  /// prices nobody could see.
  /// Signal ids this page has already rendered, and the ones that arrived
  /// since the first load and have not yet played their entrance. A new
  /// signal is the product's key moment and used to appear with no motion
  /// at all (2026-09-23 audit).
  final Set<String> _seenIds = {};
  final Set<String> _freshIds = {};
  bool _seededIds = false;

  bool _tabVisible = true;
  bool _appForeground = true;
  bool get _pollingAllowed => _tabVisible && _appForeground;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final fg = state == AppLifecycleState.resumed;
    if (fg == _appForeground) return;
    _appForeground = fg;
    _applyPollingGate();
  }

  void _applyPollingGate() {
    if (_pollingAllowed) {
      if (_priceTimer == null) _restartPricePolling();
    } else {
      _priceTimer?.cancel();
      _priceTimer = null;
    }
  }

  void _restartPricePolling() {
    _priceTimer?.cancel();
    _priceTimer = null;
    if (!_pollingAllowed) return;
    // Only poll for live data — mock mode uses static fixture prices.
    if (!(_lastRepo?.isLive ?? false)) return;
    final syms = _activeSymbols();
    if (syms.isEmpty) return;
    _priceTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      _doFetchPrices();
    });
    // Fire immediately on start so prices appear without a 5 s delay.
    _doFetchPrices();
  }

  Future<void> _doFetchPrices() async {
    final syms = _activeSymbols();
    if (syms.isEmpty) {
      _priceTimer?.cancel();
      _priceTimer = null;
      return;
    }
    final fresh = await _fetchMarkPrices(syms, _markPriceClient);
    if (!mounted) return;
    for (final entry in fresh.entries) {
      _priceNotifiers
          .putIfAbsent(entry.key, () => ValueNotifier<double>(0.0))
          .value = entry.value;
    }
  }

  void _resubscribe() {
    _sub?.cancel();
    final repo = AppConfigScope.of(context).repo;
    // Refreshed on the same triggers as the feed (first load, filter
    // switch, pull-to-refresh, foreground resume) so a card and its own
    // account strip can never describe two different moments.
    unawaited(_loadOutcomes());
    // Capture the current filter so the listener closure always writes
    // to the right bucket even if the user switches filters before the
    // async fetch completes.
    final filter = _filter;
    final stream = repo.watchSignals(status: filter.apiValue, limit: 100);
    setState(() => _errorByFilter.remove(filter));
    _sub = stream.listen(
      (items) {
        if (!mounted) return;
        // Ids already shown never animate; the first load seeds the set so
        // opening the tab does not replay an entrance for the whole feed.
        final arrivals = _seededIds
            ? items.map((s) => s.id).where((id) => !_seenIds.contains(id))
            : const <String>[];
        _freshIds.addAll(arrivals);
        _seenIds.addAll(items.map((s) => s.id));
        _seededIds = true;
        setState(() {
          _dataByFilter[filter] = items;
          _errorByFilter.remove(filter);
        });
        _restartPricePolling();
        final done = _refreshDone;
        if (done != null && !done.isCompleted) done.complete();
      },
      onError: (Object e, StackTrace _) {
        if (!mounted) return;
        setState(() => _errorByFilter[filter] = e);
        final done = _refreshDone;
        if (done != null && !done.isCompleted) done.complete();
      },
    );
  }

  @override
  void scrollToTop() {
    if (!_listController.hasClients) return;
    _listController.animateTo(
      0,
      duration: kScrollToTopDuration,
      curve: kScrollToTopCurve,
    );
  }

  @override
  void refreshFromForeground() {
    // App resumed on the Signals tab. Mirror pull-to-refresh's data path
    // for the active filter (invalidate that filter's SWR key, resubscribe)
    // without the spinner. Retained `_dataByFilter[_filter]` keeps the list
    // on screen until fresh data lands.
    if (!mounted) return;
    final repo = AppConfigScope.of(context).repo;
    repo.invalidateSignalsCache(status: _filter.apiValue, limit: 100);
    _resubscribe();
  }

  Future<void> _refresh() async {
    // Pull-to-refresh: invalidate the SWR entry, resubscribe to a
    // fresh stream, and hold the spinner until the next emit lands
    // (or 5s elapses).  Prior implementation released the spinner
    // instantly and users couldn't tell whether the pull triggered
    // a refresh — same regression the Trade tab fixed earlier.
    final repo = AppConfigScope.of(context).repo;
    final completer = Completer<void>();
    _refreshDone = completer;
    repo.invalidateSignalsCache(status: _filter.apiValue, limit: 100);
    _resubscribe();
    try {
      await completer.future.timeout(const Duration(seconds: 5));
    } on TimeoutException {
      // Stream didn't emit within 5s — release the spinner anyway.
    } finally {
      if (identical(_refreshDone, completer)) _refreshDone = null;
    }
  }

  /// Best-effort load of this account's per-signal outcomes.
  ///
  /// Deliberately not part of the signal stream: the feed is the
  /// product and must render for a user with no Binance key, no
  /// entitlement and no server-side execution at all.  Every failure
  /// path here ends in "leave the strip off", never in an error on the
  /// feed.
  Future<void> _loadOutcomes() async {
    if (!mounted) return;
    final repo = AppConfigScope.of(context).repo;
    try {
      final o = await repo.getSignalOutcomes(limit: 60);
      if (!mounted || repo != _lastRepo) return;
      setState(() => _outcomes = o);
    } catch (_) {
      // Not signed in, no server-side execution, engine unreachable, or
      // an engine that predates the endpoint.  All four mean the same
      // thing to this page: we do not know, so we claim nothing.
    }
  }

  void _setFilter(_SignalFilter f) {
    if (f == _filter) return;
    LuminHaptics.selection();
    _priceTimer?.cancel();
    _priceTimer = null;
    setState(() {
      _filter = f;
      // Reset sub-filter when switching primary chip — hidden when not Closed.
      _subFilter = _ClosedSubFilter.all;
      // Keep _dataByFilter[f]: if data was previously loaded for this
      // filter it is shown immediately while the background SWR refresh
      // runs, eliminating the skeleton flash on every tab switch.
      // DO dispose price notifiers — they're keyed to the previous
      // filter's ACTIVE symbols and must not accumulate across switches.
      for (final n in _priceNotifiers.values) {
        n.dispose();
      }
      _priceNotifiers.clear();
    });
    _resubscribe();
  }

  void _setSubFilter(_ClosedSubFilter f) {
    if (f == _subFilter) return;
    setState(() => _subFilter = f);
  }

  @override
  Widget build(BuildContext context) {
    final isLive = AppConfigScope.of(context).repo.isLive;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Setups'),
        // Engine-wide feed disclaimer — prevents subscribers from
        // confusing "ACTIVE" engine signals with their personal open
        // positions.  The Execution tab is the per-user view.
        // Left-aligned under the title at a readable size — centred 11px
        // muted text read as a stray footnote (UX review 2026-09-25).
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(24),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(LuminSpacing.lg, 0, LuminSpacing.lg, LuminSpacing.sm),
              child: const Text(
                'All Lumin signals  •  Your own trades → Execution',
                style: TextStyle(
                  color: LuminColors.textSecondary,
                  fontSize: 12,
                ),
              ),
            ),
          ),
        ),
      ),
      body: Column(
        children: [
          if (!isLive) const PreviewBadge(),
          // Automate-these-signals upsell — free/Assist users only; hides
          // itself at Auto tier.  The signals feed is the strongest
          // conversion surface, so the pitch sits right above the list.
          // Live-signal paywall strip (engine truth, 2026-09-25): why the
          // feed has no live signals for this caller, and how to get them.
          const LiveSignalsBanner(),
          // Automate-these-signals upsell — not for a guest, who has no
          // account to put a plan on yet.
          if (!isGuestSession(context))
            const UpgradeBanner(
              slot: 'signals',
              compact: true,
              gap: LuminSpacing.sm,
            ),
          _FilterRow(current: _filter, onChanged: _setFilter),
          if (_filter == _SignalFilter.closed) ...[
            const SizedBox(height: LuminSpacing.sm),
            _SubFilterRow(current: _subFilter, onChanged: _setSubFilter),
          ],
          const SizedBox(height: LuminSpacing.sm),
          Expanded(
            child: RefreshIndicator(
              color: LuminColors.accent,
              onRefresh: _refresh,
              child: AnimatedSwitcher(
                // 200ms cross-fade between skeleton ↔ data so the
                // layout doesn't snap.  Matches PulsePage's pattern.
                duration: const Duration(milliseconds: 200),
                switchInCurve: Curves.easeOut,
                switchOutCurve: Curves.easeIn,
                // Masked live cards ride the engine's latest live_access
                // (owner, 2026-09-25), so the list rebuilds when it changes.
                child: ValueListenableBuilder<LiveFeedAccess?>(
                  valueListenable:
                      AppConfigScope.of(context).repo.liveFeedAccess,
                  builder: (context, access, _) =>
                      _buildList(isLive: isLive, access: access),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildList({required bool isLive, LiveFeedAccess? access}) {
    // Live signals this caller may not see, shown masked above the feed on
    // the All and Open tabs — never on Closed, which they are not.
    final locked = (_filter == _SignalFilter.closed || access == null)
        ? const <LockedSignal>[]
        : access.lockedItems;
    final guest = access?.isGuest ?? false;
    final data = _dataByFilter[_filter];
    final error = _errorByFilter[_filter];
    if (data == null && error == null) {
      return const _SignalsSkeleton(key: ValueKey('signals-skeleton'));
    }
    if (data == null && error != null) {
      return _SignalsError(
        key: const ValueKey('signals-error'),
        error: friendlyLoadError(error, what: 'signals'),
        onRetry: _refresh,
      );
    }
    var items = data ?? const <MockSignal>[];
    if (_filter == _SignalFilter.closed &&
        _subFilter != _ClosedSubFilter.all) {
      items = items
          .where((s) => _matchesSubFilter(s, _subFilter))
          .toList(growable: false);
    }
    if (_filter == _SignalFilter.all) {
      // Open trades first (owner ask, 2026-07-10) — the All feed is the
      // default view and live positions must never scroll below closed
      // history.  Stable partition (not sort) preserves the API's
      // newest-first order inside each group.
      items = [
        ...items.where((s) => s.effectiveIsOpen),
        ...items.where((s) => !s.effectiveIsOpen),
      ];
    }
    if (items.isEmpty && locked.isEmpty) {
      return _SignalsEmpty(
        key: const ValueKey('signals-empty'),
        filter: _filter,
        subFilter: _subFilter,
        isLive: isLive,
      );
    }
    return ListView.separated(
      key: const ValueKey('signals-data'),
      controller: _listController,
      physics: const AlwaysScrollableScrollPhysics(
        parent: BouncingScrollPhysics(),
      ),
      padding: const EdgeInsets.symmetric(horizontal: LuminSpacing.lg),
      itemCount: locked.length + items.length,
      separatorBuilder: (_, __) => const SizedBox(height: LuminSpacing.md),
      itemBuilder: (_, index) {
        if (index < locked.length) {
          return LockedSignalCard(signal: locked[index], guest: guest);
        }
        final i = index - locked.length;
        final card = _SignalCard(
          sig: items[i],
          priceNotifier: _priceNotifiers[items[i].symbol],
          outcome: _outcomes?[items[i].id],
          outcomesLoaded: _outcomes != null,
          outcomesTruncated: _outcomes?.truncated ?? false,
        );
        final id = items[i].id;
        if (!_freshIds.contains(id)) return card;
        return ArrivalEntrance(
          key: ValueKey('arrival-$id'),
          // Played once: dropped from the set when done, so scrolling the
          // card away and back does not replay it.
          onDone: () => _freshIds.remove(id),
          child: card,
        );
      },
    );
  }
}

class _FilterRow extends StatelessWidget {
  const _FilterRow({required this.current, required this.onChanged});

  final _SignalFilter current;
  final ValueChanged<_SignalFilter> onChanged;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: LuminSpacing.lg),
      child: Row(
        children: [
          for (final f in _SignalFilter.values) ...[
            _Chip(
              label: f.label,
              selected: current == f,
              onTap: () => onChanged(f),
            ),
            if (f != _SignalFilter.values.last)
              const SizedBox(width: LuminSpacing.sm),
          ],
        ],
      ),
    );
  }
}

class _SubFilterRow extends StatelessWidget {
  const _SubFilterRow({required this.current, required this.onChanged});

  final _ClosedSubFilter current;
  final ValueChanged<_ClosedSubFilter> onChanged;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 32,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding:
            const EdgeInsets.symmetric(horizontal: LuminSpacing.lg),
        itemCount: _ClosedSubFilter.values.length,
        separatorBuilder: (_, __) => const SizedBox(width: LuminSpacing.sm),
        itemBuilder: (_, i) {
          final f = _ClosedSubFilter.values[i];
          return _Chip(
            label: f.label,
            selected: current == f,
            onTap: () => onChanged(f),
            compact: true,
          );
        },
      ),
    );
  }
}

class _Chip extends StatelessWidget {
  const _Chip({
    required this.label,
    required this.selected,
    required this.onTap,
    this.compact = false,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(LuminRadii.pill),
      child: InkWell(
        borderRadius: BorderRadius.circular(LuminRadii.pill),
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          padding: EdgeInsets.symmetric(
            horizontal: compact ? LuminSpacing.sm : LuminSpacing.md,
            vertical: compact ? LuminSpacing.xs : LuminSpacing.xs + 2,
          ),
          decoration: BoxDecoration(
            color: selected
                ? LuminColors.accent.withValues(alpha: 0.15)
                : LuminColors.bgCard,
            borderRadius: BorderRadius.circular(LuminRadii.pill),
            border: Border.all(
              color: selected
                  ? LuminColors.accent.withValues(alpha: 0.40)
                  : LuminColors.cardBorder,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: selected ? LuminColors.accent : LuminColors.textSecondary,
              fontSize: compact ? 11 : 12,
              fontWeight: FontWeight.w500,
              letterSpacing: 0.3,
            ),
          ),
        ),
      ),
    );
  }
}

class _SignalsEmpty extends StatelessWidget {
  const _SignalsEmpty({
    super.key,
    required this.filter,
    required this.subFilter,
    required this.isLive,
  });
  final _SignalFilter filter;
  final _ClosedSubFilter subFilter;
  final bool isLive;

  String _heading() {
    if (filter == _SignalFilter.open) return 'No open signals right now';
    if (filter == _SignalFilter.closed) {
      switch (subFilter) {
        case _ClosedSubFilter.all:
          return 'No closed signals yet';
        case _ClosedSubFilter.tp:
          return 'No TP hits yet';
        case _ClosedSubFilter.sl:
          return 'No SL hits yet';
        case _ClosedSubFilter.invalidated:
          return 'No invalidated signals';
        case _ClosedSubFilter.expired:
          return 'No expired signals';
      }
    }
    return 'No signals yet';
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(
        parent: BouncingScrollPhysics(),
      ),
      children: [
        const SizedBox(height: LuminSpacing.xxl),
        const Icon(Icons.inbox_outlined,
            size: 48, color: LuminColors.textMuted),
        const SizedBox(height: LuminSpacing.md),
        Text(
          _heading(),
          style: Theme.of(context).textTheme.bodyMedium,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: LuminSpacing.xs),
        Text(
          isLive
              ? 'New signals appear here when they fire.\nCheck Execution to see your open positions.'
              : 'Pull down to refresh.',
          textAlign: TextAlign.center,
          style: const TextStyle(color: LuminColors.textMuted, fontSize: 11),
        ),
      ],
    );
  }
}

/// Skeleton placeholder rendered while the SWR cache has no entry yet
/// (typically cold start).  Five gray-box cards shaped like real
/// signal cards — gives the user something to look at while the
/// network round-trip completes, instead of a spinner over a blank
/// background.  No shimmer animation in v1 — adds a flutter_shimmer
/// dep we don't have yet; the static placeholder is already a big
/// perceived-speed win over CircularProgressIndicator.
class _SignalsSkeleton extends StatelessWidget {
  const _SignalsSkeleton({super.key});

  @override
  Widget build(BuildContext context) {
    return Shimmer(
      child: ListView.separated(
        physics: const AlwaysScrollableScrollPhysics(
          parent: BouncingScrollPhysics(),
        ),
        padding: const EdgeInsets.symmetric(
          horizontal: LuminSpacing.md,
          vertical: LuminSpacing.sm,
        ),
        itemCount: 5,
        separatorBuilder: (_, __) => const SizedBox(height: LuminSpacing.sm),
        itemBuilder: (_, __) => const _SkeletonCard(),
      ),
    );
  }
}

class _SkeletonCard extends StatelessWidget {
  const _SkeletonCard();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(LuminSpacing.md),
      decoration: BoxDecoration(
        color: LuminColors.bgCard,
        borderRadius: BorderRadius.circular(LuminRadii.md),
        border: Border.all(color: LuminColors.cardBorder),
      ),
      child: const Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              _SkeletonBox(width: 80, height: 16),
              SizedBox(width: LuminSpacing.sm),
              _SkeletonBox(width: 48, height: 16),
              Spacer(),
              _SkeletonBox(width: 60, height: 16),
            ],
          ),
          SizedBox(height: LuminSpacing.sm),
          _SkeletonBox(width: double.infinity, height: 12),
          SizedBox(height: LuminSpacing.xs),
          _SkeletonBox(width: 180, height: 12),
        ],
      ),
    );
  }
}

class _SkeletonBox extends StatelessWidget {
  const _SkeletonBox({required this.width, required this.height});
  final double width;
  final double height;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: width,
      height: height,
      decoration: BoxDecoration(
        color: LuminColors.bgElevated,
        borderRadius: BorderRadius.circular(4),
      ),
    );
  }
}

class _SignalsError extends StatelessWidget {
  const _SignalsError({
    super.key,
    required this.error,
    required this.onRetry,
  });
  final String error;
  final Future<void> Function() onRetry;

  @override
  Widget build(BuildContext context) {
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(
        parent: BouncingScrollPhysics(),
      ),
      padding: const EdgeInsets.all(LuminSpacing.lg),
      children: [
        const SizedBox(height: LuminSpacing.xxl),
        const Icon(Icons.cloud_off, color: LuminColors.loss, size: 40),
        const SizedBox(height: LuminSpacing.md),
        const Text(
          'Could not load signals',
          textAlign: TextAlign.center,
          style: TextStyle(
            color: LuminColors.textPrimary,
            fontSize: 15,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: LuminSpacing.sm),
        Text(
          error,
          textAlign: TextAlign.center,
          style: const TextStyle(
            color: LuminColors.textSecondary,
            fontSize: 12,
            height: 1.4,
          ),
        ),
        const SizedBox(height: LuminSpacing.md),
        Center(
          child: FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: LuminColors.accent,
              foregroundColor: LuminColors.bgDeep,
            ),
            onPressed: onRetry,
            icon: const Icon(Icons.refresh, size: 18),
            label: const Text('Retry'),
          ),
        ),
      ],
    );
  }
}

/// One line on a signal card saying what the USER's Binance account did
/// with it — distinct from every other row on the card, all of which
/// describe the engine's signal.
///
/// Kept deliberately plain: an icon, a headline and a detail line.  The
/// card already carries the engine's own status dot and PnL, and a
/// second element competing with them at the same weight is how a
/// reader stops being able to tell whose number they are looking at.
class _AccountStrip extends StatelessWidget {
  const _AccountStrip({
    required this.icon,
    required this.color,
    required this.headline,
    required this.detail,
  });

  final IconData icon;
  final Color color;
  final String headline;
  final String detail;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: LuminSpacing.sm,
        vertical: LuminSpacing.xs,
      ),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(LuminRadii.sm),
        border: Border.all(color: color.withValues(alpha: 0.22)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 13, color: color),
          const SizedBox(width: LuminSpacing.xs),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  headline,
                  style: TextStyle(
                    color: color,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (detail.isNotEmpty)
                  Text(
                    detail,
                    style: const TextStyle(
                      color: LuminColors.textSecondary,
                      fontSize: 12,
                      height: 1.35,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}


class _SignalCard extends StatelessWidget {
  const _SignalCard({
    required this.sig,
    this.priceNotifier,
    this.outcome,
    this.outcomesLoaded = false,
    this.outcomesTruncated = false,
  });
  final MockSignal sig;

  /// What THIS account did with this signal, or null when there is no
  /// record for it.  Null has TWO causes and they are not the same
  /// claim: [outcomesLoaded] false means we have not asked (or could
  /// not), and null-while-loaded means the engine has no record for
  /// this signal on this account inside the windows it read.
  final SignalOutcome? outcome;
  final bool outcomesLoaded;

  /// True when the engine's read hit its window cap, so an absent
  /// outcome may simply be older than the read reached.  Without this
  /// the strip would state "not traded" about a signal it never saw.
  final bool outcomesTruncated;
  /// Per-symbol live-price notifier from the 5 s Binance poll.  When
  /// non-null and the signal is ACTIVE, the bottom price+PnL row
  /// rebuilds independently on each tick without rebuilding the rest of
  /// the card or any sibling cards in the ListView.
  final ValueNotifier<double>? priceNotifier;

  /// Shared fallback for closed signals that have no live price — never
  /// modified, never disposed, never triggers a rebuild.
  static final ValueNotifier<double> _kZeroPrice = ValueNotifier(0.0);

  Color _statusColor() {
    switch (sig.status) {
      case 'TP1_HIT':
      case 'TP2_HIT':
      case 'TP3_HIT':
      case 'FULL_TP_HIT':
        return LuminColors.success;
      case 'SL_HIT':
        return LuminColors.loss;
      case 'INVALIDATED':
      case 'EXPIRED':
      case 'CANCELLED':
        return LuminColors.textMuted;
      default:
        return LuminColors.accent;
    }
  }

  /// Price helpers used inside [ValueListenableBuilder] — kept as
  /// static helpers so they don't capture any stale widget state.
  /// Open/closed comes from [MockSignal.effectiveIsOpen] (engine truth) —
  /// a runner mover at TP1_HIT/TP2_HIT is still OPEN and keeps its live
  /// price/PnL, while a BE-then-TP1 close at TP1_HIT is terminal.
  static double _effectivePrice(MockSignal sig, double live) =>
      (sig.effectiveIsOpen && live > 0) ? live : sig.currentPrice;

  static double _effectivePnl(MockSignal sig, double live) {
    if (sig.effectiveIsOpen && live > 0 && sig.entry > 0) {
      return sig.direction == 'LONG'
          ? (live - sig.entry) / sig.entry * 100
          : (sig.entry - live) / sig.entry * 100;
    }
    // CLOSED TP-hit signals show the locked result at the TP price —
    // what subscribers banked.  An OPEN TP-hit signal (runner riding the
    // trail) keeps showing the live PnL above.
    if (!sig.effectiveIsOpen &&
        (sig.status == 'TP1_HIT' || sig.status == 'TP2_HIT') &&
        sig.bestTpPnlPct != 0.0) {
      return sig.bestTpPnlPct;
    }
    return sig.pnlPct;
  }

  @override
  Widget build(BuildContext context) {
    final isLong = sig.direction == 'LONG';
    final accountStrip = _accountStrip();
    final card = LuminCard(
      onTap: () => _showDetail(context),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Row(
                  children: [
                    // The only piece of this row that may shrink: it gets all
                    // spare width first and truncates last, so the pills and
                    // the confidence label never push the card past its edge
                    // (0.4px overflow at 1.3x text on 360dp, 2026-09-23).
                    Flexible(
                      child: Text(
                        sig.symbol,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: LuminColors.textPrimary,
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: LuminSpacing.sm),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: LuminSpacing.sm,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: (isLong ? LuminColors.success : LuminColors.loss)
                            .withValues(alpha: 0.15),
                        borderRadius: BorderRadius.circular(LuminRadii.sm),
                      ),
                      child: Text(
                        sig.direction,
                        style: TextStyle(
                          color: isLong ? LuminColors.success : LuminColors.loss,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          letterSpacing: 0.5,
                        ),
                      ),
                    ),
                    if (sig.preTpHit) ...[
                      const SizedBox(width: LuminSpacing.sm),
                      // Pre-TP banked badge — signals to the subscriber that
                      // partial profit was already taken and the residual is
                      // riding under a breakeven stop.  Explains the
                      // "SL: BE" rendering in the price row below.
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: LuminSpacing.sm,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: LuminColors.success.withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(LuminRadii.sm),
                        ),
                        child: const Text(
                          '✓ BANKED',
                          style: TextStyle(
                            color: LuminColors.success,
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            letterSpacing: 0.5,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: LuminSpacing.sm),
              // Handoff §11: this read "82.9 A" and left the reader to guess
              // what the number was, what the letter was, and whether either
              // meant the trade was likely to win. It says what it is now,
              // and tapping it explains the scale — including, explicitly,
              // that it is not a probability of profit.
              _ConfidenceBadge(
                confidence: sig.confidence,
                grade: sig.tier,
              ),
            ],
          ),
          const SizedBox(height: LuminSpacing.xs),
          // Handoff §10: keep the branded name — it is Lumin's personality —
          // and pair it with the plain sentence, so a reader who has never
          // heard of "The Reclaimer" still knows what the setup is. The
          // tagline comes from kAgents rather than a second list here; where
          // there is none, the engine's own setup name shows in sentence case
          // instead of the raw SHOUT_CASE it used to print.
          _StrategyLine(
            agentName: sig.agentName,
            setupName: sig.setupName,
          ),
          const SizedBox(height: LuminSpacing.md),
          // Two rows of two, not four across (handoff §9).
          //
          // The old layout gave each price a quarter of the card's width,
          // which is where the density complaint actually came from: much of
          // the delivered book is sub-cent, so `0.0037607` was being squeezed
          // into ~90px beside three others of the same weight, with nothing
          // telling the eye where to start. Splitting it pairs what the trade
          // RISKS above what it AIMS AT, doubles the room each number gets,
          // and costs one row of height rather than the four a full vertical
          // stack would.
          Row(
            children: [
              Expanded(
                child: _PriceCol(
                  label: 'Entry',
                  value: formatPrice(sig.entry),
                ),
              ),
              Expanded(
                child: _PriceCol(
                  label: 'Stop',
                  // BE-ratchet detection: after pre-TP fires, the engine
                  // moves stop_loss to entry — sig.sl == sig.entry by
                  // design.  Without this UX hint the card showed the
                  // same numeric price for ENTRY and SL columns (owner-
                  // reported 2026-05-18 confusion: "looks like SL ==
                  // entry, instant trigger?").  Pre-TP banked → render
                  // "BE" with the success accent (it's protection, not
                  // a risk-loss row anymore).
                  value: _isBreakeven(sig)
                      ? 'BE'
                      : formatPrice(sig.sl),
                  color: _isBreakeven(sig)
                      ? LuminColors.success
                      : LuminColors.loss,
                ),
              ),
            ],
          ),
          const SizedBox(height: LuminSpacing.sm),
          Row(
            children: [
              Expanded(
                child: _PriceCol(
                  label: 'Target 1',
                  value: formatPrice(sig.tp1),
                  color: LuminColors.success,
                ),
              ),
              Expanded(
                child: _PriceCol(
                  label: 'Target 2',
                  value: formatPrice(sig.tp2),
                  color: LuminColors.success,
                ),
              ),
            ],
          ),
          const SizedBox(height: LuminSpacing.md),
          // Only the price+PnL suffix rebuilds when the notifier ticks.
          // Status dot, status text, and hold-time label are static for
          // the signal's lifetime and stay outside the builder.
          ValueListenableBuilder<double>(
            valueListenable: priceNotifier ?? _kZeroPrice,
            builder: (_, live, __) {
              final currentPrice = _effectivePrice(sig, live);
              final effectivePnl = _effectivePnl(sig, live);
              final pnlPositive = effectivePnl >= 0;
              return Row(
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: _statusColor(),
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: LuminSpacing.xs),
                  Text(
                    // Was `sig.status` raw: a subscriber read
                    // "BREAKEVEN_EXIT" and "SL_HIT" off the engine's own
                    // enum. An unmapped status still shows, sentence-cased,
                    // so a newer engine's value is visible rather than blank.
                    signalStatusLabel(sig.status),
                    style: TextStyle(
                      color: _statusColor(),
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.2,
                    ),
                  ),
                  const SizedBox(width: LuminSpacing.sm),
                  Builder(builder: (_) {
                    // Engine is_open truth: a TP1_HIT can be a terminal
                    // BE-then-TP1 close OR an open runner mover — the
                    // status string alone can't say which (owner-reported
                    // "closed EIGENUSDT shows open 8h" / "open MVLLUSDT
                    // reads closed at TP1", 2026-07-10).
                    final isOpen = sig.effectiveIsOpen;
                    final holdMins = sig.holdMins;
                    final runnerRiding = isOpen &&
                        (sig.status == 'TP1_HIT' || sig.status == 'TP2_HIT');
                    final String timeLabel;
                    if (!isOpen && holdMins != null) {
                      timeLabel = '• held ${formatAge(holdMins)} · ${formatAge(sig.minutesAgo)} ago';
                    } else if (isOpen && holdMins != null) {
                      timeLabel = runnerRiding
                          ? '• open ${formatAge(holdMins)} · runner riding'
                          : '• open ${formatAge(holdMins)}';
                    } else {
                      timeLabel = '• ${formatAge(sig.minutesAgo)} ago';
                    }
                    return Text(
                      timeLabel,
                      style: const TextStyle(
                        color: LuminColors.textMuted,
                        fontSize: 11,
                      ),
                    );
                  }),
                  const Spacer(),
                  if (currentPrice > 0) ...[
                    Text(
                      formatPrice(currentPrice),
                      style: const TextStyle(
                        color: LuminColors.textPrimary,
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                        letterSpacing: -0.3,
                      ),
                    ),
                    const SizedBox(width: LuminSpacing.sm),
                  ],
                  Text(
                    formatPct(effectivePnl),
                    style: TextStyle(
                      color: pnlPositive ? LuminColors.success : LuminColors.loss,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  // Max profit peak indicator — shown when the signal has
                  // reached a higher point than the current result.  Persists
                  // through TP1 hit and continues updating until SL is hit
                  // (engine keeps max_favorable_excursion_pct live on TP-hit
                  // signals; it's frozen only on terminal SL/expired exit).
                  if (sig.maxFavorableExcursionPct > effectivePnl + 0.05) ...[
                    const SizedBox(width: 5),
                    Text(
                      '↑${formatPct(sig.maxFavorableExcursionPct)}',
                      style: TextStyle(
                        color: LuminColors.success.withValues(alpha: 0.70),
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ],
              );
            },
          ),
          // What YOUR account did with this signal.  Rendered only when
          // the engine has a record for it — an absent outcome is never
          // written as "not traded", because absence has three innocent
          // causes (no server-side execution on this account, a read
          // window that did not reach back this far, or an account-level
          // gate that persists no per-signal row) and asserting the
          // fourth would be a claim we cannot support.
          if (accountStrip != null) ...[
            const SizedBox(height: LuminSpacing.sm),
            accountStrip,
          ],
        ],
      ),
    );
    // Closed signals stay visible in the feed but faded out (owner brief
    // 2026-06-24) — the story stays, the eye goes to live signals.  A runner
    // mover at TP1_HIT is OPEN (engine is_open) and must not fade.
    // 0.75, not 0.55 (2026-12-24): the muted labels and the result itself
    // fell below readable contrast on the dark 2.0 card.
    return sig.effectiveIsOpen ? card : Opacity(opacity: 0.75, child: card);
  }

  /// The per-account row: what Binance actually did, beside what the
  /// engine asked for.  Returns null when we have nothing to say.
  ///
  /// Three rules, each one this system has already paid for elsewhere:
  ///
  /// * **The fill is not the signal price.**  ``entry`` above is what the
  ///   engine asked for; [SignalOutcome.entryPriceFilled] is what Binance
  ///   gave.  Showing only the first is what made "what the engine
  ///   produced" and "what traded" indistinguishable in the first place.
  /// * **Declined-by-your-own-filter is not a failure**, and must not be
  ///   coloured or worded like one — it is the user's own setting doing
  ///   exactly what they asked, and one of the two states that can stop
  ///   ONE signal on an otherwise-working account.
  /// * **Nothing is asserted from absence.**  No record renders no row.
  Widget? _accountStrip() {
    final o = outcome;
    if (o == null) return null;

    if (o.isNotTraded) {
      final preference = o.declinedByPreference;
      return _AccountStrip(
        icon: preference
            ? Icons.filter_alt_outlined
            : Icons.error_outline_rounded,
        color: preference ? LuminColors.textMuted : LuminColors.warn,
        headline: preference ? 'Not auto-traded' : 'Not placed',
        detail: o.notTradedDetail ??
            (preference
                ? 'Your own auto-trade filter excluded this signal.'
                : 'Binance or a safety gate refused the order.'),
      );
    }

    final filled = o.entryPriceFilled;
    final parts = <String>[
      if (filled != null && filled > 0) 'filled ${formatPrice(filled)}',
      if (o.filledQty != null && o.filledQty! > 0)
        'qty ${o.filledQty!.toStringAsFixed(4)}',
    ];
    if (o.isClosed) {
      final pnl = o.realizedPnlUsd;
      return _AccountStrip(
        icon: Icons.check_circle_outline_rounded,
        color: (pnl ?? 0) >= 0 ? LuminColors.success : LuminColors.loss,
        // ``closeReasonLabel``, not the raw token: the commonest reason a
        // position is closed under a signal the feed still shows as ACTIVE is
        // the engine's two-hour backstop, and "STALE_EXPIRY" reads as a fault
        // rather than as a rule.
        headline: o.closeReasonLabel == null
            ? 'Closed on Binance'
            : 'Closed on Binance · ${o.closeReasonLabel}',
        detail: [
          ...parts,
          if (pnl != null) 'realised ${formatPnl(pnl)}',
        ].join(' · '),
      );
    }
    return _AccountStrip(
      icon: Icons.bolt_rounded,
      color: LuminColors.accent,
      headline: o.source == 'manual_take'
          ? 'Open on Binance · your tap'
          : 'Open on Binance',
      // The engine manages it from here — but this row says so only
      // while the position is genuinely open, which is the difference
      // between this and the placement record it replaces.
      detail: parts.isEmpty ? 'Lumin manages it from here.' : parts.join(' · '),
    );
  }

  void _showDetail(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: LuminColors.bgCard,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(LuminRadii.lg),
        ),
      ),
      builder: (_) {
        final live = priceNotifier?.value ?? 0.0;
        final initialPrice = _effectivePrice(sig, live);
        return _SignalDetailSheet(
          sig: sig,
          initialLivePrice: initialPrice > 0 ? initialPrice : null,
        );
      },
    );
  }
}

/// The live-order CTA on the detail sheet.  Opens the review sheet
/// (sized to wallet equity + per-user settings) on tap; the user
/// confirms there before any Binance call fires.
class _TakeSignalAction extends StatelessWidget {
  const _TakeSignalAction({required this.sig, this.enabled = true});
  final MockSignal sig;

  /// When false the bar is still shown (owner brief: visible after close) but
  /// faded and non-interactive — a closed signal can't be taken.
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    if (!enabled) {
      return Opacity(
        opacity: 0.45,
        child: SizedBox(
          width: double.infinity,
          child: FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: LuminColors.textMuted,
              foregroundColor: LuminColors.bgDeep,
              padding: const EdgeInsets.symmetric(vertical: LuminSpacing.md),
            ),
            onPressed: null, // disabled — signal closed
            icon: const Icon(Icons.lock_outline, size: 18),
            label: const Text(
              'Signal closed',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
            ),
          ),
        ),
      );
    }
    return SizedBox(
      width: double.infinity,
      child: FilledButton.icon(
        style: FilledButton.styleFrom(
          backgroundColor: LuminColors.accent,
          foregroundColor: LuminColors.bgDeep,
          padding: const EdgeInsets.symmetric(vertical: LuminSpacing.md),
        ),
        onPressed: () async {
          // One-tap "take trade" is the Assist tier (B16). Free users see
          // the full signal + levels and can trade it manually on their own
          // exchange; the in-app one-tap placement is the paid feature.
          final tier = AppConfigScope.of(context).tier;
          // Close the detail sheet first so the next sheet stacks cleanly.
          Navigator.of(context).pop();
          if (!canAssist(tier)) {
            showUpgradeSheet(context);
            return;
          }
          await showTakeSignalSheet(context, signal: sig);
        },
        icon: const Icon(Icons.bolt, size: 18),
        label: const Text(
          // Handoff §13: "Take signal" never said whether this spends real
          // money. There is no paper path behind this button — it always
          // places a live Binance order — so the label says so. It opens a
          // review sheet rather than firing, which is why it reads "Review"
          // and the sheet's own button is the point of no return.
          'Review live order',
          style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
        ),
      ),
    );
  }
}

/// Bottom-sheet detail view for a single signal.  Polls Binance's
/// public mark-price endpoint every 5 s while open (ACTIVE signals
/// only) so the "Current" row reflects live market price rather than
/// the SWR-cached snapshot.
///
/// Gated and scoped (2026-09-24 audit).  The poll ran whatever the app was
/// doing — with the phone locked and the sheet left open it kept fetching
/// for a screen nobody could see — and every tick called `setState` on the
/// whole sheet, rebuilding the candle snap and the management controls to
/// move one price.  The poll now stops whenever the app leaves the
/// foreground (and fetches at once on return), and the price lives in a
/// [ValueNotifier] that only the two cards which read it listen to.
class _SignalDetailSheet extends StatefulWidget {
  const _SignalDetailSheet({required this.sig, this.initialLivePrice});
  final MockSignal sig;
  final double? initialLivePrice;

  @override
  State<_SignalDetailSheet> createState() => _SignalDetailSheetState();
}

class _SignalDetailSheetState extends State<_SignalDetailSheet>
    with WidgetsBindingObserver {
  late final ValueNotifier<double> _livePrice;
  Timer? _timer;
  final http.Client _markPriceClient = http.Client();

  // Per-symbol auto-trade management mode ('full' | 'entry').
  String _mgmtMode = 'full';
  bool _mgmtLoaded = false;
  bool _mgmtSaving = false;

  @override
  void initState() {
    super.initState();
    _livePrice = ValueNotifier<double>(widget.initialLivePrice ??
        (widget.sig.currentPrice > 0 ? widget.sig.currentPrice : 0.0));
    WidgetsBinding.instance.addObserver(this);
    _startPolling();
  }

  /// Starts the 5 s poll (ACTIVE signals only) and fetches at once, so a
  /// fresh price shows on open — and on return from the background —
  /// without waiting a full interval.  No-op while already running.
  void _startPolling() {
    if (widget.sig.status != 'ACTIVE' || _timer != null) return;
    _timer = Timer.periodic(const Duration(seconds: 5), (_) => _fetch());
    _fetch();
  }

  void _stopPolling() {
    _timer?.cancel();
    _timer = null;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _startPolling();
    } else {
      _stopPolling();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_mgmtLoaded) _loadMgmt();
  }

  Future<void> _loadMgmt() async {
    final repo = AppConfigScope.of(context).repo;
    try {
      final map = await repo.fetchSymbolManagement();
      if (!mounted) return;
      setState(() {
        _mgmtMode = map[widget.sig.symbol.toUpperCase()] ?? 'full';
        _mgmtLoaded = true;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _mgmtLoaded = true); // fall back to 'full'
    }
  }

  Future<void> _setMgmt(String mode) async {
    if (_mgmtSaving || mode == _mgmtMode) return;
    setState(() => _mgmtSaving = true);
    final repo = AppConfigScope.of(context).repo;
    try {
      final map = await repo.setSymbolManagement(widget.sig.symbol, mode);
      if (!mounted) return;
      setState(() {
        _mgmtMode = map[widget.sig.symbol.toUpperCase()] ?? 'full';
        _mgmtSaving = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            mode == 'entry'
                ? '${widget.sig.symbol}: entry-only — Lumin places entry + SL, you manage the rest'
                : '${widget.sig.symbol}: full — Lumin manages the whole trade',
          ),
          duration: const Duration(seconds: 3),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _mgmtSaving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(friendlyActionError(e, action: 'change how this trade is managed')),
          backgroundColor: LuminColors.loss,
        ),
      );
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stopPolling();
    _markPriceClient.close();
    _livePrice.dispose();
    super.dispose();
  }

  Future<void> _fetch() async {
    try {
      final prices = await _fetchMarkPrices([widget.sig.symbol], _markPriceClient);
      final price = prices[widget.sig.symbol];
      if (!mounted || price == null || price <= 0) return;
      // Only the listeners rebuild, and only when the price moved.
      _livePrice.value = price;
    } catch (_) {}
  }

  /// Full live chart with this signal's levels drawn on it — shared by the
  /// setup snap tap and the "Open chart" button.
  void _openChart(BuildContext context) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ChartPage(symbol: widget.sig.symbol, signal: widget.sig),
      ),
    );
  }

  double _pnlPctAt(double livePrice) {
    if (widget.sig.status == 'ACTIVE' && livePrice > 0 && widget.sig.entry > 0) {
      return widget.sig.direction == 'LONG'
          ? (livePrice - widget.sig.entry) / widget.sig.entry * 100
          : (widget.sig.entry - livePrice) / widget.sig.entry * 100;
    }
    return widget.sig.pnlPct;
  }

  @override
  Widget build(BuildContext context) {
    final sig = widget.sig;
    return Padding(
      padding: const EdgeInsets.all(LuminSpacing.xl),
      child: SingleChildScrollView(
        child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Center(
            child: Container(
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color: LuminColors.textMuted,
                borderRadius: BorderRadius.circular(LuminRadii.pill),
              ),
            ),
          ),
          const SizedBox(height: LuminSpacing.lg),
          Text(
            '${sig.symbol} ${sig.direction}',
            style: Theme.of(context).textTheme.headlineMedium,
          ),
          const SizedBox(height: LuminSpacing.xs),
          Text(
            'Signal ${sig.id} • ${sig.agentName}',
            style: Theme.of(context).textTheme.bodyMedium,
          ),
          const SizedBox(height: LuminSpacing.md),
          // Setup snap — the alert-card mini chart pattern: candles with the
          // entry / effective SL / TP ladder drawn on.  Tapping it opens the
          // same full chart as the button below.
          SignalSnap(sig: sig, onTap: () => _openChart(context)),
          const SizedBox(height: LuminSpacing.md),
          // Open this symbol's live chart with our signal levels drawn on it.
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              icon: const Icon(Icons.candlestick_chart_outlined),
              label: const Text('Open chart'),
              onPressed: () => _openChart(context),
            ),
          ),
          const SizedBox(height: LuminSpacing.lg),
          // Outcome summary — the centerpiece (owner brief 2026-06-24):
          // highlight the positive result and the MAX PROFIT the trade
          // reached before SL.  Default exit is TP1-full + fixed SL, so this
          // replaces the old pre-TP/BE card as the headline.
          ValueListenableBuilder<double>(
            valueListenable: _livePrice,
            builder: (_, live, __) =>
                _OutcomeSummaryCard(sig: sig, pnlPct: _pnlPctAt(live)),
          ),
          const SizedBox(height: LuminSpacing.md),
          // Pre-TP card only when banking actually fired (opt-in users) — the
          // engine default no longer banks, so don't imply it did.
          if (sig.preTpHit) ...[
            _PreTpCard(sig: sig),
            const SizedBox(height: LuminSpacing.md),
          ],
          // Auto-trade controls first (owner brief 2026-06-24: auto-trade
          // card above, trade details below), then the take CTA, then the
          // details box as reference at the bottom.
          _managementSection(),
          const SizedBox(height: LuminSpacing.lg),
          // Take-signal bar stays visible after close (owner brief) but faded
          // + disabled — a closed signal can't be taken.
          _TakeSignalAction(sig: sig, enabled: sig.status == 'ACTIVE'),
          const SizedBox(height: LuminSpacing.lg),
          // Entry / SL / TP / meta in one bordered two-column box.
          ValueListenableBuilder<double>(
            valueListenable: _livePrice,
            builder: (_, live, __) =>
                _TradeDetailsCard(sig: sig, livePrice: live),
          ),
        ],
        ),
      ),
    );
  }

  /// Per-symbol auto-trade management chooser — the two modes the owner
  /// asked to surface on tapping a symbol:
  ///   • Full      — engine takes the trade and auto-closes 100% at TP1 or SL
  ///     (the Session-34 default exit: no pre-TP, no invalidation).
  ///   • Entry-only — engine places the entry + protective SL only; you
  ///     manage the exit.
  /// Applies to every auto-trade on ``sig.symbol`` (not just this signal)
  /// and takes effect on the next dispatch for that symbol.
  Widget _managementSection() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              'AUTO-TRADE ${widget.sig.symbol}',
              style: const TextStyle(
                color: LuminColors.textMuted,
                fontSize: 11,
                letterSpacing: 1.2,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(width: LuminSpacing.sm),
            if (_mgmtSaving || !_mgmtLoaded)
              const SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
          ],
        ),
        const SizedBox(height: LuminSpacing.sm),
        _ManagementOption(
          title: 'Take full (auto execute)',
          subtitle: 'Engine takes the trade and auto-closes 100% at TP1 or SL.',
          selected: _mgmtMode == 'full',
          onTap: () => _setMgmt('full'),
        ),
        const SizedBox(height: LuminSpacing.sm),
        _ManagementOption(
          title: 'Entry only',
          subtitle: 'Lumin places the entry + a protective SL, then you '
              'manage the exit. No pre-TP, no TP ladder, no auto-invalidation.',
          selected: _mgmtMode == 'entry',
          onTap: () => _setMgmt('entry'),
        ),
      ],
    );
  }
}

/// One selectable management-mode tile (Full / Entry-only).  Highlights
/// when selected — the "highlight two things" the owner asked for.
class _ManagementOption extends StatelessWidget {
  const _ManagementOption({
    required this.title,
    required this.subtitle,
    required this.selected,
    required this.onTap,
  });

  final String title;
  final String subtitle;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final accent = LuminColors.accent;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(LuminRadii.md),
      child: Container(
        padding: const EdgeInsets.all(LuminSpacing.md),
        decoration: BoxDecoration(
          color: selected ? accent.withValues(alpha: 0.12) : LuminColors.bgDeep,
          borderRadius: BorderRadius.circular(LuminRadii.md),
          border: Border.all(
            color: selected ? accent.withValues(alpha: 0.6) : LuminColors.cardBorder,
            width: selected ? 1.5 : 1,
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
              color: selected ? accent : LuminColors.textMuted,
              size: 18,
            ),
            const SizedBox(width: LuminSpacing.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      color: selected ? accent : LuminColors.textPrimary,
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: const TextStyle(
                      color: LuminColors.textSecondary,
                      fontSize: 12,
                      height: 1.4,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Outcome summary — the headline card on the detail sheet (owner brief
/// 2026-06-24).  Highlights the positive result and the MAX PROFIT the trade
/// reached before SL.  Default exit is TP1-full + fixed SL, so this is the
/// centerpiece (replacing the old pre-TP/BE card).  Engine-recorded values
/// only — no fabricated numbers (B3 / Hard Limit).
class _OutcomeSummaryCard extends StatelessWidget {
  const _OutcomeSummaryCard({required this.sig, required this.pnlPct});
  final MockSignal sig;
  final double pnlPct;

  @override
  Widget build(BuildContext context) {
    // Engine is_open truth — a TP1_HIT runner mover is still OPEN (trail
    // riding); a BE-then-TP1 close at TP1_HIT is terminal.
    final closed = !sig.effectiveIsOpen;
    final pnlPositive = pnlPct >= 0;
    // "Peak so far" is the max favorable excursion — by definition it can never
    // sit *below* the current gain. Live PnL is computed app-side from the fresh
    // 5s price poll (see _pnlPctAt), while the engine's recorded MFE rides in on
    // the slower snapshot and, in isolated mode, from a different price sample —
    // so rendering the raw engine field can show a peak beneath the current gain
    // (owner-reported: Live +1.42% next to Peak +0.05%). For a live signal the
    // app has itself just witnessed pnlPct, so clamp the peak up to at least it;
    // a closed signal keeps the engine's recorded historical max — its excursion
    // is over and can't be recomputed from the current price.
    final rawMfe = sig.maxFavorableExcursionPct;
    final mfe = closed ? rawMfe : (rawMfe > pnlPct ? rawMfe : pnlPct);
    final hasMfe = mfe > 0;
    // MAE is clamped DOWN to the current loss for a live signal, the mirror
    // of the MFE clamp above and for the same reason: the app has itself just
    // witnessed pnlPct off the 5s poll, while the engine's recorded excursion
    // rides the slower snapshot, so a fresh dip can be deeper than anything
    // the snapshot has seen. A closed signal keeps the engine's record — its
    // excursion is over and cannot be recomputed from the current price.
    final rawMae = sig.maxAdverseExcursionPct;
    final double? mae = closed
        ? rawMae
        : (pnlPct < 0
            ? ((rawMae == null || rawMae > pnlPct) ? pnlPct : rawMae)
            : rawMae);
    final hasMae = mae != null && mae < 0;
    // Lean positive (owner: "highlight positive results"): green whenever the
    // trade closed in profit OR ever reached a positive peak.
    final accent =
        (pnlPositive || hasMfe) ? LuminColors.success : LuminColors.loss;
    return Container(
      padding: const EdgeInsets.all(LuminSpacing.md),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(LuminRadii.md),
        border: Border.all(color: accent.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            closed ? 'OUTCOME' : 'LIVE',
            style: TextStyle(
              color: accent,
              fontSize: 11,
              letterSpacing: 1.4,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: LuminSpacing.sm),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: _stat(
                  label: closed ? 'Result' : 'Live PnL',
                  value: formatPct(pnlPct),
                  color: pnlPositive ? LuminColors.success : LuminColors.loss,
                ),
              ),
              Expanded(
                child: _stat(
                  // NOT "Max profit before SL" on every closed signal.
                  //
                  // That label was conditional on closed/open alone, so a
                  // signal that closed at Target 1 — which never went near
                  // its stop — was captioned with an event that did not
                  // happen. The engine stops tracking the excursion at the
                  // terminal transition whatever that transition was, so the
                  // honest name for the figure is simply the peak it reached.
                  label: closed ? 'Peak reached' : 'Peak so far',
                  value: hasMfe ? '+${mfe.toStringAsFixed(2)}%' : '—',
                  color:
                      hasMfe ? LuminColors.success : LuminColors.textMuted,
                ),
              ),
              // The other half of the excursion.
              //
              // The engine has published `max_adverse_excursion_pct` all
              // along and nothing in this app read it, so every outcome card
              // showed how far a trade ran the subscriber's way and never how
              // far it went against them first. On a money screen that is the
              // flattering half shown alone — and the gap between them is
              // exactly the drawdown somebody had to sit through to get the
              // result on the left.
              //
              // An em-dash when the engine did not report it: absent is not
              // "it never went against the entry".
              Expanded(
                child: _stat(
                  label: closed ? 'Worst drawdown' : 'Worst so far',
                  value: hasMae
                      ? '-${mae.abs().toStringAsFixed(2)}%'
                      : '—',
                  color:
                      hasMae ? LuminColors.loss : LuminColors.textMuted,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _stat({
    required String label,
    required String value,
    required Color color,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          value,
          style: TextStyle(
            color: color,
            fontSize: 20,
            fontWeight: FontWeight.w700,
            letterSpacing: -0.3,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          label,
          style: const TextStyle(
            color: LuminColors.textSecondary,
            fontSize: 11,
          ),
        ),
      ],
    );
  }
}

/// Pre-TP centerpiece card — banked-state highlight or stamped-target.
class _PreTpCard extends StatelessWidget {
  const _PreTpCard({required this.sig});
  final MockSignal sig;

  @override
  Widget build(BuildContext context) {
    final banked = sig.preTpHit;
    final accent = banked ? LuminColors.success : LuminColors.accent;
    final title = banked ? '⚡ Pre-TP Banked' : '⚡ Pre-TP Target';
    final priceLine = formatPrice(sig.preTpTriggerPrice);
    final pctLine =
        '+${sig.preTpThresholdPct.toStringAsFixed(2)}% raw → SL ratchets to breakeven';
    return Container(
      padding: const EdgeInsets.all(LuminSpacing.md),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(LuminRadii.md),
        border: Border.all(color: accent.withValues(alpha: 0.4)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: TextStyle(
              color: accent,
              fontSize: 12,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.4,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            priceLine,
            style: const TextStyle(
              color: LuminColors.textPrimary,
              fontSize: 18,
              fontWeight: FontWeight.w600,
              letterSpacing: -0.4,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            pctLine,
            style: const TextStyle(
              color: LuminColors.textSecondary,
              fontSize: 11,
            ),
          ),
        ],
      ),
    );
  }
}

class _PriceCol extends StatelessWidget {
  const _PriceCol({required this.label, required this.value, this.color});
  final String label;
  final String value;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          // 11px, not the 9px this used to be. The theme's own test pins
          // "labelSmall is the floor and it is 11, never 9 or 10" (owner,
          // 2026-09-02) — that rule was applied to the ThemeData and not to
          // the hardcoded styles beside it, and these labels sit on the app's
          // core screen. Handoff §31: do not shrink important information to
          // fit more of it on screen.
          label.toUpperCase(),
          style: const TextStyle(
            color: LuminColors.textMuted,
            fontSize: 11,
            letterSpacing: 0.8,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 3),
        Text(
          value,
          style: TextStyle(
            color: color ?? LuminColors.textPrimary,
            fontSize: 15,
            fontWeight: FontWeight.w600,
            letterSpacing: -0.2,
          ),
        ),
      ],
    );
  }
}

/// Trade details collapsed into one bordered box (owner brief 2026-06-24:
/// "fit entry SL tps etc in one box like that PnL").  Mirrors the outcome
/// card's framing.  PnL is intentionally omitted — the outcome card above
/// already carries the result / live PnL.
class _TradeDetailsCard extends StatelessWidget {
  const _TradeDetailsCard({required this.sig, required this.livePrice});
  final MockSignal sig;
  final double livePrice;

  @override
  Widget build(BuildContext context) {
    final holdMins = sig.holdMins;
    // Engine is_open truth (see _OutcomeSummaryCard).
    final closed = !sig.effectiveIsOpen;
    // Flat cell list (Current/Hold are conditional), laid out two-per-row so
    // the box fills the full width instead of leaving the right half empty.
    final cells = <Widget>[
      _cell('Entry', formatPrice(sig.entry)),
      if (livePrice > 0)
        _cell('Current', formatPrice(livePrice),
            color: sig.status == 'ACTIVE' ? LuminColors.accent : null),
      _cell('SL', _isBreakeven(sig) ? 'BE (banked)' : formatPrice(sig.sl)),
      _cell('TP1', formatPrice(sig.tp1)),
      _cell('TP2', formatPrice(sig.tp2)),
      // Two cells, not "73.9 (A)". The parenthesis reads as a qualifier of
      // the figure; the tier is a separate stamp taken earlier in scoring and
      // routinely disagrees with it. See [_ConfidenceBadge].
      _cell('Confidence', sig.confidence.toStringAsFixed(1)),
      if (sig.tier.trim().isNotEmpty) _cell('Setup grade', sig.tier),
      _cell('Status', signalStatusLabel(sig.status)),
      if (holdMins != null)
        _cell(
          'Hold',
          closed
              ? '${formatAge(holdMins)} (closed ${formatAge(sig.minutesAgo)} ago)'
              : 'open ${formatAge(holdMins)}',
        ),
    ];
    final rows = <Widget>[];
    for (var i = 0; i < cells.length; i += 2) {
      rows.add(Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: cells[i]),
            const SizedBox(width: LuminSpacing.md),
            Expanded(
              child: i + 1 < cells.length ? cells[i + 1] : const SizedBox(),
            ),
          ],
        ),
      ));
    }
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(
        horizontal: LuminSpacing.md,
        vertical: LuminSpacing.md,
      ),
      decoration: BoxDecoration(
        color: LuminColors.bgDeep,
        borderRadius: BorderRadius.circular(LuminRadii.md),
        border: Border.all(color: LuminColors.cardBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.only(bottom: LuminSpacing.xs),
            child: Text(
              'TRADE DETAILS',
              style: TextStyle(
                color: LuminColors.textMuted,
                fontSize: 11,
                letterSpacing: 1.4,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          ...rows,
        ],
      ),
    );
  }

  /// One label/value cell in the two-column grid.
  Widget _cell(String label, String value, {Color? color}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(
            color: LuminColors.textMuted,
            fontSize: 11,
            fontWeight: FontWeight.w500,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          value,
          style: TextStyle(
            color: color ?? LuminColors.textPrimary,
            fontSize: 14,
            fontWeight: FontWeight.w600,
            letterSpacing: -0.2,
          ),
        ),
      ],
    );
  }
}

/// The confidence score, labelled, with an explanation one tap away.
///
/// Why this is its own widget rather than a `Text`: the number needed a
/// caption and the caption needed somewhere to live. Squeezing
/// "Confidence 82.9 · A" into the card's top row at full size would crowd the
/// symbol and the direction pill, which are what the card is read for — so
/// the word is set small above the figure, and the detail that does not fit
/// goes behind the tap.
///
/// **The explanation says what the score is not.** A high number beside a
/// trade invites the reading "this one is likely to win", and nothing in the
/// engine supports that claim: the score ranks how well a setup matched its
/// own criteria at the moment it fired, which is a statement about the setup
/// and not about the outcome.
///
/// **The letter does not grade the number, and this widget used to say it
/// did.** The first cut rendered "CONFIDENCE 73.9 · A" and its sheet read
/// "scored out of 100 and graded A+ to C", which asserts one relationship
/// where the engine has two separate stamps:
///
///  * `quality_tier` is written **once**, in `scanner/__init__.py`, from the
///    component total at the moment the setup is scored (≥90 A+, ≥82 A,
///    ≥74 B, else C);
///  * `confidence` starts as that same total and is then rewritten **twelve
///    more times** on the way to dispatch — chart-pattern bonus, decay,
///    composite rescore, structural flow, price-action and distance
///    penalties, a ×0.85 haircut, transition and confluence boosts — and
///    the tier is never regraded against it.
///
/// So the pair is routinely non-monotonic, and the live feed proves it:
/// `65.9 · A`, `81.5 · C`, `90.5 · B` were on screen together
/// (2026-09-21). Printed as one reading, a subscriber has to conclude that
/// one of the two is broken. They are both correct and they are about
/// different moments — the letter is how the setup graded, the number is
/// where it finished.
///
/// The repair is presentational and deliberately stops there: regrading the
/// tier changes what the money path scores on, which is owner-sign-off
/// territory. What the app owes is to stop implying an arithmetic that does
/// not hold — the number keeps the caption it earns, the letter is labelled
/// as the setup grade, and the sheet says outright that they are stamped at
/// different points.
class _ConfidenceBadge extends StatelessWidget {
  const _ConfidenceBadge({required this.confidence, required this.grade});

  final double confidence;

  /// The engine's `quality_tier` (A+ / A / B / C) — its grade of the SETUP,
  /// not of [confidence]. Rendered under its own caption for that reason.
  /// Blank on an engine that did not report one, in which case nothing is
  /// shown rather than a default letter being invented.
  final String grade;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(LuminRadii.sm),
      onTap: () => _explain(context),
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: LuminSpacing.sm,
          vertical: 3,
        ),
        decoration: BoxDecoration(
          color: LuminColors.accent.withValues(alpha: 0.10),
          borderRadius: BorderRadius.circular(LuminRadii.sm),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            const Text(
              'CONFIDENCE',
              style: TextStyle(
                color: LuminColors.textMuted,
                fontSize: 12,
                letterSpacing: 0.6,
                fontWeight: FontWeight.w600,
                height: 1.1,
              ),
            ),
            Text(
              confidence.toStringAsFixed(1),
              style: const TextStyle(
                color: LuminColors.accent,
                fontSize: 13,
                fontWeight: FontWeight.w700,
                height: 1.2,
              ),
            ),
            // The letter sits under its OWN caption, never as "73.9 · A".
            // A middot between them reads as one figure and its grade; these
            // are two stamps taken at different points in scoring, and the
            // feed shows them disagreeing. An engine that reports no tier
            // renders nothing here rather than a made-up letter.
            if (grade.trim().isNotEmpty)
              Text(
                'SETUP GRADE $grade',
                style: const TextStyle(
                  color: LuminColors.textMuted,
                  fontSize: 12,
                  letterSpacing: 0.4,
                  fontWeight: FontWeight.w600,
                  height: 1.25,
                ),
              ),
          ],
        ),
      ),
    );
  }

  void _explain(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: LuminColors.bgCard,
      shape: const RoundedRectangleBorder(
        borderRadius:
            BorderRadius.vertical(top: Radius.circular(LuminRadii.lg)),
      ),
      builder: (_) => Padding(
        padding: const EdgeInsets.fromLTRB(
          LuminSpacing.lg,
          LuminSpacing.lg,
          LuminSpacing.lg,
          LuminSpacing.xl,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Confidence ${confidence.toStringAsFixed(1)}',
              style: const TextStyle(
                color: LuminColors.textPrimary,
                fontSize: 18,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: LuminSpacing.md),
            const Text(
              'How cleanly this setup matched its own criteria when it fired '
              '— structure, momentum, volume and market regime, scored out of '
              '100.',
              style: TextStyle(
                color: LuminColors.textSecondary,
                fontSize: 14,
                height: 1.45,
              ),
            ),
            if (grade.trim().isNotEmpty) ...[
              const SizedBox(height: LuminSpacing.md),
              Text(
                'Setup grade $grade',
                style: const TextStyle(
                  color: LuminColors.textPrimary,
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 6),
              const Text(
                'A separate stamp, not a grade of the number above. The '
                'engine grades the setup once, when it is first scored; the '
                'confidence figure is then adjusted several more times before '
                'the signal is sent, and the grade is not recalculated. So a '
                'high score can carry a lower letter and the other way round '
                '— they describe different moments, and neither is wrong.',
                style: TextStyle(
                  color: LuminColors.textSecondary,
                  fontSize: 14,
                  height: 1.45,
                ),
              ),
            ],
            const SizedBox(height: LuminSpacing.md),
            Container(
              padding: const EdgeInsets.all(LuminSpacing.md),
              decoration: BoxDecoration(
                color: LuminColors.warn.withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(LuminRadii.sm),
                border: Border.all(color: LuminColors.warn.withValues(alpha: 0.30)),
              ),
              child: const Text(
                'It is not a probability of profit. A high score does not '
                'make a trade likely to win, and every signal can hit its '
                'stop. Size accordingly.',
                style: TextStyle(
                  color: LuminColors.warn,
                  fontSize: 13,
                  height: 1.45,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The strategy line under the symbol: branded name, then the plain sentence.
///
/// Handoff §10 — "keep branded strategy names, they give Lumin personality,
/// but pair them with short plain-language descriptions". The card used to
/// print `The Reclaimer • FAILED AUCTION RECLAIM`, which is the brand plus the
/// engine's identifier: two names for the setup and no explanation of it.
///
/// The tagline is looked up from [kAgents] rather than written again here.
/// When there is none — the engine has 29 setup classes and that list
/// describes 15 — the engine's own name renders in sentence case beside the
/// brand, so the line degrades to something readable instead of vanishing or
/// inventing a description.
class _StrategyLine extends StatelessWidget {
  const _StrategyLine({required this.agentName, required this.setupName});

  final String agentName;
  final String setupName;

  @override
  Widget build(BuildContext context) {
    final tagline = setupTagline(setupName);
    final secondary = tagline ?? setupDisplayName(setupName);
    final hasBrand = agentName.trim().isNotEmpty;
    final hasSecondary = secondary.trim().isNotEmpty;
    if (!hasBrand && !hasSecondary) return const SizedBox.shrink();
    // ONE rich line, not two Flexible children.
    //
    // The first cut split the row `flex: 1` / `flex: 2`, which divides the
    // width by ratio rather than by need — so "The Momentum Rider" ellipsised
    // to "The Momentum R…" beside a tagline with room to spare. Caught by
    // rendering it, not by a test.
    //
    // As a single line the ellipsis falls at the true end of the combined
    // text, which also means the BRAND is never cut before the tagline is:
    // the identity survives, and the expendable half is what gives way.
    return Text.rich(
      TextSpan(
        children: [
          if (hasBrand)
            TextSpan(
              text: agentName,
              style: const TextStyle(
                color: LuminColors.textPrimary,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          if (hasBrand && hasSecondary)
            const TextSpan(
              text: '  ·  ',
              style: TextStyle(color: LuminColors.textMuted, fontSize: 13),
            ),
          if (hasSecondary)
            TextSpan(
              text: secondary,
              style: const TextStyle(
                color: LuminColors.textSecondary,
                fontSize: 13,
              ),
            ),
        ],
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
  }
}
