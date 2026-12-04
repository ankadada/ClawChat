import 'package:clawchat/services/tools/todo_write_tool.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('TodoWriteTool & SessionTodoStore', () {
    late SessionTodoStore store;
    late TodoWriteTool tool;

    setUp(() {
      store = SessionTodoStore();
      tool = TodoWriteTool(store: store);
    });

    test('is read-only (isMutating == false) and isolates sessions', () async {
      expect(tool.isMutating, isFalse);

      final outA = await tool.executeWithContext(
        {
          'todos': [
            {'content': 'Inspect codebase', 'status': 'completed'},
            {'content': 'Implement feature', 'status': 'in_progress'},
            {'content': 'Run tests', 'status': 'pending'},
          ],
        },
        sessionId: 'sess-a',
      );

      expect(outA, contains('1/3 completed'));
      expect(outA, contains('1. [x] Inspect codebase'));
      expect(outA, contains('2. [~] Implement feature'));
      expect(outA, contains('3. [ ] Run tests'));

      expect(store.getForSession('sess-a'), hasLength(3));
      expect(store.getForSession('sess-b'), isEmpty);

      final promptA = store.formatPromptSection('sess-a');
      expect(promptA, contains('## Current Session Task Checklist'));
      expect(promptA, contains('[~] Implement feature'));
      expect(store.formatPromptSection('sess-b'), isNull);
    });

    test('enforces item cap, content length cap, and normalizes unknown status',
        () async {
      final manyTodos = List.generate(
        40,
        (i) => {
          'content': 'Step $i ${'x' * 250}',
          'status': i == 0 ? 'bogus_status' : 'pending',
        },
      );

      await tool.executeWithContext({'todos': manyTodos}, sessionId: 'sess-cap');

      final saved = store.getForSession('sess-cap');
      expect(saved.length, TodoWriteTool.maxItems);
      expect(saved.first.status, 'pending');
      expect(saved.first.content.length, lessThanOrEqualTo(TodoWriteTool.maxContentChars + 3));
    });

    test('clears checklist when empty list is passed', () async {
      await tool.executeWithContext(
        {
          'todos': [
            {'content': 'Task 1', 'status': 'pending'},
          ],
        },
        sessionId: 'sess-clear',
      );
      expect(store.getForSession('sess-clear'), hasLength(1));

      final res = await tool.executeWithContext(
        {'todos': <Map<String, dynamic>>[]},
        sessionId: 'sess-clear',
      );
      expect(res, contains('Cleared'));
      expect(store.getForSession('sess-clear'), isEmpty);
      expect(store.formatPromptSection('sess-clear'), isNull);
    });
  });
}
