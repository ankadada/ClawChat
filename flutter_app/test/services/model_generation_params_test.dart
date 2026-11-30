import 'dart:convert';
import 'dart:io';

import 'package:clawchat/services/codex_cli_service.dart';
import 'package:clawchat/services/llm_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Thinking intensity wire mapping & OpenAI 400 auto-fallback', () {
    test('maps thinkingBudget to OpenAI reasoning_effort and Codex CLI xhigh', () {
      expect(LlmService.openAIReasoningEffortForBudget(0), isNull);
      expect(LlmService.openAIReasoningEffortForBudget(4096), 'low');
      expect(LlmService.openAIReasoningEffortForBudget(10000), 'medium');
      expect(LlmService.openAIReasoningEffortForBudget(20000), 'high');
      expect(LlmService.openAIReasoningEffortForBudget(32000), 'high');

      expect(CodexCliService.reasoningEffortForBudget(0), isNull);
      expect(CodexCliService.reasoningEffortForBudget(4096), 'low');
      expect(CodexCliService.reasoningEffortForBudget(10000), 'medium');
      expect(CodexCliService.reasoningEffortForBudget(20000), 'high');
      expect(CodexCliService.reasoningEffortForBudget(32000), 'xhigh');

      final toml = CodexCliService.buildManagedConfigToml(
        model: 'gpt-5-codex',
        thinkingBudget: 32000,
      );
      expect(toml, contains('model_reasoning_effort = "xhigh"'));
    });

    test('OpenAI chat sends reasoning_effort and retries cleanly when proxy rejects it with 400', () async {
      final capturedBodies = <Map<String, dynamic>>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);

      server.listen((request) async {
        final rawBody = await utf8.decoder.bind(request).join();
        capturedBodies.add(jsonDecode(rawBody) as Map<String, dynamic>);
        if (capturedBodies.length == 1) {
          request.response
            ..statusCode = 400
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({
              'error': {
                'message': 'Unsupported parameter: reasoning_effort',
              },
            }));
        } else {
          request.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({
              'choices': [
                {
                  'message': {'role': 'assistant', 'content': 'fallback ok'},
                  'finish_reason': 'stop',
                },
              ],
            }));
        }
        await request.response.close();
      });

      final llm = LlmService(
        LlmConfig.openai(
          apiKey: 'sk-test',
          model: 'byok-openai-codex/gpt-6.1-terra',
          baseUrl: 'http://127.0.0.1:${server.port}',
          thinkingBudget: 20000,
        ),
      );
      addTearDown(llm.dispose);

      final response = await llm.chat(
        system: 'sys',
        messages: const [
          {'role': 'user', 'content': 'hello'},
        ],
        tools: const [],
      );

      expect(response.content.first.text, 'fallback ok');
      expect(capturedBodies.length, 2);
      expect(capturedBodies[0]['reasoning_effort'], 'high');
      expect(capturedBodies[1].containsKey('reasoning_effort'), isFalse);
    });

    test('OpenAI chat retries cleanly when proxy rejects custom temperature with 400', () async {
      final capturedBodies = <Map<String, dynamic>>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);

      server.listen((request) async {
        final rawBody = await utf8.decoder.bind(request).join();
        capturedBodies.add(jsonDecode(rawBody) as Map<String, dynamic>);
        if (capturedBodies.length == 1) {
          request.response
            ..statusCode = 400
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({
              'error': {
                'message':
                    'Unsupported value: temperature does not support 0.3 with this model. Only the default (1) value is supported.',
              },
            }));
        } else {
          request.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({
              'choices': [
                {
                  'message': {'role': 'assistant', 'content': 'temp ok'},
                  'finish_reason': 'stop',
                },
              ],
            }));
        }
        await request.response.close();
      });

      final llm = LlmService(
        LlmConfig(
          format: ApiFormat.openai,
          apiKey: 'sk-test',
          model: 'custom-proxy/terra-v6',
          baseUrl: 'http://127.0.0.1:${server.port}',
          temperature: 0.3,
        ),
      );
      addTearDown(llm.dispose);

      final response = await llm.chat(
        system: 'sys',
        messages: const [
          {'role': 'user', 'content': 'hi'},
        ],
        tools: const [],
      );

      expect(response.content.first.text, 'temp ok');
      expect(capturedBodies.length, 2);
      expect(capturedBodies[0]['temperature'], 0.3);
      expect(capturedBodies[1].containsKey('temperature'), isFalse);
    });
  });
}
