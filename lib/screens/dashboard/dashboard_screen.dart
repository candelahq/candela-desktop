import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../models/user_scope.dart';
import '../../models/span_stats.dart';
import '../../models/period_comparison.dart';
import '../../services/budget_notification_service.dart';
import '../../services/dashboard_notifier.dart';
import '../../services/telemetry_service.dart';
import '../../theme/colors.dart';
import '../../widgets/area_chart.dart';
import '../../widgets/budget_waterfall_card.dart';
import '../../widgets/cache_summary_strip.dart';
import '../../widgets/model_breakdown_table.dart';
import '../../widgets/model_selector_dropdown.dart';
import '../../widgets/scope_toggle.dart';
import '../../widgets/stat_card.dart';
import '../../widgets/time_range_selector.dart';
import '../../providers.dart';

/// Full-page token spend & usage dashboard.
///
/// Supports both modes transparently — picks the right data source
/// based on the user's config and shows a mode badge in the header.
///
/// • **Team mode** (`config.remote` set) → ConnectRPC backend, gcloud token.
/// • **Local mode** → `/_local/api/traces` on the sidecar.
///
/// Uses the shared [DashboardNotifier] from [dashboardProvider] so
/// that all screens share a single polling timer and response cache.
class DashboardScreen extends ConsumerStatefulWidget {
  const DashboardScreen({super.key});

  /// Returns the user-facing error message for the current dashboard state,
  /// or `null` if there is no error to display.
  @visibleForTesting
  static String? errorMessageFor(DashboardState state) {
    final result = state.result;
    if (result == null && !state.loading) {
      return state.isTeamMode
          ? 'Could not reach the Candela proxy \u2014 run: candela start'
          : 'Could not reach the Candela proxy. Is it running?';
    }
    if (result == null) return state.errorMessage;
    // TelemetryResult.empty() means connected but no calls yet \u2014 not an error.
    if (!result.hasData && result.error == null) return null;
    if (result.error == TelemetryErrorKind.authExpired) {
      return 'Session expired \u2014 run: candela auth login';
    }
    if (result.error == TelemetryErrorKind.unreachable) {
      return state.isTeamMode
          ? 'Backend unreachable \u2014 check Candela proxy status'
          : 'Candela proxy unreachable. Is it running?';
    }
    return null;
  }

  /// Overrides the shared [BudgetNotificationService] in widget tests to avoid
  /// platform-channel initialization and verify notification evaluation cadence.
  @visibleForTesting
  static void setNotificationServiceForTest(
    BudgetNotificationService? service,
  ) {
    _DashboardScreenState._notifSvc = service ?? BudgetNotificationService();
    _DashboardScreenState._notifInitialized = false;
  }

  @override
  ConsumerState<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends ConsumerState<DashboardScreen> {
  String? _selectedModel;

  // Cached per-(result, selectedModel, range) so widget rebuilds (e.g. hover,
  // config updates, loading toggles) do not recompute filtered summaries or
  // model lists unnecessarily.
  TelemetryResult? _cachedResult;
  String? _cachedSelectedModel;
  TokenTimeRange? _cachedRange;
  UsageSummary? _cachedSummary;
  List<String> _cachedUniqueModels = const [];
  TelemetryResult? _lastEvaluatedBudgetResult;
  TelemetryResult? _pendingBudgetResult;

  // Static so the notification service (and its de-duplication state) survives
  // widget tree rebuilds and navigation away from/back to the dashboard.
  static BudgetNotificationService _notifSvc = BudgetNotificationService();
  static bool _notifInitialized = false;

  @override
  void initState() {
    super.initState();
    _initNotifications();
  }

  Future<void> _initNotifications() async {
    if (!_notifInitialized) {
      await _notifSvc.init();
      _notifInitialized = true;
    }
    if (mounted) {
      _maybeEvaluateBudget(ref.read(dashboardProvider).result);
    }
  }

  void _setSelectedModel(String? model) {
    setState(() => _selectedModel = model);
  }

  void _syncDerivedCache(DashboardState state, DashboardNotifier notifier) {
    final resultChanged = !identical(_cachedResult, state.result);
    if (resultChanged) {
      _cachedUniqueModels =
          state.result?.models.map((m) => m.model).toSet().toList() ?? const [];
    }

    if (resultChanged ||
        _cachedSelectedModel != _selectedModel ||
        _cachedRange != state.range) {
      _cachedResult = state.result;
      _cachedSelectedModel = _selectedModel;
      _cachedRange = state.range;
      _cachedSummary = _selectedModel == null
          ? state.summary
          : notifier.buildFilteredSummary(_selectedModel);
    }
  }

  void _maybeEvaluateBudget(TelemetryResult? result) {
    if (!_notifInitialized) return;
    final budget = result?.budget;
    if (budget == null ||
        identical(_lastEvaluatedBudgetResult, result) ||
        identical(_pendingBudgetResult, result)) {
      return;
    }
    _pendingBudgetResult = result;
    unawaited(
      _notifSvc
          .evaluate(budget)
          .then((_) {
            if (identical(_pendingBudgetResult, result)) {
              _pendingBudgetResult = null;
            }
            if (mounted) {
              _lastEvaluatedBudgetResult = result;
            }
          })
          .catchError((Object e) {
            if (identical(_pendingBudgetResult, result)) {
              _pendingBudgetResult = null;
            }
            debugPrint('[DashboardScreen] budget evaluation failed: $e');
          }),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<DashboardState>(dashboardProvider, (prev, next) {
      if (!identical(prev?.result, next.result)) {
        _maybeEvaluateBudget(next.result);
      }
    });

    final state = ref.watch(dashboardProvider);
    final notifier = ref.read(dashboardProvider.notifier);
    final config = ref.watch(configProvider).value;

    _syncDerivedCache(state, notifier);
    _maybeEvaluateBudget(state.result);

    final summary = _cachedSummary;
    final uniqueModels = _cachedUniqueModels;
    final error = DashboardScreen.errorMessageFor(state);
    final cachingMode = config?.vertexAI?.cachingMode ?? 'off';

    return Scaffold(
      backgroundColor: CandelaColors.bgPrimary,
      body: Column(
        children: [
          _Header(
            range: state.range,
            onRangeChanged: (r) => notifier.setRange(r),
            onRefresh: () => notifier.fetch(),
            loading: state.loading,
            isTeamMode: state.isTeamMode,
            userScope: state.userScope,
            onScopeChanged: (s) => notifier.setUserScope(s),
            models: uniqueModels,
            selectedModel: _selectedModel,
            onModelChanged: _setSelectedModel,
          ),
          Expanded(
            child: _Body(
              result: state.result,
              filteredSummary: summary,
              loading: state.loading,
              error: error,
              cachingMode: cachingMode,
              semanticCache: config?.optimizations?.semanticCache ?? false,
              contextCompression:
                  config?.optimizations?.contextCompression ?? false,
              cacheTtl: cachingMode == 'off'
                  ? null
                  : config?.vertexAI?.cacheTTL,
              range: state.range,
            ),
          ),
        ],
      ),
    );
  }
}

// ── Header ────────────────────────────────────────────────────────────────────

class _Header extends StatelessWidget {
  final TokenTimeRange range;
  final ValueChanged<TokenTimeRange> onRangeChanged;
  final VoidCallback onRefresh;
  final bool loading;
  final bool isTeamMode;
  final UserScope userScope;
  final ValueChanged<UserScope> onScopeChanged;
  final List<String> models;
  final String? selectedModel;
  final ValueChanged<String?> onModelChanged;

  const _Header({
    required this.range,
    required this.onRangeChanged,
    required this.onRefresh,
    required this.loading,
    required this.isTeamMode,
    required this.userScope,
    required this.onScopeChanged,
    required this.models,
    required this.selectedModel,
    required this.onModelChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
      decoration: const BoxDecoration(
        color: CandelaColors.bgSecondary,
        border: Border(bottom: BorderSide(color: CandelaColors.border)),
      ),
      child: Row(
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Text(
                    'Token Spend',
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                      color: CandelaColors.textPrimary,
                    ),
                  ),
                  const SizedBox(width: 10),
                  _ModeBadge(isTeam: isTeamMode),
                ],
              ),
              const SizedBox(height: 2),
              const Text(
                'Usage & cost breakdown',
                style: TextStyle(fontSize: 11, color: CandelaColors.textMuted),
              ),
            ],
          ),
          const SizedBox(width: 16),
          if (isTeamMode)
            ScopeToggle(scope: userScope, onChanged: onScopeChanged),
          const Spacer(),
          if (models.isNotEmpty) ...[
            ModelSelectorDropdown(
              models: models,
              selected: selectedModel,
              onChanged: onModelChanged,
            ),
            const SizedBox(width: 10),
          ],
          TimeRangeSelector(value: range, onChanged: onRangeChanged),
          const SizedBox(width: 10),
          _RefreshButton(onRefresh: onRefresh, loading: loading),
        ],
      ),
    );
  }
}

class _ModeBadge extends StatelessWidget {
  final bool isTeam;
  const _ModeBadge({required this.isTeam});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: isTeam
            ? CandelaColors.accent.withAlpha(30)
            : CandelaColors.bgTertiary,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(
          color: isTeam
              ? CandelaColors.accent.withAlpha(80)
              : CandelaColors.border,
        ),
      ),
      child: Text(
        isTeam ? 'Team' : 'Local',
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w600,
          color: isTeam ? CandelaColors.accent : CandelaColors.textMuted,
          letterSpacing: 0.4,
        ),
      ),
    );
  }
}

class _RefreshButton extends StatelessWidget {
  final VoidCallback onRefresh;
  final bool loading;
  const _RefreshButton({required this.onRefresh, required this.loading});

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: 'Refresh',
      child: InkWell(
        onTap: loading ? null : onRefresh,
        borderRadius: BorderRadius.circular(8),
        child: Container(
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: CandelaColors.bgTertiary,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: CandelaColors.border),
          ),
          child: loading
              ? const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: CandelaColors.accent,
                  ),
                )
              : const Icon(
                  Icons.refresh,
                  size: 16,
                  color: CandelaColors.textMuted,
                ),
        ),
      ),
    );
  }
}

// ── Body ──────────────────────────────────────────────────────────────────────

class _Body extends StatelessWidget {
  final TelemetryResult? result;
  final UsageSummary? filteredSummary;
  final bool loading;
  final String? error;
  final String cachingMode;
  final bool semanticCache;
  final bool contextCompression;
  final String? cacheTtl;
  final TokenTimeRange range;

  const _Body({
    required this.result,
    required this.filteredSummary,
    required this.loading,
    required this.error,
    required this.range,
    this.cachingMode = 'off',
    this.semanticCache = false,
    this.contextCompression = false,
    this.cacheTtl,
  });

  @override
  Widget build(BuildContext context) {
    final hasOptimizations =
        cachingMode != 'off' || semanticCache || contextCompression;
    return SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (error != null) ...[
            _ErrorBanner(message: error!),
            const SizedBox(height: 16),
          ],
          if (result?.budget != null) ...[
            BudgetWaterfallCard(
              budget: result!.budget!,
              grants: result!.activeGrants,
              totalRemainingUsd: result!.totalRemainingUsd,
            ),
            const SizedBox(height: 20),
          ],
          _StatGrid(summary: filteredSummary, loading: loading, range: range),
          if (filteredSummary?.cache.hasActivity ?? false) ...[
            const SizedBox(height: 12),
            CacheSummaryStrip(cache: filteredSummary!.cache.withTtl(cacheTtl)),
          ],
          if (hasOptimizations) ...[
            const SizedBox(height: 12),
            _OptimizationChips(
              cachingMode: cachingMode,
              semanticCache: semanticCache,
              contextCompression: contextCompression,
            ),
          ],
          const SizedBox(height: 20),
          _ChartSection(summary: filteredSummary),
          const SizedBox(height: 20),
          ModelBreakdownTable(models: result?.models ?? []),
        ],
      ),
    );
  }
}

// ── Stat cards ────────────────────────────────────────────────────────────────

class _StatGrid extends StatelessWidget {
  final UsageSummary? summary;
  final bool loading;
  final TokenTimeRange range;

  const _StatGrid({
    required this.summary,
    required this.loading,
    required this.range,
  });

  @override
  Widget build(BuildContext context) {
    final s = summary;
    PeriodComparison? comp;
    if (s != null) {
      comp = PeriodComparison.fromSummary(s);
    }
    final String cmpLabel = PeriodComparison.labelForRange(range);

    return Row(
      children: [
        Expanded(
          child: StatCard(
            title: 'TOTAL COST',
            value: s != null ? '\$${s.totalCostUsd.toStringAsFixed(4)}' : '—',
            subtitle: 'USD spent • $cmpLabel',
            accentColor: const Color(0xFF4ADE80),
            icon: Icons.attach_money,
            changePercent: comp?.costChangePercent,
            sparklineData: s?.costOverTime
                .map((p) => p.value.toDouble())
                .toList(),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: StatCard(
            title: 'LLM CALLS',
            value: s != null ? _fmt(s.totalCalls) : '—',
            subtitle: 'Total requests • $cmpLabel',
            accentColor: CandelaColors.accent,
            icon: Icons.bolt,
            changePercent: comp?.callsChangePercent,
            sparklineData: s?.callsOverTime
                .map((p) => p.value.toDouble())
                .toList(),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: StatCard(
            title: 'INPUT TOKENS',
            value: s != null ? _fmtTok(s.totalInputTokens) : '—',
            subtitle: 'Prompt tokens • $cmpLabel',
            accentColor: const Color(0xFF60A5FA),
            icon: Icons.arrow_forward,
            changePercent: comp?.tokensChangePercent,
            sparklineData: s?.tokensOverTime
                .map((p) => p.value.toDouble())
                .toList(),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: StatCard(
            title: 'OUTPUT TOKENS',
            value: s != null ? _fmtTok(s.totalOutputTokens) : '—',
            subtitle: 'Completion tokens',
            accentColor: const Color(0xFFA78BFA),
            icon: Icons.arrow_back,
          ),
        ),
      ],
    );
  }

  static String _fmt(int v) =>
      v >= 1000 ? '${(v / 1000).toStringAsFixed(1)}k' : '$v';

  static String _fmtTok(int v) {
    if (v >= 1000000) return '${(v / 1000000).toStringAsFixed(2)}M';
    if (v >= 1000) return '${(v / 1000).toStringAsFixed(1)}k';
    return '$v';
  }
}
// ── Optimization status chips ─────────────────────────────────────────────────

class _OptimizationChips extends StatelessWidget {
  final String cachingMode;
  final bool semanticCache;
  final bool contextCompression;

  const _OptimizationChips({
    required this.cachingMode,
    required this.semanticCache,
    required this.contextCompression,
  });

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 8,
      runSpacing: 6,
      children: [
        if (cachingMode != 'off')
          _chip(
            icon: Icons.cached,
            label: 'Prompt cache: $cachingMode',
            color: const Color(0xFF4ADE80),
          ),
        if (semanticCache)
          _chip(
            icon: Icons.memory,
            label: 'Semantic cache',
            color: const Color(0xFF60A5FA),
          ),
        if (contextCompression)
          _chip(
            icon: Icons.compress,
            label: 'Context compression',
            color: const Color(0xFFA78BFA),
          ),
      ],
    );
  }

  Widget _chip({
    required IconData icon,
    required String label,
    required Color color,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withValues(alpha: 0.25)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: color),
          const SizedBox(width: 5),
          Text(
            label,
            style: TextStyle(
              fontSize: 11,
              color: color,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}

// ── Charts ────────────────────────────────────────────────────────────────────

class _ChartSection extends StatelessWidget {
  final UsageSummary? summary;
  const _ChartSection({required this.summary});

  @override
  Widget build(BuildContext context) {
    final s = summary;
    return Column(
      children: [
        // Row 1: Cost + Tokens side-by-side.
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: _ChartCard(
                title: 'Cost Over Time',
                subtitle: s != null
                    ? '\$${s.totalCostUsd.toStringAsFixed(4)} total'
                    : null,
                chart: CandelaAreaChart(
                  data: s?.costOverTime ?? [],
                  height: 200,
                  color: const Color(0xFF4ADE80),
                  formatValue: (v) => '\$${v.toStringAsFixed(4)}',
                  emptyMessage: 'No cost data yet',
                ),
              ),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: _ChartCard(
                title: 'Tokens Over Time',
                subtitle: s != null ? _fmtTok(s.totalTokens) : null,
                chart: CandelaAreaChart(
                  data: s?.tokensOverTime ?? [],
                  height: 200,
                  color: const Color(0xFF60A5FA),
                  formatValue: (v) => v >= 1000
                      ? '${(v / 1000).toStringAsFixed(1)}k'
                      : '${v.round()}',
                  emptyMessage: 'No token data yet',
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        // Row 2: Calls full-width — genuinely different shape from cost/tokens.
        _ChartCard(
          title: 'Calls Over Time',
          subtitle: s != null ? '${s.totalCalls} total' : null,
          chart: CandelaAreaChart(
            data: s?.callsOverTime ?? [],
            height: 160,
            color: const Color(0xFFA78BFA),
            formatValue: (v) => v >= 1000
                ? '${(v / 1000).toStringAsFixed(1)}k'
                : '${v.round()}',
            emptyMessage: 'No call data yet',
          ),
        ),
      ],
    );
  }

  static String _fmtTok(int v) {
    if (v >= 1000000) return '${(v / 1000000).toStringAsFixed(2)}M total';
    if (v >= 1000) return '${(v / 1000).toStringAsFixed(1)}k total';
    return '$v total';
  }
}

class _ChartCard extends StatelessWidget {
  final String title;
  final String? subtitle;
  final Widget chart;
  const _ChartCard({required this.title, required this.chart, this.subtitle});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: CandelaColors.bgSecondary,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: CandelaColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: CandelaColors.textPrimary,
                ),
              ),
              if (subtitle != null)
                Text(
                  subtitle!,
                  style: const TextStyle(
                    fontSize: 11,
                    color: CandelaColors.textMuted,
                    fontFamily: 'monospace',
                  ),
                ),
            ],
          ),
          const SizedBox(height: 16),
          chart,
        ],
      ),
    );
  }
}

// ── Error banner ──────────────────────────────────────────────────────────────

class _ErrorBanner extends StatelessWidget {
  final String message;
  const _ErrorBanner({required this.message});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: const Color(0xFF7F1D1D).withAlpha(128),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFFEF4444).withAlpha(100)),
      ),
      child: Row(
        children: [
          const Icon(
            Icons.warning_amber_rounded,
            size: 16,
            color: Color(0xFFEF4444),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(fontSize: 12, color: Color(0xFFFCA5A5)),
            ),
          ),
        ],
      ),
    );
  }
}
