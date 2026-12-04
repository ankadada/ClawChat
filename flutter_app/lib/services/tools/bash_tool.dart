import 'dart:async';

import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import '../../models/chat_models.dart';
import '../../models/workspace.dart';
import '../native_bridge.dart';
import '../preferences_service.dart';
import 'tool_result_formatter.dart';
import 'tool_registry.dart';
import 'untrusted_data_policy.dart';

enum LarkCliCredentialScopeFailure {
  storeUnavailable,
  missingConfiguredCredentials,
  invalidConfiguredCredentials,
}

class LarkCliCredentialScopeException implements Exception {
  const LarkCliCredentialScopeException(this.reason);

  final LarkCliCredentialScopeFailure reason;

  String get wireReason => switch (reason) {
        LarkCliCredentialScopeFailure.storeUnavailable =>
          'LARK_CREDENTIAL_STORE_UNAVAILABLE',
        LarkCliCredentialScopeFailure.missingConfiguredCredentials =>
          'LARK_CREDENTIALS_MISSING',
        LarkCliCredentialScopeFailure.invalidConfiguredCredentials =>
          'LARK_CREDENTIALS_INVALID',
      };

  @override
  String toString() => wireReason;
}

class BashTool extends Tool {
  BashTool({
    PreferencesService? prefs,
    String? workingDir,
    Future<Map<String, String>> Function()? larkCredentialLoader,
    Future<Map<String, String>> Function()? skillEnvLoader,
  })  : _prefs = prefs,
        _workingDir = WorkspaceMetadata.validateRootPath(workingDir) ??
            kDefaultWorkspaceRoot,
        _larkCredentialLoader =
            larkCredentialLoader ?? _loadConfiguredLarkCredentials,
        _skillEnvLoader = skillEnvLoader ?? _loadConfiguredSkillEnvVars;

  final PreferencesService? _prefs;
  final String _workingDir;
  final Future<Map<String, String>> Function() _larkCredentialLoader;
  final Future<Map<String, String>> Function() _skillEnvLoader;

  static final RegExp _envNamePattern = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');
  static const int _maxSkillEnvNames = 20;
  static const Set<String> _protectedSkillEnvNames = {
    'HOME',
    'USER',
    'PATH',
    'SHELL',
    'TERM',
    'TMPDIR',
    'LANG',
    'COLUMNS',
    'LINES',
    'LD_LIBRARY_PATH',
    'PROOT_TMP_DIR',
    'PROOT_LOADER',
    'PROOT_LOADER_32',
    'OPENAI_API_KEY',
    'CODEX_API_KEY',
    'LARKSUITE_CLI_APP_ID',
    'LARKSUITE_CLI_APP_SECRET',
  };

  @override
  String get name => 'bash';

  @override
  bool get isMutating => true;

  @override
  String summarize(Map<String, dynamic> input) {
    final cmd = input['command']?.toString().trim() ?? '';
    if (cmd.isEmpty) return '执行命令';
    final firstLine = cmd.split('\n').first.trim();
    return firstLine.length > 60 ? '${firstLine.substring(0, 60)}...' : firstLine;
  }

  @override
  String get description =>
      'Execute a shell command in the Alpine Linux environment. '
      'Commands run inside a proot container with $_workingDir as the default directory. '
      '${_prefs?.mountSharedStorage == true ? 'Shared Android storage is mounted at /sdcard for agent commands (user opted in). ' : 'Shared Android storage is not mounted for agent commands. '}'
      'Use this for file operations, running scripts, installing packages, etc. '
      'Set background_continuation to true only when the command must survive an external browser or app-background handoff. '
      'Set lark_cli_credentials to true only for an approved lark-cli/Feishu integration call; it is false by default and never inferred from command text. '
      'Pass env_names (e.g. ["GITHUB_TOKEN"]) ONLY when a skill or API command requires specific user-configured environment variables from Settings; omitted by default so generic commands stay secret-free. '
      'Sensitive-file blocking is defense-in-depth only and must not be treated as a complete sandbox.';

  @override
  Map<String, dynamic> get inputSchema => {
        'type': 'object',
        'properties': {
          'command': {
            'type': 'string',
            'description': 'The bash command to execute',
          },
          'timeout': {
            'type': 'integer',
            'description': 'Timeout in seconds (default: 120)',
          },
          'background_continuation': {
            'type': 'boolean',
            'description':
                'Opt in to durable background continuation for an external browser or app-background handoff (default: false)',
          },
          'lark_cli_credentials': {
            'type': 'boolean',
            'description':
                'Explicitly scope configured Feishu/Lark credentials to this lark-cli invocation (default: false)',
          },
          'env_names': {
            'type': 'array',
            'items': {'type': 'string'},
            'description':
                'Optional list of configured environment variable names to inject strictly for this skill/command invocation',
          },
        },
        'required': ['command'],
      };

  // NOTE: This blocklist is defense-in-depth only, NOT a complete security
  // solution. Determined attackers can bypass these patterns through encoding,
  // obfuscation, or other creative means. Do not rely on this as the sole
  // security control. A proper solution requires user confirmation for
  // sensitive operations.
  static final _blockedPatterns = RegExp(
    r'rm\s+(-[a-zA-Z]*f[a-zA-Z]*\s+)?/(?!root/workspace/)'
    r'|'
    r'mkfs\s|'
    r'dd\s+if=/dev/|'
    r':\s*\(\s*\)\s*\{[^}]*\|[^}]*\}|'
    r'>\s*/dev/sd|'
    r'chmod\s+-R\s+777\s+/|'
    r'wget\s.*\|\s*sh|'
    r'curl\s.*\|\s*(ba)?sh|'
    r'nc\s+-l|'
    r'python.*-c.*import\s+os|'
    r'eval\s*\(|'
    r'exec\s*>/dev/tcp|'
    r'base64\s+(-d|--decode).*\|\s*(sh|bash)|' // base64 decode piped to shell
    r'python[23]?\s+-c\s|'
    r'perl\s+-e\s|'
    r'ruby\s+-e\s|'
    r'node\s+-e\s|'
    r'php\s+-r\s|'
    r'\bsource\s+/dev/tcp|'
    r'\.\s+/dev/tcp|'
    r'bash\s+-i\s|'
    r'\beval\s|' // eval command (shell built-in)
    r'printf\s.*\|\s*(sh|bash)\b|' // printf piped to shell
    r'echo\s.*\|\s*(sh|bash)\b', // echo piped to shell
    caseSensitive: false,
  );

  static final _blockedCommands = RegExp(
    r'(?:^|;\s*|&&\s*|\|\|\s*|\|\s*|`\s*|\$\()\s*'
    r'(rm\s+-[a-zA-Z]*rf?\s+/|rm\s+/\s|reboot|shutdown|init\s+0|'
    r'halt|poweroff|mkfs|fdisk|parted|'
    r'iptables\s+-F|'
    r'passwd\s|userdel|groupdel|'
    r'kill\s+-9\s+1\b)',
    caseSensitive: false,
  );

  static final _sensitiveFiles = RegExp(
    r'\b(cat|less|more|head|tail|grep|egrep|fgrep|rg|awk|sed|od|xxd|strings)\b'
    r'[^\n;&|]*'
    r'((^|[\s/=])\.env(\b|[.*?[\]{}-])|/etc/shadow|/etc/passwd|'
    r'\.ssh/|id_rsa\b|id_ed25519\b|\.gnupg/|\.aws/credentials|'
    r'\.netrc\b|\.(pem|key)\b|'
    r'(^|[\s/=])\.(secret|secrets|credential|credentials)(\b|[./])|'
    r'(^|[\s/=])(secret|secrets|credential|credentials)\.(json|env|pem|key)\b)'
    r'|'
    r'\b(cp|mv|install|dd|tar|zip|unzip|base64)\b'
    r'[^\n;&|]*'
    r'((^|[\s/=])\.env(\b|[.*?[\]{}-])|/etc/shadow|/etc/passwd|'
    r'\.ssh/|id_rsa\b|id_ed25519\b|\.gnupg/|\.aws/credentials|'
    r'\.netrc\b|\.(pem|key)\b|'
    r'(^|[\s/=])\.(secret|secrets|credential|credentials)(\b|[./])|'
    r'(^|[\s/=])(secret|secrets|credential|credentials)\.(json|env|pem|key)\b)',
    caseSensitive: false,
  );

  bool _isCommandBlocked(String command) {
    final normalized = command.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (_blockedPatterns.hasMatch(normalized)) return true;
    if (_blockedCommands.hasMatch(normalized)) return true;
    if (_sensitiveFiles.hasMatch(normalized)) return true;
    return false;
  }

  @override
  Future<String> execute(Map<String, dynamic> input) async {
    return _execute(
      input,
      sessionId: 'standalone-bash',
      operationId: const Uuid().v4(),
    );
  }

  @override
  Future<String> executeWithContext(
    Map<String, dynamic> input, {
    String? sessionId,
  }) {
    return _execute(
      input,
      sessionId: sessionId ?? 'standalone-bash',
      operationId: const Uuid().v4(),
    );
  }

  @override
  Future<ToolResultPayload> executeResultWithOperationAndCancellation(
    Map<String, dynamic> input, {
    String? sessionId,
    required String operationId,
    required ToolCancellationSignal cancellationSignal,
    RunTaintSet? runTaintSet,
  }) async {
    final output = await _execute(
      input,
      sessionId: sessionId ?? 'standalone-bash',
      operationId: operationId,
      cancellationSignal: cancellationSignal,
    );
    return ToolResultFormatter.format(
      toolName: name,
      input: input,
      output: output,
      isError: output.startsWith('Error:'),
    );
  }

  Future<String> _execute(
    Map<String, dynamic> input, {
    required String sessionId,
    required String operationId,
    ToolCancellationSignal? cancellationSignal,
  }) async {
    final command = input['command'] as String;
    final timeout = (input['timeout'] as num?)?.toInt() ?? 120;
    final backgroundContinuationValue = input['background_continuation'];
    if (backgroundContinuationValue != null &&
        backgroundContinuationValue is! bool) {
      return 'Error: background_continuation must be a boolean.';
    }
    final backgroundContinuation = backgroundContinuationValue == true;
    final larkCredentialScopeValue = input['lark_cli_credentials'];
    if (larkCredentialScopeValue != null && larkCredentialScopeValue is! bool) {
      return 'Error: lark_cli_credentials must be a boolean.';
    }
    final larkCredentialScope = larkCredentialScopeValue == true;

    final rawEnvNames = input['env_names'];
    final requestedEnvNames = <String>[];
    if (rawEnvNames != null) {
      if (rawEnvNames is! List) {
        return 'Error: env_names must be a list of environment variable names.';
      }
      if (rawEnvNames.length > _maxSkillEnvNames) {
        return 'Error: env_names cannot exceed $_maxSkillEnvNames variables per call.';
      }
      for (final item in rawEnvNames) {
        if (item is! String) {
          return 'Error: env_names entries must be strings.';
        }
        final trimmed = item.trim();
        if (trimmed.isEmpty ||
            trimmed.length > 128 ||
            !_envNamePattern.hasMatch(trimmed)) {
          return 'Error: invalid environment variable name "$trimmed".';
        }
        final upper = trimmed.toUpperCase();
        if (_protectedSkillEnvNames.contains(upper) ||
            upper.startsWith('PROOT_') ||
            upper.startsWith('CLAWCHAT_')) {
          return 'Error: $trimmed is a protected environment variable and cannot be injected via env_names.';
        }
        if (!requestedEnvNames.contains(trimmed)) {
          requestedEnvNames.add(trimmed);
        }
      }
    }

    if (timeout < 1 || timeout > 12 * 60 * 60) {
      return 'Error: Timeout must be between 1 and 43200 seconds.';
    }

    // Command length limit to prevent abuse
    if (command.length > 10000) {
      return 'Error: Command too long (${command.length} chars, max 10000).';
    }

    if (_isCommandBlocked(command)) {
      return 'Error: Command blocked for security reasons. '
          'Potentially dangerous commands (rm -rf /, mkfs, dd, fork bombs, etc.) are not allowed.';
    }

    // Prepend workspace cd for commands that don't explicitly set their own directory
    final quotedWorkingDir = _workingDir == kDefaultWorkspaceRoot
        ? _workingDir
        : "'${_workingDir.replaceAll("'", "'\\''")}'";
    final cdPrefix = command.trimLeft().startsWith('cd ')
        ? ''
        : (_workingDir == kDefaultWorkspaceRoot
            ? 'cd $quotedWorkingDir 2>/dev/null; '
            : 'mkdir -p $quotedWorkingDir 2>/dev/null; cd $quotedWorkingDir 2>/dev/null; ');
    // Generic commands remain secret-free. Only explicit scopes
    // (`lark_cli_credentials` or `env_names`) pass configured values via
    // ephemeral process environment variables.
    final effectiveCommand = '$cdPrefix$command';

    cancellationSignal?.throwIfCancellationRequested();
    final scopedEnvironment = <String, String>{};
    final skillEnvironment = <String, String>{};
    try {
      if (larkCredentialScope) {
        try {
          scopedEnvironment.addAll(await _larkCredentialLoader());
        } on LarkCliCredentialScopeException {
          rethrow;
        } catch (_) {
          throw const LarkCliCredentialScopeException(
            LarkCliCredentialScopeFailure.storeUnavailable,
          );
        }
      }
      if (requestedEnvNames.isNotEmpty) {
        final configured = await _skillEnvLoader();
        try {
          final missing = <String>[];
          for (final name in requestedEnvNames) {
            final value = configured[name];
            if (value == null || value.isEmpty) {
              missing.add(name);
              continue;
            }
            if (!_validCredentialValue(value, maxLength: 8192)) {
              return 'Error: configured environment variable "$name" contains invalid control characters or exceeds length limit.';
            }
            skillEnvironment[name] = value;
          }
          if (missing.isNotEmpty) {
            return 'Error: 环境变量 ${missing.join(', ')} 未配置，请在「设置 → 本地 Skills → 环境变量与密钥」中添加。';
          }
        } finally {
          configured.clear();
        }
      }
      cancellationSignal?.throwIfCancellationRequested();
      var settled = false;
      if (cancellationSignal != null) {
        unawaited(cancellationSignal.whenCancelled.then((_) async {
          if (settled) return;
          try {
            await NativeBridge.cancelProotOperation(
              operationId: operationId,
              sessionId: sessionId,
              requireBackgroundContinuation: backgroundContinuation,
            );
          } catch (_) {
            // The native command completion remains the source of truth.
          }
        }));
      }
      try {
        final output = await NativeBridge.runInProot(
          effectiveCommand,
          timeout: timeout,
          mountStorage: _prefs?.mountSharedStorage == true,
          operationId: operationId,
          continuationSessionId: backgroundContinuation ? sessionId : null,
          requireBackgroundContinuation: backgroundContinuation,
          larkCliCredentialScope: larkCredentialScope,
          scopedEnvironment: scopedEnvironment,
          skillEnvironment: skillEnvironment,
        );
        settled = true;
        if (cancellationSignal?.isCancellationRequested == true) {
          throw const ToolExecutionCancelledException(
            sideEffectsPrevented: false,
          );
        }
        if (output.length > 50000) {
          return '${output.substring(0, 50000)}\n\n'
              '[Output truncated, original length: ${output.length} chars]';
        }
        return output;
      } on ToolExecutionCancelledException {
        rethrow;
      } catch (e) {
        settled = true;
        if (cancellationSignal?.isCancellationRequested == true) {
          throw const ToolExecutionCancelledException(
            sideEffectsPrevented: false,
          );
        }
        final credentialReason = _credentialScopeFailureReason(e);
        if (credentialReason != null) {
          return 'Error: lark-cli credential scope unavailable: $credentialReason';
        }
        final continuationReason = _continuationFailureReason(e);
        if (continuationReason != null) {
          return 'Error: command continuation not started: $continuationReason';
        }
        return 'Error: $e';
      } finally {
        settled = true;
      }
    } on LarkCliCredentialScopeException catch (error) {
      return 'Error: lark-cli credential scope unavailable: ${error.wireReason}';
    } finally {
      scopedEnvironment.clear();
      skillEnvironment.clear();
    }
  }

  static Future<Map<String, String>> _loadConfiguredSkillEnvVars() async {
    final preferences = PreferencesService();
    await preferences.init();
    return preferences.envVars;
  }

  static Future<Map<String, String>> _loadConfiguredLarkCredentials() async {
    final preferences = PreferencesService();
    Map<String, String> configured = {};
    try {
      await preferences.init();
      configured = preferences.envVars;
    } catch (_) {
      throw const LarkCliCredentialScopeException(
        LarkCliCredentialScopeFailure.storeUnavailable,
      );
    }
    try {
      final appId = configured['FEISHU_APP_ID']?.trim();
      final appSecret = configured['FEISHU_APP_SECRET']?.trim();
      if (appId == null ||
          appSecret == null ||
          appId.isEmpty ||
          appSecret.isEmpty) {
        throw const LarkCliCredentialScopeException(
          LarkCliCredentialScopeFailure.missingConfiguredCredentials,
        );
      }
      if (!_validCredentialValue(appId, maxLength: 256) ||
          !_validCredentialValue(appSecret, maxLength: 512)) {
        throw const LarkCliCredentialScopeException(
          LarkCliCredentialScopeFailure.invalidConfiguredCredentials,
        );
      }
      return <String, String>{
        'LARKSUITE_CLI_APP_ID': appId,
        'LARKSUITE_CLI_APP_SECRET': appSecret,
      };
    } finally {
      configured.clear();
    }
  }

  static bool _validCredentialValue(String value, {required int maxLength}) {
    if (value.isEmpty || value.length > maxLength) return false;
    return !value.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f);
  }

  String? _continuationFailureReason(Object error) {
    if (error is! PlatformException) return null;
    final details = error.details;
    final reason = details is Map ? details['reason'] : null;
    if (reason == 'SERVICE_NOT_READY') return 'SERVICE_NOT_READY';
    return error.code == 'PROOT_SERVICE_NOT_READY' ? 'SERVICE_NOT_READY' : null;
  }

  String? _credentialScopeFailureReason(Object error) {
    if (error is! PlatformException) return null;
    const allowed = <String>{
      'LARK_CREDENTIAL_SCOPE_INVALID',
      'LARK_CREDENTIAL_STORE_UNAVAILABLE',
      'LARK_CREDENTIALS_MISSING',
      'LARK_CREDENTIALS_INVALID',
    };
    final details = error.details;
    final reason = details is Map ? details['reason'] : null;
    if (reason is String && allowed.contains(reason)) return reason;
    return error.code == 'PROOT_LARK_CREDENTIAL_SCOPE_INVALID'
        ? 'LARK_CREDENTIAL_SCOPE_INVALID'
        : null;
  }
}
