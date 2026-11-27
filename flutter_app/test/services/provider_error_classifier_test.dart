import 'package:clawchat/services/provider_error_classifier.dart';
import 'package:flutter_test/flutter_test.dart';

/// §6 NET-5: one taxonomy, user-readable messages, credential-free output.
void main() {
  group('ProviderErrorClassifier', () {
    test('classifies status codes with retry semantics', () {
      final cases = <int, (ProviderErrorKind, bool)>{
        401: (ProviderErrorKind.unauthorized, false),
        403: (ProviderErrorKind.forbidden, false),
        400: (ProviderErrorKind.invalidRequest, false),
        408: (ProviderErrorKind.timeout, true),
        429: (ProviderErrorKind.rateLimited, true),
        500: (ProviderErrorKind.serverError, true),
        503: (ProviderErrorKind.serverError, true),
      };
      for (final entry in cases.entries) {
        final info = ProviderErrorClassifier.classify(entry.key);
        expect(info.kind, entry.value.$1, reason: 'status ${entry.key}');
        expect(info.retryable, entry.value.$2, reason: 'status ${entry.key}');
        expect(info.message, isNotEmpty);
      }
    });

    test('classifies transport exceptions from their text', () {
      final cases = <String, ProviderErrorKind>{
        'SocketException: Connection refused (OS Error: Connection refused)':
            ProviderErrorKind.networkUnreachable,
        'Failed host lookup: api.example.com': ProviderErrorKind.dnsFailure,
        'HandshakeException: CERTIFICATE_VERIFY_FAILED':
            ProviderErrorKind.tlsFailure,
        'TimeoutException after 0:00:30.000000: Future not completed':
            ProviderErrorKind.timeout,
        'offline: no network available': ProviderErrorKind.offline,
      };
      for (final entry in cases.entries) {
        expect(
          ProviderErrorClassifier.classify(Exception(entry.key)).kind,
          entry.value,
          reason: entry.key,
        );
      }
    });

    test('classifies a wrapped status text conservatively', () {
      expect(
        ProviderErrorClassifier.classify(
          Exception('LLM request failed: HTTP 429 Too Many Requests'),
        ).kind,
        ProviderErrorKind.rateLimited,
      );
    });

    test('never echoes the raw body or a credential-looking value', () {
      const secret = 'sk-proj-abcdefghijklmnopqrstuvwxyz123456';
      final info = ProviderErrorClassifier.classify(
        Exception('OpenAI API error (401): api_key=$secret invalid'),
      );
      expect(info.kind, ProviderErrorKind.unauthorized);
      expect(info.message, isNot(contains(secret)));
      expect(info.message, isNot(contains('api_key=')));
      expect(info.message, contains('API Key'));
    });

    test('an unknown failure still returns an actionable message', () {
      final info = ProviderErrorClassifier.classify(
        Exception('something entirely unexpected'),
      );
      expect(info.kind, ProviderErrorKind.unknown);
      expect(info.message, isNotEmpty);
      expect(info.retryable, isTrue);
    });

    test('network problems are reported as network problems', () {
      expect(
        ProviderErrorClassifier.networkUnreachable().isNetworkProblem,
        isTrue,
      );
      expect(
        ProviderErrorClassifier.unauthorized().isCredentialProblem,
        isTrue,
      );
    });
  });
}
