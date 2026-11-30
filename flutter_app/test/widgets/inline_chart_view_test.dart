import 'package:clawchat/screens/artifact_preview_screen.dart';
import 'package:clawchat/screens/mermaid_preview_screen.dart';
import 'package:clawchat/widgets/code_block.dart';
import 'package:clawchat/widgets/inline_chart_view.dart';
import 'package:clawchat/widgets/markdown_table_view.dart';
import 'package:clawchat/widgets/streaming_text.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUp(StreamingText.clearCacheForTesting);

  group('parseChartData & parseChartFromMermaid', () {
    test('parses multi-series JSON bar chart with trailing commas and CSV export', () {
      const raw = '''
{
  "type": "bar",
  "title": "近3日活跃与付费",
  "unit": "万",
  "labels": ["周一", "周二", "周三",],
  "series": [
    {"name": "DAU", "values": [12.3, 15.1, 14.8,]},
    {"name": "付费", "values": [2.1, 2.6, 2.4]}
  ],
}
''';
      final parsed = parseChartData(raw);
      expect(parsed, isNotNull);
      expect(parsed!.type, ChartType.bar);
      expect(parsed.title, '近3日活跃与付费');
      expect(parsed.unit, '万');
      expect(parsed.labels, ['周一', '周二', '周三']);
      expect(parsed.series.length, 2);
      expect(parsed.series[0].values, [12.3, 15.1, 14.8]);
      expect(parsed.toCsv(), contains('项目,DAU (万),付费 (万)'));
      expect(parsed.toCsv(), contains('周一,12.3,2.1'));
    });

    test('parses pie/donut object-array shorthand and numeric percentage strings', () {
      const raw = '''
{
  "type": "donut",
  "title": "平台占比",
  "unit": "%",
  "data": [
    {"name": "iOS", "value": "52.5%"},
    {"label": "Android", "value": 47.5}
  ]
}
''';
      final parsed = parseChartData(raw);
      expect(parsed, isNotNull);
      expect(parsed!.type, ChartType.donut);
      expect(parsed.labels, ['iOS', 'Android']);
      expect(parsed.series.single.values, [52.5, 47.5]);
    });

    test('rejects malformed or empty chart specs gracefully', () {
      expect(parseChartData('not json'), isNull);
      expect(parseChartData('{"type":"bar","labels":["A"],"series":[]}'), isNull);
      expect(parseChartData('{"type":"pie","labels":["A"],"values":[0]}'), isNull);
    });

    test('parses Mermaid pie and xychart-beta (bar+line and horizontal)', () {
      final pie = parseChartFromMermaid('''
pie showData
  title 渠道收入占比
  "App Store" : 45.2
  "Google Play" : 34.8
  "官网直充" : 20
''');
      expect(pie, isNotNull);
      expect(pie!.type, ChartType.donut);
      expect(pie.title, '渠道收入占比');
      expect(pie.labels, ['App Store', 'Google Play', '官网直充']);
      expect(pie.series.single.values, [45.2, 34.8, 20.0]);

      final xy = parseChartFromMermaid('''
xychart-beta
  title "月度营收趋势"
  x-axis ["1月", "2月", "3月", "4月"]
  y-axis "营收(万)" 0 --> 120
  bar [45, 62, 78, 95]
  line [40, 58, 72, 90]
''');
      expect(xy, isNotNull);
      expect(xy!.type, ChartType.bar);
      expect(xy.title, '月度营收趋势');
      expect(xy.unit, '营收(万)');
      expect(xy.yMin, 0);
      expect(xy.yMax, 120);
      expect(xy.series.length, 2);
      expect(xy.series[0].renderAsLine, isFalse);
      expect(xy.series[1].renderAsLine, isTrue);

      final hxy = parseChartFromMermaid('''
xychart-beta horizontal
  title "游戏排行"
  x-axis [火炬, 铃兰, 麦芬]
  bar [120, 95, 80]
''');
      expect(hxy, isNotNull);
      expect(hxy!.type, ChartType.horizontalBar);
      expect(hxy.labels, ['火炬', '铃兰', '麦芬']);
    });
  });

  group('StreamingText inline charts, mermaid cards & enhanced tables', () {
    Future<void> pumpNarrow(
      WidgetTester tester,
      String markdown, {
      bool isStreaming = false,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(useMaterial3: true),
          home: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(1.3)),
            child: Scaffold(
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(12),
                child: SizedBox(
                  width: 329, // 353dp - 24dp padding
                  child: StreamingText(
                    text: markdown,
                    isStreaming: isStreaming,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    testWidgets(
      'renders bar, horizontal_bar, area, donut charts inline and supports mode switch, tap inspect, fullscreen',
      (tester) async {
        const md = '''
下面给出核心数据对比：

```chart
{
  "type": "bar",
  "title": "近 4 周收入",
  "unit": "万",
  "labels": ["W1", "W2", "W3", "W4"],
  "series": [
    {"name": "国服", "values": [80, 95, 110, 128]},
    {"name": "海外", "values": [40, 48, 52, 66]}
  ]
}
```

```chart
{
  "type": "horizontal_bar",
  "title": "游戏排行",
  "labels": ["火炬之光", "心动小镇", "麦芬"],
  "values": [320, 280, 195]
}
```

```chart
{
  "type": "area",
  "title": "留存趋势",
  "unit": "%",
  "labels": ["D1", "D3", "D7", "D14"],
  "values": [48, 32, 22, 16]
}
```

```mermaid
pie
  title 渠道占比
  "App Store" : 55
  "Google Play" : 45
```
''';
        await pumpNarrow(tester, md);

        expect(find.byType(InlineChartView), findsNWidgets(4));
        expect(find.byKey(const ValueKey('inline-cartesian-canvas')), findsNWidgets(2));
        expect(find.byKey(const ValueKey('inline-horizontal-bar-chart')), findsOneWidget);
        expect(find.byKey(const ValueKey('inline-pie-canvas')), findsOneWidget);
        expect(tester.takeException(), isNull);

        // Tap the first bar chart canvas to inspect a data point.
        await tester.tap(find.byKey(const ValueKey('inline-cartesian-canvas')).first);
        await tester.pump();
        expect(find.byKey(const ValueKey('inline-chart-selection-banner')), findsOneWidget);

        // Toggle visual -> data table -> source -> visual on first chart.
        final toggleBtn = find.byKey(const ValueKey('inline-chart-toggle-mode')).first;
        await tester.tap(toggleBtn);
        await tester.pump();
        expect(find.byType(MarkdownTableView), findsOneWidget);

        await tester.tap(toggleBtn);
        await tester.pump();
        expect(find.textContaining('"近 4 周收入"'), findsOneWidget);

        await tester.tap(toggleBtn);
        await tester.pump();
        expect(find.byKey(const ValueKey('inline-cartesian-canvas')), findsNWidgets(2));

        // Open fullscreen chart screen.
        await tester.tap(find.byKey(const ValueKey('inline-chart-fullscreen')).first);
        await tester.pumpAndSettle();
        expect(find.byType(ChartFullscreenScreen), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'renders Mermaid flowchart inline card, streaming chart placeholder, and fallback on invalid chart JSON',
      (tester) async {
        // 1) Streaming unclosed chart fence shows clean placeholder
        await pumpNarrow(
          tester,
          '```chart\n{"type":"bar","title":"加载中',
          isStreaming: true,
        );
        expect(find.byKey(const ValueKey('streaming-chart-placeholder')), findsOneWidget);
        expect(find.byType(InlineChartView), findsNothing);

        // 2) Closed Mermaid flowchart renders MermaidInlineCard & opens fullscreen
        await pumpNarrow(
          tester,
          '''
```mermaid
flowchart LR
  A[提交工单] --> B{核验身份}
  B -->|通过| C((自动解绑))
```

```chart
{invalid json}
```
''',
        );
        expect(find.byType(MermaidInlineCard), findsOneWidget);
        // Invalid closed chart falls back cleanly to CodeBlock
        expect(find.byType(CodeBlock), findsOneWidget);
        expect(tester.takeException(), isNull);

        // Toggle source inside MermaidInlineCard
        await tester.tap(find.byKey(const ValueKey('mermaid-inline-toggle-source')));
        await tester.pump();
        expect(find.textContaining('提交工单'), findsOneWidget);

        // Open fullscreen MermaidPreviewScreen
        await tester.tap(find.byKey(const ValueKey('mermaid-inline-fullscreen')));
        await tester.pumpAndSettle();
        expect(find.byType(MermaidPreviewScreen), findsOneWidget);
        expect(find.byKey(const ValueKey('mermaid-diagram-canvas')), findsOneWidget);
      },
    );

    testWidgets(
      'MarkdownTableView renders inline markdown in cells, formats CSV/GFM, and opens fullscreen viewer',
      (tester) async {
        const md = '''
| 模块 | 状态 | 说明 |
| --- | :---: | ---: |
| **登录** | `OK` | 详情见 [文档](https://example.com) |
| ~~旧接口~~ | 弃用 | 1,234 |
''';
        await pumpNarrow(tester, md);

        expect(find.byType(MarkdownTableView), findsOneWidget);
        expect(find.text('2 行 · 3 列'), findsOneWidget);
        // Raw markdown syntax stripped in rich cells
        expect(find.textContaining('**'), findsNothing);
        expect(find.textContaining('`OK`'), findsNothing);
        expect(find.textContaining('登录'), findsOneWidget);
        expect(find.textContaining('OK'), findsOneWidget);
        expect(find.textContaining('文档'), findsOneWidget);

        // CSV formatting escapes commas properly
        final csv = formatMarkdownTableCsv(
          ['模块', '说明'],
          [
            ['登录', '1,234'],
          ],
        );
        expect(csv, '模块,说明\n登录,"1,234"');

        // Open fullscreen table view
        await tester.tap(find.byKey(const ValueKey('markdown-table-fullscreen')));
        await tester.pumpAndSettle();
        expect(find.byType(MarkdownTableFullscreenScreen), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    test('isPreviewableHtml & sandboxArtifactHtml support standalone SVG safely', () {
      const svg = '<svg viewBox="0 0 100 100"><circle cx="50" cy="50" r="40"/></svg>';
      expect(isPreviewableHtml(svg, language: 'svg'), isTrue);
      expect(isPreviewableHtml(svg), isTrue);
      final sandboxed = sandboxArtifactHtml(svg, allowJavaScript: false);
      expect(sandboxed, contains("script-src 'none'"));
      expect(sandboxed, contains('max-width:100%'));
    });
  });
}
