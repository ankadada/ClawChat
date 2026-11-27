import 'dart:convert';
import 'dart:io';

import 'package:clawchat/services/codex_tool_bridge.dart';
import 'package:clawchat/services/tools/tool_policy.dart';
import 'package:clawchat/services/tools/tool_registry.dart';
import 'package:flutter_test/flutter_test.dart';

class _StubTool extends Tool {
  _StubTool(
    this._name,
    this._handler,
  );

  final String _name;
  final Future<String> Function(Map<String, dynamic> input) _handler;

  @override
  String get name => _name;

  @override
  String get description => 'Stub tool for testing';

  @override
  Map<String, dynamic> get inputSchema => const {
        'type': 'object',
        'properties': {
          'action': {'type': 'string'},
        },
      };

  @override
  Future<String> execute(Map<String, dynamic> input) => _handler(input);
}

Future<({int statusCode, Map<String, String> headers, String body})> _sendHttp({
  required String method,
  required String url,
  String? bearerToken,
  Object? jsonBody,
}) async {
  final client = HttpClient();
  try {
    final req = await client.openUrl(method, Uri.parse(url));
    if (bearerToken != null) {
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearerToken');
    }
    if (jsonBody != null) {
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(jsonBody));
    }
    final resp = await req.close();
    final body = await utf8.decodeStream(resp);
    final headers = <String, String>{};
    resp.headers.forEach((name, values) {
      headers[name.toLowerCase()] = values.join(', ');
    });
    return (statusCode: resp.statusCode, headers: headers, body: body);
  } finally {
    client.close(force: true);
  }
}

void main() {
  group('CodexToolBridge Streamable HTTP MCP server', () {
    test('enforces Bearer auth, HTTP methods, MCP handshake, and tool filtering',
        () async {
      final registry = ToolRegistry();
      registry.register(
        _StubTool('bash', (_) async => 'should-be-excluded'),
        risk: ToolRisk.dangerous,
      );
      registry.register(
        _StubTool('read_file', (_) async => 'should-be-excluded'),
        risk: ToolRisk.moderate,
      );
      registry.register(
        _StubTool('write_file', (_) async => 'should-be-excluded'),
        risk: ToolRisk.dangerous,
      );
      registry.register(
        _StubTool('phone_read', (input) async => 'events: 10am standup'),
        risk: ToolRisk.moderate,
      );
      registry.register(
        _StubTool('phone_send', (_) async => 'sms'),
        risk: ToolRisk.dangerous,
        visibleWhen: () => false,
      );
      registry.register(
        _StubTool(
          'generate_image',
          (_) async => 'saved /root/workspace/generated/img_1.png',
        ),
        risk: ToolRisk.moderate,
      );

      final bridge = await CodexToolBridge.start(
        tools: registry,
        policy: const ToolPolicy(approvalRequiredFor: {}),
      );
      addTearDown(bridge.close);

      expect(bridge.endpointUrl, startsWith('http://127.0.0.1:'));
      expect(bridge.endpointUrl, endsWith('/mcp'));
      expect(bridge.bearerToken.length, 64);

      // Missing and invalid bearer tokens -> 401.
      final noAuth = await _sendHttp(
        method: 'POST',
        url: bridge.endpointUrl,
        jsonBody: {'jsonrpc': '2.0', 'id': 1, 'method': 'ping'},
      );
      expect(noAuth.statusCode, 401);

      final badAuth = await _sendHttp(
        method: 'POST',
        url: bridge.endpointUrl,
        bearerToken: 'wrong-token',
        jsonBody: {'jsonrpc': '2.0', 'id': 1, 'method': 'ping'},
      );
      expect(badAuth.statusCode, 401);

      // GET /mcp -> 405 Method Not Allowed (Streamable HTTP stateless spec).
      final getResp = await _sendHttp(
        method: 'GET',
        url: bridge.endpointUrl,
        bearerToken: bridge.bearerToken,
      );
      expect(getResp.statusCode, 405);
      expect(getResp.headers['allow'], contains('POST'));

      // initialize -> echoes supported protocolVersion & returns Mcp-Session-Id.
      final initResp = await _sendHttp(
        method: 'POST',
        url: bridge.endpointUrl,
        bearerToken: bridge.bearerToken,
        jsonBody: {
          'jsonrpc': '2.0',
          'id': 1,
          'method': 'initialize',
          'params': {'protocolVersion': '2025-06-18'},
        },
      );
      expect(initResp.statusCode, 200);
      expect(initResp.headers['mcp-session-id'], bridge.mcpSessionId);
      final initJson = jsonDecode(initResp.body) as Map<String, dynamic>;
      expect(initJson['result']['protocolVersion'], '2025-06-18');
      expect(initJson['result']['serverInfo']['name'], 'clawchat');

      // notifications/initialized -> 202 Accepted.
      final notifResp = await _sendHttp(
        method: 'POST',
        url: bridge.endpointUrl,
        bearerToken: bridge.bearerToken,
        jsonBody: {
          'jsonrpc': '2.0',
          'method': 'notifications/initialized',
        },
      );
      expect(notifResp.statusCode, 202);

      // tools/list -> excludes bash/read_file/write_file and hidden phone_send.
      final listResp = await _sendHttp(
        method: 'POST',
        url: bridge.endpointUrl,
        bearerToken: bridge.bearerToken,
        jsonBody: {
          'jsonrpc': '2.0',
          'id': 2,
          'method': 'tools/list',
        },
      );
      expect(listResp.statusCode, 200);
      final listJson = jsonDecode(listResp.body) as Map<String, dynamic>;
      final listedNames = (listJson['result']['tools'] as List)
          .map((t) => (t as Map)['name'].toString())
          .toList();
      expect(listedNames, containsAll(['phone_read', 'generate_image']));
      expect(listedNames, isNot(contains('bash')));
      expect(listedNames, isNot(contains('read_file')));
      expect(listedNames, isNot(contains('write_file')));
      expect(listedNames, isNot(contains('phone_send')));

      // DELETE /mcp -> 204 No Content.
      final delResp = await _sendHttp(
        method: 'DELETE',
        url: bridge.endpointUrl,
        bearerToken: bridge.bearerToken,
      );
      expect(delResp.statusCode, 204);
    });

    test('enforces ToolPolicy approval/denial and redacts secrets on tools/call',
        () async {
      final registry = ToolRegistry();
      var executed = 0;
      registry.register(
        _StubTool('phone_read', (input) async {
          executed++;
          return 'Calendar: 14:00 review (leaked sk-secret-value-999)';
        }),
        risk: ToolRisk.moderate,
      );
      registry.register(
        _StubTool('bash', (_) async => 'nope'),
        risk: ToolRisk.dangerous,
      );

      var approveNext = false;
      final approvedRequests = <ToolApprovalRequest>[];
      final policy = ToolPolicy(
        approvalRequiredFor: const {ToolRisk.moderate, ToolRisk.dangerous},
        onApprovalRequired: (req) {
          approvedRequests.add(req);
          return approveNext;
        },
      );

      final bridge = await CodexToolBridge.start(
        tools: registry,
        policy: policy,
        secretValues: const {'API_KEY': 'sk-secret-value-999'},
      );
      addTearDown(bridge.close);

      // 1. User denies -> tool is NOT executed and MCP returns isError: true.
      final deniedResp = await _sendHttp(
        method: 'POST',
        url: bridge.endpointUrl,
        bearerToken: bridge.bearerToken,
        jsonBody: {
          'jsonrpc': '2.0',
          'id': 10,
          'method': 'tools/call',
          'params': {
            'name': 'phone_read',
            'arguments': {'action': 'listCalendarEvents'},
          },
        },
      );
      expect(deniedResp.statusCode, 200);
      final deniedJson = jsonDecode(deniedResp.body) as Map<String, dynamic>;
      expect(deniedJson['result']['isError'], isTrue);
      expect(executed, 0);
      expect(approvedRequests.length, 1);

      // 2. User approves -> tool executes and secret is redacted from output.
      approveNext = true;
      final okResp = await _sendHttp(
        method: 'POST',
        url: bridge.endpointUrl,
        bearerToken: bridge.bearerToken,
        jsonBody: {
          'jsonrpc': '2.0',
          'id': 11,
          'method': 'tools/call',
          'params': {
            'name': 'phone_read',
            'arguments': {'action': 'listCalendarEvents'},
          },
        },
      );
      expect(okResp.statusCode, 200);
      final okJson = jsonDecode(okResp.body) as Map<String, dynamic>;
      expect(okJson['result']['isError'], isFalse);
      final text = okJson['result']['content'][0]['text'] as String;
      expect(text, contains('14:00 review'));
      expect(text, isNot(contains('sk-secret-value-999')));
      expect(executed, 1);

      // 3. Excluded tool (`bash`) cannot be invoked even by name.
      final excludedResp = await _sendHttp(
        method: 'POST',
        url: bridge.endpointUrl,
        bearerToken: bridge.bearerToken,
        jsonBody: {
          'jsonrpc': '2.0',
          'id': 12,
          'method': 'tools/call',
          'params': {
            'name': 'bash',
            'arguments': {'command': 'id'},
          },
        },
      );
      final excludedJson =
          jsonDecode(excludedResp.body) as Map<String, dynamic>;
      expect(excludedJson['result']['isError'], isTrue);

      await bridge.close();
      expect(bridge.isClosed, isTrue);
    });
  });
}
