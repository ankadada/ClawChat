import 'dart:convert';
import 'dart:io';

import 'package:clawchat/models/chat_models.dart';
import 'package:clawchat/services/session_storage.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
  late Directory tempDir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tempDir = await Directory.systemTemp.createTemp('clawchat_idx_test_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (call) async {
      if (call.method == 'getApplicationDocumentsDirectory') {
        return tempDir.path;
      }
      return null;
    });
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, null);
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('SessionIndexStore & no-op write skip', () {
    test('getSessionsSummary reads from session_index.json without reading bodies',
        () async {
      final storage = SessionStorage();
      await storage.init();

      for (var i = 0; i < 10; i++) {
        await storage.saveSession(ChatSession(
          id: 'sess_$i',
          title: 'Session $i',
          folder: i.isEven ? 'Work' : null,
          messages: [ChatMessage.user('body $i ' * 200)],
        ));
      }

      final sessionsDir = Directory('${tempDir.path}/clawchat_sessions');
      final indexFile =
          File('${sessionsDir.path}/${SessionIndexStore.indexFileName}');
      expect(await indexFile.exists(), isTrue);

      // Index file must NEVER appear as a session ID.
      final ids = await storage.getSessionIds();
      expect(ids, hasLength(10));
      expect(ids, isNot(contains(SessionIndexStore.indexFileName)));

      // Fresh SessionStorage instance: corrupt a session body file AFTER the
      // index was written. Because getSessionsSummary reads only the index,
      // it returns all 10 summaries without touching full message bodies.
      final session0File = File('${sessionsDir.path}/sess_0.json');
      await session0File.writeAsString('{corrupt_body_not_read_by_summary');

      final restarted = SessionStorage();
      final summaries = await restarted.getSessionsSummary();
      expect(summaries, hasLength(10));
      expect(
        summaries.firstWhere((s) => s.id == 'sess_0').title,
        'Session 0',
      );
    });

    test('corrupted or missing session_index.json rebuilds automatically',
        () async {
      final storage = SessionStorage();
      await storage.init();
      await storage.saveSession(ChatSession(
        id: 'rebuild_a',
        title: 'Alpha',
        messages: [ChatMessage.user('hello')],
      ));
      await storage.saveSession(ChatSession(
        id: 'rebuild_b',
        title: 'Beta',
        folder: 'Notes',
        messages: [ChatMessage.user('world')],
      ));

      final indexFile = File(
        '${tempDir.path}/clawchat_sessions/${SessionIndexStore.indexFileName}',
      );
      await indexFile.writeAsString('{not valid json!!!');

      final restarted = SessionStorage();
      final summaries = await restarted.getSessionsSummary();
      expect(summaries.map((s) => s.id).toSet(), {'rebuild_a', 'rebuild_b'});
      expect(summaries.firstWhere((s) => s.id == 'rebuild_b').folder, 'Notes');

      // Rebuilt index is valid JSON again.
      final decoded = jsonDecode(await indexFile.readAsString()) as Map;
      expect(decoded['schema'], SessionIndexStore.indexSchema);
      expect((decoded['entries'] as Map).keys.toSet(),
          {'rebuild_a', 'rebuild_b'});
    });

    test('identical back-to-back saves are skipped as no-ops while mutations write + keep .bak',
        () async {
      final storage = SessionStorage();
      await storage.init();

      final session = ChatSession(
        id: 'noop_session',
        title: 'Initial',
        messages: [ChatMessage.user('unchanged message')],
      );
      await storage.saveSession(session);

      final primary =
          File('${tempDir.path}/clawchat_sessions/noop_session.json');
      final backup = File('${primary.path}.bak');
      final contentAfterFirstSave = await primary.readAsString();
      expect(await backup.exists(), isFalse);

      // Second identical save must skip disk I/O (no .bak created, exact same bytes).
      await storage.saveSession(session);
      expect(await backup.exists(), isFalse);
      expect(await primary.readAsString(), contentAfterFirstSave);

      // Mutate message content -> must write atomically and preserve .bak.
      session.messages.add(ChatMessage(
        role: 'assistant',
        content: [TextContent('reply')],
      ));
      await storage.saveSession(session);
      expect(await backup.exists(), isTrue);
      expect(await backup.readAsString(), contentAfterFirstSave);

      final loaded = await storage.getSession('noop_session');
      expect(loaded!.messages, hasLength(2));
      expect(loaded.messages.last.textContent, 'reply');
    });

    test('failed save does not mark fingerprint as committed', () async {
      var failFirst = true;
      final storage = SessionStorage(beforeCommitForTesting: (_) async {
        if (failFirst) {
          failFirst = false;
          throw const FileSystemException('disk full');
        }
      });
      await storage.init();

      final session = ChatSession(
        id: 'retry_after_fail',
        title: 'Must Persist',
        messages: [ChatMessage.user('important')],
      );

      await expectLater(
        storage.saveSession(session),
        throwsA(isA<FileSystemException>()),
      );

      // Retry saving the exact same session must NOT be skipped.
      await storage.saveSession(session);
      final loaded = await storage.getSession('retry_after_fail');
      expect(loaded?.title, 'Must Persist');
    });

    test('deleteSession removes entry from session_index.json', () async {
      final storage = SessionStorage();
      await storage.init();
      await storage.saveSession(ChatSession(id: 'keep_me', title: 'Keep'));
      await storage.saveSession(ChatSession(id: 'drop_me', title: 'Drop'));

      await storage.deleteSession('drop_me');

      final summaries = await storage.getSessionsSummary();
      expect(summaries.map((s) => s.id), ['keep_me']);
      final indexFile = File(
        '${tempDir.path}/clawchat_sessions/${SessionIndexStore.indexFileName}',
      );
      final decoded = jsonDecode(await indexFile.readAsString()) as Map;
      expect((decoded['entries'] as Map).containsKey('drop_me'), isFalse);
    });

    test('valid session ID "session_index" coexists with metadata index without collision',
        () async {
      final storage = SessionStorage();
      await storage.init();

      await storage.saveSession(ChatSession(
        id: 'session_index',
        title: 'Imported Collision Session',
        messages: [ChatMessage.user('must not be overwritten by index')],
      ));

      final sessionsDir = Directory('${tempDir.path}/clawchat_sessions');
      final sessionFile = File('${sessionsDir.path}/session_index.json');
      final indexFile =
          File('${sessionsDir.path}/${SessionIndexStore.indexFileName}');
      expect(await sessionFile.exists(), isTrue);
      expect(await indexFile.exists(), isTrue);

      final restarted = SessionStorage();
      final ids = await restarted.getSessionIds();
      expect(ids, contains('session_index'));
      final loaded = await restarted.getSession('session_index');
      expect(loaded?.title, 'Imported Collision Session');
      expect(loaded?.messages.single.textContent,
          'must not be overwritten by index');
      final summaries = await restarted.getSessionsSummary();
      expect(summaries.map((s) => s.id), contains('session_index'));
    });

    test('upgrade with legacy session_index.json calling getAllSessions first migrates with zero quarantine',
        () async {
      final sessionsDir = Directory('${tempDir.path}/clawchat_sessions')
        ..createSync(recursive: true);
      final validSession = ChatSession(
        id: 'upgraded_s1',
        title: 'Upgraded Session',
        messages: [ChatMessage.user('hello after upgrade')],
      );
      await File('${sessionsDir.path}/upgraded_s1.json')
          .writeAsString(jsonEncode(validSession.toJson()));

      // Legacy v3.9/pre-fix index file named session_index.json carrying schema.
      final legacyIndex = File('${sessionsDir.path}/session_index.json');
      await legacyIndex.writeAsString(jsonEncode({
        'schema': SessionIndexStore.indexSchema,
        'version': SessionIndexStore.indexVersion,
        'entries': {
          'upgraded_s1': {
            'id': 'upgraded_s1',
            'title': 'Upgraded Session',
            'createdAt': validSession.createdAt.toIso8601String(),
            'updatedAt': validSession.updatedAt.toIso8601String(),
            'messageCount': 1,
            'preview': 'hello after upgrade',
          },
        },
      }));

      final storage = SessionStorage();
      final all = await storage.getAllSessions();
      expect(all.map((s) => s.id), ['upgraded_s1']);
      expect(storage.consumeQuarantinedFileNames(), isEmpty);
      expect(await legacyIndex.exists(), isFalse);
      expect(
        await File('${sessionsDir.path}/${SessionIndexStore.indexFileName}')
            .exists(),
        isTrue,
      );
      final corruptFiles = sessionsDir
          .listSync()
          .where((e) => e.path.contains('.corrupt-'))
          .toList();
      expect(corruptFiles, isEmpty);
    });

    test('backup recovery and quarantine keep index and preview in sync',
        () async {
      final storage = SessionStorage();
      await storage.init();

      final session = ChatSession(
        id: 'recover_idx',
        title: 'Original Title',
        messages: [ChatMessage.user('original body')],
      );
      await storage.saveSession(session);
      session.title = 'Newer Title';
      session.messages
        ..clear()
        ..add(ChatMessage.user('newer body'));
      await storage.saveSession(session);

      final primary =
          File('${tempDir.path}/clawchat_sessions/recover_idx.json');
      await primary.writeAsString('{corrupt json');

      // Recover from .bak -> index and preview must update to Original Title.
      final recovered = await storage.getSession('recover_idx');
      expect(recovered?.title, 'Original Title');
      final summaries = await storage.getSessionsSummary();
      expect(summaries.single.title, 'Original Title');
      final preview = await storage.getSessionPreview('recover_idx');
      expect(preview?.preview, 'original body');

      // Corrupt primary with NO backup -> quarantine removes stale index entry.
      final backup = File('${primary.path}.bak');
      if (await backup.exists()) await backup.delete();
      await primary.writeAsString('{corrupt again');
      expect(await storage.getSession('recover_idx'), isNull);
      expect(await storage.getSessionsSummary(), isEmpty);
      expect(await storage.getSessionPreview('recover_idx'), isNull);
    });

    test('getSessionPreview returns null when backing file was deleted externally',
        () async {
      final storage = SessionStorage();
      await storage.init();
      await storage.saveSession(ChatSession(
        id: 'vanished',
        title: 'Ghost',
        messages: [ChatMessage.user('boo')],
      ));
      expect((await storage.getSessionPreview('vanished'))?.preview, 'boo');

      final primary = File('${tempDir.path}/clawchat_sessions/vanished.json');
      await primary.delete();

      expect(await storage.getSessionPreview('vanished'), isNull);
    });
  });
}
