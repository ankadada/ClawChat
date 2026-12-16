import 'dart:convert';

import 'package:clawchat/screens/html_preview_screen.dart';
import 'package:clawchat/widgets/code_block_card.dart';
import 'package:clawchat/widgets/html_code_preview_card.dart';
import 'package:clawchat/widgets/streaming_text.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('CodeBlockCard.isHtmlPreviewFence detects complete html/htm fences only',
      () {
    expect(
      CodeBlockCard.isHtmlPreviewFence(
        language: 'html',
        code: '<h1>Hello</h1>',
        isClosed: true,
      ),
      isTrue,
    );
    expect(
      CodeBlockCard.isHtmlPreviewFence(
        language: 'HTM',
        code: '<div>Hi</div>',
        isClosed: true,
      ),
      isTrue,
    );
    expect(
      CodeBlockCard.isHtmlPreviewFence(
        language: 'html',
        code: '<h1>Streaming...</h1>',
        isClosed: false,
      ),
      isFalse,
    );
    expect(
      CodeBlockCard.isHtmlPreviewFence(
        language: 'html',
        code: '   ',
        isClosed: true,
      ),
      isFalse,
    );
    expect(
      CodeBlockCard.isHtmlPreviewFence(
        language: 'dart',
        code: 'void main() {}',
        isClosed: true,
      ),
      isFalse,
    );
  });

  test('isAllowedHtmlPreviewNavigation blocks all external, local file, and intent URLs',
      () {
    expect(isAllowedHtmlPreviewNavigation('about:blank'), isTrue);
    expect(isAllowedHtmlPreviewNavigation('about:blank#section'), isTrue);
    expect(isAllowedHtmlPreviewNavigation('about:srcdoc'), isTrue);

    const blockedUrls = [
      '',
      'http://example.com',
      'https://evil.example/steal',
      'https://127.0.0.1:8080/local',
      'file:///etc/passwd',
      'file:///data/data/com.anka.clawbot/shared_prefs',
      'intent://scan/#Intent;scheme=zxing;end',
      'content://com.android.providers/secret',
      'javascript:alert(1)',
      'data:text/html,<script>alert(1)</script>',
      'blob:https://example.com/123',
      'tel:+1234567890',
      'mailto:test@example.com',
      'ftp://files.example.com/a.txt',
    ];
    for (final url in blockedUrls) {
      expect(
        isAllowedHtmlPreviewNavigation(url),
        isFalse,
        reason: 'Expected URL to be blocked: $url',
      );
    }
  });

  test('buildSandboxedHtmlPreviewDocument injects strict CSP and JS error bridge',
      () {
    final doc = buildSandboxedHtmlPreviewDocument(
      '<html><head><title>Demo</title></head><body><script>boom()</script></body></html>',
    );
    expect(doc, contains('Content-Security-Policy'));
    expect(doc, contains("connect-src 'none'"));
    expect(doc, contains("frame-src 'none'"));
    expect(doc, contains(kHtmlPreviewErrorChannelName));
    expect(doc, contains('window.onerror'));
    expect(doc, contains('unhandledrejection'));
    expect(doc, contains('console.error'));

    // Bridge script must appear BEFORE user script so errors are caught.
    expect(
      doc.indexOf('window.onerror'),
      lessThan(doc.indexOf('boom()')),
    );

    // Regression: commented-out `<head>` must NEVER comment out CSP or bridge.
    final commentedHead = buildSandboxedHtmlPreviewDocument(
      '<!-- <head> --><script>evil()</script>',
    );
    expect(
      commentedHead.indexOf('Content-Security-Policy'),
      lessThan(commentedHead.indexOf('<!-- <head> -->')),
    );
    expect(
      commentedHead.indexOf('window.onerror'),
      lessThan(commentedHead.indexOf('evil()')),
    );

    // Regression: early `<script>` before a later `<head>` must NEVER execute
    // before CSP and error bridge are installed.
    final earlyScript = buildSandboxedHtmlPreviewDocument(
      '<script>early()</script><head><title>Late</title></head>',
    );
    expect(
      earlyScript.indexOf('Content-Security-Policy'),
      lessThan(earlyScript.indexOf('early()')),
    );
    expect(
      earlyScript.indexOf('window.onerror'),
      lessThan(earlyScript.indexOf('early()')),
    );

    // Regression: `<head>` inside a JS string literal must not capture injection.
    final jsStringHead = buildSandboxedHtmlPreviewDocument(
      '<script>const tag = "<head>"; run();</script>',
    );
    expect(
      jsStringHead.indexOf('Content-Security-Policy'),
      lessThan(jsStringHead.indexOf('const tag')),
    );

    final parsed = HtmlPreviewRuntimeError.tryParseBridgeMessage(
      jsonEncode({
        'kind': 'onerror',
        'message': 'ReferenceError: boom is not defined',
        'line': 14,
        'column': 3,
      }),
    );
    expect(parsed, isNotNull);
    expect(
      parsed!.formattedLine,
      '[onerror] ReferenceError: boom is not defined (line 14:3)',
    );
  });

  testWidgets(
      'StreamingText renders preview toggle for complete html fence and suppresses it while unclosed',
      (tester) async {
    const completeMarkdown = '''
Here is a demo:

```html
<button id="btn">Click</button>
<script>console.log("ok")</script>
```
''';

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: StreamingText(text: completeMarkdown),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('html-code-block-card')), findsOneWidget);
    expect(find.byKey(const ValueKey('html-code-preview-toggle')), findsOneWidget);
    expect(find.text('预览'), findsOneWidget);

    const streamingOpenFence = '''
```html
<h1>Still streaming
''';
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: StreamingText(
              text: streamingOpenFence,
              isStreaming: true,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byKey(const ValueKey('html-code-preview-toggle')), findsNothing);
  });

  testWidgets(
      'HtmlCodePreviewCard surfaces captured runtime errors and fires 1-tap AI fix callback',
      (tester) async {
    const brokenHtml = '<script>missingFn();</script>';
    String? fixHtml;
    String? fixError;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CodeBlockCard(
            language: 'html',
            code: brokenHtml,
            isClosed: true,
            onRequestHtmlFix: (html, errorSummary) {
              fixHtml = html;
              fixError = errorSummary;
            },
            htmlPreviewBuilderForTesting: (context, reportError) => Center(
              child: ElevatedButton(
                key: const ValueKey('simulate-js-error'),
                onPressed: () {
                  reportError(
                    HtmlPreviewRuntimeError(
                      kind: 'onerror',
                      message: 'ReferenceError: missingFn is not defined',
                      line: 1,
                      column: 9,
                    ),
                  );
                },
                child: const Text('TRIGGER_ERROR'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Toggle inline preview on.
    await tester.tap(find.byKey(const ValueKey('html-code-preview-toggle')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('html-code-preview-card')), findsOneWidget);
    expect(find.byKey(const ValueKey('html-preview-error-banner')), findsNothing);

    // Trigger simulated runtime error from WebView bridge.
    await tester.tap(find.byKey(const ValueKey('simulate-js-error')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('html-preview-error-banner')), findsOneWidget);
    expect(find.text('检测到 1 条运行错误'), findsOneWidget);
    expect(find.text('一键让 AI 修复'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('html-preview-ai-fix-button')));
    await tester.pumpAndSettle();

    expect(fixHtml, brokenHtml);
    expect(fixError, contains('ReferenceError: missingFn is not defined'));
    expect(fixError, contains('line 1:9'));
  });

  testWidgets(
      'HtmlPreviewScreen displays error banner and invokes AI fix callback',
      (tester) async {
    const html = '<script>Promise.reject("boom")</script>';
    String? capturedHtml;
    String? capturedSummary;

    await tester.pumpWidget(
      MaterialApp(
        home: HtmlPreviewScreen(
          htmlCode: html,
          popOnRequestAiFix: false,
          onRequestAiFix: (code, summary) {
            capturedHtml = code;
            capturedSummary = summary;
          },
          webViewBuilderForTesting: (_, __) => const Center(child: Text('MOCK_WV')),
          initialErrorsForTesting: [
            HtmlPreviewRuntimeError(
              kind: 'unhandledrejection',
              message: 'boom',
            ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('html-preview-error-banner')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('html-preview-ai-fix-button')));
    await tester.pumpAndSettle();

    expect(capturedHtml, html);
    expect(capturedSummary, '[unhandledrejection] boom');
  });
}
