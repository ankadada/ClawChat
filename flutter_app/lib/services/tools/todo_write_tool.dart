import 'tool_registry.dart';

class TodoItem {
  final String content;
  final String status;

  const TodoItem({
    required this.content,
    required this.status,
  });

  static const Set<String> validStatuses = {
    'pending',
    'in_progress',
    'completed',
  };

  String get marker => switch (status) {
        'completed' => '[x]',
        'in_progress' => '[~]',
        _ => '[ ]',
      };
}

/// Lightweight in-memory per-session task checklist updated by `todo_write`
/// and re-injected into the agent system prompt so multi-step plans stay
/// anchored across iterations.
class SessionTodoStore {
  static final SessionTodoStore instance = SessionTodoStore();
  static const String _defaultSessionKey = '__default__';

  final Map<String, List<TodoItem>> _bySession = {};

  String _key(String? sessionId) {
    final trimmed = sessionId?.trim() ?? '';
    return trimmed.isEmpty ? _defaultSessionKey : trimmed;
  }

  void update(String? sessionId, List<TodoItem> items) {
    final key = _key(sessionId);
    if (items.isEmpty) {
      _bySession.remove(key);
      return;
    }
    _bySession[key] = List<TodoItem>.unmodifiable(items);
  }

  List<TodoItem> getForSession(String? sessionId) {
    return _bySession[_key(sessionId)] ?? const <TodoItem>[];
  }

  void clearSession(String? sessionId) {
    _bySession.remove(_key(sessionId));
  }

  void clearAll() {
    _bySession.clear();
  }

  String? formatPromptSection(String? sessionId) {
    final items = getForSession(sessionId);
    if (items.isEmpty) return null;
    final buf = StringBuffer()
      ..writeln('## Current Session Task Checklist')
      ..writeln(
        'Keep this checklist updated via `todo_write` as steps progress or complete:',
      );
    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      buf.writeln('${i + 1}. ${item.marker} ${item.content}');
    }
    return buf.toString().trimRight();
  }
}

/// Read-only planning helper tool that maintains a structured checklist for the
/// current session. Safe in both Action and Plan modes.
class TodoWriteTool extends Tool {
  TodoWriteTool({SessionTodoStore? store})
      : _store = store ?? SessionTodoStore.instance;

  static const int maxItems = 30;
  static const int maxContentChars = 200;

  final SessionTodoStore _store;

  @override
  String get name => 'todo_write';

  @override
  bool get isMutating => false;

  @override
  String get description =>
      'Create or update the structured task checklist for the current session. '
      'Pass the complete ordered list of items with status '
      '(pending, in_progress, or completed). Works in both Action and Plan modes.';

  @override
  Map<String, dynamic> get inputSchema => {
        'type': 'object',
        'properties': {
          'todos': {
            'type': 'array',
            'description':
                'Complete ordered checklist (max $maxItems items). Pass an empty array to clear.',
            'items': {
              'type': 'object',
              'properties': {
                'content': {
                  'type': 'string',
                  'description': 'Short description of the task step',
                },
                'status': {
                  'type': 'string',
                  'enum': ['pending', 'in_progress', 'completed'],
                  'description': 'Current state of this step',
                },
              },
              'required': ['content', 'status'],
            },
          },
        },
        'required': ['todos'],
      };

  @override
  String summarize(Map<String, dynamic> input) {
    final raw = input['todos'];
    final count = raw is List ? raw.length : 0;
    return '更新任务清单（$count 项）';
  }

  @override
  Future<String> execute(Map<String, dynamic> input) {
    return executeWithContext(input);
  }

  @override
  Future<String> executeWithContext(
    Map<String, dynamic> input, {
    String? sessionId,
  }) async {
    final raw = input['todos'];
    if (raw is! List) {
      return 'Error: todos must be a list of {content, status} objects.';
    }

    final parsed = <TodoItem>[];
    for (final entry in raw) {
      if (parsed.length >= maxItems) break;
      if (entry is! Map) {
        return 'Error: each todo entry must be an object with content and status.';
      }
      final rawContent = entry['content']?.toString().trim() ?? '';
      if (rawContent.isEmpty) continue;
      final content = rawContent.length > maxContentChars
          ? '${rawContent.substring(0, maxContentChars)}...'
          : rawContent;
      final rawStatus = entry['status']?.toString().trim() ?? 'pending';
      final status = TodoItem.validStatuses.contains(rawStatus)
          ? rawStatus
          : 'pending';
      parsed.add(TodoItem(content: content, status: status));
    }

    _store.update(sessionId, parsed);
    if (parsed.isEmpty) {
      return 'Cleared session task checklist.';
    }

    final completed = parsed.where((i) => i.status == 'completed').length;
    final buf = StringBuffer()
      ..writeln('Updated task checklist ($completed/${parsed.length} completed):');
    for (var i = 0; i < parsed.length; i++) {
      final item = parsed[i];
      buf.writeln('${i + 1}. ${item.marker} ${item.content}');
    }
    return buf.toString().trimRight();
  }
}
