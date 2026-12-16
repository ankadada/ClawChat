import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:http/http.dart' as http;

import 'llm_content_sanitizer.dart';

class EncryptedContentError implements Exception {
  final String message;
  final String? code;
  final int? statusCode;

  const EncryptedContentError(
    this.message, {
    this.code,
    this.statusCode,
  });

  @override
  String toString() => message;
}

/// Structured HTTP failure carrying status code and optional server-provided
/// `Retry-After` duration so retry budgets do not rely solely on regex parsing.
class LlmHttpException implements Exception {
  const LlmHttpException({
    required this.provider,
    required this.statusCode,
    required this.message,
    this.retryAfter,
  });

  final String provider;
  final int statusCode;
  final String message;
  final Duration? retryAfter;

  bool get isRateLimited => statusCode == 429;
  bool get isServerError => statusCode >= 500 && statusCode <= 599;
  bool get isRetryable => isRateLimited || isServerError;

  @override
  String toString() => message;
}

/// Per-turn retry budget shared across initial HTTP connect retries and
/// mid-stream SSE reconnects so persistent 429 / 5xx failures cannot multiply
/// across nested retry loops.
class LlmRetryBudget {
  LlmRetryBudget({
    this.maxConnectRetries = LlmRetryPolicy.defaultMaxConnectRetries,
    this.maxStreamReconnects = LlmRetryPolicy.defaultMaxStreamReconnects,
    this.maxTotalRetries = LlmRetryPolicy.defaultMaxTotalRetries,
  });

  final int maxConnectRetries;
  final int maxStreamReconnects;
  final int maxTotalRetries;

  int _connectRetriesUsed = 0;
  int _streamReconnectsUsed = 0;
  int _totalRetriesUsed = 0;
  int _totalAttempts = 0;

  int get connectRetriesUsed => _connectRetriesUsed;
  int get streamReconnectsUsed => _streamReconnectsUsed;
  int get totalRetriesUsed => _totalRetriesUsed;
  int get totalAttempts => _totalAttempts;
  int get remainingTotalRetries =>
      math.max(0, maxTotalRetries - _totalRetriesUsed);

  bool get canRetryConnect =>
      _connectRetriesUsed < maxConnectRetries &&
      _totalRetriesUsed < maxTotalRetries;

  bool get canReconnectStream =>
      _streamReconnectsUsed < maxStreamReconnects &&
      _totalRetriesUsed < maxTotalRetries;

  void recordAttempt() {
    _totalAttempts += 1;
  }

  /// Consumes one connect retry slot and returns its 0-based retry index.
  int consumeConnectRetry() {
    final index = _connectRetriesUsed;
    _connectRetriesUsed += 1;
    _totalRetriesUsed += 1;
    return index;
  }

  /// Consumes one mid-stream reconnect slot and returns its 0-based index.
  int consumeStreamReconnect() {
    final index = _streamReconnectsUsed;
    _streamReconnectsUsed += 1;
    _totalRetriesUsed += 1;
    return index;
  }
}

/// Unified retry classification, `Retry-After` parsing, and jittered backoff
/// calculations for [LlmService].
class LlmRetryPolicy {
  LlmRetryPolicy({
    this.maxConnectRetries = defaultMaxConnectRetries,
    this.maxStreamReconnects = defaultMaxStreamReconnects,
    this.maxTotalRetries = defaultMaxTotalRetries,
    this.baseBackoff = defaultBaseBackoff,
    this.maxBackoff = defaultMaxBackoff,
    this.maxRetryAfter = defaultMaxRetryAfter,
    math.Random? random,
  }) : _random = random ?? math.Random();

  static const int defaultMaxConnectRetries = 3;
  static const int defaultMaxStreamReconnects = 2;
  static const int defaultMaxTotalRetries = 3;
  static const Duration defaultBaseBackoff = Duration(seconds: 2);
  static const Duration defaultMaxBackoff = Duration(seconds: 30);
  static const Duration defaultMaxRetryAfter = Duration(seconds: 60);

  static final RegExp _retryableStatusPattern = RegExp(r'\((429|5\d{2})\)');

  final int maxConnectRetries;
  final int maxStreamReconnects;
  final int maxTotalRetries;
  final Duration baseBackoff;
  final Duration maxBackoff;
  final Duration maxRetryAfter;
  final math.Random _random;

  LlmRetryBudget newBudget() => LlmRetryBudget(
        maxConnectRetries: maxConnectRetries,
        maxStreamReconnects: maxStreamReconnects,
        maxTotalRetries: maxTotalRetries,
      );

  static bool isRetryableStatusCode(int statusCode) =>
      statusCode == 429 || (statusCode >= 500 && statusCode <= 599);

  static bool isRetryableErrorMessage(String msg) =>
      _retryableStatusPattern.hasMatch(msg);

  /// Parses an RFC 9110 `Retry-After` header (delta-seconds or HTTP-date).
  Duration? parseRetryAfter(String? rawHeader, {required DateTime now}) {
    if (rawHeader == null) return null;
    final trimmed = rawHeader.trim();
    if (trimmed.isEmpty) return null;

    final seconds = double.tryParse(trimmed);
    if (seconds != null && seconds.isFinite) {
      if (seconds <= 0) return Duration.zero;
      final ms = (seconds * 1000).round();
      final duration = Duration(milliseconds: ms);
      return duration > maxRetryAfter ? maxRetryAfter : duration;
    }

    try {
      final retryDate = HttpDate.parse(trimmed);
      final delta = retryDate.difference(now.toUtc());
      if (delta <= Duration.zero) return Duration.zero;
      return delta > maxRetryAfter ? maxRetryAfter : delta;
    } catch (_) {
      return null;
    }
  }

  /// Sanitizes error response bodies to avoid leaking API keys or secrets.
  static String sanitizeErrorBody(String body) {
    String sanitized =
        body.length > 500 ? '${body.substring(0, 500)}...' : body;
    sanitized = sanitized.replaceAll(
      RegExp(r'(sk-|key-|api-)[a-zA-Z0-9_-]{10,}'),
      '[REDACTED]',
    );
    return const LlmContentSanitizer().sanitizeText(sanitized).text;
  }

  /// Builds a structured Anthropic API exception (or [EncryptedContentError]).
  Exception buildAnthropicApiException(
    int statusCode,
    String body, {
    String? retryAfterHeader,
    required DateTime now,
  }) {
    final sanitizedBody = sanitizeErrorBody(body);
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map) {
        final error = decoded['error'];
        if (error is Map) {
          final code = error['code']?.toString();
          final message = error['message']?.toString() ?? sanitizedBody;
          if (code == 'invalid_encrypted_content') {
            return EncryptedContentError(
              'Anthropic API error ($statusCode): ${sanitizeErrorBody(message)}',
              code: code,
              statusCode: statusCode,
            );
          }
        }
      }
    } catch (_) {
      // Fall through to generic sanitized error.
    }
    if (sanitizedBody.contains('invalid_encrypted_content')) {
      return EncryptedContentError(
        'Anthropic API error ($statusCode): $sanitizedBody',
        code: 'invalid_encrypted_content',
        statusCode: statusCode,
      );
    }
    return LlmHttpException(
      provider: 'Anthropic',
      statusCode: statusCode,
      message: 'Anthropic API error ($statusCode): $sanitizedBody',
      retryAfter: parseRetryAfter(retryAfterHeader, now: now),
    );
  }

  /// Builds a structured OpenAI-compatible API exception.
  LlmHttpException buildOpenAiApiException(
    int statusCode,
    String body, {
    String? retryAfterHeader,
    required DateTime now,
  }) {
    return LlmHttpException(
      provider: 'OpenAI',
      statusCode: statusCode,
      message: 'OpenAI API error ($statusCode): ${sanitizeErrorBody(body)}',
      retryAfter: parseRetryAfter(retryAfterHeader, now: now),
    );
  }

  /// Extracts a server-provided `Retry-After` duration from [error] if present.
  Duration? retryAfterFromError(Object error) {
    if (error is LlmHttpException) {
      return error.retryAfter;
    }
    return null;
  }

  /// Whether a connect-phase error is eligible for retry.
  bool isRetryableConnectError(
    Object error, {
    required bool isMaxWallClockTimeout,
  }) {
    if (error is http.RequestAbortedException) return false;
    if (error is TimeoutException) {
      return !isMaxWallClockTimeout;
    }
    if (error is LlmHttpException) {
      return error.isRetryable;
    }
    return error is http.ClientException ||
        error is SocketException ||
        error is HttpException ||
        error is IOException ||
        (error is Exception && isRetryableErrorMessage(error.toString()));
  }

  /// Whether a mid-stream read error is eligible for stream reconnect.
  bool isRetryableStreamError(
    Object error, {
    required bool isMaxWallClockTimeout,
  }) {
    return isRetryableConnectError(
      error,
      isMaxWallClockTimeout: isMaxWallClockTimeout,
    );
  }

  /// Computes the next retry delay, honoring [retryAfter] with additive
  /// jitter when provided, or applying bounded jittered exponential backoff
  /// otherwise. Returns `null` when [wallRemaining] is already exhausted.
  Duration? computeDelay({
    required int retryIndex,
    required Duration wallRemaining,
    Duration? retryAfter,
  }) {
    if (wallRemaining <= Duration.zero) return null;

    late final Duration candidate;
    if (retryAfter != null) {
      final bounded = retryAfter.isNegative
          ? Duration.zero
          : (retryAfter > maxRetryAfter ? maxRetryAfter : retryAfter);
      // Respect Retry-After as a lower bound and add small positive jitter to
      // avoid synchronized retries across clients.
      final maxJitterMs =
          math.min(1000, math.max(100, (bounded.inMilliseconds * 0.25).round()));
      final jitterMs =
          bounded == Duration.zero ? 0 : (_random.nextDouble() * maxJitterMs).round();
      candidate = bounded + Duration(milliseconds: jitterMs);
    } else {
      final shift = retryIndex.clamp(0, 10);
      final rawMs = baseBackoff.inMilliseconds * (1 << shift);
      final cappedMs = math.min(rawMs, maxBackoff.inMilliseconds);
      // Bounded [0.85, 1.0] jitter spreads retries while keeping deterministic
      // upper-bound backoff windows intact.
      final factor = 0.85 + (0.15 * _random.nextDouble());
      candidate = Duration(milliseconds: (cappedMs * factor).round());
    }

    return candidate <= wallRemaining ? candidate : wallRemaining;
  }
}
