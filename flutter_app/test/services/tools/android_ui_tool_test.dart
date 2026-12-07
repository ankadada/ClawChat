import 'dart:async';

import 'package:clawchat/models/chat_models.dart';
import 'package:clawchat/services/native_bridge.dart';
import 'package:clawchat/services/preferences_service.dart';
import 'package:clawchat/services/tools/android_ui_tool.dart';
import 'package:clawchat/services/tools/tool_policy.dart';
import 'package:clawchat/services/tools/tool_registry.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  late PreferencesService prefs;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PreferencesService.resetForTesting();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(secureStorageChannel, (_) async => null);
    prefs = PreferencesService();
    await prefs.init();
  });

  tearDown(() {
    NativeBridge.setAccessibilityActionBrokerForTesting(null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, null);
    PreferencesService.resetForTesting();
  });

  test('fails closed by default until user enables allowAccessibilityUi', () async {
    expect(prefs.allowAccessibilityUi, isFalse);
    var called = false;
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      called = true;
      return {'ok': true};
    });

    final tool = AndroidUiTool(prefs: prefs);
    final res = await tool.executeResult({'action': 'dump'});

    expect(called, isFalse);
    expect(res.metadata['isError'], isTrue);
    expect(res.forUser, contains('disabled'));
  });

  test('formats compact numbered UI node tree and marks output untrusted', () async {
    prefs.allowAccessibilityUi = true;
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      expect(action, 'dump');
      return {
        'ok': true,
        'packageName': 'com.android.settings',
        'screenWidth': 1080,
        'screenHeight': 2400,
        'nodes': [
          {
            'id': 1,
            'class': 'TextView',
            'text': 'Wi-Fi',
            'desc': '',
            'bounds': '[40,200,900,320]',
            'clickable': true,
            'editable': false,
            'scrollable': false,
            'checked': false,
          },
          {
            'id': 2,
            'class': 'EditText',
            'text': '',
            'desc': 'Search settings',
            'bounds': '[40,80,1040,180]',
            'clickable': true,
            'editable': true,
            'scrollable': false,
            'checked': false,
          },
        ],
      };
    });

    final tool = AndroidUiTool(prefs: prefs);
    final res = await tool.executeResult({'action': 'dump'});

    expect(res.metadata['isError'], isNot(isTrue));
    expect(res.metadata['trust'], ToolResultTrust.untrusted);
    expect(res.forUser, contains('Foreground App: com.android.settings (1080x2400)'));
    expect(res.forUser, contains('[1] TextView "Wi-Fi" [click] [40,200,900,320]'));
    expect(res.forUser, contains('[2] EditText desc="Search settings" [click,edit]'));
  });

  test('forwards click, type, scroll, and global actions cleanly', () async {
    prefs.allowAccessibilityUi = true;
    final calls = <String>[];
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      calls.add(action);
      return {'ok': true, 'message': 'Did $action'};
    });

    final tool = AndroidUiTool(prefs: prefs);
    final c = await tool.executeResult({'action': 'click', 'node_id': 1});
    final t = await tool.executeResult({'action': 'type', 'node_id': 2, 'text': 'hello'});
    final s = await tool.executeResult({'action': 'scroll', 'direction': 'down'});
    final g = await tool.executeResult({'action': 'global', 'global_action': 'back'});

    expect(calls, ['click', 'type', 'scroll', 'global']);
    expect(c.forUser, 'Did click');
    expect(t.forUser, 'Did type');
    expect(s.forUser, 'Did scroll');
    expect(g.forUser, 'Did global');
  });

  test('screenshot action returns untrusted multimodal image metadata and annotated node legend', () async {
    prefs.allowAccessibilityUi = true;
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      expect(action, 'screenshot');
      return {
        'ok': true,
        'packageName': 'com.netease.cloudmusic',
        'imageBase64': 'ZmFrZV9qcGVn',
        'mimeType': 'image/jpeg',
        'width': 576,
        'height': 1280,
        'screenWidth': 1080,
        'screenHeight': 2400,
        'annotated': true,
        'nodes': [
          {
            'id': 1,
            'class': 'EditText',
            'text': '',
            'desc': '搜索歌曲',
            'bounds': '[80,100,980,200]',
            'clickable': true,
            'editable': true,
            'scrollable': false,
            'checked': false,
          },
        ],
      };
    });

    final tool = AndroidUiTool(prefs: prefs);
    final res = await tool.executeResult({'action': 'screenshot'});

    expect(res.metadata['isError'], isNot(isTrue));
    expect(res.metadata['trust'], ToolResultTrust.untrusted);
    expect(res.metadata['imageBase64'], 'ZmFrZV9qcGVn');
    expect(res.metadata['imageMediaType'], 'image/jpeg');
    expect(res.forUser, contains('com.netease.cloudmusic (576x1280)'));
    expect(res.forUser, contains('[real screen 1080x2400]'));
    expect(res.forUser, contains('Annotated with [N] node badges'));
    expect(res.forUser, contains('[1] EditText desc="搜索歌曲" [click,edit]'));
  });

  test('forwards wait and type with submit=true cleanly', () async {
    prefs.allowAccessibilityUi = true;
    final calls = <(String, Map<String, dynamic>)>[];
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      calls.add((action, Map<String, dynamic>.from(params)));
      return {'ok': true, 'message': 'OK $action'};
    });

    final tool = AndroidUiTool(prefs: prefs);
    final w = await tool.executeResult({'action': 'wait', 'duration_ms': 1500});
    final t = await tool.executeResult({
      'action': 'type',
      'node_id': 1,
      'text': '晴天',
      'submit': true,
    });

    expect(w.metadata['isError'], isNot(isTrue));
    expect(t.metadata['isError'], isNot(isTrue));
    expect(calls[0].$1, 'wait');
    expect(calls[0].$2['duration_ms'], 1500);
    expect(calls[1].$1, 'type');
    expect(calls[1].$2['submit'], isTrue);
  });

  test('forwards type mode append and insert cleanly', () async {
    prefs.allowAccessibilityUi = true;
    final calls = <(String, Map<String, dynamic>)>[];
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      calls.add((action, Map<String, dynamic>.from(params)));
      return {'ok': true, 'message': 'OK'};
    });

    final tool = AndroidUiTool(prefs: prefs);
    final a = await tool.executeResult({
      'action': 'type',
      'node_id': 2,
      'text': ' world',
      'mode': 'append',
    });
    final i = await tool.executeResult({
      'action': 'type',
      'node_id': 2,
      'text': 'dear ',
      'mode': 'insert',
    });

    expect(a.metadata['isError'], isNot(isTrue));
    expect(i.metadata['isError'], isNot(isTrue));
    expect(calls, hasLength(2));
    expect(calls[0].$2['mode'], 'append');
    expect(calls[1].$2['mode'], 'insert');
  });

  test('formats delta and unchanged dumps and payment sheet notice', () async {
    prefs.allowAccessibilityUi = true;
    var step = 0;
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      step++;
      if (step == 1) {
        return {
          'ok': true,
          'diffMode': 'unchanged',
          'packageName': 'com.netease.cloudmusic',
          'screenWidth': 1080,
          'screenHeight': 2400,
          'unchangedCount': 18,
        };
      }
      return {
        'ok': true,
        'diffMode': 'delta',
        'packageName': 'com.taobao.taobao',
        'screenWidth': 1080,
        'screenHeight': 2400,
        'unchangedCount': 12,
        'shiftY': -420,
        'paymentSheetDetected': true,
        'added': [
          {
            'id': 25,
            'class': 'Button',
            'text': '立即支付',
            'desc': '',
            'bounds': '[60,2000,1020,2140]',
            'clickable': true,
            'editable': false,
            'scrollable': false,
            'checked': false,
          },
        ],
        'removed': [
          {'id': 9, 'text': '旧商品', 'desc': ''},
        ],
        'changed': [
          {
            'node': {
              'id': 3,
              'class': 'TextView',
              'text': '¥89.00',
              'desc': '',
              'bounds': '[60,1800,400,1880]',
              'clickable': false,
              'editable': false,
              'scrollable': false,
              'checked': false,
            },
            'prevText': '¥0.00',
          },
          {
            'node': {
              'id': 4,
              'class': 'ImageButton',
              'text': '',
              'desc': '暂停',
              'bounds': '[480,2000,600,2120]',
              'clickable': true,
              'editable': false,
              'scrollable': false,
              'checked': false,
            },
            'prevDesc': '播放',
          },
        ],
      };
    });

    final tool = AndroidUiTool(prefs: prefs);
    final unchanged = await tool.executeResult({'action': 'dump'}, sessionId: 's1');
    expect(unchanged.forUser, contains('screen unchanged (18 nodes'));

    final delta = await tool.executeResult({'action': 'dump'}, sessionId: 's1');
    expect(delta.forUser, contains('[delta: +1 -1 ~2, 12 unchanged'));
    expect(delta.forUser, contains('scrolled shift=(0,-420)'));
    expect(delta.forUser, contains('+ [25] Button "立即支付"'));
    expect(delta.forUser, contains('- [9] "旧商品"'));
    expect(delta.forUser, contains('~ [3] TextView "¥89.00"'));
    expect(delta.forUser, contains('was "¥0.00"'));
    expect(delta.forUser, contains('~ [4] ImageButton desc="暂停"'));
    expect(delta.forUser, contains('was desc="播放"'));
    expect(delta.forUser, contains('action="request_takeover"'));
  });

  test('formats action effect, treeBlind hint, and RATE_LIMIT_DETECTED notice', () async {
    prefs.allowAccessibilityUi = true;
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      return {
        'ok': true,
        'message': 'Clicked 点赞 at (500,800).',
        'effect': 'no_effect',
        'waitedMs': 900,
        'settled': true,
        'treeBlind': false,
        'foregroundPackage': 'com.example.social',
        'limitNotice': '操作过于频繁，请稍后再试',
      };
    });

    final tool = AndroidUiTool(prefs: prefs);
    final res = await tool.executeResult({'action': 'click', 'node_id': 4});
    expect(res.forUser, contains('[effect=no_effect, settled in 900ms, app=com.example.social]'));
    expect(res.forUser, contains('screen did not change'));
    expect(res.forUser, contains('RATE_LIMIT_DETECTED: "操作过于频繁，请稍后再试"'));
  });

  test('strips untrusted confirmed_irreversible and escalates forced single-use confirmation', () async {
    prefs.allowAccessibilityUi = true;
    final nativeCalls = <(String, Map<String, dynamic>)>[];
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      nativeCalls.add((action, Map<String, dynamic>.from(params)));
      if (action == 'overlay_status') return {'ok': true};
      if (params['confirmed_irreversible'] == true) {
        return {
          'ok': true,
          'message': 'Clicked 发送 at (900,2100).',
          'effect': 'done',
          'waitedMs': 280,
          'settled': true,
          'treeBlind': false,
          'foregroundPackage': 'com.tencent.mm',
        };
      }
      return {
        'ok': false,
        'requiresConfirmation': true,
        'irreversible': true,
        'category': 'send',
        'categoryLabel': '发送/发布',
        'targetLabel': '发送',
        'reason': '点击「发送」（发送/发布）',
        'packageName': 'com.tencent.mm',
      };
    });

    ToolApprovalRequest? capturedReq;
    final tool = AndroidUiTool(
      prefs: prefs,
      onEscalateConfirmation: (req) async {
        capturedReq = req;
        return true;
      },
    );

    // Even if an untrusted LLM tries to inject confirmed_irreversible=true, it MUST be stripped!
    final res = await tool.executeResultWithOperationAndCancellation(
      {
        'action': 'click',
        'node_id': 7,
        'confirmed_irreversible': true,
      },
      sessionId: 's1',
      operationId: 'op-send',
      cancellationSignal: ToolCancellationSignal(),
    );

    expect(res.metadata['isError'], isNot(isTrue));
    expect(res.forUser, contains('Clicked 发送'));
    expect(capturedReq, isNotNull);
    expect(capturedReq!.forcePromptOnce, isTrue);
    expect(capturedReq!.preview?.title, contains('发送/发布'));

    final clickCalls = nativeCalls.where((c) => c.$1 == 'click').toList();
    expect(clickCalls, hasLength(2));
    expect(clickCalls[0].$2.containsKey('confirmed_irreversible'), isFalse);
    expect(clickCalls[1].$2['confirmed_irreversible'], isTrue);

    // Fail closed when no escalation callback is wired.
    final noCallbackTool = AndroidUiTool(prefs: prefs);
    final blocked = await noCallbackTool.executeResult({'action': 'click', 'node_id': 7});
    expect(blocked.metadata['isError'], isTrue);
    expect(blocked.forUser, contains('Blocked'));
  });

  test('request_takeover shows banner, refreshes dump on done/skipped, and cancels cleanly', () async {
    prefs.allowAccessibilityUi = true;
    final prompts = <PhoneTakeoverPrompt?>[];
    final calls = <(String, Map<String, dynamic>)>[];
    var nextDecision = 'done';

    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      calls.add((action, Map<String, dynamic>.from(params)));
      if (action == 'takeover_wait') {
        return {'ok': true, 'decision': nextDecision};
      }
      if (action == 'dump') {
        return {
          'ok': true,
          'diffMode': 'full',
          'packageName': 'com.example.shop',
          'screenWidth': 1080,
          'screenHeight': 2400,
          'nodes': [
            {
              'id': 1,
              'class': 'TextView',
              'text': '验证已通过',
              'desc': '',
              'bounds': '[40,200,400,280]',
              'clickable': false,
              'editable': false,
              'scrollable': false,
              'checked': false,
            },
          ],
        };
      }
      return {'ok': true};
    });

    final tool = AndroidUiTool(
      prefs: prefs,
      onTakeoverStateChanged: (_, prompt) => prompts.add(prompt),
    );

    final doneRes = await tool.executeResultWithOperationAndCancellation(
      {'action': 'request_takeover', 'reason': '请完成滑块验证'},
      sessionId: 's1',
      operationId: 'tk-1',
      cancellationSignal: ToolCancellationSignal(),
    );
    expect(doneRes.metadata['isError'], isNot(isTrue));
    expect(doneRes.forUser, contains('result=done'));
    expect(doneRes.forUser, contains('验证已通过'));
    expect(prompts.first?.reason, '请完成滑块验证');
    expect(prompts.last, isNull);
    expect(calls.any((c) => c.$1 == 'dump' && c.$2['full'] == true), isTrue);

    // Skipped case warns the model explicitly.
    nextDecision = 'skipped';
    final skipRes = await tool.executeResultWithOperationAndCancellation(
      {'action': 'request_takeover', 'reason': '请登录'},
      sessionId: 's1',
      operationId: 'tk-2',
      cancellationSignal: ToolCancellationSignal(),
    );
    expect(skipRes.forUser, contains('result=skipped'));
    expect(skipRes.forUser, contains('NOT done'));

    // Cancellation sends takeover_resolve(cancelled) and throws ToolExecutionCancelledException.
    final waitCompleter = Completer<Map<String, dynamic>>();
    var resolvedCancel = false;
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      if (action == 'takeover_wait') return waitCompleter.future;
      if (action == 'takeover_resolve' && params['decision'] == 'cancelled') {
        resolvedCancel = true;
        if (!waitCompleter.isCompleted) {
          waitCompleter.complete({'ok': true, 'decision': 'cancelled'});
        }
        return {'ok': true, 'resolved': true};
      }
      return {'ok': true};
    });

    final signal = ToolCancellationSignal();
    final cancelFuture = tool.executeResultWithOperationAndCancellation(
      {'action': 'request_takeover', 'reason': '请支付'},
      sessionId: 's1',
      operationId: 'tk-3',
      cancellationSignal: signal,
    );
    await Future<void>.delayed(Duration.zero);
    signal.cancel();
    await expectLater(
      cancelFuture,
      throwsA(isA<ToolExecutionCancelledException>()),
    );
    expect(resolvedCancel, isTrue);
  });
}
