import 'package:clawchat/services/tools/edit_file_tool.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('EditFileTool', () {
    late Map<String, String> fs;
    late EditFileTool tool;

    setUp(() {
      fs = {
        'root/workspace/app.py': [
          'def greet(name):',
          '    msg = "hello"',
          '    print(msg, name)',
          '    return msg',
          '',
          'def bye(name):',
          '    msg = "hello"',
          '    return msg',
        ].join('\n'),
      };
      tool = EditFileTool(
        readFile: (path, {allowedRoots = const {'/root/workspace'}}) async =>
            fs[path],
        writeFile: (path, content,
            {allowedRoots = const {'/root/workspace'}}) async {
          fs[path] = content;
        },
      );
    });

    test('applies single exact replacement and returns success summary',
        () async {
      final result = await tool.execute({
        'path': 'app.py',
        'old_string': 'print(msg, name)',
        'new_string': 'print(f"{msg}, {name}!")',
      });

      expect(result, contains('Successfully edited /root/workspace/app.py'));
      expect(result, contains('1 replacement'));
      expect(fs['root/workspace/app.py'], contains('print(f"{msg}, {name}!")'));
    });

    test('rejects missing old_string', () async {
      final result = await tool.execute({
        'path': 'app.py',
        'old_string': 'not_in_file',
        'new_string': 'x',
      });

      expect(result, startsWith('Error:'));
      expect(result, contains('not found'));
    });

    test('rejects empty old_string', () async {
      final result = await tool.execute({
        'path': 'app.py',
        'old_string': '',
        'new_string': 'x',
      });

      expect(result, startsWith('Error:'));
      expect(result, contains('empty'));
    });

    test('rejects ambiguous multiple matches unless replace_all is true',
        () async {
      final ambiguous = await tool.execute({
        'path': 'app.py',
        'old_string': 'msg = "hello"',
        'new_string': 'msg = "hi"',
      });
      expect(ambiguous, startsWith('Error:'));
      expect(ambiguous, contains('2 locations'));

      final replaced = await tool.execute({
        'path': 'app.py',
        'old_string': 'msg = "hello"',
        'new_string': 'msg = "hi"',
        'replace_all': true,
      });
      expect(replaced, contains('2 replacements'));
      expect('msg = "hi"'.allMatches(fs['root/workspace/app.py']!).length, 2);
    });

    test('rejects path traversal and unsafe shell metacharacters', () async {
      final traversal = await tool.execute({
        'path': '../../etc/passwd',
        'old_string': 'root',
        'new_string': 'x',
      });
      expect(traversal, startsWith('Error:'));

      final metachar = await tool.execute({
        'path': 'bad;name.py',
        'old_string': 'a',
        'new_string': 'b',
      });
      expect(metachar, startsWith('Error:'));
      expect(metachar, contains('invalid characters'));
    });

    test('buildApprovalPreview produces contextual unified diff', () async {
      final preview = await tool.buildApprovalPreview({
        'path': 'app.py',
        'old_string': '    print(msg, name)',
        'new_string': '    print(msg.upper(), name)',
      });

      expect(preview, isNotNull);
      expect(preview!.title, '编辑文件');
      expect(preview.detail, contains('/root/workspace/app.py'));
      expect(preview.diff, isNotNull);
      expect(preview.diff, contains('@@'));
      expect(preview.diff, contains('-     print(msg, name)'));
      expect(preview.diff, contains('+     print(msg.upper(), name)'));
      expect(preview.diff, contains('  def greet(name):'));
    });

    test('buildApprovalPreview handles missing file gracefully without throwing',
        () async {
      final preview = await tool.buildApprovalPreview({
        'path': 'missing.py',
        'old_string': 'a',
        'new_string': 'b',
      });

      expect(preview, isNotNull);
      expect(preview!.detail, contains('文件不存在'));
      expect(preview.diff, isNull);
    });
  });
}
