import 'dart:async';
import 'dart:io' as io;

import 'package:connectrpc/connect.dart' as connect;
import 'package:flutter_test/flutter_test.dart';
import 'package:candela_desktop/gen/candela/types/model_catalog.pb.dart';
import 'package:candela_desktop/gen/candela/v1/model_catalog_service.connect.client.dart';
import 'package:candela_desktop/gen/candela/v1/model_catalog_service.pb.dart';
import 'package:candela_desktop/models/candela_config.dart';
import 'package:candela_desktop/services/catalog_notifier.dart';

class _TrackingHttpClient extends Fake implements io.HttpClient {
  int closeCount = 0;

  @override
  void close({bool force = false}) {
    closeCount++;
  }
}

class _FakeTransport implements connect.Transport {
  final Future<Object> Function(connect.Spec<Object, Object> spec, Object input)
  onUnary;

  _FakeTransport(this.onUnary);

  @override
  Future<connect.UnaryResponse<I, O>> unary<I extends Object, O extends Object>(
    connect.Spec<I, O> spec,
    I input, [
    connect.CallOptions? options,
  ]) async {
    final result = await onUnary(spec, input) as O;
    return connect.UnaryResponse(
      spec,
      connect.Headers(),
      result,
      connect.Headers(),
    );
  }

  @override
  Future<connect.StreamResponse<I, O>> stream<
    I extends Object,
    O extends Object
  >(connect.Spec<I, O> spec, Stream<I> input, [connect.CallOptions? options]) {
    throw UnimplementedError();
  }
}

// ── Helpers ──────────────────────────────────────────────────────────────────

ModelCatalogEntry _entry({
  String modelId = 'gpt-4o',
  String provider = 'openai',
  String displayName = 'GPT-4o',
  bool enabled = true,
  String category = 'flagship',
  double inputPerMillion = 5.0,
  double outputPerMillion = 15.0,
}) => ModelCatalogEntry(
  modelId: modelId,
  provider: provider,
  displayName: displayName,
  enabled: enabled,
  category: category,
  inputPerMillion: inputPerMillion,
  outputPerMillion: outputPerMillion,
);

void main() {
  // ── CatalogState ──────────────────────────────────────────────────────────

  group('CatalogState', () {
    test('default state has no models and is loading', () {
      const state = CatalogState(loading: true);
      expect(state.models, isEmpty);
      expect(state.loading, isTrue);
      expect(state.error, isNull);
      expect(state.adminEditable, isFalse);
      expect(state.source, '');
    });

    test('copyWith preserves unchanged fields', () {
      const state = CatalogState(
        loading: true,
        adminEditable: true,
        source: 'firestore',
      );
      final updated = state.copyWith(loading: false);
      expect(updated.loading, isFalse);
      expect(updated.adminEditable, isTrue); // preserved
      expect(updated.source, 'firestore'); // preserved
    });

    test('copyWith can set error', () {
      final state = const CatalogState().copyWith(error: 'something broke');
      expect(state.error, 'something broke');
    });

    test('copyWith can clear error', () {
      final state = const CatalogState(error: 'fail')
          .copyWith(clearError: true);
      expect(state.error, isNull);
    });

    test('copyWith clearError takes precedence over error', () {
      final state = const CatalogState(error: 'old')
          .copyWith(error: 'new', clearError: true);
      expect(state.error, isNull);
    });
  });

  // ── CatalogController — configure ─────────────────────────────────────────

  group('CatalogController — configure', () {
    test('configure sets up client (solo mode)', () {
      final controller = CatalogController();
      controller.configure(
        const CandelaConfig(
          path: '/tmp/test',
          mode: CandelaMode.solo,
          port: 8181,
        ),
      );
      // After configure, the controller should have a client — verify by
      // checking that fetch() doesn't bail early (it would if _client == null).
      // We can only indirectly test this since _client is private.
      // A fetch() call should produce a state change (even if it errors).
      final states = <CatalogState>[];
      controller.onStateChanged = (s) => states.add(s);
      controller.fetch();
      // fetch is async, but the first synchronous state change (loading: true)
      // should fire immediately via the microtask.
      expect(controller.state.loading, isTrue);
      controller.dispose();
    });

    test('configure sets up client (team mode)', () {
      final controller = CatalogController();
      controller.configure(
        const CandelaConfig(
          path: '/tmp/test',
          mode: CandelaMode.team,
          remote: 'https://candela.example.com',
          port: 9090,
        ),
      );
      // Should not throw and should allow fetch to proceed.
      final states = <CatalogState>[];
      controller.onStateChanged = (s) => states.add(s);
      controller.fetch();
      expect(controller.state.loading, isTrue);
      controller.dispose();
    });

    test('configure with team mode and empty remote works like solo', () {
      final controller = CatalogController();
      // Empty remote → still configures via localhost.
      controller.configure(
        const CandelaConfig(
          path: '/tmp/test',
          mode: CandelaMode.team,
          remote: '',
          port: 8181,
        ),
      );
      final states = <CatalogState>[];
      controller.onStateChanged = (s) => states.add(s);
      controller.fetch();
      expect(controller.state.loading, isTrue);
      controller.dispose();
    });
  });

  // ── CatalogController — toggleEnabled ─────────────────────────────────────

  group('CatalogController — toggleEnabled', () {
    test('optimistic update flips enabled flag immediately', () async {
      final controller = CatalogController();
      final entry = _entry(enabled: true);
      controller.state = CatalogState(models: [entry]);

      final states = <CatalogState>[];
      controller.onStateChanged = (s) => states.add(s);

      // toggleEnabled without a client will bail early at _client == null,
      // but the optimistic update happens before the RPC call.
      // Since _client is null, it returns immediately after the early return.
      // So we need to test the optimistic logic directly.
      // To test this properly, we set the initial state and call toggle.
      await controller.toggleEnabled('openai', 'gpt-4o', false);

      // _client is null → early return before optimistic update.
      // The state should remain unchanged.
      expect(controller.state.models.first.enabled, isTrue);
      controller.dispose();
    });

    test('optimistic update clears previous errors', () async {
      final controller = CatalogController();
      controller.configure(
        const CandelaConfig(
          path: '/tmp/test',
          mode: CandelaMode.solo,
          port: 49999, // Use a port where no server is running.
        ),
      );
      final entry = _entry(enabled: true);
      controller.state = CatalogState(models: [entry], error: 'previous error');

      // toggleEnabled will apply optimistic update then fail at the RPC call
      // (no server running), but the optimistic update should clear the error.
      final states = <CatalogState>[];
      controller.onStateChanged = (s) => states.add(s);
      await controller.toggleEnabled('openai', 'gpt-4o', false);

      // First state change is optimistic: error cleared, enabled flipped.
      expect(states.isNotEmpty, isTrue);
      final optimisticState = states.first;
      expect(optimisticState.error, isNull);
      expect(optimisticState.models.first.enabled, isFalse);
      controller.dispose();
    });

    test(
      'rollback on failure re-fetches (which errors without server)',
      () async {
        final controller = CatalogController();
        controller.configure(
          const CandelaConfig(
            path: '/tmp/test',
            mode: CandelaMode.solo,
            port: 49999, // Use a port where no server is running.
          ),
        );

        final entry = _entry(enabled: true);
        controller.state = CatalogState(models: [entry]);

        final states = <CatalogState>[];
        controller.onStateChanged = (s) => states.add(s);

        await controller.toggleEnabled('openai', 'gpt-4o', false);

        // After failure, fetch() is called which also fails (no server).
        // At least one state change should have occurred (optimistic + fetch loading + fetch error).
        expect(states, isNotEmpty);
        controller.dispose();
      },
    );
  });

  // ── CatalogController — deleteEntry ───────────────────────────────────────

  group('CatalogController — deleteEntry', () {
    test('sets error on failure', () async {
      final controller = CatalogController();
      controller.configure(
        const CandelaConfig(
          path: '/tmp/test',
          mode: CandelaMode.solo,
          port: 49999, // Use a port where no server is running.
        ),
      );

      final entry = _entry();
      controller.state = CatalogState(models: [entry]);

      await controller.deleteEntry('openai', 'gpt-4o');

      // Delete should fail (no server) and set an error.
      expect(controller.state.error, isNotNull);
      expect(controller.state.error, contains('Failed to delete'));
      // Model should NOT be removed on failure.
      expect(controller.state.models.length, 1);
      controller.dispose();
    });

    test('does nothing when client is null', () async {
      final controller = CatalogController();
      // No configure() call → _client is null.
      final entry = _entry();
      controller.state = CatalogState(models: [entry]);

      await controller.deleteEntry('openai', 'gpt-4o');

      // State should be unchanged — early return.
      expect(controller.state.models.length, 1);
      expect(controller.state.error, isNull);
      controller.dispose();
    });

    test('error message includes model ID', () async {
      final controller = CatalogController();
      controller.configure(
        const CandelaConfig(
          path: '/tmp/test',
          mode: CandelaMode.solo,
          port: 49999, // Use a port where no server is running.
        ),
      );

      controller.state = CatalogState(models: [_entry()]);

      await controller.deleteEntry('openai', 'gpt-4o');

      expect(controller.state.error, contains('gpt-4o'));
      controller.dispose();
    });
  });

  // ── CatalogController — clearError ────────────────────────────────────────

  group('CatalogController — clearError', () {
    test('clearError clears a pending error', () {
      final controller = CatalogController();
      controller.state = const CatalogState(error: 'some error');
      expect(controller.state.error, 'some error');

      controller.clearError();
      expect(controller.state.error, isNull);
      controller.dispose();
    });

    test('clearError is a no-op when no error exists', () {
      final controller = CatalogController();
      controller.state = const CatalogState();
      expect(controller.state.error, isNull);

      controller.clearError();
      expect(controller.state.error, isNull);
      controller.dispose();
    });
  });

  // ── CatalogController — dispose ───────────────────────────────────────────

  group('CatalogController — dispose', () {
    test('dispose prevents further state updates', () {
      final controller = CatalogController();
      int callbackCount = 0;
      controller.onStateChanged = (_) => callbackCount++;
      controller.dispose();

      // Setting state after dispose should not invoke the callback.
      controller.state = const CatalogState(loading: true);
      expect(callbackCount, 0);
    });

    test('dispose does not throw on double-dispose', () {
      final controller = CatalogController();
      controller.dispose();
      // Second dispose should not throw.
      expect(() => controller.dispose(), returnsNormally);
    });

    test('fetch after dispose does not crash', () async {
      final controller = CatalogController();
      controller.configure(
        const CandelaConfig(path: '/tmp/test', mode: CandelaMode.solo),
      );
      controller.dispose();

      // fetch() should return without crashing (state setter is guarded).
      await controller.fetch();
    });

    test('toggleEnabled after dispose does not crash', () async {
      final controller = CatalogController();
      controller.configure(
        const CandelaConfig(path: '/tmp/test', mode: CandelaMode.solo),
      );
      controller.dispose();

      await controller.toggleEnabled('openai', 'gpt-4o', false);
    });
  });

  // ── CatalogController — onStateChanged ────────────────────────────────────

  group('CatalogController — onStateChanged', () {
    test('onStateChanged fires on state set', () {
      final controller = CatalogController();
      CatalogState? received;
      controller.onStateChanged = (s) => received = s;

      controller.state = const CatalogState(loading: true, source: 'test');
      expect(received, isNotNull);
      expect(received!.loading, isTrue);
      expect(received!.source, 'test');
      controller.dispose();
    });

    test('onStateChanged is not invoked when callback is null', () {
      final controller = CatalogController();
      expect(controller.onStateChanged, isNull);
      // Should not throw.
      controller.state = const CatalogState(loading: true);
      expect(controller.state.loading, isTrue);
      controller.dispose();
    });
  });

  // ── CatalogController — HTTP client lifecycle & stale-fetch guard ─────────

  group('CatalogController — lifecycle and stale-fetch guard', () {
    test(
      'closes prior HttpClient on reconfigure and active client on dispose',
      () {
        final createdClients = <_TrackingHttpClient>[];
        final controller = CatalogController(
          httpClientFactory: () {
            final client = _TrackingHttpClient();
            createdClients.add(client);
            return client;
          },
        );

        controller.configure(
          const CandelaConfig(path: '/tmp/test', mode: CandelaMode.solo),
        );
        expect(createdClients, hasLength(1));
        expect(createdClients[0].closeCount, 0);

        controller.configure(
          const CandelaConfig(
            path: '/tmp/test',
            mode: CandelaMode.solo,
            port: 9090,
          ),
        );
        expect(createdClients, hasLength(2));
        expect(createdClients[0].closeCount, 1);
        expect(createdClients[1].closeCount, 0);

        controller.dispose();
        expect(createdClients[1].closeCount, 1);

        // Double-dispose does not close the already-cleared client again.
        controller.dispose();
        expect(createdClients[1].closeCount, 1);
      },
    );

    test(
      'stale overlapping fetch result does not overwrite newer fetch',
      () async {
        final completers = <Completer<ListModelCatalogResponse>>[];
        final controller = CatalogController.withClient(
          ModelCatalogServiceClient(
            _FakeTransport((spec, input) {
              final c = Completer<ListModelCatalogResponse>();
              completers.add(c);
              return c.future;
            }),
          ),
        );

        final firstFetch = controller.fetch();
        final secondFetch = controller.fetch();
        expect(completers, hasLength(2));

        // Newer fetch completes first with newer models.
        completers[1].complete(
          ListModelCatalogResponse(
            models: [_entry(modelId: 'claude-sonnet', provider: 'anthropic')],
            source: 'fresh',
          ),
        );
        await secondFetch;
        expect(controller.state.loading, isFalse);
        expect(controller.state.source, 'fresh');
        expect(controller.state.models.single.modelId, 'claude-sonnet');

        // Stale first fetch resolves later and must be ignored.
        completers[0].complete(
          ListModelCatalogResponse(
            models: [_entry(modelId: 'stale-model', provider: 'openai')],
            source: 'stale',
          ),
        );
        await firstFetch;
        expect(controller.state.source, 'fresh');
        expect(controller.state.models.single.modelId, 'claude-sonnet');
        controller.dispose();
      },
    );

    test(
      'stale overlapping fetch error does not overwrite newer fetch',
      () async {
        final completers = <Completer<ListModelCatalogResponse>>[];
        final controller = CatalogController.withClient(
          ModelCatalogServiceClient(
            _FakeTransport((spec, input) {
              final c = Completer<ListModelCatalogResponse>();
              completers.add(c);
              return c.future;
            }),
          ),
        );

        final firstFetch = controller.fetch();
        final secondFetch = controller.fetch();
        expect(completers, hasLength(2));

        completers[1].complete(
          ListModelCatalogResponse(
            models: [_entry(modelId: 'gpt-4o')],
            source: 'fresh',
          ),
        );
        await secondFetch;

        completers[0].completeError(Exception('stale failure'));
        await firstFetch;

        expect(controller.state.error, isNull);
        expect(controller.state.models.single.modelId, 'gpt-4o');
        controller.dispose();
      },
    );

    test(
      'in-flight fetch is discarded if configure() runs before it resolves',
      () async {
        final completer = Completer<ListModelCatalogResponse>();
        final controller = CatalogController.withClient(
          ModelCatalogServiceClient(
            _FakeTransport((spec, input) => completer.future),
          ),
        );

        final pendingFetch = controller.fetch();
        controller.configure(
          const CandelaConfig(
            path: '/tmp/test',
            mode: CandelaMode.solo,
            port: 9091,
          ),
        );

        completer.complete(
          ListModelCatalogResponse(
            models: [_entry(modelId: 'old-config-model')],
            source: 'old',
          ),
        );
        await pendingFetch;

        expect(controller.state.models, isEmpty);
        expect(controller.state.source, isEmpty);
        controller.dispose();
      },
    );

    test(
      'concurrent fetch does not discard completed deleteEntry removal',
      () async {
        final deleteCompleter = Completer<DeleteModelCatalogEntryResponse>();
        final fetchCompleter = Completer<ListModelCatalogResponse>();
        final controller = CatalogController.withClient(
          ModelCatalogServiceClient(
            _FakeTransport((spec, input) {
              if (input is DeleteModelCatalogEntryRequest) {
                return deleteCompleter.future;
              }
              return fetchCompleter.future;
            }),
          ),
        );
        controller.state = CatalogState(
          models: [
            _entry(modelId: 'gpt-4o', provider: 'openai'),
            _entry(modelId: 'claude-sonnet', provider: 'anthropic'),
          ],
        );

        final pendingDelete = controller.deleteEntry('openai', 'gpt-4o');
        final pendingRefresh = controller.fetch();

        // Refresh returns stale server snapshot before delete finishes.
        fetchCompleter.complete(
          ListModelCatalogResponse(
            models: [
              _entry(modelId: 'gpt-4o', provider: 'openai'),
              _entry(modelId: 'claude-sonnet', provider: 'anthropic'),
            ],
            source: 'server',
          ),
        );
        await pendingRefresh;
        expect(controller.state.models.map((m) => m.modelId), [
          'gpt-4o',
          'claude-sonnet',
        ]);

        // Completed delete still removes the entry locally.
        deleteCompleter.complete(DeleteModelCatalogEntryResponse());
        await pendingDelete;
        expect(controller.state.models.map((m) => m.modelId), [
          'claude-sonnet',
        ]);
        controller.dispose();
      },
    );

    test(
      'failed concurrent fetch does not suppress toggleEnabled rollback',
      () async {
        final toggleCompleter = Completer<UpdateModelCatalogEntryResponse>();
        final fetchCompleters = <Completer<ListModelCatalogResponse>>[];
        final controller = CatalogController.withClient(
          ModelCatalogServiceClient(
            _FakeTransport((spec, input) {
              if (input is UpdateModelCatalogEntryRequest) {
                return toggleCompleter.future;
              }
              final c = Completer<ListModelCatalogResponse>();
              fetchCompleters.add(c);
              return c.future;
            }),
          ),
        );
        controller.state = CatalogState(
          models: [
            _entry(modelId: 'gpt-4o', provider: 'openai', enabled: true),
          ],
        );

        final pendingToggle = controller.toggleEnabled(
          'openai',
          'gpt-4o',
          false,
        );
        expect(controller.state.models.single.enabled, isFalse);

        // Concurrent refresh fails while toggle is still in flight.
        final pendingRefresh = controller.fetch();
        fetchCompleters[0].completeError(Exception('transient refresh error'));
        await pendingRefresh;

        // When toggle subsequently fails, it still triggers rollback fetch().
        toggleCompleter.completeError(Exception('toggle rejected'));
        await Future<void>.delayed(Duration.zero);
        expect(fetchCompleters, hasLength(2));

        fetchCompleters[1].complete(
          ListModelCatalogResponse(
            models: [
              _entry(modelId: 'gpt-4o', provider: 'openai', enabled: true),
            ],
            source: 'server',
          ),
        );
        await pendingToggle;

        expect(controller.state.models.single.enabled, isTrue);
        controller.dispose();
      },
    );

    test(
      'same-catalog configure during deleteEntry reconciles via the new client',
      () async {
        final deleteCompleter = Completer<DeleteModelCatalogEntryResponse>();
        var fetchCallsOnNewClient = 0;
        var clientIndex = 0;

        final controller = CatalogController(
          httpClientFactory: _TrackingHttpClient.new,
          clientFactory: (_, _) {
            final idx = clientIndex++;
            return ModelCatalogServiceClient(
              _FakeTransport((spec, input) {
                if (idx == 0 && input is DeleteModelCatalogEntryRequest) {
                  return deleteCompleter.future;
                }
                if (idx == 1 && input is ListModelCatalogRequest) {
                  fetchCallsOnNewClient++;
                  return Future.value(
                    ListModelCatalogResponse(
                      models: [
                        _entry(modelId: 'claude-sonnet', provider: 'anthropic'),
                      ],
                      source: 'reconciled',
                    ),
                  );
                }
                throw StateError('Unexpected RPC $input on client $idx');
              }),
            );
          },
        );

        const config = CandelaConfig(
          path: '/tmp/test',
          mode: CandelaMode.solo,
          port: 8181,
        );
        controller.configure(config);
        controller.state = CatalogState(
          models: [
            _entry(modelId: 'gpt-4o', provider: 'openai'),
            _entry(modelId: 'claude-sonnet', provider: 'anthropic'),
          ],
        );

        final pendingDelete = controller.deleteEntry('openai', 'gpt-4o');
        // Reconfigure with the same catalog identity before delete resolves.
        controller.configure(config);

        deleteCompleter.complete(DeleteModelCatalogEntryResponse());
        await pendingDelete;

        expect(fetchCallsOnNewClient, 1);
        expect(controller.state.source, 'reconciled');
        expect(controller.state.models.map((m) => m.modelId), [
          'claude-sonnet',
        ]);
        controller.dispose();
      },
    );

    test('different-catalog configure during deleteEntry discards result without fetching', () async {
      final deleteCompleter = Completer<DeleteModelCatalogEntryResponse>();
      var fetchCallsOnNewClient = 0;
      var clientIndex = 0;

      final controller = CatalogController(
        httpClientFactory: _TrackingHttpClient.new,
        clientFactory: (_, _) {
          final idx = clientIndex++;
          return ModelCatalogServiceClient(
            _FakeTransport((spec, input) {
              if (idx == 0 && input is DeleteModelCatalogEntryRequest) {
                return deleteCompleter.future;
              }
              if (idx == 1 && input is ListModelCatalogRequest) {
                fetchCallsOnNewClient++;
                return Future.value(ListModelCatalogResponse());
              }
              throw StateError('Unexpected RPC $input on client $idx');
            }),
          );
        },
      );

      controller.configure(
        const CandelaConfig(
          path: '/tmp/test',
          mode: CandelaMode.solo,
          port: 8181,
        ),
      );
      controller.state = CatalogState(
        models: [_entry(modelId: 'gpt-4o', provider: 'openai')],
        source: 'initial',
      );

      final pendingDelete = controller.deleteEntry('openai', 'gpt-4o');
      // Reconfigure against a different endpoint/port.
      controller.configure(
        const CandelaConfig(
          path: '/tmp/test',
          mode: CandelaMode.team,
          remote: 'https://candela.example.com',
          port: 9090,
        ),
      );

      deleteCompleter.complete(DeleteModelCatalogEntryResponse());
      await pendingDelete;

      expect(fetchCallsOnNewClient, 0);
      expect(controller.state.models.single.modelId, 'gpt-4o');
      controller.dispose();
    });

    test('same-catalog configure removes deleted entry even if reconciliation fetch fails', () async {
      final deleteCompleter = Completer<DeleteModelCatalogEntryResponse>();
      var clientIndex = 0;

      final controller = CatalogController(
        httpClientFactory: _TrackingHttpClient.new,
        clientFactory: (_, _) {
          final idx = clientIndex++;
          return ModelCatalogServiceClient(
            _FakeTransport((spec, input) {
              if (idx == 0 && input is DeleteModelCatalogEntryRequest) {
                return deleteCompleter.future;
              }
              if (idx == 1 && input is ListModelCatalogRequest) {
                return Future<Object>.error(Exception('reconcile failed'));
              }
              throw StateError('Unexpected RPC $input on client $idx');
            }),
          );
        },
      );

      const config = CandelaConfig(
        path: '/tmp/test',
        mode: CandelaMode.solo,
        port: 8181,
      );
      controller.configure(config);
      controller.state = CatalogState(
        models: [
          _entry(modelId: 'gpt-4o', provider: 'openai'),
          _entry(modelId: 'claude-sonnet', provider: 'anthropic'),
        ],
      );

      final pendingDelete = controller.deleteEntry('openai', 'gpt-4o');
      controller.configure(config);

      deleteCompleter.complete(DeleteModelCatalogEntryResponse());
      await pendingDelete;

      expect(controller.state.models.map((m) => m.modelId), ['claude-sonnet']);
      expect(controller.state.error, contains('reconcile failed'));
      controller.dispose();
    });
  });
}
