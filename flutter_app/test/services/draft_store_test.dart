import 'dart:async';
import 'dart:convert';

import 'package:clawchat/services/draft_store.dart';
import 'package:flutter_test/flutter_test.dart';

class _MemoryDraftStorage implements DraftProtectedStorage {
  final Map<String, String> values = {};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;

  @override
  Future<void> delete(String key) async => values.remove(key);
}

/// §6 NET-6: drafts are encrypted-persistence-backed, quota-bounded and
/// restorable after a process restart.
void main() {
  group('DraftStore', () {
    test('a new store instance restores drafts after a restart', () async {
      final storage = _MemoryDraftStorage();
      final first = DraftStore(storage: storage);
      await first.save('session-a', 'draft text');
      await first.save('session-b', 'second draft');

      // A fresh process: new store over the same encrypted payload.
      final restarted = DraftStore(storage: storage);
      expect(await restarted.load(), {
        'session-a': 'draft text',
        'session-b': 'second draft',
      });
      expect(storage.values.keys.single, DraftStore.storageKey);
    });

    test('only draft text is persisted (no credentials)', () async {
      final storage = _MemoryDraftStorage();
      final store = DraftStore(storage: storage);
      await store.save('s', 'hello');
      final raw = storage.values[DraftStore.storageKey]!;
      expect(raw, contains('hello'));
      expect(raw, isNot(contains('sk-')));
      expect(raw, isNot(contains('apiKey')));
      expect(raw, isNot(contains('token')));
    });

    test('enforces the per-draft byte quota on save', () async {
      final storage = _MemoryDraftStorage();
      final store = DraftStore(storage: storage);
      await store.save('s', 'x' * (DraftStore.maxDraftBytes + 500));
      final restored = await store.load();
      expect(utf8.encode(restored['s']!).length,
          lessThanOrEqualTo(DraftStore.maxDraftBytes));
    });

    test('enforces the total byte quota across drafts', () async {
      final storage = _MemoryDraftStorage();
      final store = DraftStore(storage: storage);
      final chunk = 'y' * 7000;
      for (var i = 0; i < 20; i++) {
        await store.save('session-$i', chunk);
      }
      final restored = await store.load();
      final total = restored.values
          .fold<int>(0, (sum, text) => sum + utf8.encode(text).length);
      expect(restored.length, lessThanOrEqualTo(DraftStore.maxEntries));
      expect(total, lessThanOrEqualTo(DraftStore.maxTotalBytes));
    });

    test('an empty draft removes the entry and the last entry clears the key',
        () async {
      final storage = _MemoryDraftStorage();
      final store = DraftStore(storage: storage);
      await store.save('s', 'text');
      expect(await store.entryCount(), 1);
      await store.save('s', '');
      expect(await store.entryCount(), 0);
      expect(storage.values, isEmpty);
    });

    test('remove and clear delete persisted drafts', () async {
      final storage = _MemoryDraftStorage();
      final store = DraftStore(storage: storage);
      await store.save('a', 'one');
      await store.save('b', 'two');
      await store.remove('a');
      expect(await store.load(), {'b': 'two'});
      await store.clear();
      expect(await store.load(), isEmpty);
      expect(storage.values, isEmpty);
    });

    test('a delayed stale write cannot clobber a newer draft', () async {
      final storage = _BlockingDraftStorage();
      final store = DraftStore(storage: storage);
      final first = store.save('s', 'v1');
      final second = store.save('s', 'v2');
      // The older write is still in flight while the newer one was requested.
      await storage.firstWriteBlocked.future
          .timeout(const Duration(seconds: 2));
      storage.releaseNextWrite();
      await first;
      await second;
      expect(await store.load(), {'s': 'v2'});
    });

    test('clear during an in-flight save ends empty', () async {
      final storage = _BlockingDraftStorage();
      final store = DraftStore(storage: storage);
      final save = store.save('s', 'draft');
      final clear = store.clear();
      await storage.firstWriteBlocked.future
          .timeout(const Duration(seconds: 2));
      storage.releaseNextWrite();
      await save;
      await clear;
      expect(await store.load(), isEmpty);
      expect(storage.values, isEmpty);
    });

    test('dispose drops later writes and a restart keeps the committed state',
        () async {
      final storage = _MemoryDraftStorage();
      final store = DraftStore(storage: storage);
      await store.save('s', 'kept');
      store.dispose();
      await store.save('s', 'late');
      await store.remove('s');
      expect(await store.load(), {'s': 'kept'});
      final restarted = DraftStore(storage: storage);
      expect(await restarted.load(), {'s': 'kept'});
    });

    test('a corrupted payload reads as empty instead of throwing', () async {
      final storage = _MemoryDraftStorage();
      storage.values[DraftStore.storageKey] = '{not json';
      final store = DraftStore(storage: storage);
      expect(await store.load(), isEmpty);
      // And a subsequent save repairs the store.
      await store.save('s', 'recovered');
      expect(await store.load(), {'s': 'recovered'});
    });

    test('a failing storage never breaks the composer', () async {
      final store = DraftStore(storage: _FailingDraftStorage());
      await expectLater(store.save('s', 'text'), completes);
      expect(await store.load(), isEmpty);
    });
  });
}

class _BlockingDraftStorage implements DraftProtectedStorage {
  final Map<String, String> values = {};
  final List<Completer<void>> _gates = [];
  bool _blockNextWrite = true;
  final Completer<void> firstWriteBlocked = Completer<void>();

  void releaseNextWrite() {
    if (_gates.isNotEmpty) _gates.removeAt(0).complete();
  }

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async {
    if (_blockNextWrite) {
      _blockNextWrite = false;
      final gate = Completer<void>();
      _gates.add(gate);
      if (!firstWriteBlocked.isCompleted) firstWriteBlocked.complete();
      await gate.future;
    }
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async => values.remove(key);
}

class _FailingDraftStorage implements DraftProtectedStorage {
  @override
  Future<String?> read(String key) async => throw StateError('read failed');

  @override
  Future<void> write(String key, String value) async =>
      throw StateError('write failed');

  @override
  Future<void> delete(String key) async => throw StateError('delete failed');
}
