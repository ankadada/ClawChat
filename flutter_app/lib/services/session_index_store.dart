import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:uuid/uuid.dart';

import '../models/chat_models.dart';

class SessionSummary {
  final String id;
  final String title;
  final DateTime createdAt;
  final DateTime updatedAt;
  final String? folder;

  SessionSummary({
    required this.id,
    required this.title,
    required this.createdAt,
    required this.updatedAt,
    this.folder,
  });
}

class SessionPreview {
  final String? preview;
  final String? modelOverride;

  /// The workspace the session belongs to, or null for sessions written
  /// before workspaces existed (they resolve to the active workspace).
  final String? workspaceId;

  const SessionPreview({
    this.preview,
    this.modelOverride,
    this.workspaceId,
  });
}

/// Lightweight metadata entry persisted in `session_index.json`.
class SessionIndexEntry {
  const SessionIndexEntry({
    required this.id,
    required this.title,
    required this.createdAt,
    required this.updatedAt,
    this.folder,
    this.modelOverride,
    this.workspaceId,
    this.preview,
    this.contentHash,
  });

  final String id;
  final String title;
  final DateTime createdAt;
  final DateTime updatedAt;
  final String? folder;
  final String? modelOverride;
  final String? workspaceId;
  final String? preview;
  final String? contentHash;

  SessionSummary toSummary() => SessionSummary(
        id: id,
        title: title,
        createdAt: createdAt,
        updatedAt: updatedAt,
        folder: folder,
      );

  SessionPreview toPreview() => SessionPreview(
        preview: preview,
        modelOverride: modelOverride,
        workspaceId: workspaceId,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'createdAt': createdAt.toIso8601String(),
        'updatedAt': updatedAt.toIso8601String(),
        if (folder != null) 'folder': folder,
        if (modelOverride != null) 'modelOverride': modelOverride,
        if (workspaceId != null) 'workspaceId': workspaceId,
        if (preview != null) 'preview': preview,
        if (contentHash != null) 'contentHash': contentHash,
      };

  static SessionIndexEntry? fromJson(Map<dynamic, dynamic> json) {
    final id = json['id'];
    final title = json['title'];
    final createdAt = DateTime.tryParse(json['createdAt']?.toString() ?? '');
    final updatedAt = DateTime.tryParse(json['updatedAt']?.toString() ?? '');
    if (id is! String ||
        id.isEmpty ||
        title is! String ||
        createdAt == null ||
        updatedAt == null) {
      return null;
    }
    return SessionIndexEntry(
      id: id,
      title: title,
      createdAt: createdAt,
      updatedAt: updatedAt,
      folder: json['folder'] as String?,
      modelOverride: json['modelOverride'] as String?,
      workspaceId: json['workspaceId'] as String?,
      preview: json['preview'] as String?,
      contentHash: json['contentHash'] as String?,
    );
  }

  static SessionIndexEntry fromSession(
    ChatSession session, {
    String? contentHash,
  }) {
    return SessionIndexEntry(
      id: session.id,
      title: session.title,
      createdAt: session.createdAt,
      updatedAt: session.updatedAt,
      folder: session.folder,
      modelOverride: session.modelOverride,
      workspaceId: session.workspaceId,
      preview: SessionIndexStore.extractPreviewText(session),
      contentHash: contentHash,
    );
  }
}

final class _CommittedFingerprint {
  const _CommittedFingerprint({
    required this.generation,
    required this.fingerprint,
  });

  final int generation;
  final String fingerprint;
}

/// Manages the rebuildable `.session_index.meta` metadata index and in-memory
/// content-fingerprint cache used by [SessionStorage] to avoid full-body reads
/// on [SessionStorage.getSessionsSummary] and skip identical back-to-back
/// writes.
class SessionIndexStore {
  /// Leading-dot non-`.json` filename outside the valid session ID namespace
  /// (`^[A-Za-z0-9_-]+$`) so it can never collide with an imported or saved
  /// session whose ID is `session_index`.
  static const String indexFileName = '.session_index.meta';
  static const String _legacyIndexFileName = 'session_index.json';
  static const String indexSchema = 'clawchat.session-index';
  static const int indexVersion = 1;

  final Map<String, SessionIndexEntry> _entries = {};
  final Map<String, _CommittedFingerprint> _committed = {};
  bool _loaded = false;
  bool _legacyMigrationChecked = false;
  Future<void> _writeTail = Future<void>.value();

  File indexFile(Directory sessionsDir) =>
      File('${sessionsDir.path}${Platform.pathSeparator}$indexFileName');

  bool isIndexFileName(String filename) => filename == indexFileName;

  /// Whether [sessionId] at [generation] already has [fingerprint] durably
  /// committed on disk.
  bool matchesCommitted(String sessionId, int generation, String fingerprint) {
    final existing = _committed[sessionId];
    return existing != null &&
        existing.generation == generation &&
        existing.fingerprint == fingerprint;
  }

  /// Marks [fingerprint] as durably committed for [sessionId] at [generation].
  void recordCommitted(String sessionId, int generation, String fingerprint) {
    _committed[sessionId] = _CommittedFingerprint(
      generation: generation,
      fingerprint: fingerprint,
    );
  }

  /// Drops committed-fingerprint tracking for [sessionId] (on delete,
  /// tombstone, corruption recovery, or failed save).
  void invalidateCommitted(String sessionId) {
    _committed.remove(sessionId);
  }

  /// Clears in-memory state (e.g. after [SessionStorage.clearAll]).
  void resetInMemory() {
    _entries.clear();
    _committed.clear();
    _loaded = false;
    _legacyMigrationChecked = false;
  }

  /// Loads `.session_index.meta` once if present and valid. Corrupted or
  /// missing index files are treated as empty and rebuilt lazily on demand.
  Future<bool> _ensureLoaded(Directory sessionsDir) async {
    if (_loaded) return true;
    _loaded = true;
    await migrateLegacyIndexIfPresent(sessionsDir);
    final file = indexFile(sessionsDir);
    if (!await file.exists()) return false;
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map ||
          decoded['schema'] != indexSchema ||
          decoded['version'] != indexVersion ||
          decoded['entries'] is! Map) {
        return false;
      }
      final rawEntries = decoded['entries'] as Map;
      for (final entry in rawEntries.entries) {
        if (entry.key is! String || entry.value is! Map) continue;
        final parsed = SessionIndexEntry.fromJson(entry.value as Map);
        if (parsed != null && parsed.id == entry.key) {
          _entries[parsed.id] = parsed;
        }
      }
      return true;
    } catch (_) {
      _entries.clear();
      return false;
    }
  }

  /// Moves a legacy `session_index.json` ONLY when it contains our index
  /// schema header, leaving any real user/imported session named
  /// `session_index` completely untouched. Safe to call during storage init
  /// before any session directory enumeration.
  Future<void> migrateLegacyIndexIfPresent(Directory sessionsDir) async {
    if (_legacyMigrationChecked) return;
    _legacyMigrationChecked = true;
    final legacy = File(
      '${sessionsDir.path}${Platform.pathSeparator}$_legacyIndexFileName',
    );
    if (!await legacy.exists()) return;
    try {
      final raw = await legacy.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is Map && decoded['schema'] == indexSchema) {
        final target = indexFile(sessionsDir);
        if (!await target.exists()) {
          await legacy.rename(target.path);
        } else {
          await legacy.delete();
        }
      }
    } catch (_) {}
  }

  /// Upserts a pre-built immutable [entry] and persists `session_index.json`
  /// atomically.
  Future<void> upsertEntry(
    Directory sessionsDir,
    SessionIndexEntry entry,
  ) async {
    await _ensureLoaded(sessionsDir);
    _entries[entry.id] = entry;
    await _persistSerialized(sessionsDir);
  }

  /// Upserts metadata for [session] and persists `session_index.json`
  /// atomically.
  Future<void> upsertSession(
    Directory sessionsDir,
    ChatSession session, {
    String? contentHash,
  }) =>
      upsertEntry(
        sessionsDir,
        SessionIndexEntry.fromSession(session, contentHash: contentHash),
      );

  /// Removes [sessionId] from the index and committed cache.
  Future<void> removeSession(Directory sessionsDir, String sessionId) async {
    _committed.remove(sessionId);
    await _ensureLoaded(sessionsDir);
    final removed = _entries.remove(sessionId) != null;
    if (removed) {
      await _persistSerialized(sessionsDir);
    }
  }

  /// Returns sorted [SessionSummary] entries using `session_index.json`,
  /// lazily reading only sessions missing from the index and pruning stale
  /// entries whose files no longer exist.
  Future<List<SessionSummary>> getSummaries({
    required Directory sessionsDir,
    required Set<String> liveIds,
    required Future<ChatSession?> Function(String id) loadSession,
  }) async {
    final hadValidIndexFile = await _ensureLoaded(sessionsDir);
    var dirty = !hadValidIndexFile && liveIds.isNotEmpty;

    final staleIds =
        _entries.keys.where((id) => !liveIds.contains(id)).toList();
    for (final id in staleIds) {
      _entries.remove(id);
      _committed.remove(id);
      dirty = true;
    }

    for (final id in liveIds) {
      if (_entries.containsKey(id)) continue;
      final session = await loadSession(id);
      if (session != null) {
        _entries[id] = SessionIndexEntry.fromSession(
          session,
          contentHash: computeContentFingerprint(session),
        );
        dirty = true;
      }
    }

    if (dirty) {
      await _persistSerialized(sessionsDir);
    }

    final summaries = _entries.values
        .where((entry) => liveIds.contains(entry.id))
        .map((entry) => entry.toSummary())
        .toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return summaries;
  }

  /// Returns a [SessionPreview] from the index if cached and still backed by a
  /// live file on disk, falling back to [loadSession] on cache miss.
  Future<SessionPreview?> getPreview({
    required Directory sessionsDir,
    required String id,
    required Future<bool> Function() existsOnDisk,
    required Future<ChatSession?> Function(String id) loadSession,
  }) async {
    await _ensureLoaded(sessionsDir);
    if (!await existsOnDisk()) {
      await removeSession(sessionsDir, id);
      return null;
    }
    final cached = _entries[id];
    if (cached != null) return cached.toPreview();
    final session = await loadSession(id);
    if (session == null) return null;
    final entry = SessionIndexEntry.fromSession(
      session,
      contentHash: computeContentFingerprint(session),
    );
    _entries[id] = entry;
    await _persistSerialized(sessionsDir);
    return entry.toPreview();
  }

  Future<void> _persistSerialized(Directory sessionsDir) {
    final snapshot = Map<String, SessionIndexEntry>.of(_entries);
    final op = _writeTail.then((_) => _writeIndex(sessionsDir, snapshot));
    _writeTail = op.then<void>((_) {}, onError: (Object _) {});
    return op;
  }

  Future<void> _writeIndex(
    Directory sessionsDir,
    Map<String, SessionIndexEntry> entries,
  ) async {
    final file = indexFile(sessionsDir);
    try {
      if (entries.isEmpty) {
        if (await file.exists()) {
          await file.delete();
        }
        return;
      }
      if (!await sessionsDir.exists()) {
        await sessionsDir.create(recursive: true);
      }
      final encoded = jsonEncode({
        'schema': indexSchema,
        'version': indexVersion,
        'entries': {
          for (final entry in entries.entries) entry.key: entry.value.toJson(),
        },
      });
      final temp = File('${file.path}.tmp-${const Uuid().v4()}');
      await temp.writeAsString(encoded, flush: true);
      try {
        await temp.rename(file.path);
      } finally {
        if (await temp.exists()) {
          await temp.delete();
        }
      }
    } catch (_) {
      // Index is strictly rebuildable; a best-effort index write failure must
      // never fail a session save or delete.
    }
  }

  /// Extracts the latest non-empty message preview directly from [session]
  /// without round-tripping through `toJson()`.
  static String? extractPreviewText(ChatSession session) {
    for (final message in session.messages.reversed) {
      final preview = _previewTextFromMessage(message);
      if (preview != null) return preview;
    }
    return null;
  }

  static String? _previewTextFromMessage(ChatMessage message) {
    final activeAlt = message.activeAlternative;
    final alternatives = message.alternatives;
    if (activeAlt >= 0 &&
        alternatives != null &&
        activeAlt < alternatives.length) {
      final altText = _nonEmptyText(alternatives[activeAlt]);
      if (altText != null) return altText;
    }
    final parts = <String>[];
    for (final block in message.content) {
      if (block is! TextContent) continue;
      final compact = _nonEmptyText(block.text);
      if (compact != null) parts.add(compact);
    }
    return parts.isEmpty ? null : parts.join('\n');
  }

  static String? _nonEmptyText(String text) {
    final trimmed = text.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  /// Computes a fast, deterministic content fingerprint for [session]
  /// excluding [ChatSession.updatedAt] (which `saveSession` bumps on every
  /// invocation). Walks live fields in-memory without allocating intermediate
  /// JSON maps or strings.
  static String computeContentFingerprint(ChatSession session) {
    final hasher = _DualHash();
    hasher.addString(session.id);
    hasher.addString(session.title);
    hasher.addInt(session.createdAt.microsecondsSinceEpoch);
    hasher.addNullableString(session.modelOverride);
    hasher.addNullableString(session.baseUrlOverride);
    hasher.addNullableString(session.apiFormatOverride);
    hasher.addNullableString(session.systemPrompt);
    hasher.addNullableString(session.folder);
    hasher.addNullableString(session.modelGroupId);
    hasher.addNullableString(session.workspaceId);
    hasher.addNullableString(session.codexThreadId);
    hasher.addNullableString(session.parentSessionId);
    hasher.addNullableString(session.parentSessionTitle);
    hasher.addNullableInt(session.forkedFromMessageIndex);
    hasher.addBool(session.userRenamed);

    final summary = session.contextSummary;
    if (summary == null) {
      hasher.addInt(0);
    } else {
      hasher.addInt(1);
      hasher.addInt(summary.version);
      hasher.addString(summary.text);
      hasher.addInt(summary.coveredMessageCount);
      hasher.addString(summary.coveredDigest);
      hasher.addInt(summary.sourceEstimatedTokens);
      hasher.addInt(summary.summaryEstimatedTokens);
      hasher.addInt(summary.createdAt.microsecondsSinceEpoch);
      hasher.addInt(summary.updatedAt.microsecondsSinceEpoch);
      hasher.addNullableString(summary.model);
      hasher.addNullableString(summary.apiFormat);
    }

    final run = session.inFlightAgentRun;
    if (run == null) {
      hasher.addInt(0);
    } else {
      hasher.addInt(1);
      hasher.addInt(run.version);
      hasher.addString(run.runAttemptId);
      hasher.addInt(run.phase.index);
      hasher.addInt(run.startedAt.microsecondsSinceEpoch);
      hasher.addInt(run.updatedAt.microsecondsSinceEpoch);
      hasher.addBool(run.metadataCorrupted);
      final skill = run.skillActivation;
      if (skill == null) {
        hasher.addInt(0);
      } else {
        hasher.addInt(1);
        hasher.addString(skill.sourceRunAttemptId);
        hasher.addString(skill.skillId);
        hasher.addString(skill.trustDigest);
      }
      hasher.addInt(run.toolAttempts.length);
      for (final attempt in run.toolAttempts) {
        hasher.addString(attempt.operationId);
        hasher.addString(attempt.toolName);
        hasher.addInt(attempt.risk.index);
        hasher.addInt(attempt.lifecycle.index);
        hasher.addInt(attempt.proposedAt.microsecondsSinceEpoch);
        hasher.addInt(attempt.updatedAt.microsecondsSinceEpoch);
        hasher.addNullableInt(
            attempt.executionStartedAt?.microsecondsSinceEpoch);
        hasher.addBool(attempt.executionOutcomeKnown);
      }
    }

    hasher.addInt(session.pendingWorkspaceImports.length);
    for (final receipt in session.pendingWorkspaceImports) {
      hasher.addInt(receipt.schemaVersion);
      hasher.addString(receipt.operationId);
      hasher.addString(receipt.storedPath);
      hasher.addInt(receipt.size);
      hasher.addString(receipt.sha256);
      hasher.addString(receipt.displayName);
    }

    hasher.addInt(session.messages.length);
    for (final message in session.messages) {
      _hashMessage(hasher, message);
    }
    return hasher.finish(session.messages.length);
  }

  static void _hashMessage(_DualHash hasher, ChatMessage message) {
    hasher.addString(message.role);
    hasher.addInt(message.timestamp.microsecondsSinceEpoch);
    hasher.addBool(message.isSystemNotice);
    final err = message.assistantError;
    if (err == null) {
      hasher.addInt(0);
    } else {
      hasher.addInt(1);
      hasher.addString(err.message);
      hasher.addString(err.code);
      hasher.addBool(err.canRetry);
      hasher.addNullableString(err.source);
      hasher.addNullableString(err.fallbackReasonCode);
      hasher.addNullableString(err.fallbackReasonLabel);
      hasher.addInt(err.retryAction.index);
      hasher.addNullableString(err.recoveryRunAttemptId);
    }
    hasher.addNullableInt(message.inputTokens);
    hasher.addNullableInt(message.outputTokens);
    hasher.addNullableInt(message.cacheReadInputTokens);
    hasher.addNullableInt(message.cacheCreationInputTokens);
    hasher.addBool(message.inputTokensIncludeCache);
    hasher.addInt(message.activeAlternative);
    final alts = message.alternatives;
    if (alts == null) {
      hasher.addInt(-1);
    } else {
      hasher.addInt(alts.length);
      for (final alt in alts) {
        hasher.addString(alt);
      }
    }
    final provs = message.alternativeProvenance;
    if (provs == null) {
      hasher.addInt(-1);
    } else {
      hasher.addInt(provs.length);
      for (final prov in provs) {
        _hashProvenance(hasher, prov);
      }
    }
    _hashProvenance(hasher, message.currentProvenance);
    hasher.addInt(message.content.length);
    for (final block in message.content) {
      switch (block) {
        case TextContent():
          hasher.addInt(1);
          hasher.addString(block.text);
          hasher.addNullableString(block.reasoningContent);
        case ImageContent():
          hasher.addInt(2);
          hasher.addString(block.mediaType);
          hasher.addNullableString(block.filename);
          hasher.addString(block.data);
        case ToolUseContent():
          hasher.addInt(3);
          hasher.addString(block.id);
          hasher.addString(block.name);
          hasher.addDynamic(block.input);
          hasher.addNullableString(block.output);
          hasher.addBool(block.isError);
        case ToolResultContent():
          hasher.addInt(4);
          hasher.addString(block.toolUseId);
          hasher.addString(block.output);
          hasher.addNullableString(block.forLlm);
          hasher.addNullableString(block.summary);
          hasher.addDynamic(block.metadata);
          hasher.addBool(block.isError);
          hasher.addString(block.trust);
          hasher.addNullableInt(block.durationMs);
      }
    }
  }

  static void _hashProvenance(
    _DualHash hasher,
    AssistantOutcomeProvenance? prov,
  ) {
    if (prov == null) {
      hasher.addInt(0);
    } else {
      hasher.addInt(1);
      hasher.addString(prov.model);
      hasher.addNullableInt(prov.outputTokens);
      hasher.addNullableInt(prov.latencyMs);
    }
  }
}

final class _DualHash {
  int _h1 = 0x811c9dc5;
  int _h2 = 0x9e3779b9;

  void addInt(int value) {
    final lo = value & 0xFFFFFFFF;
    final hi = (value >>> 32) & 0xFFFFFFFF;
    _h1 = ((_h1 ^ lo) * 0x01000193) & 0xFFFFFFFF;
    _h1 = ((_h1 ^ hi) * 0x01000193) & 0xFFFFFFFF;
    _h2 = (((_h2 << 5) | (_h2 >>> 27)) ^ (lo * 0x85ebca6b)) & 0xFFFFFFFF;
    _h2 = ((_h2 + hi + 0xc2b2ae35) * 0x27d4eb2d) & 0xFFFFFFFF;
  }

  void addBool(bool value) => addInt(value ? 1 : 0);

  void addNullableInt(int? value) {
    if (value == null) {
      addInt(0x7fffffff);
    } else {
      addInt(1);
      addInt(value);
    }
  }

  void addString(String value) {
    final len = value.length;
    addInt(len);
    addInt(value.hashCode);
    if (len == 0) return;
    if (len <= 64) {
      for (var i = 0; i < len; i++) {
        addInt(value.codeUnitAt(i));
      }
    } else {
      // String.hashCode in Dart VM covers the full string and caches in header;
      // mix boundary and evenly-spaced samples into lane 2 for extra safety.
      addInt(value.codeUnitAt(0));
      addInt(value.codeUnitAt(len >> 2));
      addInt(value.codeUnitAt(len >> 1));
      addInt(value.codeUnitAt((len * 3) >> 2));
      addInt(value.codeUnitAt(len - 1));
    }
  }

  void addNullableString(String? value) {
    if (value == null) {
      addInt(0x55aa55aa);
    } else {
      addInt(0x11223344);
      addString(value);
    }
  }

  void addDynamic(Object? value) {
    if (value == null) {
      addInt(0);
    } else if (value is String) {
      addInt(1);
      addString(value);
    } else if (value is int) {
      addInt(2);
      addInt(value);
    } else if (value is double) {
      addInt(3);
      addInt(value.hashCode);
    } else if (value is bool) {
      addInt(4);
      addBool(value);
    } else if (value is List) {
      addInt(5);
      addInt(value.length);
      for (final item in value) {
        addDynamic(item);
      }
    } else if (value is Map) {
      addInt(6);
      addInt(value.length);
      for (final entry in value.entries) {
        addDynamic(entry.key);
        addDynamic(entry.value);
      }
    } else {
      addInt(7);
      addString(value.toString());
    }
  }

  String finish(int messageCount) =>
      '${_h1.toRadixString(16)}:${_h2.toRadixString(16)}:$messageCount';
}
