import 'package:clawchat/app.dart';
import 'package:clawchat/widgets/chat/composer_context_ring.dart';
import 'package:clawchat/widgets/chat/fullscreen_composer_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ComposerContextRing pure math', () {
    test('enforces 2% minimum visible arc when usage > 0', () {
      expect(ComposerContextRing.effectiveSweepFraction(0.0), 0.0);
      expect(ComposerContextRing.effectiveSweepFraction(-0.2), 0.0);
      expect(ComposerContextRing.effectiveSweepFraction(double.nan), 0.0);
      expect(ComposerContextRing.effectiveSweepFraction(0.001), 0.02);
      expect(ComposerContextRing.effectiveSweepFraction(0.019), 0.02);
      expect(ComposerContextRing.effectiveSweepFraction(0.55), 0.55);
      expect(ComposerContextRing.effectiveSweepFraction(1.4), 1.0);
    });

    test('transitions colors at 70% amber and 88% red', () {
      final cs = ColorScheme.fromSeed(seedColor: Colors.blue);
      expect(ComposerContextRing.colorForUsage(0.0, cs), cs.primary);
      expect(ComposerContextRing.colorForUsage(0.69, cs), cs.primary);
      expect(
        ComposerContextRing.colorForUsage(0.70, cs),
        AppColors.statusAmber,
      );
      expect(
        ComposerContextRing.colorForUsage(0.87, cs),
        AppColors.statusAmber,
      );
      expect(
        ComposerContextRing.colorForUsage(0.88, cs),
        AppColors.statusRed,
      );
      expect(
        ComposerContextRing.colorForUsage(1.0, cs),
        AppColors.statusRed,
      );
    });
  });

  group('ComposerContextRing & FullscreenComposerSheet widgets', () {
    testWidgets('renders smoothly and animates progress without shifting child',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(useMaterial3: true),
          home: const Scaffold(
            body: Center(
              child: ComposerContextRing(
                usageRatio: 0.01,
                size: 38,
                strokeWidth: 2.5,
                child: SizedBox(
                  key: ValueKey('inner-plus'),
                  width: 38,
                  height: 38,
                  child: Icon(Icons.add_rounded),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final ringRect = tester.getRect(find.byType(ComposerContextRing));
      final innerRect = tester.getRect(find.byKey(const ValueKey('inner-plus')));
      expect(ringRect.size, const Size(38, 38));
      expect(ringRect.center, innerRect.center);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(useMaterial3: true),
          home: const Scaffold(
            body: Center(
              child: ComposerContextRing(
                usageRatio: 0.90,
                size: 38,
                strokeWidth: 2.5,
                child: SizedBox(
                  key: ValueKey('inner-plus'),
                  width: 38,
                  height: 38,
                  child: Icon(Icons.add_rounded),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 130));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('FullscreenComposerSheet syncs edits and returns send action',
        (tester) async {
      final controller = TextEditingController(text: '初始草稿');
      addTearDown(controller.dispose);
      final changedEvents = <String>[];
      bool? sendResult;

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(useMaterial3: true),
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () async {
                  sendResult = await showFullscreenComposerSheet(
                    context: context,
                    controller: controller,
                    contextUsageRatio: 0.75,
                    isRunning: false,
                    onChanged: changedEvents.add,
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('fullscreen-composer-sheet')),
        findsOneWidget,
      );
      await tester.enterText(
        find.byKey(const ValueKey('fullscreen-composer-textfield')),
        '第一行\n第二行详细内容',
      );
      await tester.pump();
      expect(controller.text, '第一行\n第二行详细内容');
      expect(changedEvents.last, '第一行\n第二行详细内容');

      await tester.tap(
        find.byKey(const ValueKey('fullscreen-composer-send-button')),
      );
      await tester.pumpAndSettle();
      expect(sendResult, isTrue);
      expect(tester.takeException(), isNull);
    });
  });
}
