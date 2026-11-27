import 'package:clawchat/models/model_capabilities.dart';
import 'package:clawchat/services/context_manager.dart';
import 'package:clawchat/services/llm_service.dart';
import 'package:clawchat/services/token_calibration_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const llmConfig = LlmConfig(
    format: ApiFormat.anthropic,
    apiKey: 'sk-test',
    model: 'claude-sonnet-4-20250514',
    baseUrl: 'http://127.0.0.1',
    maxTokens: 8192,
  );

  Future<ContextManager> createManager() async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final manager = ContextManager(
      tokenCalibration: TokenCalibrationService(prefs: prefs),
    );
    await manager.init();
    return manager;
  }

  test('assembles recent messages within budget without truncation', () async {
    final manager = await createManager();
    final messages = [
      {'role': 'user', 'content': 'Hello'},
      {'role': 'assistant', 'content': 'Hi! How can I help?'},
      {'role': 'user', 'content': 'Check files'},
    ];

    final result = await manager.assembleForSend(
      ContextSendRequest(
        sessionId: 's1',
        llmConfig: llmConfig,
        capabilities: const ModelCapabilities(),
        systemPrompt: 'system',
        fullApiMessages: messages,
        contextTokenBudget: 32768,
        autoCompact: true,
        toolDefinitions: const [],
      ),
    );

    expect(result.messages, hasLength(3));
    expect(result.truncation?.wasTruncated ?? false, isFalse);
  });
}
