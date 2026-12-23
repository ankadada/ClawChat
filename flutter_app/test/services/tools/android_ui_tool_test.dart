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

  test('formats compact numbered UI node tree without bounds by default and includes bounds with detail=true', () async {
    prefs.allowAccessibilityUi = true;
    final sentParams = <Map<String, dynamic>>[];
    final longText = 'A' * 75;
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      expect(action, 'dump');
      sentParams.add(Map<String, dynamic>.from(params));
      return {
        'ok': true,
        'packageName': 'com.android.settings',
        'screenWidth': 1080,
        'screenHeight': 2400,
        'nodes': [
          {
            'id': 1,
            'class': 'android.widget.TextView',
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
            'class': 'android.widget.EditText',
            'text': '',
            'desc': 'Search settings',
            'bounds': '[40,80,1040,180]',
            'clickable': true,
            'editable': true,
            'scrollable': false,
            'checked': false,
          },
          {
            'id': 3,
            'class': 'android.widget.Button',
            'text': longText,
            'desc': '',
            'bounds': '[40,400,1040,500]',
            'clickable': true,
            'editable': false,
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
    expect(res.forUser, contains('[1] TextView "Wi-Fi" [click]'));
    expect(res.forUser, isNot(contains('[40,200,900,320]')));
    expect(res.forUser, isNot(contains('android.widget.TextView')));
    expect(res.forUser, contains('[2] EditText desc="Search settings" [click,edit]'));
    expect(res.forUser, contains('[3] Button "${'A' * 59}…" [click]'));
    expect(res.forUser, isNot(contains(longText)));
    expect(sentParams.last.containsKey('detail'), isFalse);

    final detailRes = await tool.executeResult({'action': 'dump', 'detail': true});
    expect(detailRes.forUser, contains('[1] TextView "Wi-Fi" [click] [40,200,900,320]'));
    expect(sentParams.last.containsKey('detail'), isFalse);
  });

  test('auto-appends dump on interactive actions, supports include_dump=false, and preserves success on dump failure', () async {
    prefs.allowAccessibilityUi = true;
    final calls = <(String, Map<String, dynamic>)>[];
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      calls.add((action, Map<String, dynamic>.from(params)));
      if (action == 'dump') {
        return {
          'ok': true,
          'diffMode': 'unchanged',
          'packageName': 'com.android.settings',
          'screenWidth': 1080,
          'screenHeight': 2400,
          'unchangedCount': 5,
        };
      }
      return {'ok': true, 'message': 'Did $action'};
    });

    final tool = AndroidUiTool(prefs: prefs);
    final c = await tool.executeResult({'action': 'click', 'node_id': 1}, sessionId: 's1');
    final lc = await tool.executeResult({'action': 'long_click', 'node_id': 1}, sessionId: 's1');
    final t = await tool.executeResult({'action': 'type', 'node_id': 2, 'text': 'hello'}, sessionId: 's1');
    final s = await tool.executeResult({'action': 'scroll', 'direction': 'down'}, sessionId: 's1');
    final g = await tool.executeResult({'action': 'global', 'global_action': 'back'}, sessionId: 's1');
    final skipped = await tool.executeResult(
      {'action': 'click', 'node_id': 1, 'include_dump': false},
      sessionId: 's1',
    );
    final w = await tool.executeResult({'action': 'wait', 'duration_ms': 100});

    expect(
      calls.map((e) => e.$1).toList(),
      ['click', 'dump', 'long_click', 'dump', 'type', 'dump', 'scroll', 'dump', 'global', 'dump', 'click', 'wait'],
    );
    expect(calls[10].$2.containsKey('include_dump'), isFalse);
    expect(calls[1].$2['session_id'], 's1');
    expect(c.forUser, contains('Did click'));
    expect(c.forUser, contains('screen unchanged (5 nodes'));
    expect(lc.forUser, contains('Did long_click'));
    expect(t.forUser, contains('Did type'));
    expect(s.forUser, contains('Did scroll'));
    expect(g.forUser, contains('Did global'));
    expect(skipped.forUser, 'Did click');
    expect(w.forUser, 'Did wait');

    // Successful action with suggestTakeover=true skips auto-dump.
    final takeoverCalls = <String>[];
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      takeoverCalls.add(action);
      return {'ok': true, 'suggestTakeover': true, 'message': 'Takeover suggested'};
    });
    final suggested = await tool.executeResult({'action': 'click', 'node_id': 3});
    expect(takeoverCalls, ['click']);
    expect(suggested.forUser, 'Takeover suggested');

    // Failed post-action dump preserves original action success.
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      if (action == 'dump') {
        return {'ok': false, 'blocked': true, 'error': 'sensitive app'};
      }
      return {'ok': true, 'message': 'Clicked OK'};
    });
    final blockedRefresh = await tool.executeResult({'action': 'click', 'node_id': 3});
    expect(blockedRefresh.metadata['isError'], isNot(isTrue));
    expect(blockedRefresh.forUser, contains('Clicked OK'));
    expect(blockedRefresh.forUser, contains('Post-action screen refresh blocked'));
    expect(blockedRefresh.forUser, contains('do not blindly retry'));

    // Thrown post-action dump also preserves original action success.
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      if (action == 'dump') throw StateError('bridge glitch');
      return {'ok': true, 'message': 'Swiped OK'};
    });
    final throwRefresh = await tool.executeResult(
      {'action': 'swipe', 'x1': 100, 'y1': 500, 'x2': 100, 'y2': 200},
    );
    expect(throwRefresh.metadata['isError'], isNot(isTrue));
    expect(throwRefresh.forUser, contains('Swiped OK'));
    expect(throwRefresh.forUser, contains('Post-action screen refresh error'));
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
    final typeCalls = calls.where((c) => c.$1 == 'type').toList();
    expect(typeCalls, hasLength(2));
    expect(typeCalls[0].$2['mode'], 'append');
    expect(typeCalls[1].$2['mode'], 'insert');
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
            'movedFrom': '[480,1900]',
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
    expect(delta.forUser, isNot(contains('moved from')));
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
      if (action == 'dump') {
        return {
          'ok': true,
          'diffMode': 'full',
          'packageName': 'com.tencent.mm',
          'screenWidth': 1080,
          'screenHeight': 2400,
          'nodes': [
            {
              'id': 99,
              'class': 'android.widget.TextView',
              'text': '已发出',
              'desc': '',
              'bounds': '[10,20,30,40]',
              'clickable': false,
              'editable': false,
              'scrollable': false,
              'checked': false,
            },
          ],
        };
      }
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
    expect(nativeCalls.where((c) => c.$1 == 'dump'), hasLength(1));
    expect(res.forUser, contains('[99] TextView "已发出"'));
    expect(res.forUser, isNot(contains('[10,20,30,40]')));

    // Confirmed retry honors detail=true and include_dump=false without leaking flags.
    nativeCalls.clear();
    final detailConfirm = await tool.executeResultWithOperationAndCancellation(
      {'action': 'click', 'node_id': 7, 'detail': true},
      sessionId: 's1',
      operationId: 'op-send-detail',
      cancellationSignal: ToolCancellationSignal(),
    );
    expect(detailConfirm.forUser, contains('[10,20,30,40]'));
    expect(nativeCalls.where((c) => c.$1 == 'click').every((c) => !c.$2.containsKey('detail')), isTrue);

    nativeCalls.clear();
    await tool.executeResultWithOperationAndCancellation(
      {'action': 'click', 'node_id': 7, 'include_dump': false},
      sessionId: 's1',
      operationId: 'op-send-nodump',
      cancellationSignal: ToolCancellationSignal(),
    );
    expect(nativeCalls.where((c) => c.$1 == 'click'), hasLength(2));
    expect(nativeCalls.where((c) => c.$1 == 'dump'), isEmpty);
    expect(nativeCalls.where((c) => c.$1 == 'click').every((c) => !c.$2.containsKey('include_dump')), isTrue);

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

  test('schema documents node_id scope, boundaries, and collect action', () {
    final tool = AndroidUiTool(prefs: prefs);
    final props = tool.inputSchema['properties'] as Map<String, dynamic>;
    final actionEnum = (props['action'] as Map<String, dynamic>)['enum'] as List;
    final nodeIdDesc = (props['node_id'] as Map<String, dynamic>)['description'] as String;
    final dirDesc = (props['direction'] as Map<String, dynamic>)['description'] as String;

    expect(actionEnum, contains('collect'));
    expect(nodeIdDesc, contains('click/long_click/type'));
    expect(nodeIdDesc, isNot(contains('scroll')));
    expect(dirDesc, contains('main screen'));
    expect(props.containsKey('detail'), isTrue);
    expect(props.containsKey('include_dump'), isTrue);
    expect(props.containsKey('max_pages'), isTrue);
    expect(props.containsKey('until'), isTrue);
    expect(tool.description, contains('NOT prove business completion'));
  });

  test('collect action forwards session_id, formats deduped text, handles blocked final dump, and respects cancellation', () async {
    prefs.allowAccessibilityUi = true;
    final calls = <(String, Map<String, dynamic>)>[];
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      calls.add((action, Map<String, dynamic>.from(params)));
      return {
        'ok': true,
        'packageName': 'com.example.shop',
        'text': 'Order 1\nOrder 2',
        'pageCount': 2,
        'pagesVisited': 2,
        'charCount': 15,
        'stopReason': 'until_matched',
        'untilMatched': true,
        'limitNotice': '操作过于频繁',
        'screenDump': {
          'ok': true,
          'diffMode': 'full',
          'packageName': 'com.example.shop',
          'screenWidth': 1080,
          'screenHeight': 2400,
          'nodes': [
            {
              'id': 5,
              'class': 'android.widget.TextView',
              'text': '没有更多了',
              'desc': '',
              'bounds': '[0,100,1080,200]',
              'clickable': false,
              'editable': false,
              'scrollable': false,
              'checked': false,
            },
          ],
        },
      };
    });

    final tool = AndroidUiTool(prefs: prefs);
    final res = await tool.executeResult(
      {'action': 'collect', 'max_pages': 4, 'until': '没有更多了'},
      sessionId: 's-collect',
    );
    expect(calls, hasLength(1));
    expect(calls.single.$1, 'collect');
    expect(calls.single.$2['session_id'], 's-collect');
    expect(calls.single.$2['max_pages'], 4);
    expect(res.metadata['trust'], ToolResultTrust.untrusted);
    expect(res.forUser, contains('Collected 2 page(s) from com.example.shop'));
    expect(res.forUser, contains('stopReason=until_matched, matched until'));
    expect(res.forUser, contains('RATE_LIMIT_DETECTED: "操作过于频繁"'));
    expect(res.forUser, contains('Order 1\nOrder 2'));
    expect(res.forUser, contains('[5] TextView "没有更多了"'));
    expect(res.forUser, isNot(contains('[0,100,1080,200]')));

    // Blocked final screenDump does not leak nodes.
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      return {
        'ok': true,
        'packageName': 'com.example.shop',
        'text': 'Safe page',
        'pageCount': 1,
        'charCount': 9,
        'stopReason': 'sensitive_app',
        'screenDump': {
          'ok': false,
          'blocked': true,
          'error': 'sensitive blocked',
        },
      };
    });
    final blockedRes = await tool.executeResult({'action': 'collect'});
    expect(blockedRes.metadata['isError'], isNot(isTrue));
    expect(blockedRes.forUser, contains('Safe page'));
    expect(blockedRes.forUser, contains('Final screen refresh blocked: sensitive blocked'));

    // Cancellation during in-flight collect relays collect_cancel with operation_id.
    final signal = ToolCancellationSignal();
    final collectCompleter = Completer<Map<String, dynamic>>();
    String? cancelledOpId;
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      if (action == 'collect') return collectCompleter.future;
      if (action == 'collect_cancel') {
        cancelledOpId = params['operationId']?.toString();
        if (!collectCompleter.isCompleted) {
          collectCompleter.complete({
            'ok': true,
            'packageName': 'com.example.shop',
            'text': 'x',
            'pageCount': 1,
            'charCount': 1,
            'stopReason': 'cancelled',
          });
        }
        return {'ok': true, 'cancelled': true};
      }
      return {'ok': true};
    });
    final cancelFuture = tool.executeResultWithOperationAndCancellation(
      {'action': 'collect'},
      sessionId: 's-collect',
      operationId: 'op-collect',
      cancellationSignal: signal,
    );
    await Future<void>.delayed(Duration.zero);
    signal.cancel();
    await expectLater(
      cancelFuture,
      throwsA(isA<ToolExecutionCancelledException>()),
    );
    expect(cancelledOpId, 'op-collect');
  });

  test('collect budget preserves final dump and payment notice and truncates emojis safely', () async {
    prefs.allowAccessibilityUi = true;
    final hugeEmojiText = '😀' * 7000;
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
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
              'class': 'android.widget.TextView',
              'text': hugeEmojiText,
              'desc': '',
              'bounds': '[0,0,100,100]',
              'clickable': false,
              'editable': false,
              'scrollable': false,
              'checked': false,
            },
          ],
        };
      }
      return {
        'ok': true,
        'packageName': 'com.example.shop',
        'text': hugeEmojiText,
        'pageCount': 3,
        'charCount': hugeEmojiText.length,
        'stopReason': 'max_pages',
        'screenDump': {
          'ok': true,
          'diffMode': 'full',
          'packageName': 'com.example.shop',
          'screenWidth': 1080,
          'screenHeight': 2400,
          'paymentSheetDetected': true,
          'nodes': [
            {
              'id': 42,
              'class': 'android.widget.Button',
              'text': '去结算',
              'desc': '',
              'bounds': '[0,2000,1080,2200]',
              'clickable': true,
              'editable': false,
              'scrollable': false,
              'checked': false,
            },
          ],
        },
      };
    });

    final tool = AndroidUiTool(prefs: prefs);
    final dumpEmoji = await tool.executeResult({'action': 'dump'});
    // No unpaired UTF-16 surrogates.
    expect(dumpEmoji.forUser.codeUnits.where((u) => u >= 0xD800 && u <= 0xDBFF).length,
        dumpEmoji.forUser.codeUnits.where((u) => u >= 0xDC00 && u <= 0xDFFF).length);

    final bigCollect = await tool.executeResult({'action': 'collect'});
    expect(bigCollect.forUser.length, lessThanOrEqualTo(11000));
    expect(bigCollect.forUser, contains('truncated to keep final screen state'));
    expect(bigCollect.forUser, contains('[42] Button "去结算"'));
    expect(bigCollect.forUser, contains('payment/checkout screen detected'));
  });

  test('budgets oversized 160-node dumps to preserve payment notice', () async {
    prefs.allowAccessibilityUi = true;
    final label = 'X' * 60;
    final manyNodes = List.generate(
      160,
      (i) => {
        'id': i + 1,
        'class': 'android.widget.TextView',
        'text': label,
        'desc': '',
        'bounds': '[0,${i * 10},1080,${i * 10 + 10}]',
        'clickable': false,
        'editable': false,
        'scrollable': false,
        'checked': false,
      },
    );
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      if (action == 'dump') {
        return {
          'ok': true,
          'diffMode': 'full',
          'packageName': 'com.example.shop',
          'screenWidth': 1080,
          'screenHeight': 2400,
          'paymentSheetDetected': true,
          'nodes': manyNodes,
        };
      }
      return {
        'ok': true,
        'packageName': 'com.example.shop',
        'text': 'Y' * 2000,
        'pageCount': 2,
        'charCount': 2000,
        'stopReason': 'max_pages',
        'screenDump': {
          'ok': true,
          'diffMode': 'full',
          'packageName': 'com.example.shop',
          'screenWidth': 1080,
          'screenHeight': 2400,
          'paymentSheetDetected': true,
          'nodes': manyNodes,
        },
      };
    });

    final tool = AndroidUiTool(prefs: prefs);
    final bigDump = await tool.executeResult({'action': 'dump', 'detail': true});
    expect(bigDump.forUser.length, lessThanOrEqualTo(11000));
    expect(bigDump.forUser, contains('node(s) omitted'));
    expect(bigDump.forUser, contains('payment/checkout screen detected'));

    final bigCollectDump = await tool.executeResult({'action': 'collect', 'detail': true});
    expect(bigCollectDump.forUser.length, lessThanOrEqualTo(11000));
    expect(bigCollectDump.forUser, contains('Y' * 2000));
    expect(bigCollectDump.forUser, contains('node(s) omitted'));
    expect(bigCollectDump.forUser, contains('payment/checkout screen detected'));

    // R4-06: short 256-char collected text is preserved intact alongside a 160-node dump.
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      return {
        'ok': true,
        'packageName': 'com.example.shop',
        'text': 'S' * 256,
        'pageCount': 1,
        'charCount': 256,
        'stopReason': 'max_pages',
        'screenDump': {
          'ok': true,
          'diffMode': 'full',
          'packageName': 'com.example.shop',
          'screenWidth': 1080,
          'screenHeight': 2400,
          'paymentSheetDetected': true,
          'nodes': manyNodes,
        },
      };
    });
    final shortCollectDump = await tool.executeResult({'action': 'collect', 'detail': true});
    expect(shortCollectDump.forUser.length, lessThanOrEqualTo(11000));
    expect(shortCollectDump.forUser, contains('S' * 256));
    expect(shortCollectDump.forUser, contains('payment/checkout screen detected'));

    // R5-03: post-action auto-dump passes abort_on_payment_sheet=true and never leaks payment nodes.
    Map<String, dynamic>? sentAutoDumpParams;
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      if (action == 'dump') {
        sentAutoDumpParams = Map<String, dynamic>.from(params);
        return {
          'ok': false,
          'blocked': true,
          'suggestTakeover': true,
          'paymentSheetDetected': true,
          'paymentSheetCue': '立即支付',
          'error': 'payment blocked',
        };
      }
      return {'ok': true, 'message': 'Clicked 去结算'};
    });
    final checkoutClick = await tool.executeResult({'action': 'click', 'node_id': 8});
    expect(sentAutoDumpParams?['abort_on_payment_sheet'], isTrue);
    expect(checkoutClick.metadata['isError'], isNot(isTrue));
    expect(checkoutClick.forUser, contains('Clicked 去结算'));
    expect(checkoutClick.forUser, contains('payment/checkout screen detected'));
    expect(checkoutClick.forUser, contains('request_takeover'));
    expect(checkoutClick.forUser, contains('do not blindly retry'));

    // R6-06: cancelled collect that already returned a committed screenDump invalidates baseline.
    var invalidatedSession = '';
    final lateCancel = ToolCancellationSignal();
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      if (action == 'invalidate_dump') {
        invalidatedSession = params['session_id']?.toString() ?? '';
        return {'ok': true};
      }
      if (action == 'collect') {
        lateCancel.cancel();
        return {
          'ok': true,
          'packageName': 'com.example.shop',
          'text': 'Committed text',
          'pageCount': 1,
          'charCount': 14,
          'stopReason': 'max_pages',
          'screenDump': {'ok': true, 'diffMode': 'full', 'nodes': const []},
        };
      }
      return {'ok': true};
    });
    await expectLater(
      tool.executeResultWithOperationAndCancellation(
        {'action': 'collect'},
        sessionId: 's-inv',
        operationId: 'op-inv',
        cancellationSignal: lateCancel,
      ),
      throwsA(isA<ToolExecutionCancelledException>()),
    );
    expect(invalidatedSession, 's-inv');

    // R6-07: omitted nodes trigger invalidate_dump and node_offset pages through remaining nodes.
    var dumpInvalidated = false;
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      if (action == 'invalidate_dump') {
        dumpInvalidated = true;
        return {'ok': true};
      }
      return {
        'ok': true,
        'diffMode': 'full',
        'packageName': 'com.example.shop',
        'screenWidth': 1080,
        'screenHeight': 2400,
        'nodes': manyNodes,
      };
    });
    final firstPage = await tool.executeResult({'action': 'dump', 'detail': true}, sessionId: 's-page');
    expect(firstPage.forUser, contains('node_offset='));
    expect(dumpInvalidated, isTrue);
    final matchOffset = RegExp(r'node_offset=(\d+)').firstMatch(firstPage.forUser);
    expect(matchOffset, isNotNull);
    final offsetVal = int.parse(matchOffset!.group(1)!);
    final secondPage = await tool.executeResult(
      {'action': 'dump', 'full': true, 'detail': true, 'node_offset': offsetVal},
      sessionId: 's-page',
    );
    expect(secondPage.forUser, contains('[160] TextView'));

    // R7-07: cancelled collect awaits invalidate_dump before throwing.
    final invCompleter = Completer<Map<String, dynamic>>();
    final lateCancelAwait = ToolCancellationSignal();
    var invFinished = false;
    var threwBeforeInv = false;
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      if (action == 'invalidate_dump') return invCompleter.future;
      if (action == 'collect') {
        lateCancelAwait.cancel();
        return {
          'ok': true,
          'packageName': 'com.example.shop',
          'text': 'Committed',
          'pageCount': 1,
          'charCount': 9,
          'stopReason': 'max_pages',
          'screenDump': {'ok': true, 'diffMode': 'full', 'nodes': const []},
        };
      }
      return {'ok': true};
    });
    final pendingCancel = tool
        .executeResultWithOperationAndCancellation(
          {'action': 'collect'},
          sessionId: 's-await',
          operationId: 'op-await',
          cancellationSignal: lateCancelAwait,
        )
        .then<void>(
          (_) {},
          onError: (_) {
            if (!invFinished) threwBeforeInv = true;
          },
        );
    await Future<void>.delayed(Duration.zero);
    expect(threwBeforeInv, isFalse);
    invFinished = true;
    invCompleter.complete({'ok': true});
    await pendingCancel;
    expect(threwBeforeInv, isFalse);

    // R7-05: truncated delta advises full=true, node_offset=0 (never a delta index).
    final bigAdded = List.generate(
      120,
      (i) => {
        'id': i + 1,
        'class': 'TextView',
        'text': 'D' * 60,
        'desc': '',
        'bounds': '[0,$i,100,${i + 10}]',
        'clickable': false,
        'editable': false,
        'scrollable': false,
        'checked': false,
      },
    );
    var deltaInvalidated = false;
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      if (action == 'invalidate_dump') {
        deltaInvalidated = true;
        return {'ok': true};
      }
      return {
        'ok': true,
        'diffMode': 'delta',
        'packageName': 'com.example.shop',
        'screenWidth': 1080,
        'screenHeight': 2400,
        'unchangedCount': 10,
        'added': bigAdded,
        'removed': const [],
        'changed': const [],
      };
    });
    final deltaRes = await tool.executeResult({'action': 'dump', 'detail': true}, sessionId: 's-delta');
    expect(deltaRes.forUser, contains('pass full=true, node_offset=0'));
    expect(deltaInvalidated, isTrue);

    // R7-06: app content literally containing "node(s) omitted" does not trigger invalidation.
    var literalInvalidated = false;
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      if (action == 'invalidate_dump') {
        literalInvalidated = true;
        return {'ok': true};
      }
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
            'text': '5 node(s) omitted in report',
            'desc': '',
            'bounds': '[0,0,100,50]',
            'clickable': false,
            'editable': false,
            'scrollable': false,
            'checked': false,
          },
        ],
      };
    });
    await tool.executeResult({'action': 'dump'}, sessionId: 's-lit');
    expect(literalInvalidated, isFalse);
  });
}
