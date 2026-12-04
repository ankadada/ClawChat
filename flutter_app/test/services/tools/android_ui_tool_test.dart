import 'package:clawchat/models/chat_models.dart';
import 'package:clawchat/services/native_bridge.dart';
import 'package:clawchat/services/preferences_service.dart';
import 'package:clawchat/services/tools/android_ui_tool.dart';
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

  test('screenshot action returns untrusted multimodal image metadata', () async {
    prefs.allowAccessibilityUi = true;
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      expect(action, 'screenshot');
      return {
        'ok': true,
        'packageName': 'com.tencent.mm',
        'imageBase64': 'ZmFrZV9qcGVn',
        'mimeType': 'image/jpeg',
        'width': 576,
        'height': 1280,
      };
    });

    final tool = AndroidUiTool(prefs: prefs);
    final res = await tool.executeResult({'action': 'screenshot'});

    expect(res.metadata['isError'], isNot(isTrue));
    expect(res.metadata['trust'], ToolResultTrust.untrusted);
    expect(res.metadata['imageBase64'], 'ZmFrZV9qcGVn');
    expect(res.metadata['imageMediaType'], 'image/jpeg');
    expect(res.forUser, contains('com.tencent.mm (576x1280)'));
  });
}
