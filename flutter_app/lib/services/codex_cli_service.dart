import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import 'agent_service.dart';
import 'llm_service.dart';
import 'native_bridge.dart';
import 'privacy_filter.dart';
import 'terminal_service.dart';

/// Installation status of the official OpenAI Codex CLI inside the Alpine
/// Linux PRoot sandbox.
class CodexInstallStatus {
  const CodexInstallStatus({
    required this.installed,
    this.version,
    this.binaryPath,
    this.arch,
    this.error,
  });

  final bool installed;
  final String? version;
  final String? binaryPath;
  final String? arch;
  final String? error;
}

/// Abstract process handle for unit-testable streaming execution.
abstract class CodexManagedProcess {
  Stream<List<int>> get stdout;
  Stream<List<int>> get stderr;
  IOSink get stdin;
  Future<int> get exitCode;
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]);
}

class _DartCodexProcess implements CodexManagedProcess {
  _DartCodexProcess(this._process);
  final Process _process;

  @override
  Stream<List<int>> get stdout => _process.stdout;

  @override
  Stream<List<int>> get stderr => _process.stderr;

  @override
  IOSink get stdin => _process.stdin;

  @override
  Future<int> get exitCode => _process.exitCode;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) =>
      _process.kill(signal);
}

typedef CodexProotCommandRunner = Future<String> Function(
  String command, {
  int timeout,
});

typedef CodexProcessStarter = Future<CodexManagedProcess> Function(
  String executable,
  List<String> arguments,
  Map<String, String> environment,
);

/// Integrates the official OpenAI Codex CLI (`openai/codex`) running inside
/// ClawChat's Alpine Linux PRoot sandbox.
///
/// ClawChat manages an isolated `$CODEX_HOME` (`/root/.clawchat-codex`) with a
/// generated `config.toml` that NEVER contains any API key. Credentials stay
/// encrypted in `FlutterSecureStorage` and are injected strictly through the
/// child process environment table at execution time.
class CodexCliService {
  CodexCliService._();

  static const String managedCodexHomeGuest = '/root/.clawchat-codex';
  static const String managedApiKeyEnvName = 'CLAWCHAT_CODEX_API_KEY';
  static const String managedProviderId = 'clawchat_configured';
  static const String defaultInstallBinary = '/usr/local/bin/codex';

  @visibleForTesting
  static CodexProotCommandRunner? prootRunnerForTesting;

  /// Normalizes a user-configured base URL for Codex's `base_url` field.
  ///
  /// Appends `/v1` when the URL has no path component (e.g.
  /// `https://proxy.corp.com` -> `https://proxy.corp.com/v1`), while
  /// preserving explicit proxy paths (e.g. `https://proxy.corp.com/openai/v1`).
  static String normalizeBaseUrl(String raw) {
    final trimmed = raw.trim().replaceAll(RegExp(r'/+$'), '');
    if (trimmed.isEmpty) return '';
    final uri = Uri.tryParse(trimmed);
    if (uri == null ||
        !(uri.scheme == 'https' || uri.scheme == 'http') ||
        uri.host.isEmpty) {
      return '';
    }
    if (uri.path.isEmpty || uri.path == '/') {
      return '$trimmed/v1';
    }
    return trimmed;
  }

  static String _tomlEscape(String value) {
    final cleaned = value.replaceAll(RegExp(r'[\x00-\x08\x0B-\x1F\x7F]'), '');
    return cleaned
        .replaceAll(r'\', r'\\')
        .replaceAll('"', r'\"')
        .replaceAll('\n', r'\n')
        .replaceAll('\r', r'\r')
        .replaceAll('\t', r'\t');
  }

  static String? _reasoningEffortForBudget(int thinkingBudget) {
    if (thinkingBudget <= 0) return null;
    if (thinkingBudget <= 4096) return 'low';
    if (thinkingBudget <= 12000) return 'medium';
    return 'high';
  }

  /// Generates ClawChat's managed `config.toml` for the official Codex CLI.
  ///
  /// Security invariant: NEVER embeds any API key or bearer token in the file.
  static String buildManagedConfigToml({
    required String model,
    String baseUrl = '',
    int thinkingBudget = 0,
  }) {
    final normalizedModel = model.trim();
    final normalizedUrl = normalizeBaseUrl(baseUrl);
    final effort = _reasoningEffortForBudget(thinkingBudget);

    final buf = StringBuffer()
      ..writeln('# Managed automatically by ClawChat — do not edit manually.')
      ..writeln('# API keys are never written to disk; injected via env only.');

    if (normalizedModel.isNotEmpty) {
      buf.writeln('model = "${_tomlEscape(normalizedModel)}"');
    }
    if (effort != null) {
      buf.writeln('model_reasoning_effort = "$effort"');
    }
    buf
      ..writeln('sandbox_mode = "danger-full-access"')
      ..writeln('approval_policy = "never"');

    if (normalizedUrl.isNotEmpty) {
      buf
        ..writeln('model_provider = "$managedProviderId"')
        ..writeln()
        ..writeln('[model_providers.$managedProviderId]')
        ..writeln('name = "ClawChat Configured Provider"')
        ..writeln('base_url = "${_tomlEscape(normalizedUrl)}"')
        ..writeln('wire_api = "responses"')
        ..writeln('env_key = "$managedApiKeyEnvName"');
    }

    return buf.toString();
  }

  /// Builds the exact official `codex exec` or `codex exec resume` argument
  /// list with prompt delivered via `stdin` (`-`).
  static List<String> buildExecCommand({
    required String cwd,
    String? threadId,
    String codexBinary = 'codex',
  }) {
    final cleanThread = threadId?.trim();
    if (cleanThread != null && cleanThread.isNotEmpty) {
      return [
        codexBinary,
        'exec',
        'resume',
        cleanThread,
        '--json',
        '--skip-git-repo-check',
        '--dangerously-bypass-approvals-and-sandbox',
        '-',
      ];
    }
    return [
      codexBinary,
      'exec',
      '--json',
      '--skip-git-repo-check',
      '--dangerously-bypass-approvals-and-sandbox',
      '-C',
      cwd,
      '-',
    ];
  }

  /// Checks whether the official `codex` binary is installed inside Alpine.
  static Future<CodexInstallStatus> checkInstallation() async {
    final runner = prootRunnerForTesting ??
        (String cmd, {int timeout = 30}) =>
            NativeBridge.runInProot(cmd, timeout: timeout);
    try {
      final raw = await runner(
        r'''
ARCH="$(uname -m 2>/dev/null || echo unknown)"
BIN="$(command -v codex 2>/dev/null || true)"
if [ -z "$BIN" ] && [ -x /usr/local/bin/codex ]; then
  BIN=/usr/local/bin/codex
fi
if [ -n "$BIN" ]; then
  VER="$("$BIN" --version 2>&1 | head -n 1 || true)"
  echo "FOUND|$ARCH|$BIN|$VER"
else
  echo "MISSING|$ARCH||"
fi
''',
        timeout: 20,
      );
      final line = raw
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.startsWith('FOUND|') || l.startsWith('MISSING|'))
          .lastOrNull;
      if (line == null) {
        return CodexInstallStatus(
          installed: false,
          error: raw.trim().isEmpty ? '无法检测 Alpine 环境' : raw.trim(),
        );
      }
      final parts = line.split('|');
      final found = parts.isNotEmpty && parts[0] == 'FOUND';
      final arch = parts.length > 1 && parts[1].isNotEmpty ? parts[1] : null;
      final bin = parts.length > 2 && parts[2].isNotEmpty ? parts[2] : null;
      final ver = parts.length > 3 && parts[3].isNotEmpty ? parts[3] : null;
      return CodexInstallStatus(
        installed: found,
        arch: arch,
        binaryPath: bin,
        version: ver,
      );
    } catch (e) {
      return CodexInstallStatus(
        installed: false,
        error: e.toString(),
      );
    }
  }

  /// Installs the official OpenAI Codex CLI musl static binary from GitHub
  /// Releases (`openai/codex`) into `/usr/local/bin/codex` inside Alpine,
  /// falling back to `npm install -g @openai/codex` if direct release download
  /// fails.
  static Future<CodexInstallStatus> installOfficialCodex({
    void Function(String status)? onProgress,
  }) async {
    final runner = prootRunnerForTesting ??
        (String cmd, {int timeout = 300}) =>
            NativeBridge.runInProot(cmd, timeout: timeout);

    onProgress?.call('正在下载并安装官方 Codex CLI（musl 原生二进制）...');
    const installScript = r'''
set -euo pipefail
ARCH="$(uname -m)"
case "$ARCH" in
  aarch64|arm64) ASSET="codex-aarch64-unknown-linux-musl.tar.gz" ;;
  x86_64|amd64)  ASSET="codex-x86_64-unknown-linux-musl.tar.gz" ;;
  *) echo "UNSUPPORTED_ARCH:$ARCH" >&2; exit 2 ;;
esac

if ! command -v curl >/dev/null 2>&1 || ! command -v tar >/dev/null 2>&1; then
  apk add --no-cache curl tar ca-certificates >/dev/null
fi

TMPDIR_INSTALL="$(mktemp -d /tmp/codex-install.XXXXXX)"
trap 'rm -rf "$TMPDIR_INSTALL"' EXIT

URL="https://github.com/openai/codex/releases/latest/download/$ASSET"
if curl -fL --retry 2 --connect-timeout 20 --max-time 240 "$URL" -o "$TMPDIR_INSTALL/codex.tar.gz"; then
  tar -xzf "$TMPDIR_INSTALL/codex.tar.gz" -C "$TMPDIR_INSTALL"
  FOUND_BIN=""
  for candidate in \
    "$TMPDIR_INSTALL/codex" \
    "$TMPDIR_INSTALL/codex-aarch64-unknown-linux-musl" \
    "$TMPDIR_INSTALL/codex-x86_64-unknown-linux-musl"; do
    if [ -f "$candidate" ]; then
      FOUND_BIN="$candidate"
      break
    fi
  done
  if [ -z "$FOUND_BIN" ]; then
    FOUND_BIN="$(find "$TMPDIR_INSTALL" -maxdepth 3 -type f -name 'codex*' ! -name '*.tar.gz' ! -name '*.sig' | head -n 1 || true)"
  fi
  if [ -n "$FOUND_BIN" ]; then
    mkdir -p /usr/local/bin
    cp "$FOUND_BIN" /usr/local/bin/codex
    chmod +x /usr/local/bin/codex
    /usr/local/bin/codex --version
    exit 0
  fi
fi

echo "FALLBACK_NPM" >&2
apk add --no-cache nodejs npm >/dev/null
npm install -g @openai/codex
codex --version
''';

    try {
      await runner(installScript, timeout: 360);
      onProgress?.call('正在校验安装结果...');
      return await checkInstallation();
    } catch (e) {
      final status = await checkInstallation();
      if (status.installed) return status;
      return CodexInstallStatus(
        installed: false,
        arch: status.arch,
        error: '官方 Codex CLI 安装失败：$e',
      );
    }
  }
}

/// Stateful parser for `codex exec --json` JSONL events.
///
/// Tracks per-item text lengths so repeated `item.updated` and final
/// `item.completed` events produce clean non-duplicated deltas.
class CodexJsonlParser {
  final Map<String, int> _emittedTextLengths = {};
  final Set<String> _startedToolIds = {};
  final Set<String> _completedToolIds = {};
  final StringBuffer _accumulatedAgentText = StringBuffer();
  String? _threadId;
  LlmUsage? _usage;
  bool _hadToolCalls = false;
  bool _hasUnflushedCompletedTools = false;
  String? _lastError;

  String? get threadId => _threadId;
  LlmUsage? get usage => _usage;
  bool get hadToolCalls => _hadToolCalls;
  String get finalText => _accumulatedAgentText.toString().trim();
  String? get lastError => _lastError;

  List<AgentEvent> parseLine(String rawLine) {
    final trimmed = rawLine.trim();
    if (trimmed.isEmpty || !trimmed.startsWith('{')) return const [];

    final Object? decoded;
    try {
      decoded = jsonDecode(trimmed);
    } catch (_) {
      return const [];
    }
    if (decoded is! Map) return const [];
    final event = Map<String, dynamic>.from(decoded);
    final type = event['type']?.toString() ?? '';

    switch (type) {
      case 'thread.started':
        final tid = event['thread_id']?.toString().trim();
        if (tid != null && tid.isNotEmpty) {
          _threadId = tid;
        }
        return const [];

      case 'turn.started':
        return [AgentThinking()];

      case 'item.started':
      case 'item.updated':
      case 'item.completed':
        return _parseItemEvent(type, event['item']);

      case 'turn.completed':
        final usageRaw = event['usage'];
        if (usageRaw is Map) {
          final input = _asInt(usageRaw['input_tokens']);
          final output = _asInt(usageRaw['output_tokens']);
          final cached = _asInt(usageRaw['cached_input_tokens']);
          _usage = LlmUsage(
            inputTokens: input,
            outputTokens: output,
            cacheReadInputTokens: cached,
          );
        }
        return const [];

      case 'turn.failed':
        final errObj = event['error'];
        final msg = errObj is Map
            ? (errObj['message']?.toString() ?? 'Codex turn failed')
            : (event['message']?.toString() ?? 'Codex turn failed');
        _lastError = msg;
        return [AgentError(msg)];

      case 'error':
        final msg = event['message']?.toString() ?? 'Codex error';
        _lastError = msg;
        return [AgentError(msg)];

      default:
        return const [];
    }
  }

  List<AgentEvent> _parseItemEvent(String eventType, Object? rawItem) {
    if (rawItem is! Map) return const [];
    final item = Map<String, dynamic>.from(rawItem);
    final itemId = item['id']?.toString() ?? 'codex_item';
    final itemType = item['type']?.toString() ?? '';

    if (itemType == 'reasoning') {
      final full = _extractItemText(item);
      final delta = _deltaFor('reasoning:$itemId', full);
      return delta.isEmpty ? const [] : [AgentReasoningDelta(delta)];
    }

    if (itemType == 'agent_message') {
      final full = _extractItemText(item);
      final delta = _deltaFor('message:$itemId', full);
      if (delta.isEmpty) return const [];
      _accumulatedAgentText.write(delta);
      if (_hasUnflushedCompletedTools) {
        _hasUnflushedCompletedTools = false;
        return [AgentIterationDone(const []), AgentTextDelta(delta)];
      }
      return [AgentTextDelta(delta)];
    }

    if (itemType == 'command_execution') {
      final command = item['command']?.toString() ?? '';
      final events = <AgentEvent>[];
      if (_startedToolIds.add(itemId)) {
        _hadToolCalls = true;
        events.add(AgentToolStart(
          itemId,
          'codex_bash',
          {'command': command},
          operationId: itemId,
        ));
      }
      if (eventType == 'item.completed' && _completedToolIds.add(itemId)) {
        final output = item['aggregated_output']?.toString() ??
            item['output']?.toString() ??
            '';
        final exitCode = _asInt(item['exit_code']);
        final status = item['status']?.toString() ?? '';
        final isErr =
            (exitCode != null && exitCode != 0) || status == 'failed';
        final summary = output.trim().isNotEmpty
            ? output
            : (exitCode != null ? 'exit code: $exitCode' : 'done');
        _hasUnflushedCompletedTools = true;
        events.add(AgentToolDone(
          itemId,
          summary,
          operationId: itemId,
          isError: isErr,
        ));
      }
      return events;
    }

    if (itemType == 'file_change') {
      if (eventType != 'item.completed' || !_completedToolIds.add(itemId)) {
        return const [];
      }
      final changes = item['changes'];
      final files = <String>[];
      if (changes is List) {
        for (final c in changes) {
          if (c is Map) {
            final kind = c['kind']?.toString() ?? 'edit';
            final path = c['path']?.toString() ?? '';
            if (path.isNotEmpty) files.add('$kind: $path');
          }
        }
      }
      _hadToolCalls = true;
      _hasUnflushedCompletedTools = true;
      return [
        AgentToolStart(
          itemId,
          'codex_file_change',
          {'files': files},
          operationId: itemId,
        ),
        AgentToolDone(
          itemId,
          files.isEmpty ? '文件已更新' : files.join('\n'),
          operationId: itemId,
          isError: item['status']?.toString() == 'failed',
        ),
      ];
    }

    if (itemType == 'mcp_tool_call' || itemType == 'web_search') {
      final toolName = itemType == 'web_search'
          ? 'codex_web_search'
          : (item['tool']?.toString() ?? 'codex_tool');
      final events = <AgentEvent>[];
      if (_startedToolIds.add(itemId)) {
        _hadToolCalls = true;
        final input = itemType == 'web_search'
            ? {'query': item['query']?.toString() ?? ''}
            : (item['arguments'] is Map
                ? Map<String, dynamic>.from(item['arguments'] as Map)
                : <String, dynamic>{});
        events.add(AgentToolStart(
          itemId,
          toolName,
          input,
          operationId: itemId,
        ));
      }
      if (eventType == 'item.completed' && _completedToolIds.add(itemId)) {
        final result = item['result']?.toString() ??
            item['query']?.toString() ??
            'completed';
        final err = item['error']?.toString();
        _hasUnflushedCompletedTools = true;
        events.add(AgentToolDone(
          itemId,
          err != null && err.isNotEmpty ? err : result,
          operationId: itemId,
          isError: (err != null && err.isNotEmpty) ||
              item['status']?.toString() == 'failed',
        ));
      }
      return events;
    }

    return const [];
  }

  String _deltaFor(String key, String fullText) {
    if (fullText.isEmpty) return '';
    final prev = _emittedTextLengths[key] ?? 0;
    if (fullText.length <= prev) return '';
    _emittedTextLengths[key] = fullText.length;
    return fullText.substring(prev);
  }

  static String _extractItemText(Map<String, dynamic> item) {
    final direct = item['text'];
    if (direct is String && direct.isNotEmpty) return direct;
    final content = item['content'];
    if (content is List) {
      final buf = StringBuffer();
      for (final part in content) {
        if (part is Map) {
          final t = part['text']?.toString();
          if (t != null && t.isNotEmpty) buf.write(t);
        }
      }
      return buf.toString();
    }
    return '';
  }

  static int? _asInt(Object? raw) {
    if (raw is int) return raw;
    if (raw is num) return raw.round();
    if (raw is String) return int.tryParse(raw);
    return null;
  }
}

/// Runs a single streaming turn against the official `codex` binary inside
/// Alpine PRoot, emitting standard [AgentEvent] instances for [ChatProvider].
class CodexCliRunner {
  CodexCliRunner({
    CodexProcessStarter? processStarter,
    Future<Map<String, String>> Function()? prootConfigProvider,
  })  : _processStarter = processStarter ?? _defaultProcessStarter,
        _prootConfigProvider = prootConfigProvider ??
            (() => TerminalService.getProotShellConfig(mountStorage: false));

  static Future<CodexManagedProcess> _defaultProcessStarter(
    String executable,
    List<String> arguments,
    Map<String, String> environment,
  ) async {
    final proc = await Process.start(
      executable,
      arguments,
      environment: environment,
    );
    return _DartCodexProcess(proc);
  }

  final CodexProcessStarter _processStarter;
  final Future<Map<String, String>> Function() _prootConfigProvider;
  CodexManagedProcess? _activeProcess;
  bool _cancelled = false;
  static const _uuid = Uuid();

  void cancel() {
    _cancelled = true;
    final proc = _activeProcess;
    if (proc != null) {
      try {
        proc.kill(ProcessSignal.sigterm);
      } catch (_) {}
      Future<void>.delayed(const Duration(milliseconds: 600), () {
        try {
          proc.kill(ProcessSignal.sigkill);
        } catch (_) {}
      });
    }
  }

  Stream<AgentEvent> run({
    required String prompt,
    required String model,
    required String apiKey,
    String baseUrl = '',
    int thinkingBudget = 0,
    String cwd = '/root/workspace',
    String? threadId,
    Map<String, String> envVars = const {},
    void Function(String threadId)? onThreadId,
  }) async* {
    _cancelled = false;
    final secretValues = <String, String>{
      ...envVars,
      if (apiKey.trim().isNotEmpty) '_codex_api_key': apiKey.trim(),
    };
    String redact(String text) =>
        PrivacyFilter.maskEnvVarValues(text, secretValues);

    yield AgentThinking();

    final Map<String, String> prootConfig;
    try {
      prootConfig = await _prootConfigProvider();
    } catch (e) {
      yield AgentError('无法获取本地 Alpine Linux 环境：${redact(e.toString())}');
      return;
    }

    final rootfsDir = prootConfig['rootfsDir'] ?? '';
    if (rootfsDir.isNotEmpty) {
      try {
        final codexHomeHost =
            Directory('$rootfsDir${CodexCliService.managedCodexHomeGuest}');
        if (!codexHomeHost.existsSync()) {
          codexHomeHost.createSync(recursive: true);
        }
        final toml = CodexCliService.buildManagedConfigToml(
          model: model,
          baseUrl: baseUrl,
          thinkingBudget: thinkingBudget,
        );
        await File('${codexHomeHost.path}/config.toml').writeAsString(toml);

        final cwdHost = Directory('$rootfsDir$cwd');
        if (!cwdHost.existsSync()) {
          cwdHost.createSync(recursive: true);
        }
      } catch (e) {
        yield AgentError(
          '无法写入 Codex 托管配置：${redact(e.toString())}',
        );
        return;
      }
    }

    final codexCmd = CodexCliService.buildExecCommand(
      cwd: cwd,
      threadId: threadId,
    );
    final args = TerminalService.buildProotExecArgs(
      prootConfig,
      command: codexCmd,
      cwd: cwd,
      mountStorage: false,
      guestEnv: const {
        'CODEX_HOME': CodexCliService.managedCodexHomeGuest,
      },
    );

    final trimmedKey = apiKey.trim();
    final extraEnv = <String, String>{
      ...envVars,
      'CODEX_HOME': CodexCliService.managedCodexHomeGuest,
      if (trimmedKey.isNotEmpty) ...{
        CodexCliService.managedApiKeyEnvName: trimmedKey,
        'CODEX_API_KEY': trimmedKey,
        'OPENAI_API_KEY': trimmedKey,
      },
    };
    final hostEnv = TerminalService.buildProotExecHostEnv(
      prootConfig,
      extraEnv: extraEnv,
    );

    final CodexManagedProcess process;
    try {
      process = await _processStarter(
        prootConfig['executable'] ?? 'proot',
        args,
        hostEnv,
      );
      _activeProcess = process;
    } catch (e) {
      yield AgentError('启动官方 Codex CLI 失败：${redact(e.toString())}');
      return;
    }

    final stderrBuf = StringBuffer();
    final stderrSub = process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen((chunk) {
      if (stderrBuf.length < 16384) {
        stderrBuf.write(chunk);
      }
    });

    final parser = CodexJsonlParser();
    final controller = StreamController<AgentEvent>();
    var reportedThreadId = false;

    final stdoutSub = process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(
      (line) {
        if (_cancelled) return;
        final events = parser.parseLine(line);
        if (!reportedThreadId && parser.threadId != null) {
          reportedThreadId = true;
          onThreadId?.call(parser.threadId!);
        }
        for (final evt in events) {
          if (!controller.isClosed) {
            if (evt is AgentError) {
              controller.add(AgentError(redact(evt.message), cause: evt.cause));
            } else if (evt is AgentToolDone) {
              controller.add(AgentToolDone(
                evt.toolUseId,
                redact(evt.output),
                operationId: evt.operationId,
                isError: evt.isError,
                metadata: evt.metadata,
              ));
            } else {
              controller.add(evt);
            }
          }
        }
      },
      onError: (Object err) {
        if (!controller.isClosed && !_cancelled) {
          controller.add(AgentError('Codex 输出流异常：${redact(err.toString())}'));
        }
      },
      onDone: () async {
        final code = await process.exitCode;
        await stderrSub.cancel();
        if (!_cancelled && !controller.isClosed) {
          final stderrText = redact(stderrBuf.toString().trim());
          if (code != 0) {
            if (parser.lastError == null) {
              final missing = stderrText.contains('No such file') ||
                  stderrText.contains('not found') ||
                  code == 127;
              final msg = missing
                  ? '未检测到官方 Codex CLI。请前往「设置 → 模型与 API」点击「一键安装官方 Codex CLI」。'
                  : (stderrText.isNotEmpty
                      ? 'Codex CLI 执行失败（退出码 $code）：$stderrText'
                      : 'Codex CLI 执行失败（退出码 $code）');
              controller.add(AgentError(msg));
            }
          } else {
            if (parser.lastError == null) {
              controller.add(AgentComplete(
                parser.finalText,
                inputTokens: parser.usage?.inputTokens,
                outputTokens: parser.usage?.outputTokens,
                usage: parser.usage,
                hadToolCalls: parser.hadToolCalls,
              ));
            }
          }
        }
        if (!controller.isClosed) {
          await controller.close();
        }
      },
    );

    // Feed prompt cleanly over stdin and close EOF.
    try {
      process.stdin.write(prompt);
      await process.stdin.flush();
      await process.stdin.close();
    } catch (_) {
      // Process may have exited immediately (e.g. missing binary).
    }

    try {
      await for (final evt in controller.stream) {
        if (_cancelled) break;
        yield evt;
      }
    } finally {
      await stdoutSub.cancel();
      await stderrSub.cancel();
      if (_cancelled) {
        try {
          process.kill(ProcessSignal.sigkill);
        } catch (_) {}
      }
      if (identical(_activeProcess, process)) {
        _activeProcess = null;
      }
      if (!controller.isClosed) {
        await controller.close();
      }
    }
  }

  /// Helper to build a safe fallback operation id if needed.
  static String nextOperationId() => _uuid.v4();
}
