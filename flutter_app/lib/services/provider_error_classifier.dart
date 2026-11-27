/// §6 NET-5: one classification for every provider/network failure.
enum ProviderErrorKind {
  unauthorized,
  forbidden,
  rateLimited,
  serverError,
  timeout,
  offline,
  networkUnreachable,
  dnsFailure,
  tlsFailure,
  invalidRequest,
  cancelled,
  unknown,
}

/// Classified provider error: what happened, what the user can do, and whether
/// retrying is meaningful.
class ProviderErrorInfo {
  const ProviderErrorInfo({
    required this.kind,
    required this.message,
    required this.retryable,
    this.retryHint,
  });

  final ProviderErrorKind kind;

  /// User-readable, credential-free message.
  final String message;

  /// True when the user can safely retry (a new run, never an automatic one).
  final bool retryable;

  /// Short action hint shown next to retry affordances.
  final String? retryHint;

  bool get isCredentialProblem =>
      kind == ProviderErrorKind.unauthorized ||
      kind == ProviderErrorKind.forbidden;

  bool get isNetworkProblem =>
      kind == ProviderErrorKind.offline ||
      kind == ProviderErrorKind.networkUnreachable ||
      kind == ProviderErrorKind.dnsFailure ||
      kind == ProviderErrorKind.tlsFailure ||
      kind == ProviderErrorKind.timeout;
}

/// Maps raw provider/transport failures onto [ProviderErrorInfo].
///
/// The raw response body is never part of the result: only a short, classified
/// message plus an action hint. Status codes and exception types are matched
/// first; the text fallback exists for pre-wrapped errors (for example a
/// `StreamError('LLM request failed: ...')`) and stays conservative.
class ProviderErrorClassifier {
  static ProviderErrorInfo classify(Object? error) {
    final status = _extractStatusCode(error);
    if (status != null) {
      final byStatus = _forStatusCode(status);
      if (byStatus != null) return byStatus;
    }

    final text = _lowerText(error);
    if (text.isEmpty) return unknown();

    final byException = _forExceptionText(text);
    if (byException != null) return byException;

    final byStatusText = _forStatusText(text);
    if (byStatusText != null) return byStatusText;

    if (_containsAny(text, const [
      'offline',
      'no network',
      'network is unreachable',
      'network unreachable',
    ])) {
      return offline();
    }
    return unknown();
  }

  static ProviderErrorInfo unauthorized() => const ProviderErrorInfo(
        kind: ProviderErrorKind.unauthorized,
        message: 'API Key 无效或已过期（401）。请在设置中更新密钥后重试。',
        retryable: false,
        retryHint: '更新密钥',
      );

  static ProviderErrorInfo forbidden() => const ProviderErrorInfo(
        kind: ProviderErrorKind.forbidden,
        message: '请求被拒绝（403）：该密钥没有访问此模型或端点的权限。',
        retryable: false,
        retryHint: '检查密钥权限或更换模型',
      );

  static ProviderErrorInfo rateLimited() => const ProviderErrorInfo(
        kind: ProviderErrorKind.rateLimited,
        message: '请求过于频繁（429）。请稍后重试，或更换其它可用模型。',
        retryable: true,
        retryHint: '稍后重试',
      );

  static ProviderErrorInfo serverError(int status) => ProviderErrorInfo(
        kind: ProviderErrorKind.serverError,
        message: '服务端错误（$status）。这是 Provider 侧的问题，可稍后重试。',
        retryable: true,
        retryHint: '稍后重试',
      );

  static ProviderErrorInfo timeout() => const ProviderErrorInfo(
        kind: ProviderErrorKind.timeout,
        message: '请求超时。可检查网络后重试；重试会创建新的一次运行。',
        retryable: true,
        retryHint: '重试',
      );

  static ProviderErrorInfo offline() => const ProviderErrorInfo(
        kind: ProviderErrorKind.offline,
        message: '当前无网络连接，消息未发送，草稿已保留。',
        retryable: true,
        retryHint: '恢复网络后重试',
      );

  static ProviderErrorInfo networkUnreachable() => const ProviderErrorInfo(
        kind: ProviderErrorKind.networkUnreachable,
        message: '无法连接到 Provider。请检查网络或代理设置后重试。',
        retryable: true,
        retryHint: '检查网络后重试',
      );

  static ProviderErrorInfo dnsFailure() => const ProviderErrorInfo(
        kind: ProviderErrorKind.dnsFailure,
        message: '无法解析 Provider 地址（DNS）。请检查网络或地址配置后重试。',
        retryable: true,
        retryHint: '检查地址后重试',
      );

  static ProviderErrorInfo tlsFailure() => const ProviderErrorInfo(
        kind: ProviderErrorKind.tlsFailure,
        message: 'TLS 握手失败。地址证书可能不受信任；请确认服务地址正确后重试。',
        retryable: true,
        retryHint: '检查地址后重试',
      );

  static ProviderErrorInfo invalidRequest() => const ProviderErrorInfo(
        kind: ProviderErrorKind.invalidRequest,
        message: '请求被 Provider 判定为无效（400/422）：模型或参数不被支持。',
        retryable: false,
        retryHint: '更换模型或参数',
      );

  static ProviderErrorInfo cancelled() => const ProviderErrorInfo(
        kind: ProviderErrorKind.cancelled,
        message: '请求已取消。',
        retryable: false,
      );

  static ProviderErrorInfo unknown() => const ProviderErrorInfo(
        kind: ProviderErrorKind.unknown,
        message: '请求失败。可查看诊断信息后重试。',
        retryable: true,
        retryHint: '重试',
      );

  static ProviderErrorInfo? _forStatusCode(int status) {
    if (status == 401) return unauthorized();
    if (status == 403) return forbidden();
    if (status == 408) return timeout();
    if (status == 429) return rateLimited();
    if (status == 400 || status == 422) return invalidRequest();
    if (status >= 500 && status <= 599) return serverError(status);
    return null;
  }

  static ProviderErrorInfo? _forStatusText(String text) {
    for (final status in const [
      401,
      403,
      408,
      429,
      400,
      422,
      500,
      502,
      503,
      504
    ]) {
      if (text.contains('$status')) {
        final info = _forStatusCode(status);
        if (info != null) return info;
      }
    }
    if (_containsAny(text, const [
      'status code 5',
      'http 5',
      'server error',
      'internal server error',
      'bad gateway',
      'service unavailable',
      'gateway timeout',
    ])) {
      return serverError(503);
    }
    return null;
  }

  static ProviderErrorInfo? _forExceptionText(String text) {
    if (_containsAny(text, const [
      'timeoutexception',
      'timed out',
      'timeout',
      '超时',
    ])) {
      return timeout();
    }
    if (_containsAny(text, const [
      'handshakeexception',
      'certificate verif',
      'certificateverify',
      'tls',
      'ssl',
    ])) {
      return tlsFailure();
    }
    if (_containsAny(text, const [
      'sockethandshakeexception',
      'socketexception',
      'connection refused',
      'connection reset',
      'connection closed',
      'connection terminated',
      'failed host lookup',
      'nodename nor servname',
      'host lookup failed',
      'broken pipe',
      'errno = 111',
    ])) {
      return _containsAny(text, const ['lookup', 'servname'])
          ? dnsFailure()
          : networkUnreachable();
    }
    if (_containsAny(text, const ['clientexception with socketexception'])) {
      return networkUnreachable();
    }
    return null;
  }

  static int? _extractStatusCode(Object? error) {
    if (error is int) return error;
    final dynamic dynamicError = error;
    try {
      final status = dynamicError.statusCode;
      if (status is int) return status;
    } catch (_) {
      // Not an HTTP-shaped error.
    }
    try {
      final status = dynamicError.response?.statusCode;
      if (status is int) return status;
    } catch (_) {
      // Not an HTTP-shaped error.
    }
    return null;
  }

  static String _lowerText(Object? error) {
    if (error == null) return '';
    if (error is List) {
      for (final entry in error) {
        final nested = _lowerText(entry);
        if (nested.isNotEmpty) return nested;
      }
      return '';
    }
    return error.toString().toLowerCase();
  }

  static bool _containsAny(String text, List<String> needles) =>
      needles.any(text.contains);
}
