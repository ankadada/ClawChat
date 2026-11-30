import 'dart:async';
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

    test('OpenAI stream peels multiple sequential 400 unsupported params and parses delta.reasoning', () async {
      LlmService.clearStreamUsageUnsupportedHostsForTesting();
      final receivedBodies = <Map<String, dynamic>>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);

      unawaited(() async {
        await for (final req in server) {
          final raw = await utf8.decoder.bind(req).join();
          final body = jsonDecode(raw) as Map<String, dynamic>;
          receivedBodies.add(body);

          if (body.containsKey('stream_options')) {
            req.response.statusCode = 400;
            req.response.write(jsonEncode({
              'error': {'message': 'Unknown field stream_options'},
            }));
            await req.response.close();
            continue;
          }
          if (body.containsKey('temperature')) {
            req.response.statusCode = 400;
            req.response.write(jsonEncode({
              'error': {
                'message': 'temperature is not supported for this model',
              },
            }));
            await req.response.close();
            continue;
          }
          if (body.containsKey('reasoning_effort')) {
            req.response.statusCode = 400;
            req.response.write(jsonEncode({
              'error': {'message': 'Unsupported parameter: reasoning_effort'},
            }));
            await req.response.close();
            continue;
          }

          req.response.statusCode = 200;
          req.response.headers.set('content-type', 'text/event-stream');
          req.response.write(
            'data: ${jsonEncode({
              'choices': [
                {
                  'delta': {'reasoning': 'step-by-step'},
                  'finish_reason': null,
                },
              ],
            })}\n\n',
          );
          req.response.write(
            'data: ${jsonEncode({
              'choices': [
                {'delta': {'content': 'done'}, 'finish_reason': 'stop'},
              ],
            })}\n\n',
          );
          req.response.write('data: [DONE]\n\n');
          await req.response.close();
        }
      }());

      final llm = LlmService(
        LlmConfig(
          format: ApiFormat.openai,
          apiKey: 'sk-test',
          baseUrl: 'http://127.0.0.1:${server.port}/v1',
          model: 'custom-proxy-model',
          thinkingBudget: 10000,
          temperature: 0.7,
        ),
      );
      addTearDown(llm.dispose);

      final events = await llm.chatStream(
        system: 'sys',
        messages: const [
          {'role': 'user', 'content': 'hi'},
        ],
        tools: const [],
      ).toList();

      expect(receivedBodies, hasLength(4));
      expect(
        events.whereType<ReasoningDelta>().map((e) => e.text).join(),
        'step-by-step',
      );
      expect(events.whereType<TextDelta>().map((e) => e.text).join(), 'done');
      expect(events.whereType<StreamDone>(), hasLength(1));
    });

    test('OpenAI SSE surfaces in-stream error frames & Anthropic thinking caps max_tokens at 64K', () async {
      LlmService.clearStreamUsageUnsupportedHostsForTesting();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);

      Map<String, dynamic>? capturedAnthropicBody;
      unawaited(() async {
        await for (final req in server) {
          final raw = await utf8.decoder.bind(req).join();
          if (req.uri.path.endsWith('/messages')) {
            capturedAnthropicBody = jsonDecode(raw) as Map<String, dynamic>;
            req.response.statusCode = 200;
            req.response.write(jsonEncode({
              'stop_reason': 'end_turn',
              'content': [
                {'type': 'text', 'text': 'ok'},
              ],
            }));
            await req.response.close();
            continue;
          }
          req.response.statusCode = 200;
          req.response.headers.set('content-type', 'text/event-stream');
          req.response.write(
            'data: ${jsonEncode({
              'error': {'message': 'upstream provider overloaded'},
            })}\n\n',
          );
          await req.response.close();
        }
      }());

      final openaiLlm = LlmService(
        LlmConfig(
          format: ApiFormat.openai,
          apiKey: 'sk-test',
          baseUrl: 'http://127.0.0.1:${server.port}/v1',
          model: 'gpt-4o',
        ),
      );
      addTearDown(openaiLlm.dispose);
      final events = await openaiLlm.chatStream(
        system: 'sys',
        messages: const [
          {'role': 'user', 'content': 'hi'},
        ],
        tools: const [],
      ).toList();
      final err = events.whereType<StreamError>().first;
      expect(err.message, contains('upstream provider overloaded'));

      final anthropicLlm = LlmService(
        LlmConfig(
          format: ApiFormat.anthropic,
          apiKey: 'sk-ant',
          baseUrl: 'http://127.0.0.1:${server.port}',
          model: 'claude-sonnet-4-20250514',
          thinkingBudget: 32000,
          maxTokens: 65536,
        ),
      );
      addTearDown(anthropicLlm.dispose);
      await anthropicLlm.chat(
        system: 'sys',
        messages: const [
          {'role': 'user', 'content': 'hi'},
        ],
        tools: const [],
      );
      expect(capturedAnthropicBody?['max_tokens'], 64000);
      expect(capturedAnthropicBody?['thinking']['budget_tokens'], 32000);
    });
  });
}
