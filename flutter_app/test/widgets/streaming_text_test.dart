import 'package:clawchat/widgets/streaming_text.dart';
import 'package:clawchat/widgets/tool_call_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUp(StreamingText.clearCacheForTesting);

  test('repairStreamingMarkdownTail closes unclosed spans and suppresses bare markers', () {
    expect(repairStreamingMarkdownTail('这是 **重点'), '这是 **重点**');
    expect(repairStreamingMarkdownTail('调用 `foo()'), '调用 `foo()`');
    expect(repairStreamingMarkdownTail('完整 **加粗** 文本'), '完整 **加粗** 文本');
    expect(repairStreamingMarkdownTail('###'), '');
    expect(repairStreamingMarkdownTail('-'), '');
    expect(repairStreamingMarkdownTail('```dart'), '');
    expect(repairStreamingMarkdownTail('![preview](generated/a'), '');
  });

  test('resolveMarkdownImageSource resolves workspace paths and blocks traversal', () {
    final rel = resolveMarkdownImageSource('generated/cat.png');
    expect(rel, isNotNull);
    expect(rel!.kind, ToolResultImageKind.path);
    expect(rel.value, '/root/workspace/generated/cat.png');

    final abs = resolveMarkdownImageSource('/root/workspace/out.webp');
    expect(abs, isNotNull);
    expect(abs!.kind, ToolResultImageKind.path);
    expect(abs.value, '/root/workspace/out.webp');

    final net = resolveMarkdownImageSource('https://example.com/a.jpg');
    expect(net, isNotNull);
    expect(net!.kind, ToolResultImageKind.network);

    expect(resolveMarkdownImageSource('../etc/passwd.png'), isNull);
    expect(resolveMarkdownImageSource('/etc/hosts.png'), isNull);
    expect(resolveMarkdownImageSource('generated/notes.txt'), isNull);
  });

  testWidgets('protects oversized messages with collapsed tail rendering',
      (tester) async {
    var opened = false;
    final longText = [
      'HEAD_UNIQUE',
      'a' * (StreamingText.cacheMaxCharactersForTesting ~/ 3 + 10000),
      'TAIL_UNIQUE',
    ].join('\n');

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: SizedBox(
            width: 420,
            child: StreamingText(
              text: longText,
              onOpenFullResponse: () => opened = true,
            ),
          ),
        ),
      ),
    ));

    expect(find.text('打开完整回复'), findsOneWidget);
    expect(find.textContaining('TAIL_UNIQUE'), findsOneWidget);
    expect(find.textContaining('HEAD_UNIQUE'), findsNothing);

    await tester.tap(find.text('打开完整回复'));
    await tester.pumpAndSettle();

    expect(opened, isTrue);
    expect(find.textContaining('HEAD_UNIQUE'), findsNothing);
  });
}
