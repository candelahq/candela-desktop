import 'dart:io' as io;

import 'package:connectrpc/connect.dart';
import 'package:connectrpc/io.dart';
import 'package:connectrpc/protobuf.dart';
import 'package:connectrpc/protocol/connect.dart' as connect_protocol;
import 'package:fixnum/fixnum.dart';
import 'package:flutter/foundation.dart';

import '../gen/candela/types/user.pb.dart';
import '../gen/candela/v1/dashboard_service.connect.client.dart';
import '../gen/candela/v1/dashboard_service.pb.dart';
import '../gen/candela/types/common.pb.dart' as common;

import '../gen/google/protobuf/timestamp.pb.dart' as ts;
import '../models/budget_info.dart';
import '../models/span_stats.dart';

// ── Helpers ──────────────────────────────────────────────────────────────────

ts.Timestamp _toTimestamp(DateTime dt) {
  final utc = dt.toUtc();
  return ts.Timestamp()
    ..seconds = Int64(utc.millisecondsSinceEpoch ~/ 1000)
    ..nanos = (utc.millisecondsSinceEpoch % 1000) * 1000000;
}

/// Convert a proto Timestamp to a Dart [DateTime].
DateTime _fromTimestamp(ts.Timestamp t) {
  return DateTime.fromMillisecondsSinceEpoch(
    t.seconds.toInt() * 1000 + t.nanos ~/ 1000000,
    isUtc: true,
  );
}

// ── Service ──────────────────────────────────────────────────────────────────

/// Creates a Connect protocol transport for the Candela backend.
///
/// Uses [io.HttpClient] for desktop (HTTP/1.1). Pass [httpClient] when the
/// caller owns the client's lifecycle and will close it on disposal.
Transport createCandelaTransport({
  required String baseUrl,
  io.HttpClient? httpClient,
}) {
  return connect_protocol.Transport(
    baseUrl: baseUrl,
    codec: const ProtoCodec(),
    httpClient: createHttpClient(httpClient ?? io.HttpClient()),
  );
}

/// Type-safe ConnectRPC client for the Candela backend.
///
/// Wraps the generated [DashboardServiceClient] stubs, providing a clean
/// Dart-idiomatic API that returns domain models directly.
class ConnectApiService {
  final DashboardServiceClient _dashboard;
  final String? _authToken;
  final io.HttpClient? _ownedHttpClient;

  ConnectApiService({required String baseUrl, String? authToken})
    : this._withOwnedClient(
        baseUrl: baseUrl,
        authToken: authToken,
        ownedClient: io.HttpClient(),
      );

  ConnectApiService._withOwnedClient({
    required String baseUrl,
    this._authToken,
    required io.HttpClient ownedClient,
  }) : _dashboard = DashboardServiceClient(
         createCandelaTransport(baseUrl: baseUrl, httpClient: ownedClient),
       ),
       _ownedHttpClient = ownedClient;

  /// Injectable constructor for testing with a custom transport.
  @visibleForTesting
  ConnectApiService.withTransport(Transport transport, {this._authToken})
    : _dashboard = DashboardServiceClient(transport),
      _ownedHttpClient = null;

  /// Close the underlying [io.HttpClient] connection pool if owned by this
  /// instance.
  void dispose() => _ownedHttpClient?.close();

  Headers? get _headers {
    if (_authToken == null) return null;
    final h = Headers();
    h['authorization'] = 'Bearer $_authToken';
    return h;
  }

  common.TimeRange _makeTimeRange(DateTime start, DateTime end) {
    return common.TimeRange()
      ..start = _toTimestamp(start)
      ..end = _toTimestamp(end);
  }

  /// Fetch usage summary for the given time range.
  @Deprecated('Use getDashboardData instead')
  Future<GetUsageSummaryResponse> getUsageSummary({
    required DateTime start,
    required DateTime end,
  }) {
    final req = GetUsageSummaryRequest()
      ..timeRange = _makeTimeRange(start, end);
    // ignore: deprecated_member_use
    return _dashboard.getUsageSummary(req, headers: _headers);
  }

  /// Fetch model-level breakdown for the given time range.
  @Deprecated('Use getDashboardData instead')
  Future<GetModelBreakdownResponse> getModelBreakdown({
    required DateTime start,
    required DateTime end,
  }) {
    final req = GetModelBreakdownRequest()
      ..timeRange = _makeTimeRange(start, end);
    // ignore: deprecated_member_use
    return _dashboard.getModelBreakdown(req, headers: _headers);
  }

  /// Fetch the current user's personal usage (budget, grants, models).
  @Deprecated('Use getDashboardData instead')
  Future<GetMyUsageResponse> getMyUsage({
    required DateTime start,
    required DateTime end,
  }) {
    final req = GetMyUsageRequest()..timeRange = _makeTimeRange(start, end);
    // ignore: deprecated_member_use
    return _dashboard.getMyUsage(req, headers: _headers);
  }

  /// Fetch a consolidated dashboard snapshot: usage summary, model breakdown,
  /// and (optionally) budget context — all in a single RPC round-trip.
  ///
  /// Replaces the concurrent fan-out of [getUsageSummary] +
  /// [getModelBreakdown] + [getMyUsage].
  Future<GetDashboardDataResponse> getDashboardData({
    required DateTime start,
    required DateTime end,
    bool includeBudget = true,
    String? environment,
  }) {
    final req = GetDashboardDataRequest()
      ..timeRange = _makeTimeRange(start, end)
      ..includeBudget = includeBudget;
    if (environment != null) {
      req.environment = environment;
    }
    return _dashboard.getDashboardData(req, headers: _headers);
  }

  // ── Domain conversions ───────────────────────────────────────────────────

  /// Convert proto [ModelUsage] list → [SpanRecord] list for the chart
  /// pipeline.
  ///
  /// Distributes calls evenly across the time window so charts have data.
  static List<SpanRecord> spansFromModels(
    List<ModelUsage> models,
    DateTime start,
    DateTime end, {
    int maxSyntheticSpans = 1000,
  }) {
    final spans = <SpanRecord>[];
    for (final m in models) {
      final callCount = m.callCount.toInt().clamp(1, maxSyntheticSpans);
      final inputTok = m.inputTokens.toInt();
      final outputTok = m.outputTokens.toInt();
      final cacheRead = m.cacheReadTokens.toInt();
      final cacheCreation = m.cacheCreationTokens.toInt();
      final cost = m.costUsd;
      final latency = m.avgLatencyMs;
      final model = m.model.isEmpty ? 'unknown' : m.model;
      final provider = m.provider.isEmpty ? 'team' : m.provider;

      for (var i = 0; i < callCount; i++) {
        spans.add(
          SpanRecord(
            spanId: 'r-$model-$i',
            traceId: 'r-$model',
            model: model,
            provider: provider,
            inputTokens: (inputTok / callCount).round(),
            outputTokens: (outputTok / callCount).round(),
            totalTokens: ((inputTok + outputTok) / callCount).round(),
            costUsd: cost / callCount,
            durationMs: latency,
            status: 'ok',
            timestamp: _spread(start, end, i, callCount),
            name: 'chat $model',
            cacheReadTokens: (cacheRead / callCount).round(),
            cacheCreationTokens: (cacheCreation / callCount).round(),
          ),
        );
      }
    }
    return spans;
  }

  /// Convert proto [GetMyUsageResponse] → domain [BudgetInfo].
  @Deprecated('Use budgetFromDashboard instead')
  static BudgetInfo? budgetFromProto(
    GetMyUsageResponse resp, {
    DateTime? referenceNow,
  }) {
    if (!resp.hasBudget()) return null;
    return _budgetFromUserBudget(resp.budget, referenceNow: referenceNow);
  }

  /// Convert proto [GetDashboardDataResponse] → domain [BudgetInfo].
  static BudgetInfo? budgetFromDashboard(
    GetDashboardDataResponse resp, {
    DateTime? referenceNow,
  }) {
    if (!resp.hasBudgetContext() || !resp.budgetContext.hasBudget()) {
      return null;
    }
    return _budgetFromUserBudget(
      resp.budgetContext.budget,
      referenceNow: referenceNow,
    );
  }

  /// Shared conversion from proto [UserBudget] → domain [BudgetInfo].
  static BudgetInfo _budgetFromUserBudget(
    UserBudget b, {
    DateTime? referenceNow,
  }) {
    final now = referenceNow ?? DateTime.now().toUtc();
    return BudgetInfo(
      limitUsd: b.limitUsd,
      spentUsd: b.spentUsd,
      tokensUsed: b.tokensUsed.toInt(),
      period: BudgetPeriodKind.daily,
      periodEnd: b.hasPeriodEnd()
          ? _fromTimestamp(b.periodEnd)
          : now.add(const Duration(days: 1)),
    );
  }

  /// Convert proto [BudgetGrant] list → domain [GrantInfo] list.
  @Deprecated('Use grantsFromDashboard instead')
  static List<GrantInfo> grantsFromProto(GetMyUsageResponse resp) {
    return resp.activeGrants.map(_grantFromBudgetGrant).toList();
  }

  /// Convert grants from [GetDashboardDataResponse] → domain [GrantInfo] list.
  static List<GrantInfo> grantsFromDashboard(GetDashboardDataResponse resp) {
    if (!resp.hasBudgetContext()) return [];
    return resp.budgetContext.activeGrants.map(_grantFromBudgetGrant).toList();
  }

  /// Shared conversion from a single proto [BudgetGrant] → domain [GrantInfo].
  static GrantInfo _grantFromBudgetGrant(BudgetGrant g) {
    return GrantInfo(
      id: g.id,
      amountUsd: g.amountUsd,
      spentUsd: g.spentUsd,
      reason: g.reason,
      grantedBy: g.grantedBy,
      expiresAt: g.hasExpiresAt() ? _fromTimestamp(g.expiresAt) : null,
    );
  }

  /// Build [ModelBreakdown] list directly from proto [ModelUsage] data.
  ///
  /// Aggregates by model name (ignoring provider) so the same model served
  /// through different providers isn't shown as duplicate rows.
  /// Uses the server's real call counts — avoids the synthetic-span clamp.
  static List<ModelBreakdown> modelBreakdownsFromProto(
    List<ModelUsage> models,
  ) {
    // Aggregate by model name to merge entries with different providers.
    final map = <String, _ProtoAccum>{};
    for (final m in models) {
      final name = m.model.isEmpty ? 'unknown' : m.model;
      final a = map.putIfAbsent(
        name,
        () => _ProtoAccum(
          model: name,
          provider: m.provider.isEmpty ? 'team' : m.provider,
        ),
      );
      final calls = m.callCount.toInt();
      a.callCount += calls;
      a.inputTokens += m.inputTokens.toInt();
      a.outputTokens += m.outputTokens.toInt();
      a.costUsd += m.costUsd;
      a.cacheReadTokens += m.cacheReadTokens.toInt();
      a.cacheCreationTokens += m.cacheCreationTokens.toInt();
      // Weighted average for latency.
      a.latencyWeightedSum += m.avgLatencyMs * calls;
    }
    return map.values
        .map(
          (a) => ModelBreakdown(
            model: a.model,
            provider: a.provider,
            callCount: a.callCount,
            inputTokens: a.inputTokens,
            outputTokens: a.outputTokens,
            costUsd: a.costUsd,
            avgLatencyMs: a.callCount == 0
                ? 0
                : a.latencyWeightedSum / a.callCount,
            cacheReadTokens: a.cacheReadTokens,
            cacheCreationTokens: a.cacheCreationTokens,
          ),
        )
        .toList()
      ..sort((a, b) => b.costUsd.compareTo(a.costUsd));
  }

  /// Evenly spread synthetic spans across a time window.
  static DateTime _spread(DateTime start, DateTime end, int i, int total) {
    if (total <= 1) {
      return start.add(
        Duration(milliseconds: end.difference(start).inMilliseconds ~/ 2),
      );
    }
    final step = end.difference(start).inMilliseconds / total;
    return start.add(Duration(milliseconds: (step * (i + 0.5)).round()));
  }
}

/// Accumulator for aggregating proto ModelUsage by model name.
class _ProtoAccum {
  final String model;
  final String provider;
  int callCount = 0;
  int inputTokens = 0;
  int outputTokens = 0;
  double costUsd = 0;
  double latencyWeightedSum = 0;
  int cacheReadTokens = 0;
  int cacheCreationTokens = 0;
  _ProtoAccum({required this.model, required this.provider});
}
