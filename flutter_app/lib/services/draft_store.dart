import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Encrypted, allowlisted persistence for composer drafts (§6 NET-6).
///
/// Only draft text is stored, under one key, through the same encrypted
/// platform store the trust/journal state uses - credentials never enter this
/// payload. Quotas keep the store small: per-draft bytes, total bytes and a
/// hard entry count. A corrupted payload reads as empty instead of throwing,
/// so a bad write can never block startup.
class DraftStore {
  DraftStore({
    DraftProtectedStorage? storage,
    DateTime Function()? now,
  })  : _storage = storage ?? FlutterSecureDraftStorage(),
        _now = now ?? DateTime.now;

  static const String storageKey = 'clawchat.drafts.v1';

  /// Hard quotas.
  static const int maxEntries = 64;
  static const int maxDraftBytes = 8 * 1024;
  static const int maxTotalBytes = 64 * 1024;

  final DraftProtectedStorage _storage;
  final DateTime Function() _now;

  /// §6 NET-6: every mutation is serialized through this tail so a
  /// delayed stale write can never clobber a newer draft or resurrect a
  /// draft after clear/dispose.
  Future<void> _queue = Future<void>.value();
  bool _disposed = false;

  /// Restores every persisted draft. Returns an empty map when nothing was
  /// stored or the payload is unreadable.
  Future<Map<String, String>> load() async {
    final raw = await _readRaw();
    if (raw == null || raw.isEmpty) return {};
    final drafts = _decode(raw);
    // Evict oldest entries beyond the quota on load as well, so a store written
    // by an older build cannot keep growing.
    final ordered = drafts.entries.toList()
      ..sort((a, b) => b.value.updatedAt.compareTo(a.value.updatedAt));
    final kept = <String, String>{};
    var total = 0;
    for (final entry in ordered.take(maxEntries)) {
      final bytes = utf8.encode(entry.value.text).length;
      if (bytes > maxDraftBytes) continue;
      if (total + bytes > maxTotalBytes) break;
      total += bytes;
      kept[entry.key] = entry.value.text;
    }
    return kept;
  }

  /// Serializes [action] behind every previously queued mutation.
  Future<void> _enqueue(Future<void> Function() action) {
    final result = _queue.then((_) => action());
    // Keep the chain alive even when an action fails.
    _queue = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> save(String sessionId, String text) {
    if (sessionId.isEmpty) return Future<void>.value();
    final bounded = _truncateToBytes(text, maxDraftBytes);
    return _enqueue(() async {
      if (_disposed) return;
      final drafts = await load();
      if (bounded.isEmpty) {
        drafts.remove(sessionId);
      } else {
        drafts[sessionId] = bounded;
      }
      await _persist(drafts);
    });
  }

  Future<void> remove(String sessionId) {
    if (sessionId.isEmpty) return Future<void>.value();
    return _enqueue(() async {
      if (_disposed) return;
      final drafts = await load();
      if (drafts.remove(sessionId) == null) return;
      await _persist(drafts);
    });
  }

  Future<void> clear() {
    return _enqueue(() async {
      try {
        await _storage.delete(storageKey);
      } catch (_) {
        // Cleanup stays best effort.
      }
    });
  }

  /// Stops accepting new drafts. Mutations queued after this point are
  /// dropped, so a disposed composer can never resurrect cleared content.
  void dispose() {
    _disposed = true;
  }

  /// Entries currently persisted, for the cleanup UI.
  Future<int> entryCount() async => (await load()).length;

  Future<void> _persist(Map<String, String> drafts) async {
    final payload = <String, dynamic>{};
    final ordered = drafts.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    var total = 0;
    var count = 0;
    for (final entry in ordered) {
      if (count >= maxEntries) break;
      final bytes = utf8.encode(entry.value).length;
      if (bytes > maxDraftBytes) continue;
      if (total + bytes > maxTotalBytes) break;
      total += bytes;
      count += 1;
      payload[entry.key] = {
        'text': entry.value,
        'updatedAt': _now().toUtc().millisecondsSinceEpoch,
      };
    }
    try {
      if (payload.isEmpty) {
        await _storage.delete(storageKey);
        return;
      }
      await _storage.write(storageKey, jsonEncode(payload));
    } catch (_) {
      // A draft write must never break the composer.
    }
  }

  Future<String?> _readRaw() async {
    try {
      return await _storage.read(storageKey);
    } catch (_) {
      return null;
    }
  }

  Map<String, _StoredDraft> _decode(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      final drafts = <String, _StoredDraft>{};
      decoded.forEach((key, value) {
        if (key is! String || value is! Map) return;
        final text = value['text'];
        final updatedAt = value['updatedAt'];
        if (text is! String || text.isEmpty) return;
        drafts[key] = _StoredDraft(
          text: text,
          updatedAt: updatedAt is int ? updatedAt : 0,
        );
      });
      return drafts;
    } catch (_) {
      return {};
    }
  }

  static String _truncateToBytes(String value, int maxBytes) {
    final trimmed = value.trimRight();
    if (utf8.encode(trimmed).length <= maxBytes) return trimmed;
    var end = trimmed.length;
    while (
        end > 0 && utf8.encode(trimmed.substring(0, end)).length > maxBytes) {
      end -= 1;
    }
    return trimmed.substring(0, end);
  }
}

class _StoredDraft {
  const _StoredDraft({required this.text, required this.updatedAt});

  final String text;
  final int updatedAt;
}

/// Minimal encrypted key/value surface (satisfied by the platform store).
abstract interface class DraftProtectedStorage {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

/// Production storage: the same encrypted platform store as trust state.
class FlutterSecureDraftStorage implements DraftProtectedStorage {
  FlutterSecureDraftStorage({FlutterSecureStorage? storage})
      : _storage = storage ??
            const FlutterSecureStorage(
              aOptions: AndroidOptions(encryptedSharedPreferences: true),
            );

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);

  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}
