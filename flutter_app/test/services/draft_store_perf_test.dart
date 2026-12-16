import 'dart:convert';

import 'package:clawchat/services/draft_store.dart';
import 'package:flutter_test/flutter_test.dart';

class _MemDraftStorage implements DraftProtectedStorage {
  final Map<String, String> values = {};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;

  @override
  Future<void> delete(String key) async => values.remove(key);
}

void main() {
  group('DraftStore O(N) truncation & LRU eviction', () {
    test('truncates 32,000-char ASCII, CJK, and emoji quickly in O(N)',
        () async {
      final storage = _MemDraftStorage();
      final store = DraftStore(storage: storage);

      final payloads = <String, String>{
        'ascii': 'a' * 32000,
        'cjk': '中' * 32000,
        'emoji': '🚀' * 16000, // 32,000 UTF-16 code units, 64,000 UTF-8 bytes
      };

      for (final entry in payloads.entries) {
        // Warm up JIT/codecs so parallel CI load does not distort median time.
        await store.save('warmup-${entry.key}', entry.value);
        final timesUs = <int>[];
        for (var i = 0; i < 3; i++) {
          final sw = Stopwatch()..start();
          await store.save('s-${entry.key}', entry.value);
          sw.stop();
          timesUs.add(sw.elapsedMicroseconds);
        }
        timesUs.sort();
        expect(
          timesUs[1],
          lessThan(50000),
          reason: '${entry.key} median save took ${timesUs[1]} us',
        );

        final saved = (await store.load())['s-${entry.key}']!;
        final encoded = utf8.encode(saved);
        expect(encoded.length, lessThanOrEqualTo(DraftStore.maxDraftBytes));
        // Must decode back identically (no split UTF-16 surrogate pairs or
        // broken multi-byte sequences).
        expect(utf8.decode(encoded), saved);
      }
    });

    test('stops at exact Unicode code-point boundary for CJK and emoji',
        () async {
      final storage = _MemDraftStorage();
      final store = DraftStore(storage: storage);

      // 8192 bytes / 3 bytes per CJK char = 2730 chars (8190 bytes).
      await store.save('cjk', '汉' * 5000);
      final cjk = (await store.load())['cjk']!;
      expect(cjk.length, 2730);
      expect(utf8.encode(cjk).length, 8190);

      // 1 ASCII byte + emoji (4 bytes each): 8192 - 1 = 8191 -> 2047 emojis
      // (8188 bytes) + 1 ASCII byte = 8189 bytes, no dangling high surrogate.
      await store.save('emoji', 'x${'😀' * 3000}');
      final emoji = (await store.load())['emoji']!;
      expect(utf8.encode(emoji).length, 8189);
      expect(emoji.runes.length, 1 + 2047);
    });

    test('preserves existing updatedAt timestamps and evicts oldest on 65th',
        () async {
      final storage = _MemDraftStorage();
      final fixedClock = DateTime.utc(2026, 12, 16, 12, 0, 0);
      final store = DraftStore(storage: storage, now: () => fixedClock);

      for (var i = 0; i < 64; i++) {
        await store.save('a$i', 'older-$i');
      }
      final before65 =
          jsonDecode(storage.values[DraftStore.storageKey]!) as Map;
      final a10TimeBefore = (before65['a10'] as Map)['updatedAt'] as int;

      // 65th entry with alphabetically last key 'z' must be retained and
      // oldest entry 'a0' must be evicted.
      await store.save('z', 'latest');
      final loaded = await store.load();
      expect(loaded.length, DraftStore.maxEntries);
      expect(loaded['z'], 'latest');
      expect(loaded.containsKey('a0'), isFalse);

      // Unrelated entry's updatedAt was not overwritten during the save of 'z'.
      final after65 = jsonDecode(storage.values[DraftStore.storageKey]!) as Map;
      expect((after65['a10'] as Map)['updatedAt'], a10TimeBefore);
    });

    test('updating an older draft promotes it above subsequent entries',
        () async {
      final storage = _MemDraftStorage();
      final fixedClock = DateTime.utc(2026, 12, 16, 12, 0, 0);
      final store = DraftStore(storage: storage, now: () => fixedClock);

      for (var i = 0; i < 64; i++) {
        await store.save('s$i', 'draft-$i');
      }
      // Refresh s0 so s1 becomes the oldest.
      await store.save('s0', 'refreshed');
      await store.save('s64', 'newest');

      final loaded = await store.load();
      expect(loaded['s0'], 'refreshed');
      expect(loaded['s64'], 'newest');
      expect(loaded.containsKey('s1'), isFalse);
    });
  });
}
