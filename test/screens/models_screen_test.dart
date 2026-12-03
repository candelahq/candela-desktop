import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:candela_desktop/gen/candela/types/model_catalog.pb.dart';
import 'package:candela_desktop/models/candela_config.dart';
import 'package:candela_desktop/models/span_stats.dart';
import 'package:candela_desktop/providers.dart';
import 'package:candela_desktop/screens/models/models_screen.dart';
import 'package:candela_desktop/services/catalog_notifier.dart';
import 'package:candela_desktop/services/dashboard_notifier.dart';
import 'package:candela_desktop/services/telemetry_service.dart';

// ── Helpers ──────────────────────────────────────────────────────────────────

ModelBreakdown _model({
  String name = 'gpt-4',
  String provider = 'openai',
  int calls = 10,
  int input = 1000,
  int output = 500,
  double cost = 0.50,
  double avgLatency = 1200,
}) => ModelBreakdown(
  model: name,
  provider: provider,
  callCount: calls,
  inputTokens: input,
  outputTokens: output,
  costUsd: cost,
  avgLatencyMs: avgLatency,
);

void main() {
  group('Model sorting', () {
    final models = [
      _model(name: 'a', cost: 0.10, calls: 5, avgLatency: 300),
      _model(name: 'c', cost: 0.50, calls: 20, avgLatency: 100),
      _model(name: 'b', cost: 0.30, calls: 10, avgLatency: 200),
    ];

    test('sort by cost descending', () {
      final sorted = List<ModelBreakdown>.from(models)
        ..sort((a, b) => b.costUsd.compareTo(a.costUsd));
      expect(sorted.map((m) => m.model).toList(), ['c', 'b', 'a']);
    });

    test('sort by calls descending', () {
      final sorted = List<ModelBreakdown>.from(models)
        ..sort((a, b) => b.callCount.compareTo(a.callCount));
      expect(sorted.map((m) => m.model).toList(), ['c', 'b', 'a']);
    });

    test('sort by name ascending', () {
      final sorted = List<ModelBreakdown>.from(models)
        ..sort((a, b) => a.model.compareTo(b.model));
      expect(sorted.map((m) => m.model).toList(), ['a', 'b', 'c']);
    });

    test('sort by latency ascending', () {
      final sorted = List<ModelBreakdown>.from(models)
        ..sort((a, b) => a.avgLatencyMs.compareTo(b.avgLatencyMs));
      expect(sorted.map((m) => m.model).toList(), ['c', 'b', 'a']);
    });

    test('sort toggle reverses order', () {
      final sorted = List<ModelBreakdown>.from(models)
        ..sort((a, b) => b.costUsd.compareTo(a.costUsd));
      expect(sorted.first.model, 'c');
      sorted.sort((a, b) => a.costUsd.compareTo(b.costUsd));
      expect(sorted.first.model, 'a');
    });
  });

  group('Model efficiency metrics', () {
    test('cost per call', () {
      final m = _model(cost: 1.0, calls: 10);
      expect(m.costUsd / m.callCount, 0.1);
    });

    test('tokens per call', () {
      final m = _model(input: 500, output: 500, calls: 10);
      expect(m.totalTokens / m.callCount, 100);
    });

    test('output ratio', () {
      final m = _model(input: 700, output: 300);
      expect(m.outputTokens / m.totalTokens * 100, 30.0);
    });

    test('cost per call with zero calls', () {
      final m = _model(cost: 0.50, calls: 0);
      // Should handle gracefully — UI guards with ternary.
      expect(m.callCount, 0);
    });

    test('output ratio with zero tokens', () {
      final m = _model(input: 0, output: 0);
      expect(m.totalTokens, 0);
    });

    test('totalTokens is sum of input and output', () {
      final m = _model(input: 1234, output: 5678);
      expect(m.totalTokens, 1234 + 5678);
    });
  });

  group('Model selection', () {
    final models = [
      _model(name: 'gpt-4', provider: 'openai'),
      _model(name: 'claude-3', provider: 'anthropic'),
    ];

    test('select model by name', () {
      const selected = 'claude-3';
      final found = models.where((m) => m.model == selected).firstOrNull;
      expect(found, isNotNull);
      expect(found!.provider, 'anthropic');
    });

    test('deselect returns null', () {
      const selected = 'nonexistent';
      final found = models.where((m) => m.model == selected).firstOrNull;
      expect(found, isNull);
    });
  });

  group('Token formatting', () {
    String fmtTokens(int v) {
      if (v >= 1000000) return '${(v / 1000000).toStringAsFixed(1)}M';
      if (v >= 1000) return '${(v / 1000).toStringAsFixed(1)}k';
      return v.toString();
    }

    test('formats millions', () => expect(fmtTokens(2500000), '2.5M'));
    test('formats thousands', () => expect(fmtTokens(12500), '12.5k'));
    test('formats small values', () => expect(fmtTokens(42), '42'));
    test('formats exactly 1k', () => expect(fmtTokens(1000), '1.0k'));
    test('formats exactly 1M', () => expect(fmtTokens(1000000), '1.0M'));
  });

  group('Cost bar calculation', () {
    test('bar percentage scales to max cost', () {
      final models = [
        _model(name: 'a', cost: 0.10),
        _model(name: 'b', cost: 0.50),
        _model(name: 'c', cost: 0.25),
      ];
      final maxCost = models
          .map((m) => m.costUsd)
          .reduce((a, b) => a > b ? a : b);
      expect(maxCost, 0.50);
      expect(models[0].costUsd / maxCost, 0.2);
      expect(models[1].costUsd / maxCost, 1.0);
      expect(models[2].costUsd / maxCost, 0.5);
    });

    test('bar percentage is 0 when maxCost is 0', () {
      const maxCost = 0.0;
      final barPct = maxCost > 0 ? (0.5 / maxCost) : 0.0;
      expect(barPct, 0.0);
    });
  });

  group('ModelsScreen Usage tab widget', () {
    testWidgets(
      'renders team models from dashboardProvider with catalog pricing and delegates range switches',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final rangeSwitches = <TokenTimeRange>[];
        final dashboardState = DashboardState(
          range: TokenTimeRange.d7,
          result: TelemetryResult(
            summary: const UsageSummary(
              totalCalls: 12,
              totalInputTokens: 2000,
              totalOutputTokens: 1000,
              totalCostUsd: 0.42,
              avgLatencyMs: 320,
              costOverTime: [],
              tokensOverTime: [],
              callsOverTime: [],
            ),
            models: [
              _model(
                name: 'claude-sonnet-4',
                provider: 'anthropic',
                calls: 12,
                cost: 0.42,
              ),
            ],
            spans: const [],
            isTeamMode: true,
          ),
        );
        final catalogState = CatalogState(
          models: [
            ModelCatalogEntry(
              modelId: 'claude-sonnet-4',
              provider: 'anthropic',
              displayName: 'Claude Sonnet 4',
              enabled: true,
              inputPerMillion: 3.0,
              outputPerMillion: 15.0,
            ),
          ],
          source: 'server',
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              configProvider.overrideWithValue(
                const AsyncValue.data(
                  CandelaConfig(
                    path: '/tmp/test',
                    mode: CandelaMode.team,
                    remote: 'https://candela.example.com',
                  ),
                ),
              ),
              dashboardProvider.overrideWith(
                () => _FakeDashboardNotifier(dashboardState, rangeSwitches.add),
              ),
              catalogProvider.overrideWith(
                () => _FakeCatalogNotifier(catalogState),
              ),
            ],
            child: const MaterialApp(home: ModelsScreen()),
          ),
        );
        await tester.pump();

        // Switch from Catalog tab to Usage tab.
        await tester.tap(find.text('Usage'));
        await tester.pumpAndSettle();

        expect(find.text('claude-sonnet-4'), findsOneWidget);
        // Enriched catalog pricing ($3.00 / $15.00).
        expect(find.text('\$3.00'), findsOneWidget);
        expect(find.text('\$15.00'), findsOneWidget);

        // Tapping a time range chip delegates to DashboardNotifier.setRange.
        await tester.tap(find.text('30d'));
        await tester.pump();
        expect(rangeSwitches, [TokenTimeRange.d30]);
      },
    );

    testWidgets(
      'solo /v1/models preserves inventory on 503 failure and clears on empty 200',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        var requestCount = 0;
        final mockClient = MockClient((request) async {
          expect(request.url.toString(), 'http://localhost:8181/v1/models');
          requestCount++;
          if (requestCount == 1) {
            return http.Response(
              jsonEncode({
                'data': [
                  {'id': 'gpt-4o-mini'},
                ],
              }),
              200,
            );
          }
          if (requestCount == 2) {
            return http.Response('unavailable', 503);
          }
          return http.Response(jsonEncode({'data': <Object>[]}), 200);
        });

        final dashboardState = DashboardState(
          range: TokenTimeRange.d7,
          result: TelemetryResult(
            summary: const UsageSummary(
              totalCalls: 1,
              totalInputTokens: 100,
              totalOutputTokens: 50,
              totalCostUsd: 0.01,
              avgLatencyMs: 120,
              costOverTime: [],
              tokensOverTime: [],
              callsOverTime: [],
            ),
            models: [_model(name: 'claude-sonnet-4', calls: 1, cost: 0.01)],
            spans: const [],
            isTeamMode: false,
          ),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              configProvider.overrideWithValue(
                const AsyncValue.data(
                  CandelaConfig(
                    path: '/tmp/test',
                    mode: CandelaMode.solo,
                    port: 8181,
                  ),
                ),
              ),
              dashboardProvider.overrideWith(
                () => _FakeDashboardNotifier(dashboardState),
              ),
              catalogProvider.overrideWith(
                () => _FakeCatalogNotifier(const CatalogState()),
              ),
            ],
            child: MaterialApp(
              home: ModelsScreen(httpClientFactory: () => mockClient),
            ),
          ),
        );
        await tester.pump();

        await tester.tap(find.text('Usage'));
        await tester.pumpAndSettle();

        expect(requestCount, 1);
        expect(find.text('gpt-4o-mini'), findsOneWidget);

        // Transient 503 preserves previously fetched inventory.
        await tester.tap(find.byIcon(Icons.refresh).last);
        await tester.pumpAndSettle();
        expect(requestCount, 2);
        expect(find.text('gpt-4o-mini'), findsOneWidget);

        // Valid empty 200 clears the removed unused model.
        await tester.tap(find.byIcon(Icons.refresh).last);
        await tester.pumpAndSettle();
        expect(requestCount, 3);
        expect(find.text('gpt-4o-mini'), findsNothing);
      },
    );

    testWidgets(
      'solo /v1/models retries boundedly when initial cold-start request fails',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        var requestCount = 0;
        final mockClient = MockClient((_) async {
          requestCount++;
          if (requestCount == 1) {
            return http.Response('starting', 503);
          }
          return http.Response(
            jsonEncode({
              'data': [
                {'id': 'gemini-2.5-pro'},
              ],
            }),
            200,
          );
        });

        const dashboardState = DashboardState(
          range: TokenTimeRange.d7,
          result: TelemetryResult(
            summary: UsageSummary(
              totalCalls: 0,
              totalInputTokens: 0,
              totalOutputTokens: 0,
              totalCostUsd: 0,
              avgLatencyMs: 0,
              costOverTime: [],
              tokensOverTime: [],
              callsOverTime: [],
            ),
            models: [],
            spans: [],
            isTeamMode: false,
          ),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              configProvider.overrideWithValue(
                const AsyncValue.data(
                  CandelaConfig(
                    path: '/tmp/test',
                    mode: CandelaMode.solo,
                    port: 8181,
                  ),
                ),
              ),
              dashboardProvider.overrideWith(
                () => _FakeDashboardNotifier(dashboardState),
              ),
              catalogProvider.overrideWith(
                () => _FakeCatalogNotifier(const CatalogState()),
              ),
            ],
            child: MaterialApp(
              home: ModelsScreen(
                httpClientFactory: () => mockClient,
                inventoryRetryDelay: const Duration(milliseconds: 250),
              ),
            ),
          ),
        );
        await tester.pump();

        await tester.tap(find.text('Usage'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(requestCount, 1);
        expect(find.text('gemini-2.5-pro'), findsNothing);

        await tester.pump(const Duration(milliseconds: 300));
        await tester.pumpAndSettle();
        expect(requestCount, 2);
        expect(find.text('gemini-2.5-pro'), findsOneWidget);
      },
    );

    testWidgets('hides stale previous-range rows while loading a new range', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final initial = DashboardState(
        range: TokenTimeRange.d7,
        result: TelemetryResult(
          summary: const UsageSummary(
            totalCalls: 5,
            totalInputTokens: 500,
            totalOutputTokens: 250,
            totalCostUsd: 0.15,
            avgLatencyMs: 210,
            costOverTime: [],
            tokensOverTime: [],
            callsOverTime: [],
          ),
          models: [_model(name: 'claude-sonnet-4', calls: 5, cost: 0.15)],
          spans: const [],
          isTeamMode: true,
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            configProvider.overrideWithValue(
              const AsyncValue.data(
                CandelaConfig(
                  path: '/tmp/test',
                  mode: CandelaMode.team,
                  remote: 'https://candela.example.com',
                ),
              ),
            ),
            dashboardProvider.overrideWith(
              () => _FakeDashboardNotifier(initial, null, true),
            ),
            catalogProvider.overrideWith(
              () => _FakeCatalogNotifier(const CatalogState()),
            ),
          ],
          child: const MaterialApp(home: ModelsScreen()),
        ),
      );
      await tester.pump();

      await tester.tap(find.text('Usage'));
      await tester.pumpAndSettle();
      expect(find.text('claude-sonnet-4'), findsOneWidget);

      await tester.tap(find.text('30d'));
      await tester.pump();
      expect(find.text('claude-sonnet-4'), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsWidgets);
    });

    testWidgets('surfaces state.errorMessage before missing-result fallback', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            configProvider.overrideWithValue(
              const AsyncValue.data(
                CandelaConfig(
                  path: '/tmp/test',
                  mode: CandelaMode.team,
                  remote: 'https://candela.example.com',
                ),
              ),
            ),
            dashboardProvider.overrideWith(
              () => _FakeDashboardNotifier(
                const DashboardState(
                  result: null,
                  loading: false,
                  errorMessage: 'boom',
                ),
              ),
            ),
            catalogProvider.overrideWith(
              () => _FakeCatalogNotifier(const CatalogState()),
            ),
          ],
          child: const MaterialApp(home: ModelsScreen()),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Usage'));
      await tester.pumpAndSettle();
      expect(find.text('Failed to load models: boom'), findsOneWidget);
    });

    testWidgets(
      '_UsageDetail renders input-only pricing without crashing when output price is null',
      (tester) async {
        tester.view.physicalSize = const Size(2200, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final partialPricingState = DashboardState(
          range: TokenTimeRange.d7,
          result: TelemetryResult(
            summary: const UsageSummary(
              totalCalls: 2,
              totalInputTokens: 400,
              totalOutputTokens: 0,
              totalCostUsd: 0.02,
              avgLatencyMs: 100,
              costOverTime: [],
              tokensOverTime: [],
              callsOverTime: [],
            ),
            models: [_model(name: 'custom-embed', calls: 2, cost: 0.02)],
            spans: const [],
            isTeamMode: true,
          ),
        );
        final partialCatalog = CatalogState(
          models: [
            ModelCatalogEntry(
              modelId: 'custom-embed',
              provider: 'openai',
              displayName: 'Custom Embed',
              enabled: true,
              inputPerMillion: 2.5,
              outputPerMillion: 0.0,
            ),
          ],
          source: 'server',
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              configProvider.overrideWithValue(
                const AsyncValue.data(
                  CandelaConfig(
                    path: '/tmp/test',
                    mode: CandelaMode.team,
                    remote: 'https://candela.example.com',
                  ),
                ),
              ),
              dashboardProvider.overrideWith(
                () => _FakeDashboardNotifier(partialPricingState),
              ),
              catalogProvider.overrideWith(
                () => _FakeCatalogNotifier(partialCatalog),
              ),
            ],
            child: const MaterialApp(home: ModelsScreen()),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Usage'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('custom-embed'));
        await tester.pumpAndSettle();

        expect(find.text('List Pricing'), findsOneWidget);
        expect(find.text('Input / 1M tokens'), findsOneWidget);
        expect(find.text('\$2.50'), findsWidgets);
        expect(find.text('Output / 1M tokens'), findsNothing);
      },
    );
  });
}

class _FakeDashboardNotifier extends DashboardNotifier {
  final DashboardState _initial;
  final void Function(TokenTimeRange)? _onSetRange;
  final bool _keepLoadingOnRangeSwitch;

  _FakeDashboardNotifier(
    this._initial, [
    this._onSetRange,
    this._keepLoadingOnRangeSwitch = false,
  ]);

  @override
  DashboardState build() => _initial;

  @override
  Future<void> fetch() async {}

  @override
  Future<void> setRange(TokenTimeRange range) async {
    _onSetRange?.call(range);
    state = state.copyWith(range: range, loading: _keepLoadingOnRangeSwitch);
  }
}

class _FakeCatalogNotifier extends CatalogNotifier {
  final CatalogState _initial;

  _FakeCatalogNotifier(this._initial);

  @override
  CatalogState build() => _initial;
}
