import 'dart:io';

import 'package:clawchat/services/machine_health_probe.dart';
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

  test('discovers legacy v2.x skills, .agents/skills, nested dirs, and symlinks while skipping .system', () async {
    final rootfs = Directory('${tempDir.path}/rootfs/alpine')..createSync(recursive: true);
    const nativeChannel = MethodChannel('com.anka.clawbot/native');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(nativeChannel, (call) async {
      if (call.method == 'getBootstrapStatus') {
        return {'rootfsPath': rootfs.path};
      }
      if (call.method == 'getFilesDir') {
        return tempDir.path;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(nativeChannel, null));

    // 1. Legacy v2.x /root/workspace/skills/<id>/SKILL.md
    final legacyDir = Directory('${rootfs.path}/root/workspace/skills/jira-helper')
      ..createSync(recursive: true);
    File('${legacyDir.path}/SKILL.md').writeAsStringSync(
      '---\nname: Jira Helper\ndescription: Query Jira issues\n---\nUse JIRA_API_TOKEN.\n',
    );

    // 2. Legacy xd-skill CLI /root/workspace/.agents/skills/<id> via PRoot-style symlink
    final realTarget = Directory('${rootfs.path}/root/workspace/.xd_store/xds-query')
      ..createSync(recursive: true);
    File('${realTarget.path}/SKILL.md').writeAsStringSync(
      '---\nname: XDS Query\ndescription: Query XDS data\n---\nRun query.\n',
    );
    final agentsSkills = Directory('${rootfs.path}/root/workspace/.agents/skills')
      ..createSync(recursive: true);
    Link('${agentsSkills.path}/xds-query').createSync('/root/workspace/.xd_store/xds-query');

    // 3. Nested skill folder under /root/workspace/skills/<group>/<skill>/SKILL.md
    final nestedDir = Directory('${rootfs.path}/root/workspace/skills/team/ops-runbook')
      ..createSync(recursive: true);
    File('${nestedDir.path}/SKILL.md').writeAsStringSync(
      '---\nname: Ops Runbook\ndescription: Team runbook\n---\nCheck logs.\n',
    );

    // 4. Codex built-in .system skill must be ignored.
    final sysImgGen = Directory('${rootfs.path}/root/.clawchat-codex/skills/.system/imagegen')
      ..createSync(recursive: true);
    File('${sysImgGen.path}/SKILL.md').writeAsStringSync(
      '---\nname: imagegen\ndescription: Internal codex imagegen\n---\nIgnore me.\n',
    );

    // 5. Guest-absolute /usr/... symlink (e.g. lark-cli / npm global skills)
    //    and symlinked SKILL.md inside /root/.agents/skills/
    final npmLarkDir = Directory(
      '${rootfs.path}/usr/local/lib/node_modules/@larksuite/cli/skills/lark-approval',
    )..createSync(recursive: true);
    File('${npmLarkDir.path}/SKILL.md').writeAsStringSync(
      '---\nname: lark-approval\ndescription: Feishu approval workflow\n---\nRun lark-cli.\n',
    );
    final rootAgentsSkills = Directory('${rootfs.path}/root/.agents/skills')
      ..createSync(recursive: true);
    Link('${rootAgentsSkills.path}/lark-approval').createSync(
      '/usr/local/lib/node_modules/@larksuite/cli/skills/lark-approval',
    );

    final userDir = Directory('${tempDir.path}/user')..createSync();
    final service = SkillService(
      prefs: prefs,
      userSkillsDirProvider: () async => userDir,
      assetLoader: (_) async => throw StateError('skip bundled'),
    );

    final loaded = await service.loadSkills();
    final ids = loaded.map((s) => s.id).toSet();
    expect(
      ids,
      containsAll(['jira-helper', 'xds-query', 'ops-runbook', 'lark-approval']),
    );
    expect(ids, isNot(contains('imagegen')));

    final jiraBody = await service.loadSkillContent('jira-helper');
    expect(jiraBody, contains('Skill directory: /root/workspace/skills/jira-helper'));
    expect(jiraBody, contains('Use JIRA_API_TOKEN.'));

    final larkBody = await service.loadSkillContent('lark-approval');
    expect(larkBody, contains('Skill directory: /root/.agents/skills/lark-approval'));
    expect(larkBody, contains('Run lark-cli.'));
  });

  test('MachineHealthProbe measures rootfs and workspace off UI thread via isolate', () async {
    final rootfs = Directory('${tempDir.path}/rootfs/alpine')..createSync(recursive: true);
    final ws = Directory('${rootfs.path}/root/workspace')..createSync(recursive: true);
    File('${rootfs.path}/base.bin').writeAsBytesSync(List<int>.filled(1024, 1));
    File('${ws.path}/note.txt').writeAsBytesSync(List<int>.filled(256, 2));

    final probe = MachineHealthProbe(
      filesDir: () async => tempDir.path,
      bootstrapStatus: () async => {'rootfsPath': rootfs.path, 'availableBytes': 999999},
    );
    final usage = await probe.diskUsage();
    expect(usage.known, isTrue);
    expect(usage.rootfsBytes, 1280);
    expect(usage.workspaceBytes, 256);
    expect(usage.freeBytes, 999999);
  });

  test('migrates legacy v2 JSON-string disabled_skills without breaking skill discovery', () async {
    SharedPreferences.setMockInitialValues({
      'disabled_skills': '["web-search","legacy-disabled"]',
    });
    PreferencesService.resetForTesting();
    final migratedPrefs = PreferencesService();
    await migratedPrefs.init();

    expect(
      migratedPrefs.disabledSkills,
      equals({'web-search', 'legacy-disabled'}),
    );
    // Underlying SharedPreferences entry should now be migrated to List<String>.
    final sp = await SharedPreferences.getInstance();
    expect(sp.getStringList('disabled_skills'), ['legacy-disabled', 'web-search']);

    final userDir = Directory('${tempDir.path}/migrated_user')..createSync();
    final service = SkillService(
      prefs: migratedPrefs,
      userSkillsDirProvider: () async => userDir,
      extraScanDirsProvider: () async => const [],
      assetLoader: (path) async => '''---
name: ${path.split('/')[2]}
description: Bundled test skill
---
Body
''',
    );
    final loaded = await service.loadSkills();
    expect(loaded, isNotEmpty);
    final webSearch = loaded.firstWhere((s) => s.id == 'web-search');
    final fileMgr = loaded.firstWhere((s) => s.id == 'file-manager');
    expect(webSearch.enabled, isFalse);
    expect(fileMgr.enabled, isTrue);
  });

  test('importSkill auto-infers valid Skill ID from YAML frontmatter name when ID is blank', () async {
    final userDir = Directory('${tempDir.path}/infer_user')..createSync();
    final service = SkillService(
      prefs: prefs,
      userSkillsDirProvider: () async => userDir,
      extraScanDirsProvider: () async => const [],
      assetLoader: (_) async => throw StateError('skip bundled'),
    );

    final imported = await service.importSkill(
      id: '   ',
      markdownContent: '''---
name: daily-brief
description: Morning summary skill
---
## Steps
1. Summarize calendar.
''',
    );
    expect(imported.id, 'daily-brief');
    expect(imported.name, 'daily-brief');
    expect(File('${userDir.path}/daily-brief/SKILL.md').existsSync(), isTrue);
  });

  test('bundledSkillAssets includes phone-control skill and its markdown parses cleanly', () {
    expect(
      SkillService.bundledSkillAssets,
      contains('assets/skills/phone-control/SKILL.md'),
    );
    final raw = File('assets/skills/phone-control/SKILL.md').readAsStringSync();
    final parsed = SkillService.parseSkillMarkdown(
      raw,
      fallbackId: 'phone-control',
      source: SkillSource.bundled,
      enabled: true,
    );
    expect(parsed.id, 'phone-control');
    expect(parsed.description, contains('媒体播放'));
    expect(parsed.content, contains('playMusic'));
    expect(parsed.content, contains('Hard Safety Rules'));
  });
}
