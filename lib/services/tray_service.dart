import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;
import 'package:flutter/services.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'process_manager.dart';
import 'update_service.dart';

/// Manages the macOS/Windows/Linux system tray icon and menu.
class TrayService with TrayListener {
  final ProcessManagerNotifier processManager;
  final UpdateService? updateService;
  final Future<void> Function(Menu menu)? _setContextMenu;
  Timer? _updateTimer;
  String? _lastMenuSignature;
  bool _listenerRegistered = false;
  VoidCallback? onShowWindow;

  TrayService({
    required this.processManager,
    this.updateService,
    @visibleForTesting this._setContextMenu,
  });

  Future<void> init() async {
    // Use a built-in icon path. For production, use a proper .png asset.
    // tray_manager requires an icon file path.
    final iconPath = _trayIconPath();
    if (iconPath != null) {
      await trayManager.setIcon(iconPath);
    }
    await trayManager.setToolTip('Candela — LLM Proxy');
    trayManager.addListener(this);
    _listenerRegistered = true;

    // Initial menu build.
    await _updateMenu();

    // Refresh menu every 10s to reflect process state.
    _updateTimer = Timer.periodic(
      const Duration(seconds: 10),
      (_) => _updateMenu(),
    );
  }

  String? _trayIconPath() {
    final devPng = File(
      '${Directory.current.path}/macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_32.png',
    );

    if (Platform.isMacOS) {
      // In production .app bundles, resolve relative to the executable.
      final exePath = Platform.resolvedExecutable;
      final bundleDir = exePath.contains('/Contents/MacOS/')
          ? exePath.substring(0, exePath.indexOf('/Contents/MacOS/'))
          : null;

      // Try bundle resources first (production).
      if (bundleDir != null) {
        final resourceIcon = File('$bundleDir/Contents/Resources/AppIcon.icns');
        if (resourceIcon.existsSync()) return resourceIcon.path;
      }

      // Fallback: dev mode.
      if (devPng.existsSync()) return devPng.path;
    } else if (Platform.isWindows) {
      // Production: CMake copies app_icon.ico next to the executable.
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      final icoFile = File(path.join(exeDir, 'app_icon.ico'));
      if (icoFile.existsSync()) return icoFile.path;

      // Fallback: dev mode — use Windows runner resources.
      final devIcon = File(
        '${Directory.current.path}/windows/runner/resources/app_icon.ico',
      );
      if (devIcon.existsSync()) return devIcon.path;
    } else if (Platform.isLinux) {
      // Production: resolve relative to the executable directory.
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      final bundledIcon = File(
        '$exeDir/data/flutter_assets/assets/app_icon.png',
      );
      if (bundledIcon.existsSync()) return bundledIcon.path;

      // Fallback: dev mode.
      if (devPng.existsSync()) return devPng.path;
    }
    return null;
  }

  /// Exposed for testing menu deduplication without platform channel calls.
  @visibleForTesting
  Future<void> updateMenuForTest() => _updateMenu();

  Future<void> _updateMenu() async {
    final processes = processManager.readState().all;
    final hasUpdate =
        updateService != null &&
        updateService!.status == UpdateStatus.available &&
        updateService!.latestVersion != null;
    final signature = [
      for (final p in processes) '${p.name}:${p.state.name}:${p.port}',
      if (hasUpdate) 'update:${updateService!.latestVersion}' else 'no-update',
    ].join('|');
    if (signature == _lastMenuSignature) return;

    final items = <MenuItem>[];

    // Process status section.
    for (final p in processes) {
      final stateStr = switch (p.state) {
        ProcessState.running => '● Running :${p.port}',
        ProcessState.starting => '◐ Starting...',
        ProcessState.stopping => '◐ Stopping...',
        ProcessState.detecting => '◐ Detecting...',
        ProcessState.error => '✖ Error',
        ProcessState.notInstalled => '○ Not installed',
        ProcessState.stopped => '○ Stopped',
      };
      items.add(
        MenuItem(
          label: '${p.icon}  ${p.displayName}   $stateStr',
          disabled: true,
        ),
      );
    }

    items.add(MenuItem.separator());

    // Controls.
    final hasRunning = processes.any((p) => p.state == ProcessState.running);
    final hasStopped = processes.any((p) => p.state == ProcessState.stopped);

    if (hasStopped) {
      items.add(MenuItem(key: 'start_all', label: '▶  Start All'));
    }
    if (hasRunning) {
      items.add(MenuItem(key: 'stop_all', label: '■  Stop All'));
    }

    items.add(MenuItem.separator());

    // Update available.
    if (hasUpdate) {
      items.add(
        MenuItem(
          key: 'update',
          label: '↑  Update Available (${updateService!.latestVersion})',
        ),
      );
    }

    items.add(MenuItem.separator());

    items.add(MenuItem(key: 'show', label: 'Show Window'));

    items.add(MenuItem.separator());

    items.add(MenuItem(key: 'quit', label: 'Quit Candela'));

    await (_setContextMenu ?? trayManager.setContextMenu)(Menu(items: items));
    _lastMenuSignature = signature;
  }

  @override
  void onTrayIconMouseDown() {
    // Left click — toggle window.
    onShowWindow?.call();
  }

  @override
  void onTrayIconRightMouseDown() {
    trayManager.popUpContextMenu();
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    switch (menuItem.key) {
      case 'show':
        onShowWindow?.call();
        break;
      case 'start_all':
        processManager.startAll();
        break;
      case 'stop_all':
        processManager.stopAll();
        break;
      case 'quit':
        _quit();
        break;
      case 'update':
        _performUpdate();
        break;
    }
  }

  Future<void> _quit() async {
    await processManager.stopAll();
    // Give processes a moment to terminate gracefully.
    await Future.delayed(const Duration(milliseconds: 500));
    await windowManager.destroy();
    // Use SystemNavigator to allow Flutter cleanup instead of hard exit.
    SystemNavigator.pop();
  }

  Future<void> _performUpdate() async {
    if (updateService?.detectChannel() == InstallChannel.homebrew) {
      await processManager.stopAll();
      await updateService!.performBrewUpgrade();
    }
  }

  void dispose() {
    _updateTimer?.cancel();
    if (_listenerRegistered) {
      trayManager.removeListener(this);
      _listenerRegistered = false;
    }
  }
}
