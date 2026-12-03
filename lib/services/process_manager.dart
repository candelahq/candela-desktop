import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../utils/platform_paths.dart' as platform_paths;
import '../utils/process_runner.dart';

part 'process_manager.g.dart';

/// State of a managed process.
enum ProcessState {
  detecting,
  stopped,
  starting,
  running,
  stopping,
  error,
  notInstalled,
}

/// An immutable snapshot of a locally managed process (Ollama, vLLM, LM Studio, Proxy).
class ManagedProcess {
  final String name;
  final String displayName;
  final String icon;
  final ProcessState state;
  final int? pid;
  final String? port;
  final DateTime? startedAt;
  final String? errorMessage;

  /// Recent log lines — stored as an immutable list snapshot.
  final List<String> recentLogs;

  static const int maxLogLines = 50;

  const ManagedProcess({
    required this.name,
    required this.displayName,
    required this.icon,
    this.state = ProcessState.detecting,
    this.pid,
    this.port,
    this.startedAt,
    this.errorMessage,
    this.recentLogs = const [],
  });

  Duration? get uptime =>
      startedAt != null ? DateTime.now().difference(startedAt!) : null;

  String get uptimeString {
    final d = uptime;
    if (d == null) return '';
    if (d.inHours > 0) return '${d.inHours}h ${d.inMinutes.remainder(60)}m';
    if (d.inMinutes > 0) return '${d.inMinutes}m';
    return '${d.inSeconds}s';
  }

  ManagedProcess copyWith({
    String? name,
    String? displayName,
    String? icon,
    ProcessState? state,
    int? Function()? pid,
    String? Function()? port,
    DateTime? Function()? startedAt,
    String? Function()? errorMessage,
    List<String>? recentLogs,
  }) {
    return ManagedProcess(
      name: name ?? this.name,
      displayName: displayName ?? this.displayName,
      icon: icon ?? this.icon,
      state: state ?? this.state,
      pid: pid != null ? pid() : this.pid,
      port: port != null ? port() : this.port,
      startedAt: startedAt != null ? startedAt() : this.startedAt,
      errorMessage: errorMessage != null ? errorMessage() : this.errorMessage,
      recentLogs: recentLogs ?? this.recentLogs,
    );
  }
}

/// Immutable state exposed by [ProcessManagerNotifier].
class ProcessManagerState {
  final List<ManagedProcess> processes;

  const ProcessManagerState({this.processes = const []});

  /// All managed processes.
  List<ManagedProcess> get all => processes;

  /// Lookup a process by name, returns null if not found.
  ManagedProcess? get(String name) {
    for (final p in processes) {
      if (p.name == name) return p;
    }
    return null;
  }

  ProcessManagerState copyWith({List<ManagedProcess>? processes}) {
    return ProcessManagerState(processes: processes ?? this.processes);
  }
}

/// Manages local processes: configured runtime backend + Candela Proxy.
///
/// Exposed state is immutable [ProcessManagerState]. OS process handles,
/// health timers, and the HTTP client are internal implementation details.
@Riverpod(keepAlive: true)
class ProcessManagerNotifier extends _$ProcessManagerNotifier {
  ProcessRunner _runner = const SystemProcessRunner();
  final Map<String, Process> _handles = {};
  final Map<String, Timer> _healthTimers = {};
  http.Client _client = http.Client();
  bool _appVisible = true;
  bool _disposed = false;
  Duration _healthPollInterval = const Duration(seconds: 10);

  /// Internal mutable ring buffers for log accumulation.
  /// Snapshot into immutable lists when emitting state.
  final Map<String, List<String>> _logBuffers = {};

  @override
  ProcessManagerState build() {
    ref.onDispose(_cleanup);
    return const ProcessManagerState();
  }

  /// Public accessor for the current state.
  /// Use this in non-widget code (e.g. TrayService) instead of the
  /// protected [state] getter.
  ProcessManagerState readState() => state;

  /// Override the process runner for testing.
  // ignore: use_setters_to_change_properties
  void setRunner(ProcessRunner runner) {
    _runner = runner;
  }

  /// Override the HTTP client used for health checks in tests.
  @visibleForTesting
  void setHttpClient(http.Client client) {
    _client.close();
    _client = client;
  }

  /// Override the health-polling interval in tests.
  @visibleForTesting
  void setHealthPollInterval(Duration interval) {
    _healthPollInterval = interval;
  }

  /// Pause periodic health probes when the app is hidden/minimized to tray,
  /// and trigger an immediate refresh when returning to the foreground.
  void setAppVisible(bool visible) {
    if (_disposed || !ref.mounted) return;
    final wasVisible = _appVisible;
    _appVisible = visible;
    if (visible && !wasVisible) {
      unawaited(refreshHealthChecks());
    }
  }

  /// Run one health-check pass for every process currently running or in error.
  Future<void> refreshHealthChecks() async {
    if (_disposed || !ref.mounted) return;
    await Future.wait([
      for (final p in state.processes)
        if (p.state == ProcessState.running || p.state == ProcessState.error)
          _checkHealthOnce(p.name),
    ]);
  }

  /// Configure which processes to manage based on the providers list.
  /// Always includes proxy. Adds any local providers found in the list.
  ///
  /// Preserves existing runtime state (pid, logs, health timers) for
  /// processes that remain configured, to avoid resetting running services.
  void configure({
    required List<String> providerNames,
    String? proxyPort,
    Map<String, String>? portOverrides,
  }) {
    // Build the set of names that should remain after reconfiguration.
    final desiredNames = {'proxy', ...providerNames};
    final existingByName = {for (final p in state.processes) p.name: p};

    // Kill handles and cancel timers for processes being removed.
    for (final name in existingByName.keys) {
      if (!desiredNames.contains(name)) {
        final h = _handles.remove(name);
        if (h != null) _killProcess(h);
        _healthTimers[name]?.cancel();
        _healthTimers.remove(name);
        _logBuffers.remove(name);
      }
    }

    final newProcesses = <ManagedProcess>[];

    // Proxy is always managed — preserve existing state if present.
    final existingProxy = existingByName['proxy'];
    if (existingProxy != null) {
      newProcesses.add(existingProxy.copyWith(port: () => proxyPort ?? '8181'));
    } else {
      newProcesses.add(
        ManagedProcess(
          name: 'proxy',
          displayName: 'Candela Proxy',
          icon: '🕯️',
          port: proxyPort ?? '8181',
        ),
      );
    }

    // Add local providers — preserve existing state when available.
    for (final name in providerNames) {
      final existing = existingByName[name];
      if (existing != null) {
        // Apply port override if changed.
        if (portOverrides != null && portOverrides.containsKey(name)) {
          newProcesses.add(existing.copyWith(port: () => portOverrides[name]));
        } else {
          newProcesses.add(existing);
        }
      } else {
        var info = _runtimeInfo(name);
        if (info != null) {
          if (portOverrides != null && portOverrides.containsKey(name)) {
            info = info.copyWith(port: () => portOverrides[name]);
          }
          newProcesses.add(info);
        }
      }
    }

    state = ProcessManagerState(processes: newProcesses);
  }

  static ManagedProcess? _runtimeInfo(String name) => switch (name) {
    'ollama' => const ManagedProcess(
      name: 'ollama',
      displayName: 'Ollama',
      icon: '🦙',
      port: '11434',
    ),
    'vllm' => const ManagedProcess(
      name: 'vllm',
      displayName: 'vLLM',
      icon: 'V',
      port: '8000',
    ),
    'lmstudio' => const ManagedProcess(
      name: 'lmstudio',
      displayName: 'LM Studio',
      icon: 'L',
      port: '1234',
    ),
    _ => null,
  };

  /// Check if a binary is installed.
  Future<bool> isInstalled(String name) async {
    final binary = _binaryName(name);
    if (binary == null) return false;
    try {
      final cmd = Platform.isWindows ? 'where.exe' : 'which';
      final result = await _runner.run(cmd, [binary]);
      return result.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  /// Detect already-running processes on startup.
  /// Checks all processes in parallel to avoid sequential 2s timeouts.
  Future<void> detectRunning() async {
    if (_disposed || !ref.mounted) return;
    final processes = state.processes;
    final results = await Future.wait(
      processes.map((p) async {
        final healthy = await _isHealthy(p.name);
        final installed = healthy || await isInstalled(p.name);
        int? pid;
        if (healthy && p.port != null) {
          final portNum = int.tryParse(p.port!);
          if (portNum != null) pid = await _findPidForPort(portNum);
        }
        return (healthy: healthy, installed: installed, pid: pid);
      }),
    );
    if (_disposed || !ref.mounted) return;

    final updated = <ManagedProcess>[];
    for (var i = 0; i < processes.length; i++) {
      final p = processes[i];
      if (results[i].healthy) {
        updated.add(
          p.copyWith(state: ProcessState.running, pid: () => results[i].pid),
        );
        _startHealthPolling(p.name);
      } else if (!results[i].installed) {
        updated.add(p.copyWith(state: ProcessState.notInstalled));
      } else {
        // Installed but not running — transition from detecting to stopped.
        updated.add(p.copyWith(state: ProcessState.stopped));
      }
    }
    state = state.copyWith(processes: updated);
  }

  /// Start a process.
  Future<void> start(String name) async {
    if (_disposed || !ref.mounted) return;
    if (state.get(name) == null) return;

    final binary = _binaryName(name);
    final args = _binaryArgs(name);
    if (binary == null) return;

    if (!await isInstalled(name)) {
      _updateProcess(
        name,
        (p) => p.copyWith(
          state: ProcessState.notInstalled,
          errorMessage: () => '$binary not found in PATH',
        ),
      );
      return;
    }
    if (_disposed || !ref.mounted) return;

    _updateProcess(
      name,
      (p) => p.copyWith(state: ProcessState.starting, errorMessage: () => null),
    );
    _logBuffers[name] = [];

    try {
      final process = await _runner.start(
        binary,
        args,
        environment: _env(name),
      );
      if (_disposed || !ref.mounted) {
        _killProcess(process, force: true);
        return;
      }
      // Guard: if configure() ran while we were starting, the process
      // is no longer in our managed set — kill it to prevent orphans.
      if (state.get(name) == null) {
        _killProcess(process, force: true);
        return;
      }
      _handles[name] = process;
      _updateProcess(name, (p) => p.copyWith(pid: () => process.pid));

      // Capture stdout/stderr with error handlers — prevents unhandled
      // stream errors from invalid UTF-8 (GPU drivers, crash dumps, vLLM).
      process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(
            (line) => _addLog(name, line),
            onError: (Object e) => _addLog(name, '[stdout-err] $e'),
          );
      process.stderr
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(
            (line) => _addLog(name, '[err] $line'),
            onError: (Object e) => _addLog(name, '[stderr-err] $e'),
          );

      // Wait for health check (poll up to 15 seconds).
      // Check state each iteration for early exit if stop() was called.
      var healthy = false;
      for (var i = 0; i < 30; i++) {
        await Future.delayed(const Duration(milliseconds: 500));
        if (_disposed || !ref.mounted) return;
        // Bail if stop() was called during startup.
        if (state.get(name)?.state != ProcessState.starting) break;
        if (await _isHealthy(name)) {
          healthy = true;
          break;
        }
        if (_disposed || !ref.mounted) return;
      }

      // Re-check: process may have been removed or stopped during the loop.
      final postLoopState = state.get(name);
      if (postLoopState == null) return;
      if (postLoopState.state != ProcessState.starting) return;

      if (healthy) {
        _updateProcess(
          name,
          (p) => p.copyWith(
            state: ProcessState.running,
            startedAt: () => DateTime.now(),
          ),
        );
        _startHealthPolling(name);
      } else {
        _updateProcess(
          name,
          (p) => p.copyWith(
            state: ProcessState.error,
            errorMessage: () => 'Started but health check failed after 15s',
          ),
        );
      }

      // Handle unexpected exit.
      process.exitCode.then((code) {
        if (_disposed || !ref.mounted) return;
        final currentState = state.get(name)?.state;
        if (currentState == ProcessState.running ||
            currentState == ProcessState.starting) {
          _updateProcess(
            name,
            (p) => p.copyWith(
              state: ProcessState.error,
              errorMessage: () => 'Process exited with code $code',
            ),
          );
          _handles.remove(name);
          _healthTimers[name]?.cancel();
        }
      });
    } catch (e) {
      _updateProcess(
        name,
        (p) => p.copyWith(
          state: ProcessState.error,
          errorMessage: () => e.toString(),
        ),
      );
    }
  }

  /// Stop a process using two-phase graceful shutdown.
  ///
  /// Phase 1: Ask nicely — HTTP shutdown for proxy, SIGTERM for others (Unix).
  ///          On Windows, only the proxy has a graceful path (HTTP); other
  ///          processes are force-killed immediately since TerminateProcess
  ///          is the only option and there's nothing to wait for.
  /// Phase 2: If still alive after 5s, force kill the entire process tree.
  Future<void> stop(String name) async {
    if (_disposed || !ref.mounted) return;
    if (state.get(name) == null) return;

    _updateProcess(name, (p) => p.copyWith(state: ProcessState.stopping));

    _healthTimers[name]?.cancel();

    final handle = _handles[name];
    if (handle != null) {
      // Phase 1: graceful — try HTTP shutdown for processes that support it.
      await _requestGracefulShutdown(name);
      // On Unix, SIGTERM is the graceful signal for all processes.
      // On Windows, only the proxy has a graceful path (HTTP shutdown).
      // Other processes have no signal mechanism — force-kill immediately
      // instead of stalling 5s for a timeout that will always fire.
      final attemptedGraceful = !Platform.isWindows || name == 'proxy';
      if (!Platform.isWindows) {
        _killProcess(handle);
      }

      if (attemptedGraceful) {
        // Wait up to 5s for graceful exit.
        try {
          await handle.exitCode.timeout(const Duration(seconds: 5));
        } catch (_) {
          // Phase 2: force kill entire process tree.
          await _forceKillTree(handle.pid);
        }
      } else {
        // No graceful path available — force kill immediately.
        await _forceKillTree(handle.pid);
      }
      _handles.remove(name);
    } else {
      if (_disposed || !ref.mounted) return;
      final currentPid = state.get(name)?.pid;
      if (currentPid != null) {
        // Process we detected but didn't start — kill by PID tree.
        await _forceKillTree(currentPid);
      }
    }

    _updateProcess(
      name,
      (p) => p.copyWith(
        state: ProcessState.stopped,
        pid: () => null,
        startedAt: () => null,
      ),
    );
  }

  /// Restart a process.
  Future<void> restart(String name) async {
    if (_disposed || !ref.mounted) return;
    await stop(name);
    await Future.delayed(const Duration(milliseconds: 500));
    if (_disposed || !ref.mounted) return;
    await start(name);
  }

  /// Stop all managed processes (including detected ones without handles).
  /// Also stops error-state processes that may still have live OS handles/PIDs.
  Future<void> stopAll() async {
    if (_disposed || !ref.mounted) return;
    for (final p in state.processes.toList()) {
      if (_disposed || !ref.mounted) return;
      if (p.state == ProcessState.running ||
          p.state == ProcessState.starting ||
          p.state == ProcessState.error) {
        await stop(p.name);
      }
    }
  }

  /// Start all configured processes.
  Future<void> startAll() async {
    if (_disposed || !ref.mounted) return;
    for (final p in state.processes) {
      if (_disposed || !ref.mounted) return;
      if (p.state == ProcessState.stopped && await isInstalled(p.name)) {
        if (_disposed || !ref.mounted) return;
        await start(p.name);
      }
    }
  }

  // --- Private helpers ---

  /// Update a single process in state by name.
  void _updateProcess(
    String name,
    ManagedProcess Function(ManagedProcess) updater,
  ) {
    if (_disposed || !ref.mounted) return;
    state = state.copyWith(
      processes: [
        for (final p in state.processes)
          if (p.name == name) updater(p) else p,
      ],
    );
  }

  /// Send a graceful stop signal to a process.
  ///
  /// On Windows, `handle.kill()` sends `TerminateProcess` which is a hard
  /// kill — but we call this only as the SIGTERM equivalent. The actual
  /// graceful path is `_requestGracefulShutdown()` (HTTP) + this signal.
  void _killProcess(Process handle, {bool force = false}) {
    if (Platform.isWindows) {
      handle.kill(); // TerminateProcess — best we can do without Job Object
    } else {
      handle.kill(force ? ProcessSignal.sigkill : ProcessSignal.sigterm);
    }
  }

  /// Try to shut down a process gracefully via HTTP before killing it.
  ///
  /// Currently only the proxy has a shutdown endpoint. Other processes
  /// (Ollama, vLLM) rely on signal-based shutdown.
  Future<void> _requestGracefulShutdown(String name) async {
    if (name == 'proxy') {
      final port = state.get(name)?.port ?? '8181';
      try {
        await _client
            .post(Uri.parse('http://localhost:$port/_local/api/shutdown'))
            .timeout(const Duration(seconds: 2));
      } catch (_) {
        // Shutdown endpoint may not exist — that's fine, we'll signal next.
      }
    }
  }

  /// Force kill an entire process tree by PID.
  ///
  /// On Windows, uses `taskkill /T /F /PID` to kill the process and all its
  /// children (e.g. Ollama GPU workers, proxy subprocesses). On Unix, uses
  /// SIGKILL on the single PID (process groups are handled by the shell).
  Future<void> _forceKillTree(int targetPid) async {
    if (Platform.isWindows) {
      try {
        final result = await _runner.run('taskkill', [
          '/T',
          '/F',
          '/PID',
          '$targetPid',
        ]);
        if (result.exitCode != 0) {
          // taskkill returned non-zero (e.g. PID not found) — fallback.
          Process.killPid(targetPid);
        }
      } catch (_) {
        // taskkill command not found — best-effort fallback.
        Process.killPid(targetPid);
      }
    } else {
      Process.killPid(targetPid, ProcessSignal.sigkill);
    }
  }

  String? _binaryName(String name) => switch (name) {
    'ollama' => 'ollama',
    'proxy' => 'candela',
    'vllm' => 'vllm',
    'lmstudio' => null, // LM Studio is a GUI app, can't start from CLI
    _ => null,
  };

  List<String> _binaryArgs(String name) => switch (name) {
    'ollama' => ['serve'],
    'proxy' => ['run'], // `candela run` = foreground mode
    'vllm' => ['serve'],
    _ => [],
  };

  /// Build the environment map for a process. Starts with the augmented
  /// PATH (so gcloud, candela, etc. are discoverable) and merges any
  /// per-process overrides on top.
  Map<String, String> _env(String name) {
    Map<String, String> base;
    try {
      base = platform_paths.buildAugmentedEnv();
    } catch (_) {
      // If path resolution fails (e.g. missing env vars), fall back to
      // the unaugmented system environment.
      base = Map<String, String>.from(Platform.environment);
    }
    final overrides = switch (name) {
      'ollama' => {
        'OLLAMA_HOST': '0.0.0.0:${state.get('ollama')?.port ?? '11434'}',
      },
      _ => <String, String>{},
    };
    return {...base, ...overrides};
  }

  Future<bool> _isHealthy(String name) async {
    final url = _healthUrl(name);
    if (url == null) return false;
    try {
      final resp = await _client
          .get(Uri.parse(url))
          .timeout(const Duration(seconds: 2));
      return resp.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// Resolve the health-check URL for [name]. Exposed for testing.
  @visibleForTesting
  String? healthUrlFor(String name) => _healthUrl(name);

  String? _healthUrl(String name) {
    final port = state.get(name)?.port;
    return switch (name) {
      'ollama' => 'http://localhost:${port ?? "11434"}/api/tags',
      // Probe the local traces endpoint rather than /v1/models, which returns
      // 404 on a working proxy that has no local models configured.
      'proxy' => 'http://localhost:${port ?? "8181"}/_local/api/traces?limit=1',
      'vllm' => 'http://localhost:${port ?? "8000"}/health',
      'lmstudio' => 'http://localhost:${port ?? "1234"}/v1/models',
      _ => null,
    };
  }

  Future<void> _checkHealthOnce(String name) async {
    if (_disposed || !ref.mounted) return;
    final p = state.get(name);
    if (p == null) return;
    // Only poll processes that are running or in recoverable error.
    if (p.state != ProcessState.running && p.state != ProcessState.error) {
      return;
    }

    final healthy = await _isHealthy(name);
    if (_disposed || !ref.mounted) return;

    // Re-fetch state after the async gap — the snapshot `p` is stale.
    final current = state.get(name);
    if (current == null) return;

    if (healthy && current.state == ProcessState.error) {
      // Recovered from transient failure.
      _updateProcess(
        name,
        (p) =>
            p.copyWith(state: ProcessState.running, errorMessage: () => null),
      );
      _startHealthPolling(name);
    } else if (!healthy && current.state == ProcessState.running) {
      _updateProcess(
        name,
        (p) => p.copyWith(
          state: ProcessState.error,
          errorMessage: () => 'Health check failed',
        ),
      );
    }
  }

  void _startHealthPolling(String name) {
    if (_disposed || !ref.mounted) return;
    _healthTimers[name]?.cancel();
    _healthTimers[name] = Timer.periodic(_healthPollInterval, (_) async {
      if (_disposed || !ref.mounted || !_appVisible) return;
      await _checkHealthOnce(name);
    });
  }

  /// Retrieve a snapshot of the log buffer for a process.
  ///
  /// Logs are kept as private mutable buffers to avoid triggering
  /// Riverpod state rebuilds on every line. The UI (ProcessLogsDialog)
  /// polls this method periodically.
  List<String> getLogs(String name) =>
      List.unmodifiable(_logBuffers[name] ?? const <String>[]);

  void _addLog(String name, String line) {
    final buffer = _logBuffers.putIfAbsent(name, () => []);
    buffer.add(line);
    while (buffer.length > ManagedProcess.maxLogLines) {
      buffer.removeAt(0);
    }
    // Logs are intentionally NOT emitted as state to avoid flooding
    // Riverpod listeners on every line from chatty processes.
  }

  /// Resolve the PID of a process listening on [port].
  ///
  /// Uses `netstat -ano` on Windows, `lsof -ti` on macOS/Linux.
  /// Returns null if not found or the command fails (best-effort).
  Future<int?> _findPidForPort(int port) async {
    // CRITICAL-5: validate port is a safe positive integer before shell use.
    if (port <= 0 || port > 65535) return null;

    if (Platform.isWindows) {
      return _findPidForPortWindows(port);
    }

    try {
      final result = await _runner.run('lsof', ['-ti', ':$port']);
      if (result.exitCode == 0) {
        final pid = int.tryParse(
          (result.stdout as String).trim().split('\n').first,
        );
        return pid;
      }
    } catch (_) {
      // lsof not available — PID resolution is best-effort.
    }
    return null;
  }

  /// Windows implementation: parse `netstat -ano` for LISTENING on [port].
  ///
  /// Example netstat output line:
  ///   TCP    0.0.0.0:8080           0.0.0.0:0              LISTENING       1234
  Future<int?> _findPidForPortWindows(int port) async {
    try {
      final result = await _runner
          .run('netstat', ['-ano'])
          .timeout(const Duration(seconds: 3));
      if (result.exitCode != 0) return null;

      final portSuffix = ':$port';
      for (final line in (result.stdout as String).split('\n')) {
        final trimmed = line.trim();
        if (!trimmed.contains('LISTENING')) continue;

        // Split by whitespace: [protocol, local, foreign, state, pid]
        final parts = trimmed.split(RegExp(r'\s+'));
        if (parts.length < 5) continue;

        final localAddr = parts[1]; // e.g. "0.0.0.0:8080" or "[::]:8080"
        if (!localAddr.endsWith(portSuffix)) continue;

        final pid = int.tryParse(parts[4]);
        if (pid != null && pid > 0) return pid;
      }
    } catch (_) {
      // netstat not available — PID resolution is best-effort.
    }
    return null;
  }

  void _cleanup() {
    _disposed = true;
    for (final t in _healthTimers.values) {
      t.cancel();
    }
    _healthTimers.clear();
    // Kill any processes we started to prevent orphans.
    for (final handle in _handles.values) {
      _killProcess(handle);
    }
    _handles.clear();
    _client.close();
  }
}
