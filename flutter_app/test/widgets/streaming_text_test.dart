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

  testWidgets(
      'multi-line CJK bullet list at 1.3x text scale has zero phantom bottom whitespace',
      (tester) async {
    const bullet =
        '- 麦芬 国内、麦芬 国内开发、麦芬 日本、麦芬 海外媒体、麦芬 海外正式、麦芬 港澳台、麦芬 韩国、麦芬二、麦芬二 国内测试、麦芬小游戏 国内、黑漆漆';
    final text = List.generate(12, (_) => bullet).join('\n');

    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(useMaterial3: true),
      home: MediaQuery(
        data: const MediaQueryData(textScaler: TextScaler.linear(1.3)),
        child: Scaffold(
          body: SingleChildScrollView(
            child: SizedBox(
              width: 325,
              child: SelectionArea(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    StreamingText(key: const ValueKey('st'), text: text),
                    const Text('FOOTER_MARKER', key: ValueKey('footer')),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.pump();

    final stRect = tester.getRect(find.byKey(const ValueKey('st')));
    final footerRect = tester.getRect(find.byKey(const ValueKey('footer')));
    final lastRowRect = tester.getRect(find.byType(Row).last);

    // Regression guard: WidgetSpan(PlaceholderAlignment.baseline) previously
    // inflated ~245px of blank white void below the final multi-line bullet.
    expect(stRect.bottom - lastRowRect.bottom, lessThanOrEqualTo(1.0));
    expect(footerRect.top - lastRowRect.bottom, lessThanOrEqualTo(1.0));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'renders inline bold/code inside bullets, ordered lists, blockquotes and streams smoothly',
      (tester) async {
    const streamingSample = '''
## 项目概览

```dart
final x = 42;
```

- **核心模块**：调用 `runAgent()`
1. 第一步：验证 `stream`
> 引用里的 **关键结论**

- 正在流式输出 **重点''';

    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(useMaterial3: true),
      home: const Scaffold(
        body: SingleChildScrollView(
          child: SizedBox(
            width: 340,
            child: StreamingText(
              key: ValueKey('st-live'),
              text: streamingSample,
              isStreaming: true,
            ),
          ),
        ),
      ),
    ));
    await tester.pump();

    // Streaming bullet renders immediately as a bullet without raw "**" markers.
    expect(find.text('•'), findsNWidgets(2));
    expect(find.text('1.'), findsOneWidget);
    expect(find.textContaining('**'), findsNothing);
    expect(find.textContaining('核心模块'), findsOneWidget);
    expect(find.textContaining('正在流式输出'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Transitioning to finished removes streaming cursor cleanly with zero bottom bloat.
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(useMaterial3: true),
      home: const Scaffold(
        body: SingleChildScrollView(
          child: SizedBox(
            width: 340,
            child: StreamingText(
              key: ValueKey('st-live'),
              text: '$streamingSample**完成\n\n',
              isStreaming: false,
            ),
          ),
        ),
      ),
    ));
    await tester.pump();

    final stRect = tester.getRect(find.byKey(const ValueKey('st-live')));
    final lastRowRect = tester.getRect(find.byType(Row).last);
    expect(stRect.bottom - lastRowRect.bottom, lessThanOrEqualTo(1.0));
    expect(tester.takeException(), isNull);
  });
}
