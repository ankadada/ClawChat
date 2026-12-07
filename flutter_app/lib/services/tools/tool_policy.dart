import 'dart:async';

enum ToolRisk {
  safe,
  moderate,
  dangerous,
}

enum AgentMode {
  action,
  plan,
}

class ToolApprovalPreview {
  final String title;
  final String detail;
  final String? diff;

  const ToolApprovalPreview({
    required this.title,
    required this.detail,
    this.diff,
  });
}

class ToolApprovalRequest {
  final String toolName;
  final Map<String, dynamic> arguments;
  final ToolRisk risk;
  final String? runAttemptId;
  final String operationId;
  final ToolApprovalPreview? preview;
  final bool forcePromptOnce;

  const ToolApprovalRequest({
    required this.toolName,
    required this.arguments,
    required this.risk,
    required this.operationId,
    this.runAttemptId,
    this.preview,
    this.forcePromptOnce = false,
  });

  ToolApprovalRequest copyWith({
    ToolApprovalPreview? preview,
    bool? forcePromptOnce,
  }) {
    return ToolApprovalRequest(
      toolName: toolName,
      arguments: arguments,
      risk: risk,
      operationId: operationId,
      runAttemptId: runAttemptId,
      preview: preview ?? this.preview,
      forcePromptOnce: forcePromptOnce ?? this.forcePromptOnce,
    );
  }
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

class _BashCommandSegment {
  final String text;
  final String? precedingOperator; // null, '&&', or '|'

  const _BashCommandSegment(this.text, this.precedingOperator);
}

class ToolPolicy {
  static final RegExp _unsafeShellOperatorPattern = RegExp(
    r'&&|\|\||[;|&`<>]|\$\(|\r|\n',
  );
  static final RegExp _safePrefixTokenPattern = RegExp(r'^[a-zA-Z0-9._/-]+$');
  static const Set<String> _safePipeFilterBins = {
    'head',
    'tail',
    'wc',
    'cut',
    'tr',
    'grep',
    'egrep',
    'fgrep',
    'rg',
    'nl',
    'cat',
    'column',
    'jq',
  };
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
  final AgentMode agentMode;

  const ToolPolicy({
    this.approvalRequiredFor = const {ToolRisk.moderate, ToolRisk.dangerous},
    this.onApprovalRequired,
    this.deniedToolNames = const {},
    this.bashCommandDenyPatterns = const [],
    this.bashCommandAllowPrefixes = const [],
    this.additionalDenyCheck,
    this.agentMode = AgentMode.action,
  });

  bool isBlockedByMode({required bool isMutating}) {
    return agentMode == AgentMode.plan && isMutating;
  }

  /// Extracts the leading executable token for a *single simple shell command*
  /// so users can safely allowlist routine prefixes (e.g. `git`, `ls`, `pytest`)
  /// without ever matching chained/piped/redirected commands or dangerous bins.
  static String? extractSafeBashPrefix(String command) {
    final trimmed = command.trim();
    if (trimmed.isEmpty) return null;
    if (_unsafeShellOperatorPattern.hasMatch(trimmed)) return null;
    return _extractSegmentExecutable(trimmed);
  }

  /// Extracts a safe executable prefix for the approval banner's "始终允许"
  /// action. Supports either a single simple command or a safe compound command
  /// combining leading `cd <dir> &&`, `2>&1`, and read-only pipe filters
  /// (e.g. `cd /root/workspace && python3 run.py 2>&1 | head -n 50` → `python3`).
  static String? extractAllowableBashPrefix(String command) {
    final segments = _splitSafeCompoundCommand(command);
    if (segments == null || segments.isEmpty) return null;

    final primaryBins = <String>{};
    for (var i = 0; i < segments.length; i++) {
      final segment = segments[i];
      final bin = _extractSegmentExecutable(segment.text);
      if (bin == null) return null;
      if (i == 0 && bin == 'cd' && segments.length > 1) {
        continue;
      }
      if (segment.precedingOperator == '|' &&
          _safePipeFilterBins.contains(bin)) {
        continue;
      }
      primaryBins.add(bin);
    }
    return primaryBins.length == 1 ? primaryBins.first : null;
  }

  /// Returns true when [command] is either a single simple command or a safe
  /// compound command (`cd ... &&`, `2>&1`, read-only pipe filters) whose
  /// executable segments are covered by [allowPrefixes].
  static bool isCommandAllowedByPrefix(
    String command,
    List<String> allowPrefixes,
  ) {
    if (allowPrefixes.isEmpty) return false;
    final segments = _splitSafeCompoundCommand(command);
    if (segments == null || segments.isEmpty) return false;

    var matchedUserRule = false;
    for (var i = 0; i < segments.length; i++) {
      final segment = segments[i];
      final bin = _extractSegmentExecutable(segment.text);
      if (bin == null) return false;

      if (_matchesAllowPrefixes(segment.text, bin, allowPrefixes)) {
        matchedUserRule = true;
        continue;
      }
      if (i == 0 && bin == 'cd' && segments.length > 1) {
        continue;
      }
      if (segment.precedingOperator == '|' &&
          _safePipeFilterBins.contains(bin)) {
        continue;
      }
      return false;
    }
    return matchedUserRule;
  }

  static String? _extractSegmentExecutable(String segment) {
    final trimmed = segment.trim();
    if (trimmed.isEmpty) return null;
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

  static bool _matchesAllowPrefixes(
    String trimmedSegment,
    String bin,
    List<String> allowPrefixes,
  ) {
    for (final rawRule in allowPrefixes) {
      final rule = rawRule.trim();
      if (rule.isEmpty) continue;
      if (_unsafeShellOperatorPattern.hasMatch(rule)) continue;
      final ruleHead = rule.split(RegExp(r'\s+')).first.toLowerCase();
      if (_neverAutoAllowPrefixes.contains(ruleHead)) continue;
      if (rule == bin) return true;
      if (trimmedSegment == rule || trimmedSegment.startsWith('$rule ')) {
        return true;
      }
    }
    return false;
  }

  /// Splits [command] on top-level `&&` and `|` while stripping standalone
  /// `2>&1` tokens. Rejects newlines, backticks, `$(`, `;`, `||`, single `&`,
  /// file redirections (`<`, `>`), unquoted subshells (`(`, `)`), and
  /// unbalanced quotes.
  static List<_BashCommandSegment>? _splitSafeCompoundCommand(String command) {
    final trimmed = command.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.contains('\n') ||
        trimmed.contains('\r') ||
        trimmed.contains('`') ||
        trimmed.contains(r'$(')) {
      return null;
    }

    final segments = <_BashCommandSegment>[];
    final current = StringBuffer();
    String? pendingOp;
    var inSingle = false;
    var inDouble = false;
    var escaped = false;

    bool isSpace(String ch) => ch == ' ' || ch == '\t';

    for (var i = 0; i < trimmed.length; i++) {
      final ch = trimmed[i];
      if (escaped) {
        current.write(ch);
        escaped = false;
        continue;
      }
      if (inSingle) {
        if (ch == "'") inSingle = false;
        current.write(ch);
        continue;
      }
      if (inDouble) {
        if (ch == r'\') {
          escaped = true;
          current.write(ch);
        } else {
          if (ch == '"') inDouble = false;
          current.write(ch);
        }
        continue;
      }

      // Outside quotes:
      if (ch == r'\') {
        escaped = true;
        current.write(ch);
        continue;
      }
      if (ch == "'") {
        inSingle = true;
        current.write(ch);
        continue;
      }
      if (ch == '"') {
        inDouble = true;
        current.write(ch);
        continue;
      }

      // Allow standalone `2>&1` stderr-to-stdout merge (no file I/O).
      if (ch == '2' &&
          i + 3 < trimmed.length &&
          trimmed.substring(i, i + 4) == '2>&1' &&
          (i == 0 || isSpace(trimmed[i - 1])) &&
          (i + 4 == trimmed.length ||
              isSpace(trimmed[i + 4]) ||
              trimmed[i + 4] == '|' ||
              trimmed[i + 4] == '&')) {
        current.write(' ');
        i += 3;
        continue;
      }

      if (ch == ';' || ch == '<' || ch == '>' || ch == '(' || ch == ')') {
        return null;
      }

      if (ch == '|') {
        if (i + 1 < trimmed.length && trimmed[i + 1] == '|') {
          return null; // Reject `||`
        }
        final seg = current.toString().trim();
        if (seg.isEmpty) return null;
        segments.add(_BashCommandSegment(seg, pendingOp));
        current.clear();
        pendingOp = '|';
        continue;
      }

      if (ch == '&') {
        if (i + 1 >= trimmed.length || trimmed[i + 1] != '&') {
          return null; // Reject background `&`
        }
        final seg = current.toString().trim();
        if (seg.isEmpty) return null;
        segments.add(_BashCommandSegment(seg, pendingOp));
        current.clear();
        pendingOp = '&&';
        i++; // Skip second `&`
        continue;
      }

      current.write(ch);
    }

    if (inSingle || inDouble || escaped) return null;
    final tail = current.toString().trim();
    if (tail.isEmpty) return null;
    segments.add(_BashCommandSegment(tail, pendingOp));
    return segments;
  }

  bool requiresApproval(ToolRisk risk) => approvalRequiredFor.contains(risk);

  ToolDenyDecision? denyFor(
    ToolApprovalRequest request, {
    bool isMutating = false,
  }) {
    if (isBlockedByMode(isMutating: isMutating)) {
      return ToolDenyDecision(
        ruleType: 'agent_mode',
        ruleId: 'plan_mode_read_only',
        message:
            'Plan 模式为只读规划模式，已拦截写操作/执行工具 "${request.toolName}"。如需执行请切换回 Action 模式。',
      );
    }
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

  Future<bool> approve(
    ToolApprovalRequest request, {
    bool isMutating = false,
  }) async {
    // Deny rules and untrusted-data policy always beat any allowlist.
    if (denyFor(request, isMutating: isMutating) != null) return false;
    if (!request.forcePromptOnce && !requiresApproval(request.risk)) {
      return true;
    }

    final command = _shellLikeCommand(request);
    if (!request.forcePromptOnce &&
        command != null &&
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
