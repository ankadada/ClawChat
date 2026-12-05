import '../models/chat_models.dart';

/// Protocol-level decision guarding tool batch execution against truncated
/// (`max_tokens` / `length`) or policy-refused (`content_filter` / `refusal`)
/// model responses so partial/corrupted tool arguments are never executed.
class ToolBatchProtocolDecision {
  const ToolBatchProtocolDecision({
    required this.allowExecution,
    this.rejectionReason,
  });

  final bool allowExecution;
  final String? rejectionReason;

  static const ToolBatchProtocolDecision allowed =
      ToolBatchProtocolDecision(allowExecution: true);
}

class AgentLoopProtocolGuard {
  static ToolBatchProtocolDecision evaluate({
    required String stopReason,
    required int toolCallCount,
  }) {
    if (toolCallCount <= 0) return ToolBatchProtocolDecision.allowed;
    final reason = stopReason.trim().toLowerCase();
    if (reason == 'max_tokens' || reason == 'length') {
      return ToolBatchProtocolDecision(
        allowExecution: false,
        rejectionReason:
            'Model response was truncated (stop_reason=$reason) before finishing '
            'tool arguments. None of the truncated tool calls were executed; '
            'split the step or produce shorter tool arguments and retry.',
      );
    }
    if (reason == 'content_filter' || reason == 'refusal') {
      return ToolBatchProtocolDecision(
        allowExecution: false,
        rejectionReason:
            'Model response terminated with stop_reason=$reason; tool calls '
            'in this turn were rejected and not executed.',
      );
    }
    return ToolBatchProtocolDecision.allowed;
  }

  static bool shouldAbortRun({
    required String stopReason,
    required int consecutiveRejections,
  }) {
    final reason = stopReason.trim().toLowerCase();
    if (reason == 'content_filter' || reason == 'refusal') return true;
    return consecutiveRejections >= 2;
  }

  static Map<String, dynamic> buildToolResultBlock(
    String toolUseId,
    ToolResultPayload payload,
    bool isError,
  ) {
    final imgB64 = payload.metadata['imageBase64'] as String?;
    final imgMime =
        (payload.metadata['imageMediaType'] as String?) ?? 'image/png';
    if (imgB64 != null && imgB64.isNotEmpty) {
      return {
        'type': 'tool_result',
        'tool_use_id': toolUseId,
        'content': [
          if (payload.llmOutput.isNotEmpty)
            {'type': 'text', 'text': payload.llmOutput},
          {
            'type': 'image',
            'source': {
              'type': 'base64',
              'media_type': imgMime,
              'data': imgB64,
            },
          },
        ],
        if (isError) 'is_error': true,
      };
    }
    return {
      'type': 'tool_result',
      'tool_use_id': toolUseId,
      'content': payload.llmOutput,
      if (isError) 'is_error': true,
    };
  }
}
