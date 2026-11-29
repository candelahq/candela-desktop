import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;

import '../utils/platform_paths.dart' as platform_paths;
import '../utils/process_runner.dart';

import 'package:yaml/yaml.dart';
import 'package:yaml_edit/yaml_edit.dart';

import '../models/candela_config.dart';

/// Reads, parses, validates, and modifies the candela config file.
///
/// Default path: `~/.config/candela/config.yaml` (Linux honors `$XDG_CONFIG_HOME`).
///
/// Uses [yaml_edit] for all modifications to preserve comments and formatting.
class ConfigService {
  final String? configPath;
  final ProcessRunner _runner;
  Future<void>? _writeLock;

  ConfigService({this.configPath, ProcessRunner? runner})
    : _runner = runner ?? const SystemProcessRunner();

  /// Load and validate the candela config file.
  ///
  /// Search order: configPath → $CANDELA_CONFIG → ~/.config/candela/config.yaml
  Future<CandelaConfig> load() async {
    final resolvedPath = _tryResolveConfigPath();
    if (resolvedPath == null) {
      return const CandelaConfig(
        path: '',
        issues: [
          ConfigIssue(
            severity: IssueSeverity.error,
            message:
                'Cannot resolve config path: '
                'required environment variables are not set',
            field: 'file',
          ),
        ],
      );
    }
    final file = File(resolvedPath);

    if (!await file.exists()) {
      return CandelaConfig(
        path: resolvedPath,
        issues: const [
          ConfigIssue(
            severity: IssueSeverity.info,
            message: 'No config file found — using defaults',
            field: 'file',
          ),
        ],
      );
    }

    final stat = await file.stat();
    String content;
    try {
      content = await file.readAsString();
    } catch (e) {
      return CandelaConfig(
        path: resolvedPath,
        lastModified: stat.modified,
        issues: [
          ConfigIssue(
            severity: IssueSeverity.error,
            message: 'Config file is not valid text: $e',
            field: 'file',
          ),
        ],
      );
    }

    try {
      final yaml = loadYaml(content) as YamlMap?;
      if (yaml == null) {
        return CandelaConfig(
          path: resolvedPath,
          lastModified: stat.modified,
          issues: const [
            ConfigIssue(
              severity: IssueSeverity.warning,
              message: 'Config file is empty',
              field: 'file',
            ),
          ],
        );
      }
      return _parse(resolvedPath, stat.modified, yaml);
    } on YamlException catch (e) {
      return CandelaConfig(
        path: resolvedPath,
        lastModified: stat.modified,
        issues: [
          ConfigIssue(
            severity: IssueSeverity.error,
            message: 'YAML syntax error: ${e.message}',
            field: 'file',
          ),
        ],
      );
    }
  }

  /// Watch the config file for changes.
  ///
  /// Returns a debounced stream that emits after file modifications settle.
  /// Editors often write to temp files then rename, causing multiple events —
  /// the 500ms debounce collapses these into a single reload.
  Stream<void>? watchForChanges() {
    final configPath = _tryResolveConfigPath();
    if (configPath == null) return null;
    final dir = File(configPath).parent;
    if (!dir.existsSync()) return null;

    // Watch the directory (not the file) to catch atomic rename writes.
    final raw = dir.watch(
      events: FileSystemEvent.modify | FileSystemEvent.create,
    );

    // Filter to only our config file and debounce.
    // ignore: close_sinks — closed via onCancel below.
    final controller = StreamController<void>.broadcast();
    Timer? debounce;
    final basename = path.basename(configPath);

    final sub = raw.listen((event) {
      if (path.basename(event.path) != basename) return;
      debounce?.cancel();
      debounce = Timer(const Duration(milliseconds: 500), () {
        controller.add(null);
      });
    });

    controller.onCancel = () {
      debounce?.cancel();
      sub.cancel();
    };

    return controller.stream;
  }

  /// The default config path, platform-aware.
  ///
  /// - Unix/macOS: `~/.config/candela/config.yaml`
  /// - Windows: `%APPDATA%\candela\config.yaml`
  static String defaultConfigPath() => platform_paths.candelaConfigPath();

  /// The legacy config path (`~/.candela.yaml`).
  static String legacyConfigPath() => platform_paths.candelaLegacyConfigPath();

  /// Resolve the config path. May throw [StateError] if platform env vars
  /// (e.g. `%APPDATA%`, `$HOME`) are not set.
  ///
  /// On Windows, checks `%USERPROFILE%\.config\candela\config.yaml` first
  /// (matching Go CLI step 3) before falling back to
  /// `%APPDATA%\candela\config.yaml` (Go CLI step 4).
  String _resolveConfigPath() {
    if (configPath != null) return configPath!;
    final envPath = Platform.environment['CANDELA_CONFIG'];
    if (envPath != null && envPath.isNotEmpty) return envPath;

    // On Windows, match Go CLI search order: check the Unix-style
    // ~/.config/candela/ path first (where `candela init` may have
    // created it), then fall back to the Windows-native %APPDATA% path.
    if (Platform.isWindows) {
      try {
        final home = platform_paths.homeDir();
        final unixStylePath = path.join(
          home,
          '.config',
          'candela',
          'config.yaml',
        );
        if (File(unixStylePath).existsSync()) return unixStylePath;
      } catch (_) {
        // homeDir() unavailable — fall through to default.
      }
    }

    return defaultConfigPath();
  }

  /// Like [_resolveConfigPath] but returns `null` instead of throwing.
  String? _tryResolveConfigPath() {
    try {
      return _resolveConfigPath();
    } on StateError {
      return null;
    }
  }

  /// Whether a config file exists at the resolved path.
  Future<bool> configExists() async {
    final configPath = _tryResolveConfigPath();
    if (configPath == null) return false;
    return File(configPath).exists();
  }

  /// Find an available port, starting with [preferred].
  ///
  /// Tries the preferred port first, then scans up to [preferred + maxScan].
  /// Returns the preferred port if all attempts fail (let the proxy report the
  /// actual error).
  static Future<int> findAvailablePort({
    int preferred = 8181,
    int maxScan = 18,
  }) async {
    for (var port = preferred; port <= preferred + maxScan; port++) {
      try {
        final socket = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          port,
          shared: false,
        );
        await socket.close();
        return port;
      } on SocketException {
        // Port in use — try next.
        continue;
      }
    }
    return preferred; // fallback
  }

  CandelaConfig _parse(String configPath, DateTime lastModified, YamlMap yaml) {
    final issues = <ConfigIssue>[];

    // Parse fields.
    final configVersion = yaml['config_version'] is int
        ? yaml['config_version'] as int
        : 0;
    final remote = yaml['remote']?.toString();
    final audience = yaml['audience']?.toString();
    final iapServiceAccount = yaml['iap_service_account']?.toString();
    final port = yaml['port'] is int ? yaml['port'] as int : 8181;
    final lmStudioPort = yaml['lmstudio_port'] is int
        ? yaml['lmstudio_port'] as int
        : 1234;
    final autoStartProxy = yaml['auto_start_proxy'] is bool
        ? yaml['auto_start_proxy'] as bool
        : true;

    // Parse providers.
    final providers = <ProviderConfig>[];
    final providersYaml = yaml['providers'] is YamlList
        ? yaml['providers'] as YamlList
        : null;
    if (providersYaml != null) {
      for (final p in providersYaml) {
        if (p is YamlMap) {
          final name = p['name'] as String? ?? '';
          final models =
              (p['models'] as YamlList?)?.map((m) => m.toString()).toList() ??
              [];
          providers.add(ProviderConfig(name: name, models: models));
        }
      }
    }

    // Parse vertex_ai.
    VertexAIConfig? vertexAI;
    final vtx = yaml['vertex_ai'] is YamlMap
        ? yaml['vertex_ai'] as YamlMap
        : null;
    if (vtx != null) {
      // Backward compat: bool true → 'auto', false → 'off'.
      final rawCaching = vtx['prompt_caching'];
      String cachingMode;
      if (rawCaching == true) {
        cachingMode = 'auto';
      } else if (rawCaching is String &&
          const ['off', 'auto', 'system-only'].contains(rawCaching)) {
        cachingMode = rawCaching;
      } else {
        cachingMode = 'off';
      }
      vertexAI = VertexAIConfig(
        project: vtx['project'] as String?,
        region: vtx['region'] as String?,
        cachingMode: cachingMode,
        cacheTTL: (vtx['cache_ttl'] as String?) ?? '5m',
      );
    }

    // Parse pricing.
    PricingConfig? pricing;
    final pricingYaml = yaml['pricing'] is YamlMap
        ? yaml['pricing'] as YamlMap
        : null;
    if (pricingYaml != null) {
      final modelsYaml = pricingYaml['models'] is YamlList
          ? pricingYaml['models'] as YamlList
          : null;
      if (modelsYaml != null) {
        final modelPricing = <ModelPricing>[];
        for (final m in modelsYaml) {
          if (m is YamlMap) {
            modelPricing.add(
              ModelPricing(
                provider: m['provider'] as String? ?? '',
                model: m['model'] as String? ?? '',
                inputPerMillion:
                    (m['input_per_million'] as num?)?.toDouble() ?? 0.0,
                outputPerMillion:
                    (m['output_per_million'] as num?)?.toDouble() ?? 0.0,
              ),
            );
          }
        }
        pricing = PricingConfig(models: modelPricing);
      }
    }

    // Parse optimizations.
    OptimizationConfig? optimizations;
    final optYaml = yaml['optimizations'] is YamlMap
        ? yaml['optimizations'] as YamlMap
        : null;
    if (optYaml != null) {
      optimizations = OptimizationConfig(
        semanticCache: optYaml['semantic_cache'] == true,
        contextCompression: optYaml['context_compression'] == true,
      );
    }

    // Detect mode.
    CandelaMode mode;
    if (remote != null && remote.isNotEmpty) {
      mode = CandelaMode.team;
    } else if (providers.isNotEmpty) {
      mode = CandelaMode.soloCloud;
    } else {
      mode = CandelaMode.solo;
    }

    // ── Validation ──

    // Team mode requires audience.
    if (mode == CandelaMode.team && (audience == null || audience.isEmpty)) {
      issues.add(
        const ConfigIssue(
          severity: IssueSeverity.error,
          message: '`audience` is required when `remote` is set',
          field: 'audience',
        ),
      );
    }

    // Team mode: iap_service_account is needed for ID token acquisition.
    if (mode == CandelaMode.team &&
        (iapServiceAccount == null || iapServiceAccount.isEmpty)) {
      issues.add(
        const ConfigIssue(
          severity: IssueSeverity.warning,
          message:
              '`iap_service_account` not set — team auth may fail. '
              'Set it to the service account email used by your team backend.',
          field: 'iap_service_account',
        ),
      );
    }

    // Cloud providers require vertex_ai.project — but only in solo modes.
    // In team mode, the remote server provides GCP credentials.
    if (mode != CandelaMode.team) {
      final hasGcpProvider = providers.any(
        (p) =>
            p.name == 'google' || p.name == 'anthropic' || p.name == 'gemini',
      );
      if (hasGcpProvider &&
          (vertexAI?.project == null || vertexAI!.project!.isEmpty)) {
        issues.add(
          const ConfigIssue(
            severity: IssueSeverity.error,
            message: '`vertex_ai.project` is required for cloud providers',
            field: 'vertex_ai.project',
          ),
        );
      }

      // Region warning.
      if (hasGcpProvider && vertexAI?.region == null) {
        issues.add(
          const ConfigIssue(
            severity: IssueSeverity.warning,
            message: '`vertex_ai.region` not set — defaulting to us-central1',
            field: 'vertex_ai.region',
          ),
        );
      }
    }

    return CandelaConfig(
      path: configPath,
      lastModified: lastModified,
      configVersion: configVersion,
      remote: remote,
      audience: audience,
      iapServiceAccount: iapServiceAccount,
      port: port,
      lmStudioPort: lmStudioPort,
      providers: providers,
      vertexAI: vertexAI,
      pricing: pricing,
      optimizations: optimizations,
      mode: mode,
      autoStartProxy: autoStartProxy,
      issues: issues,
    );
  }

  /// Migrate legacy config location and fields.
  ///
  /// 1. If ~/.candela.yaml exists but ~/.config/candela/config.yaml does not,
  ///    move the legacy file to the new XDG-compliant location.
  /// 2. Remove deprecated fields (runtime_backend, runtime_config, runtime_manage).
  Future<void> migrateLegacyFields() async {
    // Skip migration if using explicit path override.
    if (configPath != null || Platform.environment['CANDELA_CONFIG'] != null) {
      return _migrateLegacyFieldsInPlace();
    }

    // Step 1: Migrate file location using atomic rename to prevent data
    // loss if two Candela instances launch simultaneously.
    final legacy = File(legacyConfigPath());
    final modern = File(defaultConfigPath());
    if (await legacy.exists() && !await modern.exists()) {
      // Ensure target directory exists.
      await modern.parent.create(recursive: true);
      // Atomic migration: copy to temp, then rename (POSIX atomic).
      final tempFile = File('${modern.path}.migrating');
      try {
        await legacy.copy(tempFile.path);
        await tempFile.rename(modern.path);
      } on FileSystemException {
        // Another process already migrated — clean up temp if it exists.
        if (await tempFile.exists()) await tempFile.delete();
      }
      // Leave a breadcrumb in the old file.
      await legacy.writeAsString(
        '# Candela config has moved to ${_tryResolveConfigPath() ?? 'the new config location'}\n'
        '# This file is no longer used and can be safely deleted.\n',
      );
    }

    // Step 2: Remove deprecated fields from the active config.
    await _migrateLegacyFieldsInPlace();
  }

  /// Write an initial config map in a single atomic operation.
  ///
  /// Used by onboarding to avoid N sequential read-modify-write cycles.
  /// Only writes if the config file does not already exist.
  Future<void> writeInitialConfig(Map<String, dynamic> config) async {
    final resolvedPath = _resolveConfigPath();
    final file = File(resolvedPath);
    if (await file.exists()) {
      throw StateError(
        'Config file already exists at $resolvedPath. '
        'Use setPort/setMode/addProvider to modify.',
      );
    }
    // Prepend config_version and schema comment for initial configs.
    final fullConfig = <String, dynamic>{'config_version': 1, ...config};
    await _writeYaml(file, fullConfig);
  }

  /// Write raw YAML content to the config file, routed through the write
  /// mutex to prevent data loss from concurrent modifications.
  ///
  /// Validates YAML syntax before writing. Throws [FormatException] on
  /// invalid YAML.
  Future<void> writeRawConfig(String yamlContent) async {
    // Reject empty content — writing an empty string would wipe the config.
    if (yamlContent.trim().isEmpty) {
      throw const FormatException('Cannot write empty config');
    }

    // Validate YAML before acquiring the lock.
    try {
      loadYaml(yamlContent);
    } on YamlException catch (e) {
      throw FormatException('Invalid YAML: ${e.message}');
    }

    final resolvedPath = _resolveConfigPath();
    final file = File(resolvedPath);

    // Chain through the write mutex.
    final previous = _writeLock;
    final completer = Completer<void>();
    _writeLock = completer.future;
    try {
      if (previous != null) await previous;
      await file.parent.create(recursive: true);
      await _atomicWrite(file, yamlContent);
      await _securePermissions(file);
    } finally {
      completer.complete();
      if (_writeLock == completer.future) _writeLock = null;
    }
  }

  Future<void> _migrateLegacyFieldsInPlace() async {
    final resolvedPath = _resolveConfigPath();
    final file = File(resolvedPath);
    if (!await file.exists()) return;

    final content = await file.readAsString();
    final parsed = loadYaml(content);
    if (parsed is! YamlMap) return;

    // Use yaml_edit for surgical removal — preserves comments.
    final editor = YamlEditor(content);
    var changed = false;
    for (final field in [
      'runtime_backend',
      'runtime_config',
      'runtime_manage',
    ]) {
      if (parsed.containsKey(field)) {
        editor.remove([field]);
        changed = true;
      }
    }
    if (changed) {
      await _writeRaw(file, editor.toString());
    }
  }

  /// Set a port field (port or lmstudio_port) in the config.
  Future<void> setPort(String field, int port) async {
    const allowed = {'port', 'lmstudio_port'};
    if (!allowed.contains(field)) {
      throw ArgumentError('Invalid port field: $field. Allowed: $allowed');
    }
    if (port <= 0 || port > 65535) {
      throw ArgumentError('Port must be 1-65535, got $port');
    }

    final resolvedPath = _resolveConfigPath();
    final file = File(resolvedPath);

    if (await file.exists()) {
      final content = await file.readAsString();
      final editor = YamlEditor(content);
      editor.update([field], port);
      await _writeRaw(file, editor.toString());
    } else {
      await _writeYaml(file, {'config_version': 1, field: port});
    }
  }

  /// Set the auto_start_proxy flag in the config.
  Future<void> setAutoStartProxy(bool enabled) async {
    final resolvedPath = _resolveConfigPath();
    final file = File(resolvedPath);

    if (await file.exists()) {
      final content = await file.readAsString();
      final editor = YamlEditor(content);
      editor.update(['auto_start_proxy'], enabled);
      await _writeRaw(file, editor.toString());
    } else {
      await _writeYaml(file, {
        'config_version': 1,
        'auto_start_proxy': enabled,
      });
    }
  }

  /// Set mode: team (with remote URL) or solo (remove remote).
  Future<void> setMode({String? remote, String? audience}) async {
    final resolvedPath = _resolveConfigPath();
    final file = File(resolvedPath);

    if (await file.exists()) {
      final content = await file.readAsString();
      final editor = YamlEditor(content);
      if (remote != null && remote.isNotEmpty) {
        editor.update(['remote'], remote);
        editor.update(['audience'], audience ?? remote);
      } else {
        final parsed = loadYaml(content);
        if (parsed is YamlMap) {
          if (parsed.containsKey('remote')) editor.remove(['remote']);
          if (parsed.containsKey('audience')) editor.remove(['audience']);
        }
      }
      await _writeRaw(file, editor.toString());
    } else {
      final config = <String, dynamic>{'config_version': 1};
      if (remote != null && remote.isNotEmpty) {
        config['remote'] = remote;
        config['audience'] = audience ?? remote;
      }
      await _writeYaml(file, config);
    }
  }

  /// Add a provider to the config file.
  Future<void> addProvider(
    String providerName, {
    List<String> models = const [],
  }) async {
    final resolvedPath = _resolveConfigPath();
    final file = File(resolvedPath);

    if (await file.exists()) {
      final content = await file.readAsString();
      final parsed = loadYaml(content);
      if (parsed is YamlMap) {
        // Check for duplicates.
        final existing = parsed['providers'] as YamlList?;
        if (existing != null) {
          for (final p in existing) {
            if (p is YamlMap && p['name'] == providerName) return;
          }
        }
      }
      final editor = YamlEditor(content);
      final entry = <String, dynamic>{
        'name': providerName,
        if (models.isNotEmpty) 'models': models,
      };
      // If providers list exists, append; otherwise create it.
      if (parsed is YamlMap && parsed.containsKey('providers')) {
        final list = parsed['providers'] as YamlList?;
        editor.insertIntoList(['providers'], list?.length ?? 0, entry);
      } else {
        editor.update(['providers'], [entry]);
      }
      await _writeRaw(file, editor.toString());
    } else {
      await _writeYaml(file, {
        'config_version': 1,
        'providers': [
          {'name': providerName, if (models.isNotEmpty) 'models': models},
        ],
      });
    }
  }

  /// Remove a provider from the config file.
  Future<void> removeProvider(String providerName) async {
    final resolvedPath = _resolveConfigPath();
    final file = File(resolvedPath);
    if (!await file.exists()) return;

    final content = await file.readAsString();
    final parsed = loadYaml(content);
    if (parsed is! YamlMap) return;

    final providers = parsed['providers'] as YamlList?;
    if (providers == null) return;

    // Find the index of the provider to remove.
    int? removeIdx;
    for (var i = 0; i < providers.length; i++) {
      final p = providers[i];
      if (p is YamlMap && p['name'] == providerName) {
        removeIdx = i;
        break;
      }
    }
    if (removeIdx == null) return;

    final editor = YamlEditor(content);
    if (providers.length == 1) {
      // Remove the entire providers key when it would become empty.
      editor.remove(['providers']);
    } else {
      editor.remove(['providers', removeIdx]);
    }
    await _writeRaw(file, editor.toString());
  }

  /// Set caching mode under `vertex_ai.prompt_caching`.
  ///
  /// Valid modes: 'off', 'auto', 'system-only'.
  /// Also calls the running proxy's runtime API for immediate effect.
  Future<void> setCachingMode(String mode) async {
    final resolvedPath = _resolveConfigPath();
    final file = File(resolvedPath);

    if (await file.exists()) {
      final content = await file.readAsString();
      final parsed = loadYaml(content);
      final editor = YamlEditor(content);
      if (parsed is YamlMap && parsed.containsKey('vertex_ai')) {
        editor.update(['vertex_ai', 'prompt_caching'], mode);
      } else {
        editor.update(['vertex_ai'], {'prompt_caching': mode});
      }
      await _writeRaw(file, editor.toString());
    } else {
      await _writeYaml(file, {
        'config_version': 1,
        'vertex_ai': {'prompt_caching': mode},
      });
    }

    // Hot-apply to the running proxy (best-effort).
    final config = await load();
    await _applyCachingToProxy(
      mode,
      config.port,
      cacheTTL: config.vertexAI?.cacheTTL,
    );
  }

  /// Send caching mode and TTL to the running proxy for immediate effect.
  Future<void> _applyCachingToProxy(
    String mode,
    int port, {
    String? cacheTTL,
  }) async {
    try {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 2);
      final request = await client.postUrl(
        Uri.parse('http://127.0.0.1:$port/_local/api/config/caching'),
      );
      request.headers.contentType = ContentType.json;
      final body = <String, dynamic>{'anthropic': mode};
      if (cacheTTL != null) body['cache_ttl'] = cacheTTL;
      request.write(jsonEncode(body));
      final response = await request.close();
      await response.drain<void>();
      client.close();
    } catch (_) {
      // Proxy may not be running — that's fine, config is persisted.
    }
  }

  /// Set cache TTL under `vertex_ai.cache_ttl`.
  ///
  /// Valid values: '5m' (default, 1.25x write cost) or '1h' (2x write cost).
  /// Also calls the running proxy's runtime API for immediate effect.
  Future<void> setCacheTTL(String ttl) async {
    final resolvedPath = _resolveConfigPath();
    final file = File(resolvedPath);

    if (await file.exists()) {
      final content = await file.readAsString();
      final parsed = loadYaml(content);
      final editor = YamlEditor(content);
      if (parsed is YamlMap && parsed['vertex_ai'] is YamlMap) {
        editor.update(['vertex_ai', 'cache_ttl'], ttl);
      } else {
        editor.update(['vertex_ai'], {'cache_ttl': ttl});
      }
      await _writeRaw(file, editor.toString());
    } else {
      await _writeYaml(file, {
        'config_version': 1,
        'vertex_ai': {'cache_ttl': ttl},
      });
    }

    // Hot-apply to the running proxy (best-effort).
    final config = await load();
    final mode = config.vertexAI?.cachingMode ?? 'off';
    await _applyCachingToProxy(mode, config.port, cacheTTL: ttl);
  }

  /// Set optimizations settings.
  Future<void> setOptimizations({
    bool? semanticCache,
    bool? contextCompression,
  }) async {
    final resolvedPath = _resolveConfigPath();
    final file = File(resolvedPath);

    if (await file.exists()) {
      final content = await file.readAsString();
      final editor = YamlEditor(content);

      // Ensure optimizations node exists
      final parsed = loadYaml(content) as YamlMap?;
      if (parsed == null || parsed['optimizations'] is! YamlMap) {
        editor.update(['optimizations'], {});
      }

      if (semanticCache != null) {
        editor.update(['optimizations', 'semantic_cache'], semanticCache);
      }
      if (contextCompression != null) {
        editor.update([
          'optimizations',
          'context_compression',
        ], contextCompression);
      }

      await _writeRaw(file, editor.toString());
    } else {
      final opt = <String, dynamic>{};
      if (semanticCache != null) {
        opt['semantic_cache'] = semanticCache;
      }
      if (contextCompression != null) {
        opt['context_compression'] = contextCompression;
      }
      await _writeYaml(file, {'config_version': 1, 'optimizations': opt});
    }
  }

  // ── Write helpers ────────────────────────────────────────────────────────

  /// Write raw content through the async mutex with chmod 600.
  Future<void> _writeRaw(File file, String content) async {
    final previous = _writeLock;
    final completer = Completer<void>();
    _writeLock = completer.future;
    try {
      if (previous != null) await previous;
      await file.parent.create(recursive: true);
      await _atomicWrite(file, content);
      await _securePermissions(file);
    } finally {
      completer.complete();
      if (_writeLock == completer.future) _writeLock = null;
    }
  }

  /// Write [content] to [file] atomically via temp-file + rename.
  ///
  /// This prevents partial reads if another process (e.g. the CLI) reads
  /// config.yaml while we're mid-write. On POSIX, rename() is atomic within
  /// the same filesystem. On Windows, File.rename replaces the target.
  Future<void> _atomicWrite(File file, String content) async {
    // Use PID in the temp name so concurrent writers (CLI + Desktop) don't
    // collide on the same temp file.
    final tempFile = File('${file.path}.$pid.tmp');
    try {
      await tempFile.writeAsString(content, flush: true);
      // Secure permissions before rename so secrets are never briefly
      // world-readable on disk.
      await _securePermissions(tempFile);
      await tempFile.rename(file.path);
    } on FileSystemException {
      // Rename failed (e.g. cross-device) — fall back to direct write.
      await file.writeAsString(content, flush: true);
      // Clean up temp file if it still exists.
      try {
        if (await tempFile.exists()) await tempFile.delete();
      } catch (_) {}
    }
  }

  /// Set restrictive file permissions: chmod 600 on Unix, icacls on Windows.
  Future<void> _securePermissions(File file) async {
    if (!Platform.isWindows) {
      try {
        await _runner.run('chmod', ['600', file.path]);
      } catch (_) {}
    } else {
      final username = Platform.environment['USERNAME'];
      if (username != null && username.isNotEmpty) {
        try {
          await _runner.run('icacls', [
            file.path,
            '/inheritance:r',
            '/grant:r',
            '$username:F',
          ]);
        } catch (_) {}
      }
    }
  }

  /// Write a map as YAML through the async mutex (for initial config creation).
  Future<void> _writeYaml(File file, Map<String, dynamic> data) async {
    final sb = StringBuffer();
    sb.writeln(
      '# yaml-language-server: \$schema=https://candelahq.com/schemas/config.v1.json',
    );
    _writeYamlMap(sb, data, 0);
    await _writeRaw(file, sb.toString());
  }

  void _writeYamlMap(StringBuffer sb, Map<String, dynamic> map, int indent) {
    final prefix = '  ' * indent;
    for (final entry in map.entries) {
      final key = entry.key;
      final value = entry.value;
      if (value is Map<String, dynamic>) {
        sb.writeln('$prefix$key:');
        _writeYamlMap(sb, value, indent + 1);
      } else if (value is List) {
        sb.writeln('$prefix$key:');
        for (final item in value) {
          if (item is Map<String, dynamic>) {
            sb.write('$prefix  - ');
            var first = true;
            for (final e in item.entries) {
              if (first) {
                sb.writeln('${e.key}: ${_yamlValue(e.value)}');
                first = false;
              } else {
                sb.writeln('$prefix    ${e.key}: ${_yamlValue(e.value)}');
              }
            }
          } else {
            sb.writeln('$prefix  - ${_yamlValue(item)}');
          }
        }
      } else {
        sb.writeln('$prefix$key: ${_yamlValue(value)}');
      }
    }
  }

  static final _yamlUnsafe = RegExp(r'[:#{}\\[\]&*!|>%@`]');
  static final _yamlNumeric = RegExp(
    r'^[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?$',
  );
  static final _yamlOctal = RegExp(r'^0[0-7]+$');
  static final _yamlHex = RegExp(r'^0x[0-9a-fA-F]+$');
  static const _yamlKeywords = {
    'true',
    'false',
    'null',
    'yes',
    'no',
    'on',
    'off',
  };

  String _yamlValue(dynamic value) {
    if (value is String) {
      if (value.isEmpty ||
          _yamlUnsafe.hasMatch(value) ||
          _yamlKeywords.contains(value.toLowerCase()) ||
          _yamlNumeric.hasMatch(value) ||
          _yamlOctal.hasMatch(value) ||
          _yamlHex.hasMatch(value)) {
        return "'${value.replaceAll("'", "''")}'";
      }
      return value;
    }
    if (value is bool) return value.toString();
    if (value is num) return value.toString();
    if (value is List) return '[${value.map(_yamlValue).join(', ')}]';
    return value.toString();
  }
}
