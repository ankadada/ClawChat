import 'dart:convert';
import 'dart:typed_data';

import 'package:clawchat/models/chat_models.dart';
import 'package:clawchat/services/browser_service.dart';
import 'package:clawchat/services/tools/browser_tool.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeBrowserBackend implements BrowserBackend {
  String _url = '';
  String _title = '';
  final List<String> executedJs = [];
  final List<String> navHistory = [];
  Uint8List? fakeScreenshot;
  Object? Function(String js)? onEval;

  @override
  Future<void> loadUrl(String url, {Duration timeout = const Duration(seconds: 25)}) async {
    _url = url;
    _title = 'Title for $url';
    navHistory.add('open:$url');
  }

  @override
  Future<Object?> runJavaScriptReturningResult(String javaScript) async {
    executedJs.add(javaScript);
    if (onEval != null) return onEval!(javaScript);
    if (javaScript.contains('data-claw-ref') && javaScript.contains('elements')) {
      return jsonEncode({
        'ok': true,
        'url': _url,
        'title': _title,
        'scrollY': 0,
        'scrollHeight': 2400,
        'elements': [
          {'ref': 1, 'tag': 'input', 'type': 'search', 'label': 'Search', 'href': ''},
          {'ref': 2, 'tag': 'button', 'type': 'submit', 'label': 'Go', 'href': ''},
        ],
        'text': 'Welcome to Example News',
      });
    }
    if (javaScript.contains('.click()')) {
      return jsonEncode({'ok': true, 'tag': 'button', 'text': 'Go', 'url': _url});
    }
    if (javaScript.contains('HTMLInputElement')) {
      return jsonEncode({'ok': true, 'length': 5, 'submitted': true});
    }
    if (javaScript.contains('scrollBy') || javaScript.contains('scrollTo')) {
      return jsonEncode({'ok': true, 'scrollY': 600, 'scrollHeight': 2400});
    }
    return jsonEncode({'ok': true, 'result': '42'});
  }

  @override
  Future<void> goBack() async => navHistory.add('back');

  @override
  Future<void> goForward() async => navHistory.add('forward');

  @override
  Future<void> reload() async => navHistory.add('reload');

  @override
  Future<String?> currentUrl() async => _url;

  @override
  Future<String?> title() async => _title;

  @override
  Future<Uint8List?> captureScreenshot() async => fakeScreenshot;

  @override
  void dispose() {}
}

void main() {
  late _FakeBrowserBackend backend;
  late BrowserService service;
  late BrowserTool tool;

  setUp(() {
    backend = _FakeBrowserBackend();
    service = BrowserService(backend: backend);
    tool = BrowserTool(browser: service);
  });

  test('blocks unsafe non-http URL schemes', () async {
    for (final bad in [
      'file:///etc/passwd',
      'javascript:alert(1)',
      'content://sms/inbox',
      'intent://scan',
      'not-a-url',
    ]) {
      final res = await tool.executeResult({'action': 'open', 'url': bad});
      expect(res.metadata['isError'], isTrue, reason: 'should block $bad');
    }
    expect(backend.navHistory, isEmpty);
  });

  test('open loads URL and automatically returns numbered snapshot tagged untrusted', () async {
    final res = await tool.executeResult({
      'action': 'open',
      'url': 'https://example.com',
    });

    expect(res.metadata['isError'], isNot(isTrue));
    expect(res.metadata['trust'], ToolResultTrust.untrusted);
    expect(res.forUser, contains('Opened https://example.com'));
    expect(res.forUser, contains('[1] input(search) "Search"'));
    expect(res.forUser, contains('[2] button(submit) "Go"'));
    expect(res.forUser, contains('Welcome to Example News'));
  });

  test('click, type, scroll, eval_js, and navigation actions work end-to-end', () async {
    await tool.executeResult({'action': 'open', 'url': 'https://example.com'});

    final typeRes = await tool.executeResult({
      'action': 'type',
      'ref': 1,
      'text': 'hello',
      'submit': true,
    });
    expect(typeRes.forUser, contains('Typed 5 chars and submitted'));

    final clickRes = await tool.executeResult({'action': 'click', 'ref': 2});
    expect(clickRes.forUser, contains('Clicked button "Go"'));

    final scrollRes = await tool.executeResult({
      'action': 'scroll',
      'direction': 'down',
      'amount': 600,
    });
    expect(scrollRes.forUser, contains('Scrolled down'));

    final evalRes = await tool.executeResult({
      'action': 'eval_js',
      'script': 'return 6 * 7;',
    });
    expect(evalRes.forUser, contains('42'));

    await tool.executeResult({'action': 'back'});
    await tool.executeResult({'action': 'reload'});
    expect(backend.navHistory, containsAll(['back', 'reload']));
  });

  test('screenshot returns base64 PNG metadata when available and errors cleanly when absent', () async {
    await tool.executeResult({'action': 'open', 'url': 'https://example.com'});

    final missing = await tool.executeResult({'action': 'screenshot'});
    expect(missing.metadata['isError'], isTrue);

    backend.fakeScreenshot = Uint8List.fromList([137, 80, 78, 71]);
    final ok = await tool.executeResult({'action': 'screenshot'});
    expect(ok.metadata['isError'], isNot(isTrue));
    expect(ok.metadata['imageMediaType'], 'image/png');
    expect(ok.metadata['imageBase64'], base64Encode([137, 80, 78, 71]));
    expect(ok.metadata['trust'], ToolResultTrust.untrusted);
  });

  test('handoff pauses for user intervention without reloading and returns fresh snapshot', () async {
    await tool.executeResult({'action': 'open', 'url': 'https://login.example.com'});
    final navBefore = List<String>.from(backend.navHistory);

    final pending = tool.executeResult({
      'action': 'handoff',
      'reason': '请完成账号登录和验证码',
    });

    // Yield microtask so handoff registers on BrowserService.
    await Future<void>.delayed(Duration.zero);
    expect(service.isAwaitingHumanHandoff, isTrue);
    expect(service.handoffReason, '请完成账号登录和验证码');

    service.completeHumanHandoff(handedBack: true);
    final result = await pending;

    expect(service.isAwaitingHumanHandoff, isFalse);
    expect(result.metadata['isError'], isNot(isTrue));
    expect(result.metadata['trust'], ToolResultTrust.untrusted);
    expect(result.forUser, contains('User completed manual browser handoff'));
    expect(result.forUser, contains('Welcome to Example News'));
    // Must not trigger an extra reload/open during handoff.
    expect(backend.navHistory, equals(navBefore));
  });

  test('handoff returns clean error when user cancels takeover', () async {
    await tool.executeResult({'action': 'open', 'url': 'https://login.example.com'});

    final pending = tool.executeResult({
      'action': 'handoff',
      'reason': '需要手动验证',
    });
    await Future<void>.delayed(Duration.zero);
    expect(service.isAwaitingHumanHandoff, isTrue);

    service.completeHumanHandoff(handedBack: false);
    final result = await pending;

    expect(service.isAwaitingHumanHandoff, isFalse);
    expect(result.metadata['isError'], isTrue);
    expect(result.forUser, contains('cancelled'));
  });

  test('type guards password fields in injected JS and surfaces handoff guidance', () async {
    await tool.executeResult({'action': 'open', 'url': 'https://login.example.com'});
    backend.onEval = (js) {
      if (js.contains('password')) {
        return jsonEncode({
          'ok': false,
          'error': 'Refused to type into password input; use action="handoff"',
        });
      }
      return jsonEncode({'ok': true});
    };

    final res = await tool.executeResult({
      'action': 'type',
      'ref': 1,
      'text': 'super-secret',
    });
    expect(res.metadata['isError'], isTrue);
    expect(res.forUser, contains('handoff'));
    expect(
      backend.executedJs.last,
      contains("inputType === 'password'"),
    );
  });
}
