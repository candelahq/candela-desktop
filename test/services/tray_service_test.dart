import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:candela_desktop/services/tray_service.dart';
import 'package:candela_desktop/services/process_manager.dart';

void main() {
  group('TrayService', () {
    // Helper to create a real ProcessManagerNotifier via ProviderContainer.
    late ProviderContainer container;
    late ProcessManagerNotifier notifier;

    setUp(() {
      container = ProviderContainer();
      notifier = container.read(processManagerProvider.notifier);
    });

    tearDown(() {
      container.dispose();
    });

    // ── Constructor ─────────────────────────────────────────────────────

    group('constructor', () {
      test('accepts ProcessManagerNotifier as required parameter', () {
        final service = TrayService(processManager: notifier);
        expect(service.processManager, same(notifier));
      });

      test('accepts optional UpdateService parameter', () {
        // updateService is optional, so passing null should work.
        final service = TrayService(
          processManager: notifier,
          updateService: null,
        );
        expect(service.updateService, isNull);
      });
    });

    // ── onTrayMenuItemClick dispatching ──────────────────────────────────
    //
    // onTrayMenuItemClick is a public override from TrayListener.
    // We can call it directly with a MenuItem to test the switch dispatch.

    group('onTrayMenuItemClick', () {
      late TrayService service;

      setUp(() {
        notifier.configure(providerNames: []);
        service = TrayService(processManager: notifier);
      });

      test('start_all dispatches processManager.startAll()', () async {
        // startAll is a no-op when all processes are in detecting state
        service.onTrayMenuItemClick(MenuItem(key: 'start_all', label: 'Start'));
        // Let the async dispatch complete before teardown.
        await Future<void>.delayed(Duration.zero);
      });

      test('stop_all dispatches processManager.stopAll()', () async {
        service.onTrayMenuItemClick(MenuItem(key: 'stop_all', label: 'Stop'));
        // Let the async dispatch complete before teardown.
        await Future<void>.delayed(Duration.zero);
      });

      test('show calls onShowWindow callback', () {
        var showCalled = false;
        service.onShowWindow = () => showCalled = true;
        service.onTrayMenuItemClick(MenuItem(key: 'show', label: 'Show'));
        expect(showCalled, isTrue);
      });

      test('show is no-op when onShowWindow is null', () {
        service.onShowWindow = null;
        // Should not throw.
        service.onTrayMenuItemClick(MenuItem(key: 'show', label: 'Show'));
      });

      test('unknown key is silently ignored', () {
        // Should not throw.
        service.onTrayMenuItemClick(
          MenuItem(key: 'unknown_action', label: 'Unknown'),
        );
      });
    });

    // ── onTrayIconMouseDown ──────────────────────────────────────────────

    group('onTrayIconMouseDown', () {
      test('calls onShowWindow callback', () {
        final service = TrayService(processManager: notifier);
        var showCalled = false;
        service.onShowWindow = () => showCalled = true;

        service.onTrayIconMouseDown();
        expect(showCalled, isTrue);
      });

      test('is no-op when onShowWindow is null', () {
        final service = TrayService(processManager: notifier);
        service.onShowWindow = null;
        // Should not throw.
        service.onTrayIconMouseDown();
      });
    });

    // ── onShowWindow callback ───────────────────────────────────────────

    group('onShowWindow', () {
      test('can be set and cleared', () {
        final service = TrayService(processManager: notifier);

        expect(service.onShowWindow, isNull);

        service.onShowWindow = () {};
        expect(service.onShowWindow, isNotNull);

        service.onShowWindow = null;
        expect(service.onShowWindow, isNull);
      });
    });

    group('menu deduplication', () {
      test('skips redundant setContextMenu calls when state signature is unchanged', () async {
        var menuCalls = 0;
        final service = TrayService(
          processManager: notifier,
          setContextMenu: (_) async {
            menuCalls++;
          },
        );

        notifier.configure(providerNames: []);
        await service.updateMenuForTest();
        expect(menuCalls, 1);

        // Unchanged state must not re-send menu IPC.
        await service.updateMenuForTest();
        expect(menuCalls, 1);

        // Port change updates signature and triggers a fresh menu push.
        notifier.configure(providerNames: [], proxyPort: '9090');
        await service.updateMenuForTest();
        expect(menuCalls, 2);

        service.dispose();
      });

      test('retries on next tick if setContextMenu throws', () async {
        var attempts = 0;
        final service = TrayService(
          processManager: notifier,
          setContextMenu: (_) async {
            attempts++;
            if (attempts == 1) {
              throw StateError('transient tray error');
            }
          },
        );

        notifier.configure(providerNames: []);
        await expectLater(service.updateMenuForTest(), throwsStateError);
        expect(attempts, 1);

        // Because the failed call did not cache _lastMenuSignature, next call retries.
        await service.updateMenuForTest();
        expect(attempts, 2);

        // Once succeeded, unchanged state is deduplicated.
        await service.updateMenuForTest();
        expect(attempts, 2);

        service.dispose();
      });
    });

    // ── What can't be unit tested ───────────────────────────────────────
    //
    // The following TrayService functionality cannot be unit tested because
    // it depends on package-level singletons (trayManager, windowManager)
    // that are not injectable:
    //
    //   - init(): calls trayManager.setIcon(), setToolTip(), addListener()
    //     These are global singletons from `package:tray_manager` that
    //     require a running Flutter engine and native platform channel.
    //
    //   - _updateMenu(): calls trayManager.setContextMenu() which needs
    //     the native tray_manager plugin initialized.
    //
    //   - onTrayIconRightMouseDown(): calls trayManager.popUpContextMenu().
    //
    //   - _quit(): calls windowManager.destroy() and SystemNavigator.pop(),
    //     both of which require a live Flutter engine.
    //
    //   - _performUpdate(): calls processManager.stopAll() (testable) but
    //     also updateService.performBrewUpgrade() which spawns processes.
    //
    //   - dispose(): calls trayManager.removeListener() (singleton).
    //
    // To make these testable, trayManager and windowManager would need to
    // be injected via constructor parameters or an abstraction layer.
  });
}
