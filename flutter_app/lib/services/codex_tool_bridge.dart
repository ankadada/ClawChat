import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:uuid/uuid.dart';

import '../constants.dart';
import '../models/chat_models.dart';
import 'agent_service.dart';
import 'llm_service.dart';
import 'native_bridge.dart';
import 'privacy_filter.dart';
import 'tool_attempt_journal.dart';
import 'tools/tool_policy.dart';
import 'tools/tool_registry.dart';
import 'tools/untrusted_data_policy.dart';

/// Ephemeral loopback-only Streamable HTTP MCP server that bridges ClawChat's
/// native Android, browser, memory, skill, and multimodal media tools to the
/// official OpenAI Codex CLI running inside Alpine PRoot.
///
/// Security invariants:
/// - Listens strictly on `127.0.0.1` with an OS-assigned ephemeral port (`0`).
/// - Requires a per-run 256-bit `Random.secure()` Bearer token on every HTTP
///   request (injected exclusively via process env, never written to disk).
/// - Exposes only visible, allowed tools from [ToolRegistry] (excluding
///   `bash`, `read_file`, and `write_file` which Codex runs natively).
/// - Enforces ClawChat's [ToolPolicy] approval banner and [UntrustedDataPolicy]
///   taint checks on every `tools/call` invocation.
class CodexToolBridge {
  CodexToolBridge._({
    required HttpServer server,
    required this.bearerToken,
    required this.mcpSessionId,
    required ToolRegistry tools,
    required ToolPolicy policy,
    required String? sessionId,
    required String? runAttemptId,
    required Map<String, String> secretValues,
    required Set<String> excludedTools,
    required RunTaintSet taintSet,
    ToolAttemptObserver? onToolAttemptUpdated,
  })  : _server = server,
        _tools = tools,
        _policy = policy,
        _sessionId = sessionId,
        _runAttemptId = runAttemptId,
        _secretValues = secretValues,
        _excludedTools = excludedTools,
        _taintSet = taintSet,
        _onToolAttemptUpdated = onToolAttemptUpdated {
    _listenSub = _server.listen(_handleRequest);
  }

  static const String mcpEnvVarName = 'CLAWCHAT_MCP_TOKEN';
  static const String mcpServerName = 'clawchat';
  static const String mcpPath = '/mcp';
  static const int _maxBodyBytes = 4 * 1024 * 1024;
  static const Set<String> defaultExcludedTools = {
    'bash',
    'read_file',
    'list_dir',
    'grep',
    'write_file',
    'edit_file',
  };
  static const Set<String> _supportedProtocolVersions = {
    '2025-06-18',
    '2025-03-26',
    '2024-11-05',
  };
  static const _uuid = Uuid();

  final HttpServer _server;
  final String bearerToken;
  final String mcpSessionId;
  final ToolRegistry _tools;
  final ToolPolicy _policy;
  final String? _sessionId;
  final String? _runAttemptId;
  final Map<String, String> _secretValues;
  final Set<String> _excludedTools;
  final RunTaintSet _taintSet;
  final ToolAttemptObserver? _onToolAttemptUpdated;
  final Set<ToolCancellationSignal> _activeSignals = {};
  StreamSubscription<HttpRequest>? _listenSub;
  bool _closed = false;
  bool _cancelled = false;
  int _requestCount = 0;
  bool _initialized = false;
  bool _toolsListed = false;
  int _toolCallCount = 0;
  int? _lastStatusCode;
  String? _lastRpcMethod;

  int get port => _server.port;
  String get endpointUrl => 'http://127.0.0.1:$port$mcpPath';
  bool get isClosed => _closed;
  int get requestCount => _requestCount;
  bool get initialized => _initialized;
  bool get toolsListed => _toolsListed;
  int get toolCallCount => _toolCallCount;
  int? get lastStatusCode => _lastStatusCode;
  String? get lastRpcMethod => _lastRpcMethod;
  AgentMode get agentMode => _policy.agentMode;

  /// Tool names currently visible and bridged to Codex CLI.
  List<String> get exposedToolNames => _visibleBridgedDefinitions()
      .map((d) => d.name)
      .toList(growable: false);

  /// Live tool definitions currently visible and bridged to Codex CLI.
  List<ToolDefinition> get exposedToolDefinitions =>
      _visibleBridgedDefinitions();

  /// Starts a loopback-only MCP server bound to an ephemeral port.
  static Future<CodexToolBridge> start({
    required ToolRegistry tools,
    required ToolPolicy policy,
    String? sessionId,
    String? runAttemptId,
    String? userPromptText,
    Map<String, String> secretValues = const {},
    Set<String> excludedTools = defaultExcludedTools,
    ToolAttemptObserver? onToolAttemptUpdated,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final token = _generateSecureHexToken(32);
    final mcpSessionId = _uuid.v4();
    final taintSet = RunTaintSet();
    if (userPromptText != null && userPromptText.isNotEmpty) {
      taintSet.addUserTypedText(userPromptText);
    }
    return CodexToolBridge._(
      server: server,
      bearerToken: token,
      mcpSessionId: mcpSessionId,
      tools: tools,
      policy: policy,
      sessionId: sessionId,
      runAttemptId: runAttemptId,
      secretValues: Map<String, String>.from(secretValues),
      excludedTools: Set<String>.from(excludedTools),
      taintSet: taintSet,
      onToolAttemptUpdated: onToolAttemptUpdated,
    );
  }

  static String _generateSecureHexToken(int byteLength) {
    final rng = Random.secure();
    final buf = StringBuffer();
    for (var i = 0; i < byteLength; i++) {
      buf.write(rng.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buf.toString();
  }

  static bool _constantTimeEquals(String a, String b) {
    final aUnits = a.codeUnits;
    final bUnits = b.codeUnits;
    var diff = aUnits.length ^ bUnits.length;
    final len = aUnits.length < bUnits.length ? aUnits.length : bUnits.length;
    for (var i = 0; i < len; i++) {
      diff |= aUnits[i] ^ bUnits[i];
    }
    return diff == 0;
  }

  bool _isAuthorized(HttpRequest request) {
    final auth = request.headers.value(HttpHeaders.authorizationHeader) ?? '';
    const prefix = 'Bearer ';
    if (!auth.startsWith(prefix)) return false;
    final provided = auth.substring(prefix.length);
    return provided.isNotEmpty && _constantTimeEquals(provided, bearerToken);
  }

  List<ToolDefinition> _visibleBridgedDefinitions() {
    return _tools
        .getToolDefinitions(
          sessionId: _sessionId,
          agentMode: _policy.agentMode,
          excludedToolNames: _policy.deniedToolNames,
        )
        .where((def) => !_excludedTools.contains(def.name))
        .toList(growable: false);
  }

  /// Signals cancellation to any currently executing or pending bridged tool calls.
  void cancelActiveTools() {
    _cancelled = true;
    for (final signal in _activeSignals.toList(growable: false)) {
      signal.cancel();
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    cancelActiveTools();
    await _listenSub?.cancel();
    _listenSub = null;
    try {
      await _server.close(force: true);
    } catch (_) {}
  }

  Future<void> _handleRequest(HttpRequest request) async {
    _requestCount++;
    final response = request.response;
    response.headers.set('Mcp-Session-Id', mcpSessionId);
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    var diagRpc = '';
    var diagTool = '';
    var diagStatus = HttpStatus.ok;

    try {
      if (!_isAuthorized(request)) {
        diagStatus = HttpStatus.unauthorized;
        response.statusCode = diagStatus;
        response.headers.contentType = ContentType.json;
        response.write(jsonEncode({'error': 'Unauthorized'}));
        await response.close();
        return;
      }

      if (request.uri.path != mcpPath) {
        diagStatus = HttpStatus.notFound;
        response.statusCode = diagStatus;
        response.headers.contentType = ContentType.json;
        response.write(jsonEncode({'error': 'Not Found'}));
        await response.close();
        return;
      }

      if (request.method == 'GET') {
        // Per MCP Streamable HTTP spec: servers without out-of-band SSE stream
        // return 405 Method Not Allowed on GET.
        diagStatus = HttpStatus.methodNotAllowed;
        response.statusCode = diagStatus;
        response.headers.set(HttpHeaders.allowHeader, 'POST, DELETE');
        await response.close();
        return;
      }

      if (request.method == 'DELETE') {
        diagStatus = HttpStatus.noContent;
        response.statusCode = diagStatus;
        await response.close();
        return;
      }

      if (request.method != 'POST') {
        diagStatus = HttpStatus.methodNotAllowed;
        response.statusCode = diagStatus;
        response.headers.set(HttpHeaders.allowHeader, 'POST, DELETE');
        await response.close();
        return;
      }

      final bodyBytes = await _readBoundedBody(request);
      if (bodyBytes == null) {
        diagStatus = HttpStatus.requestEntityTooLarge;
        response.statusCode = diagStatus;
        response.headers.contentType = ContentType.json;
        response.write(jsonEncode({
          'jsonrpc': '2.0',
          'error': {'code': -32600, 'message': 'Request body too large'},
          'id': null,
        }));
        await response.close();
        return;
      }

      final Object? decoded;
      try {
        decoded = jsonDecode(utf8.decode(bodyBytes));
      } catch (_) {
        diagStatus = HttpStatus.badRequest;
        await _sendJsonRpc(
          response,
          statusCode: diagStatus,
          payload: {
            'jsonrpc': '2.0',
            'error': {'code': -32700, 'message': 'Parse error'},
            'id': null,
          },
        );
        return;
      }

      if (decoded is! Map) {
        diagStatus = HttpStatus.badRequest;
        await _sendJsonRpc(
          response,
          statusCode: diagStatus,
          payload: {
            'jsonrpc': '2.0',
            'error': {'code': -32600, 'message': 'Invalid JSON-RPC request'},
            'id': null,
          },
        );
        return;
      }

      final rpc = Map<String, dynamic>.from(decoded);
      final id = rpc['id'];
      final method = rpc['method']?.toString() ?? '';
      diagRpc = method;
      _lastRpcMethod = method;
      final params = rpc['params'] is Map
          ? Map<String, dynamic>.from(rpc['params'] as Map)
          : const <String, dynamic>{};
      if (method == 'tools/call') {
        diagTool = params['name']?.toString().trim() ?? '';
      }

      // JSON-RPC notifications have no `id` and expect 202 Accepted.
      if (!rpc.containsKey('id') || id == null) {
        if (method == 'notifications/cancelled') {
          cancelActiveTools();
        }
        diagStatus = HttpStatus.accepted;
        response.statusCode = diagStatus;
        await response.close();
        return;
      }

      final resultPayload = await _dispatchRpc(
        id: id,
        method: method,
        params: params,
      );
      await _sendJsonRpc(response, payload: resultPayload);
    } catch (e) {
      diagStatus = HttpStatus.internalServerError;
      try {
        await _sendJsonRpc(
          response,
          statusCode: diagStatus,
          payload: {
            'jsonrpc': '2.0',
            'error': {
              'code': -32603,
              'message': _redact('Internal bridge error: $e'),
            },
            'id': null,
          },
        );
      } catch (_) {}
    } finally {
      _lastStatusCode = diagStatus;
      NativeBridge.logDiagnostic(
        'bridge_req #$_requestCount ${request.method} ${request.uri.path} '
        'status=$diagStatus rpc=$diagRpc${diagTool.isNotEmpty ? ' tool=$diagTool' : ''}',
      );
    }
  }

  Future<Map<String, dynamic>> _dispatchRpc({
    required Object id,
    required String method,
    required Map<String, dynamic> params,
  }) async {
    switch (method) {
      case 'initialize':
        _initialized = true;
        final requestedVersion = params['protocolVersion']?.toString();
        final negotiatedVersion = requestedVersion != null &&
                _supportedProtocolVersions.contains(requestedVersion)
            ? requestedVersion
            : '2025-03-26';
        return {
          'jsonrpc': '2.0',
          'id': id,
          'result': {
            'protocolVersion': negotiatedVersion,
            'capabilities': {
              'tools': {'listChanged': false},
            },
            'serverInfo': {
              'name': mcpServerName,
              'version': AppConstants.version,
            },
          },
        };

      case 'ping':
        return {'jsonrpc': '2.0', 'id': id, 'result': <String, dynamic>{}};

      case 'tools/list':
        _toolsListed = true;
        final defs = _visibleBridgedDefinitions();
        return {
          'jsonrpc': '2.0',
          'id': id,
          'result': {
            'tools': defs
                .map((def) => {
                      'name': def.name,
                      'description': def.description,
                      'inputSchema': def.inputSchema,
                    })
                .toList(growable: false),
          },
        };

      case 'tools/call':
        _toolCallCount++;
        final toolResult = await _handleToolCall(params);
        return {
          'jsonrpc': '2.0',
          'id': id,
          'result': toolResult,
        };

      default:
        return {
          'jsonrpc': '2.0',
          'id': id,
          'error': {
            'code': -32601,
            'message': 'Method not found: $method',
          },
        };
    }
  }

  Future<Map<String, dynamic>> _handleToolCall(
    Map<String, dynamic> params,
  ) async {
    final name = params['name']?.toString().trim() ?? '';
    final arguments = params['arguments'] is Map
        ? Map<String, dynamic>.from(params['arguments'] as Map)
        : <String, dynamic>{};

    final visibleNames = _visibleBridgedDefinitions().map((d) => d.name).toSet();
    if (name.isEmpty ||
        _excludedTools.contains(name) ||
        !visibleNames.contains(name)) {
      return _mcpTextResult(
        'Tool `$name` is not enabled or unavailable in ClawChat.',
        isError: true,
      );
    }

    final opId = _uuid.v4();
    final risk = _tools.riskFor(name);
    final approvalRequest = ToolApprovalRequest(
      toolName: name,
      arguments: arguments,
      risk: risk,
      operationId: opId,
      runAttemptId: _runAttemptId,
    );

    final untrustedDeny = UntrustedDataPolicy(_taintSet).denyFor(approvalRequest);
    if (untrustedDeny != null) {
      return _mcpTextResult(untrustedDeny.message, isError: true);
    }

    final isMutating = _tools.isMutatingFor(name);
    final policyDeny = _policy.denyFor(approvalRequest, isMutating: isMutating);
    if (policyDeny != null) {
      return _mcpTextResult(policyDeny.message, isError: true);
    }

    if (_closed || _cancelled) {
      return _mcpTextResult('Tool `$name` was cancelled.', isError: true);
    }

    final cancelSignal = ToolCancellationSignal();
    _activeSignals.add(cancelSignal);
    try {
      try {
        await _emitAttempt(
          opId: opId,
          toolName: name,
          risk: risk,
          lifecycle: ToolAttemptLifecycle.approvalPending,
          outcomeKnown: false,
        );
      } on ToolAttemptPersistenceException catch (e) {
        return _mcpTextResult(
          _redact('Unable to persist tool state before approval: ${e.cause}'),
          isError: true,
        );
      }

      if (_closed || _cancelled || cancelSignal.isCancellationRequested) {
        await _emitAttempt(
          opId: opId,
          toolName: name,
          risk: risk,
          lifecycle: ToolAttemptLifecycle.failed,
          outcomeKnown: true,
        );
        return _mcpTextResult('Tool `$name` was cancelled.', isError: true);
      }

      final approved = await _policy.approve(
        approvalRequest,
        isMutating: isMutating,
      );
      if (_closed || _cancelled || cancelSignal.isCancellationRequested) {
        await _emitAttempt(
          opId: opId,
          toolName: name,
          risk: risk,
          lifecycle: ToolAttemptLifecycle.failed,
          outcomeKnown: true,
        );
        return _mcpTextResult('Tool `$name` was cancelled.', isError: true);
      }
      if (!approved) {
        await _emitAttempt(
          opId: opId,
          toolName: name,
          risk: risk,
          lifecycle: ToolAttemptLifecycle.failed,
          outcomeKnown: true,
        );
        return _mcpTextResult(
          'User denied execution of `$name`.',
          isError: true,
        );
      }

      try {
        await _emitAttempt(
          opId: opId,
          toolName: name,
          risk: risk,
          lifecycle: ToolAttemptLifecycle.started,
          outcomeKnown: false,
        );
      } on ToolAttemptPersistenceException catch (e) {
        return _mcpTextResult(
          _redact('Unable to persist tool state before execution: ${e.cause}'),
          isError: true,
        );
      }

      if (_closed || _cancelled || cancelSignal.isCancellationRequested) {
        await _emitAttempt(
          opId: opId,
          toolName: name,
          risk: risk,
          lifecycle: ToolAttemptLifecycle.failed,
          outcomeKnown: true,
        );
        return _mcpTextResult('Tool `$name` was cancelled.', isError: true);
      }

      final payload = await _tools.executeToolResult(
        name,
        arguments,
        sessionId: _sessionId,
        runAttemptId: _runAttemptId,
        operationId: opId,
        cancellationSignal: cancelSignal,
        runTaintSet: _taintSet,
      );

      final text = _redact(payload.forUser);
      if (isUntrustedResultTool(name) && text.isNotEmpty) {
        _taintSet.addPayload(
          text,
          source: resultSourceForTool(name),
        );
      }
      final isError = payload.metadata['isError'] == true ||
          payload.metadata['status'] == 'error' ||
          text.startsWith('Error:');
      await _emitAttempt(
        opId: opId,
        toolName: name,
        risk: risk,
        lifecycle: isError
            ? ToolAttemptLifecycle.failed
            : ToolAttemptLifecycle.completed,
        outcomeKnown: true,
      );
      return _mcpTextResult(text, isError: isError);
    } on ToolExecutionCancelledException {
      await _emitAttempt(
        opId: opId,
        toolName: name,
        risk: risk,
        lifecycle: ToolAttemptLifecycle.failed,
        outcomeKnown: true,
      );
      return _mcpTextResult('Tool `$name` was cancelled.', isError: true);
    } catch (e) {
      await _emitAttempt(
        opId: opId,
        toolName: name,
        risk: risk,
        lifecycle: ToolAttemptLifecycle.failed,
        outcomeKnown: true,
      );
      return _mcpTextResult(
        _redact('Tool `$name` failed: $e'),
        isError: true,
      );
    } finally {
      _activeSignals.remove(cancelSignal);
    }
  }

  Future<void> _emitAttempt({
    required String opId,
    required String toolName,
    required ToolRisk risk,
    required ToolAttemptLifecycle lifecycle,
    required bool outcomeKnown,
  }) async {
    final observer = _onToolAttemptUpdated;
    if (observer == null) return;
    await observer(ToolAttemptUpdate(
      runAttemptId: _runAttemptId ?? 'codex',
      operationId: opId,
      toolName: toolName,
      risk: risk,
      lifecycle: lifecycle,
      timestamp: DateTime.now(),
      executionOutcomeKnown: outcomeKnown,
    ));
  }

  Map<String, dynamic> _mcpTextResult(String text, {required bool isError}) => {
        'content': [
          {'type': 'text', 'text': text},
        ],
        'isError': isError,
      };

  String _redact(String text) {
    if (_secretValues.isEmpty) return text;
    return PrivacyFilter.maskEnvVarValues(text, _secretValues);
  }

  Future<List<int>?> _readBoundedBody(HttpRequest request) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in request) {
      builder.add(chunk);
      if (builder.length > _maxBodyBytes) return null;
    }
    return builder.takeBytes();
  }

  Future<void> _sendJsonRpc(
    HttpResponse response, {
    int statusCode = HttpStatus.ok,
    required Map<String, dynamic> payload,
  }) async {
    final bytes = utf8.encode(jsonEncode(payload));
    response.statusCode = statusCode;
    response.headers.contentType = ContentType.json;
    response.headers.contentLength = bytes.length;
    response.add(bytes);
    await response.close();
  }
}
