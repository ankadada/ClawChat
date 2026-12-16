import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'codex_cli_service.dart';
import 'codex_tool_bridge.dart';
import 'tools/tool_policy.dart';

/// Plan-mode enforcement rules for Codex CLI runs.
class CodexPlanModeGuard {
  CodexPlanModeGuard._();

  static const String unsupportedMessage =
      'Plan 模式为只读规划模式，当前 PRoot 环境无法对 Codex CLI 原生命令和文件工具强制启用只读沙箱，已阻止启动。'
      '请切换回 Action 模式，或改用支持只读策略的 HTTP 模型。';

  static String sandboxModeFor(AgentMode mode) =>
      mode == AgentMode.plan ? 'read-only' : 'danger-full-access';

  static List<String> buildExecArgs({
    required String cwd,
    String? threadId,
    String codexBinary = 'codex',
    AgentMode agentMode = AgentMode.action,
  }) {
    final cleanThread = threadId?.trim();
    final isPlan = agentMode == AgentMode.plan;
    if (cleanThread != null && cleanThread.isNotEmpty) {
      return [
        codexBinary,
        'exec',
        'resume',
        cleanThread,
        '--json',
        '--skip-git-repo-check',
        if (isPlan) ...['-c', 'sandbox_mode="read-only"']
        else '--dangerously-bypass-approvals-and-sandbox',
        '-',
      ];
    }
    return [
      codexBinary,
      'exec',
      '--json',
      '--skip-git-repo-check',
      if (isPlan) ...['--sandbox', 'read-only']
      else '--dangerously-bypass-approvals-and-sandbox',
      '-C',
      cwd,
      '-',
    ];
  }
}

/// Independent per-run cancellation token for a single [CodexCliRunner.run]
/// invocation. Guarantees late-spawned processes are immediately terminated and
/// stale runs cannot reset a newer run's cancellation state.
class CodexRunCancelToken {
  final Completer<void> _cancelledCompleter = Completer<void>();
  bool _cancelled = false;
  CodexManagedProcess? _process;
  CodexToolBridge? _toolBridge;

  bool get isCancelled => _cancelled;
  Future<void> get whenCancelled => _cancelledCompleter.future;

  void attachToolBridge(CodexToolBridge? bridge) {
    _toolBridge = bridge;
    if (_cancelled) {
      bridge?.cancelActiveTools();
    }
  }

  /// Registers [process] with this run token. Returns `false` (and immediately
  /// kills [process]) if cancellation was already requested before spawn finished.
  bool attachProcess(CodexManagedProcess process) {
    if (_cancelled) {
      _terminateProcess(process, immediateKill: true);
      return false;
    }
    _process = process;
    return true;
  }

  void detachProcess(CodexManagedProcess process) {
    if (identical(_process, process)) {
      _process = null;
    }
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    if (!_cancelledCompleter.isCompleted) {
      _cancelledCompleter.complete();
    }
    _toolBridge?.cancelActiveTools();
    final proc = _process;
    if (proc != null) {
      _terminateProcess(proc, immediateKill: false);
    }
  }

  static void _terminateProcess(
    CodexManagedProcess proc, {
    required bool immediateKill,
  }) {
    try {
      proc.kill(
        immediateKill ? ProcessSignal.sigkill : ProcessSignal.sigterm,
      );
    } catch (_) {}
    if (!immediateKill) {
      Future<void>.delayed(const Duration(milliseconds: 600), () {
        try {
          proc.kill(ProcessSignal.sigkill);
        } catch (_) {}
      });
    }
  }
}

class _CodexHomeWaiter {
  final Completer<void> ready = Completer<void>();
  bool cancelled = false;
}

class _CodexHomeLockState {
  bool locked = false;
  final Queue<_CodexHomeWaiter> waiters = Queue<_CodexHomeWaiter>();
}

/// Coordinates per-session `CODEX_HOME` paths and serializes concurrent runs
/// targeting the same `CODEX_HOME` directory so `config.toml`, `AGENTS.md`, and
/// ephemeral MCP bridge URLs are never clobbered across overlapping runs.
class CodexHomeCoordinator {
  CodexHomeCoordinator._();

  static const String sessionHomesPrefix = '/root/.clawchat-codex-sessions';
  static final Map<String, _CodexHomeLockState> _locks = {};
  static final RegExp _safeSegmentPattern = RegExp(r'[^a-zA-Z0-9._-]');

  /// Computes a deterministic isolated guest `CODEX_HOME` for [sessionId].
  static String sessionCodexHomeGuest(String sessionId) {
    final cleaned =
        sessionId.trim().replaceAll(_safeSegmentPattern, '_');
    if (cleaned.isEmpty) return CodexCliService.managedCodexHomeGuest;
    return '$sessionHomesPrefix/$cleaned';
  }

  /// Acquires exclusive ownership of [codexHomeGuest] for the duration of a
  /// Codex CLI run, returning a release callback. Returns `null` if [cancelToken]
  /// is cancelled while waiting.
  static Future<void Function()?> acquire(
    String codexHomeGuest, {
    required CodexRunCancelToken cancelToken,
  }) async {
    if (cancelToken.isCancelled) return null;
    final state = _locks.putIfAbsent(codexHomeGuest, _CodexHomeLockState.new);
    if (!state.locked) {
      state.locked = true;
      return () => _release(codexHomeGuest, state);
    }

    final waiter = _CodexHomeWaiter();
    state.waiters.addLast(waiter);
    var waiting = true;
    unawaited(cancelToken.whenCancelled.then((_) {
      if (!waiting || waiter.cancelled || waiter.ready.isCompleted) return;
      waiter.cancelled = true;
      state.waiters.remove(waiter);
      waiter.ready.complete();
    }));

    await waiter.ready.future;
    waiting = false;

    if (waiter.cancelled) {
      return null;
    }
    if (cancelToken.isCancelled) {
      _release(codexHomeGuest, state);
      return null;
    }
    return () => _release(codexHomeGuest, state);
  }

  static void _release(String codexHomeGuest, _CodexHomeLockState state) {
    while (state.waiters.isNotEmpty) {
      final next = state.waiters.removeFirst();
      if (next.cancelled || next.ready.isCompleted) continue;
      next.ready.complete();
      return;
    }
    state.locked = false;
    if (identical(_locks[codexHomeGuest], state)) {
      _locks.remove(codexHomeGuest);
    }
  }

  static const String _knownThreadsFile = '.clawchat_known_threads';

  /// Prepares [effectiveCodexHome] under [rootfsDir], copying managed auth
  /// credentials and migrating matching legacy thread logs from the shared
  /// primary home when upgrading an existing conversation.
  ///
  /// Returns `false` when [threadId] is requested for an isolated session home
  /// and that specific thread ID is neither recorded as known for this home nor
  /// found/migrated on disk, signaling the runner to fall back to a fresh
  /// thread with full conversation context.
  static Future<bool> prepareSessionHome({
    required String rootfsDir,
    required String effectiveCodexHome,
    String? threadId,
  }) async {
    final codexHomeHost = Directory('$rootfsDir$effectiveCodexHome');
    if (!codexHomeHost.existsSync()) {
      codexHomeHost.createSync(recursive: true);
    }
    final cleanThread = threadId?.trim();
    if (effectiveCodexHome == CodexCliService.managedCodexHomeGuest) {
      return true;
    }

    final primaryHomePath =
        '$rootfsDir${CodexCliService.managedCodexHomeGuest}';
    for (final credName in const ['auth.json', 'credentials.json']) {
      final src = File('$primaryHomePath/$credName');
      if (src.existsSync() && !FileSystemEntity.isLinkSync(src.path)) {
        try {
          await src.copy('${codexHomeHost.path}/$credName');
        } catch (_) {}
      }
    }

    if (cleanThread == null || cleanThread.isEmpty) {
      return true;
    }

    final knownThreads = _readKnownThreads(codexHomeHost.path);
    if (knownThreads.contains(cleanThread)) {
      return true;
    }

    final migrated = await _migrateLegacyThreadFiles(
      primaryHomePath: primaryHomePath,
      targetHomePath: codexHomeHost.path,
      threadId: cleanThread,
    );
    if (migrated || _homeContainsThreadFile(codexHomeHost.path, cleanThread)) {
      await recordKnownThread(
        rootfsDir: rootfsDir,
        effectiveCodexHome: effectiveCodexHome,
        threadId: cleanThread,
      );
      return true;
    }
    return false;
  }

  /// Persists [threadId] as a verified thread belonging to [effectiveCodexHome]
  /// so subsequent resumes recognize it without relying on a home-wide boolean.
  static Future<void> recordKnownThread({
    required String rootfsDir,
    required String effectiveCodexHome,
    required String threadId,
  }) async {
    final cleanThread = threadId.trim();
    if (rootfsDir.isEmpty ||
        cleanThread.isEmpty ||
        effectiveCodexHome == CodexCliService.managedCodexHomeGuest) {
      return;
    }
    final homePath = '$rootfsDir$effectiveCodexHome';
    final known = _readKnownThreads(homePath);
    if (known.contains(cleanThread)) return;
    known.add(cleanThread);
    try {
      final dir = Directory(homePath);
      if (!dir.existsSync()) dir.createSync(recursive: true);
      await File('$homePath/$_knownThreadsFile')
          .writeAsString('${known.join('\n')}\n');
    } catch (_) {}
  }

  static Set<String> _readKnownThreads(String homePath) {
    final file = File('$homePath/$_knownThreadsFile');
    if (!file.existsSync()) return <String>{};
    try {
      return file
          .readAsLinesSync()
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .toSet();
    } catch (_) {
      return <String>{};
    }
  }

  static bool _homeContainsThreadFile(String homePath, String threadId) {
    final sessionsDir = Directory('$homePath/sessions');
    if (!sessionsDir.existsSync()) return false;
    try {
      for (final entity in sessionsDir.listSync(recursive: true, followLinks: false)) {
        if (entity is File && entity.path.contains(threadId)) {
          return true;
        }
      }
    } catch (_) {}
    return false;
  }

  static Future<bool> _migrateLegacyThreadFiles({
    required String primaryHomePath,
    required String targetHomePath,
    required String threadId,
  }) async {
    final legacySessionsDir = Directory('$primaryHomePath/sessions');
    if (!legacySessionsDir.existsSync()) return false;
    var copiedAny = false;
    try {
      final prefix = legacySessionsDir.path;
      for (final entity in legacySessionsDir.listSync(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        if (!entity.path.contains(threadId)) continue;
        final relative = entity.path.substring(prefix.length);
        final dest = File('$targetHomePath/sessions$relative');
        if (!dest.parent.existsSync()) {
          dest.parent.createSync(recursive: true);
        }
        if (!dest.existsSync()) {
          await entity.copy(dest.path);
        }
        copiedAny = true;
      }
    } catch (_) {}
    return copiedAny;
  }

  static void resetForTesting() {
    for (final state in _locks.values) {
      while (state.waiters.isNotEmpty) {
        final w = state.waiters.removeFirst();
        w.cancelled = true;
        if (!w.ready.isCompleted) w.ready.complete();
      }
      state.locked = false;
    }
    _locks.clear();
  }
}
