import 'dart:io';

import 'package:clawchat/services/preferences_service.dart';
import 'package:clawchat/services/skill_service.dart';
import 'package:clawchat/services/tools/load_skill_tool.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  late Directory tempDir;
  late PreferencesService prefs;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PreferencesService.resetForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, (_) async => null);
    prefs = PreferencesService();
    await prefs.init();
    tempDir = await Directory.systemTemp.createTemp('clawchat_skills_');
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, null);
    PreferencesService.resetForTesting();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  test('discovers bundled, user, and workspace SKILL.md files with YAML frontmatter', () async {
    final userDir = Directory('${tempDir.path}/user')..createSync();
    final wsDir = Directory('${tempDir.path}/workspace')..createSync();
    final wsSkill = Directory('${wsDir.path}/daily-news')..createSync();
    File('${wsSkill.path}/SKILL.md').writeAsStringSync('''---
name: Daily News
description: Summarize top stories from Hacker News
---

## Steps
1. Open Hacker News using browser tool.
''');

    final service = SkillService(
      prefs: prefs,
      userSkillsDirProvider: () async => userDir,
      extraScanDirsProvider: () async => [wsDir],
      assetLoader: (path) async {
        if (path.contains('file-manager')) {
          return '---\nname: File Manager\ndescription: Manage workspace files\n---\nBody';
        }
        throw StateError('not mocked');
      },
    );

    final loaded = await service.loadSkills();
    expect(loaded.map((s) => s.id), containsAll(['file-manager', 'daily-news']));

    final catalog = service.buildSkillCatalogPrompt();
    expect(catalog, contains('`daily-news`: Summarize top stories from Hacker News'));
    expect(catalog, isNot(contains('Open Hacker News using browser tool')));

    final tool = LoadSkillTool(skillService: service);
    final body = await tool.execute({'id': 'daily-news'});
    expect(body, contains('Open Hacker News using browser tool.'));
  });

  test('supports toggling enable/disable, importing, and deleting user skills', () async {
    final userDir = Directory('${tempDir.path}/user')..createSync();
    final service = SkillService(
      prefs: prefs,
      userSkillsDirProvider: () async => userDir,
      extraScanDirsProvider: () async => const [],
      assetLoader: (_) async => throw StateError('none'),
    );

    final imported = await service.importSkill(
      id: 'my-helper',
      markdownContent: '---\nname: My Helper\ndescription: Helpful workflow\n---\nDo X.',
    );
    expect(imported.id, 'my-helper');
    expect(imported.enabled, isTrue);

    await service.setSkillEnabled('my-helper', false);
    expect(await service.loadSkillContent('my-helper'), isNull);
    expect(prefs.disabledSkills, contains('my-helper'));

    await service.setSkillEnabled('my-helper', true);
    expect(await service.loadSkillContent('my-helper'), contains('Do X.'));

    expect(await service.deleteUserSkill('my-helper'), isTrue);
    expect(service.skills, isEmpty);
  });

  test('rejects invalid skill IDs on import', () async {
    final service = SkillService(
      prefs: prefs,
      userSkillsDirProvider: () async => tempDir,
      extraScanDirsProvider: () async => const [],
      assetLoader: (_) async => throw StateError('none'),
    );

    expect(
      () => service.importSkill(id: '../escape', markdownContent: '# bad'),
      throwsArgumentError,
    );
  });
}
