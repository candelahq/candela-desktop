import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'dart:io';

import '../utils/process_runner.dart';

/// Result of a Homebrew command.
class BrewResult {
  final bool success;
  final String output;
  final String? errorMessage;

  const BrewResult({
    required this.success,
    this.output = '',
    this.errorMessage,
  });
}

/// Thin wrapper around the `brew` CLI for install/upgrade operations.
///
/// All methods spawn `brew` as a subprocess and parse stdout/stderr.
/// The caller is responsible for running these off the main isolate if
/// the UI needs to remain responsive during long-running installs.
class BrewService {
  final ProcessRunner _runner;
  String _brewPath = 'brew';
  Future<void>? _resolveFuture;

  BrewService({ProcessRunner? runner})
    : _runner = runner ?? const SystemProcessRunner();

  Future<void> _resolveBrewPath() {
    if (_resolveFuture != null) return _resolveFuture!;
    return _resolveFuture = () async {
      try {
        if (File('/opt/homebrew/bin/brew').existsSync()) {
          _brewPath = '/opt/homebrew/bin/brew';
        } else if (File('/usr/local/bin/brew').existsSync()) {
          _brewPath = '/usr/local/bin/brew';
        } else if ((await _runner.run('which', ['brew'])).exitCode == 0) {
          _brewPath = 'brew';
        } else {
          _resolveFuture = null; // brew not found — allow retry later
        }
      } catch (_) {
        _resolveFuture = null; // transient failure — allow retry later
      }
    }();
  }

  /// Check if Homebrew is installed.
  Future<bool> isBrewInstalled() async {
    if (!Platform.isMacOS) return false;
    await _resolveBrewPath();
    try {
      final result = await _runner.run(_brewPath, ['--version']);
      return result.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  /// Check if a formula is installed (e.g. `candelahq/tap/candela`).
  Future<bool> isFormulaInstalled(String formula) async {
    await _resolveBrewPath();
    try {
      final result = await _runner.run(_brewPath, [
        'list',
        '--formula',
        formula,
      ]);
      return result.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  /// Get the installed version of a formula, or null if not installed.
  Future<String?> installedVersion(String formula) async {
    await _resolveBrewPath();
    try {
      final result = await _runner.run(_brewPath, [
        'info',
        '--json=v2',
        formula,
      ]);
      if (result.exitCode != 0) return null;

      final json = jsonDecode(result.stdout as String) as Map<String, dynamic>;
      final formulae = json['formulae'] as List<dynamic>?;
      if (formulae != null && formulae.isNotEmpty) {
        final installed = formulae[0]['installed'] as List<dynamic>?;
        if (installed != null && installed.isNotEmpty) {
          return installed.last['version'] as String?;
        }
      }

      // Check casks too.
      final casks = json['casks'] as List<dynamic>?;
      if (casks != null && casks.isNotEmpty) {
        return casks[0]['installed'] as String?;
      }

      return null;
    } catch (_) {
      return null;
    }
  }

  /// Get the latest available version from the tap.
  Future<String?> latestVersion(String formula) async {
    await _resolveBrewPath();
    try {
      final result = await _runner.run(_brewPath, [
        'info',
        '--json=v2',
        formula,
      ]);
      if (result.exitCode != 0) return null;

      final json = jsonDecode(result.stdout as String) as Map<String, dynamic>;
      final formulae = json['formulae'] as List<dynamic>?;
      if (formulae != null && formulae.isNotEmpty) {
        final versions = formulae[0]['versions'] as Map<String, dynamic>?;
        return versions?['stable'] as String?;
      }

      final casks = json['casks'] as List<dynamic>?;
      if (casks != null && casks.isNotEmpty) {
        return casks[0]['version'] as String?;
      }

      return null;
    } catch (_) {
      return null;
    }
  }

  /// Parse installed and latest version from a `brew info --json=v2` response.
  ///
  /// Exposed for testing — production code calls this from [formulaVersions].
  @visibleForTesting
  static (String?, String?) parseFormulaVersionsFromJson(
    Map<String, dynamic> json,
  ) {
    final formulae = json['formulae'] as List<dynamic>?;
    if (formulae != null && formulae.isNotEmpty) {
      final f = formulae[0];
      String? installed;
      final installedList = f['installed'] as List<dynamic>?;
      if (installedList != null && installedList.isNotEmpty) {
        installed = installedList.last['version'] as String?;
      }
      final versions = f['versions'] as Map<String, dynamic>?;
      final latest = versions?['stable'] as String?;
      return (installed, latest);
    }
    final casks = json['casks'] as List<dynamic>?;
    if (casks != null && casks.isNotEmpty) {
      final c = casks[0];
      return (c['installed'] as String?, c['version'] as String?);
    }
    return (null, null);
  }

  /// Get both installed and latest version in a single `brew info` call.
  ///
  /// Returns (installedVersion, latestVersion). Either may be null.
  /// This avoids spawning two identical `brew info --json=v2` subprocesses.
  Future<(String?, String?)> formulaVersions(String formula) async {
    await _resolveBrewPath();
    try {
      final result = await _runner.run(_brewPath, [
        'info',
        '--json=v2',
        formula,
      ]);
      if (result.exitCode != 0) return (null, null);

      final json = jsonDecode(result.stdout as String) as Map<String, dynamic>;
      return parseFormulaVersionsFromJson(json);
    } catch (_) {
      return (null, null);
    }
  }

  /// Install a formula: `brew install candelahq/tap/candela`.
  Future<BrewResult> install(String formula) async {
    return _runBrew(['install', formula]);
  }

  /// Upgrade a formula: `brew upgrade candelahq/tap/candela`.
  Future<BrewResult> upgrade(String formula) async {
    return _runBrew(['upgrade', formula]);
  }

  /// Upgrade a cask: `brew upgrade --cask candelahq/tap/candela-desktop`.
  Future<BrewResult> upgradeCask(String cask) async {
    return _runBrew(['upgrade', '--cask', cask]);
  }

  /// Update tap metadata so latest versions are visible.
  Future<BrewResult> updateTap() async {
    return _runBrew(['update']);
  }

  Future<BrewResult> _runBrew(List<String> args) async {
    await _resolveBrewPath();
    try {
      final result = await _runner.run(_brewPath, args);
      final stdout = (result.stdout as String).trim();
      final stderr = (result.stderr as String).trim();

      if (result.exitCode == 0) {
        return BrewResult(success: true, output: stdout);
      } else {
        return BrewResult(
          success: false,
          output: stdout,
          errorMessage: stderr.isNotEmpty
              ? stderr
              : 'Exit code ${result.exitCode}',
        );
      }
    } catch (e) {
      return BrewResult(success: false, errorMessage: e.toString());
    }
  }
}
