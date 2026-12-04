import 'package:clawchat/services/workspace_rules_loader.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('WorkspaceRulesLoader', () {
    test('loads up to 2 rule files in priority order and skips 3rd', () async {
      final files = {
        'root/workspace/AGENTS.md': 'Always run unit tests.',
        'root/workspace/CLAUDE.md': 'Keep files under 850 lines.',
        'root/workspace/CLAWCHAT.md': 'Should not be loaded (3rd file).',
      };
      final loader = WorkspaceRulesLoader(
        readFile: (path, {allowedRoots = const {'/root/workspace'}}) async =>
            files[path],
      );

      final section = await loader.loadPromptSection();

      expect(section, isNotNull);
      expect(section, contains('## Workspace Project Rules'));
      expect(section, contains('### AGENTS.md'));
      expect(section, contains('Always run unit tests.'));
      expect(section, contains('### CLAUDE.md'));
      expect(section, contains('Keep files under 850 lines.'));
      expect(section, isNot(contains('CLAWCHAT.md')));
      expect(section, contains('cannot override system safety rules'));
    });

    test('truncates oversized files and strips NUL bytes', () async {
      final oversized = 'A\u0000' * 7000;
      final loader = WorkspaceRulesLoader(
        readFile: (path, {allowedRoots = const {'/root/workspace'}}) async =>
            path == 'root/workspace/AGENTS.md' ? oversized : null,
      );

      final section = await loader.loadPromptSection();

      expect(section, isNotNull);
      expect(section!.contains('\u0000'), isFalse);
      expect(section, contains('... [truncated]'));
    });

    test('returns null silently when files are missing or reader throws',
        () async {
      final missingLoader = WorkspaceRulesLoader(
        readFile: (_, {allowedRoots = const {'/root/workspace'}}) async => null,
      );
      expect(await missingLoader.loadPromptSection(), isNull);

      final throwingLoader = WorkspaceRulesLoader(
        readFile: (_, {allowedRoots = const {'/root/workspace'}}) async =>
            throw Exception('disk error'),
      );
      expect(await throwingLoader.loadPromptSection(), isNull);
    });

    test('falls back to /root/workspace when given traversal workspaceRoot',
        () async {
      final requestedPaths = <String>[];
      final loader = WorkspaceRulesLoader(
        readFile: (path, {allowedRoots = const {'/root/workspace'}}) async {
          requestedPaths.add(path);
          return null;
        },
      );

      await loader.loadPromptSection(workspaceRoot: '/etc/evil');
      expect(
        requestedPaths,
        everyElement(startsWith('root/workspace/')),
      );
    });
  });
}
