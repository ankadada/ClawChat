import 'dart:async';

enum ToolRisk {
  safe,
  moderate,
  dangerous,
}

class ToolApprovalRequest {
  final String toolName;
  final Map<String, dynamic> arguments;
  final ToolRisk risk;
  final String? runAttemptId;
  final String operationId;

  const ToolApprovalRequest({
    required this.toolName,
    required this.arguments,
    required this.risk,
    required this.operationId,
    this.runAttemptId,
  });
}

typedef ToolApprovalCallback = FutureOr<bool> Function(
  ToolApprovalRequest request,
);

typedef ToolAdditionalDenyCheck = ToolDenyDecision? Function(
  ToolApprovalRequest request,
);

class ToolDenyDecision {
  final String ruleType;
  final String ruleId;
  final String message;

  const ToolDenyDecision({
    required this.ruleType,
    required this.ruleId,
    required this.message,
  });
}

class ToolPolicy {
  static final RegExp _unsafeShellOperatorPattern = RegExp(
    r'&&|\|\||[;|`<>]|\$\(|\r|\n',
  );
  static final RegExp _safePrefixTokenPattern = RegExp(r'^[a-zA-Z0-9._/-]+$');
  static const Set<String> _neverAutoAllowPrefixes = {
    'rm',
    'sh',
    'bash',
    'ash',
    'dash',
    'zsh',
    'eval',
    'exec',
    'curl',
    'wget',
    'nc',
    'ncat',
    'dd',
    'mkfs',
    'chmod',
    'chown',
    'su',
    'sudo',
    'kill',
    'killall',
    'pkill',
    'reboot',
    'shutdown',
  };

  final Set<ToolRisk> approvalRequiredFor;
  final ToolApprovalCallback? onApprovalRequired;
  final Set<String> deniedToolNames;
  final List<String> bashCommandDenyPatterns;
  final List<String> bashCommandAllowPrefixes;
  final ToolAdditionalDenyCheck? additionalDenyCheck;

  const ToolPolicy({
    this.approvalRequiredFor = const {ToolRisk.moderate, ToolRisk.dangerous},
    this.onApprovalRequired,
    this.deniedToolNames = const {},
    this.bashCommandDenyPatterns = const [],
    this.bashCommandAllowPrefixes = const [],
    this.additionalDenyCheck,
  });

  /// Extracts the leading executable token for a *single simple shell command*
  /// so users can safely allowlist routine prefixes (e.g. `git`, `ls`, `pytest`)
  /// without ever matching chained/piped/redirected commands or dangerous bins.
  static String? extractSafeBashPrefix(String command) {
    final trimmed = command.trim();
    if (trimmed.isEmpty) return null;
    if (_unsafeShellOperatorPattern.hasMatch(trimmed)) return null;
    final parts = trimmed.split(RegExp(r'\s+'));
    if (parts.isEmpty) return null;
    var token = parts.first;
    if (token.contains('=')) return null;
    if (token.startsWith('./') || token.startsWith('/')) {
      final base = token.split('/').last;
      if (base.isEmpty) return null;
      token = base;
    }
    if (!_safePrefixTokenPattern.hasMatch(token)) return null;
    if (_neverAutoAllowPrefixes.contains(token.toLowerCase())) return null;
    return token;
  }

  /// Returns true when [command] is a single simple shell command whose leading
  /// executable matches one of [allowPrefixes].
  static bool isCommandAllowedByPrefix(
    String command,
    List<String> allowPrefixes,
  ) {
    if (allowPrefixes.isEmpty) return false;
    final prefix = extractSafeBashPrefix(command);
    if (prefix == null) return false;
    final trimmed = command.trim();
    for (final rawRule in allowPrefixes) {
      final rule = rawRule.trim();
      if (rule.isEmpty) continue;
      if (_unsafeShellOperatorPattern.hasMatch(rule)) continue;
      if (_neverAutoAllowPrefixes.contains(rule.split(RegExp(r'\s+')).first.toLowerCase())) {
        continue;
      }
      if (rule == prefix) return true;
      if (trimmed == rule || trimmed.startsWith('$rule ')) {
        return true;
      }
    }
    return false;
  }

  bool requiresApproval(ToolRisk risk) => approvalRequiredFor.contains(risk);

  ToolDenyDecision? denyFor(ToolApprovalRequest request) {
    if (deniedToolNames.contains(request.toolName)) {
      return ToolDenyDecision(
        ruleType: 'tool',
        ruleId: 'tool:${request.toolName}',
        message: 'Tool blocked by safety settings.',
      );
    }
    final command = _shellLikeCommand(request);
    if (command != null && command.isNotEmpty) {
      for (var i = 0; i < bashCommandDenyPatterns.length; i++) {
        if (_matchesBashDenyPattern(command, bashCommandDenyPatterns[i])) {
          return ToolDenyDecision(
            ruleType: 'bash_pattern',
            ruleId: 'bash_pattern_${i + 1}',
            message: 'Bash command blocked by safety settings.',
          );
        }
      }
    }
    return additionalDenyCheck?.call(request);
  }

  Future<bool> approve(ToolApprovalRequest request) async {
    // Deny rules and untrusted-data policy always beat any allowlist.
    if (denyFor(request) != null) return false;
    if (!requiresApproval(request.risk)) return true;

    final command = _shellLikeCommand(request);
    if (command != null &&
        isCommandAllowedByPrefix(command, bashCommandAllowPrefixes)) {
      return true;
    }

    final callback = onApprovalRequired;
    if (callback == null) return false;

    return callback(request);
  }

  bool _matchesBashDenyPattern(String command, String pattern) {
    final normalizedPattern = pattern.trim();
    if (normalizedPattern.isEmpty) return false;
    try {
      return RegExp(normalizedPattern, caseSensitive: false).hasMatch(command);
    } on FormatException {
      return command.toLowerCase().contains(normalizedPattern.toLowerCase());
    }
  }

  String? _shellLikeCommand(ToolApprovalRequest request) {
    if (request.toolName == 'bash') {
      final command = request.arguments['command'];
      return command is String ? command : null;
    }
    return null;
  }
}
