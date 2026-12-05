import 'dart:async';

import 'package:clawchat/services/agent_loop_guards.dart';
import 'package:clawchat/services/tools/gui_control_coordinator.dart';
import 'package:clawchat/services/tools/tool_registry.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  tearDown(() {
    GuiControlCoordinator.instance.resetForTesting();
  });

  group('GuiControlCoordinator', () {
    test('identifies GUI-locking tools accurately while leaving non-GUI tools unblocked', () {
      expect(
        GuiControlCoordinator.requiresGuiLock('android_ui', {'action': 'click'}),
        isTrue,
      );
      expect(
        GuiControlCoordinator.requiresGuiLock('android_ui', {'action': 'status'}),
        isFalse,
      );
      expect(
        GuiControlCoordinator.requiresGuiLock(
          'phone_act',
          {'action': 'playMusic', 'params': {'query': '晴天'}},
        ),
        isTrue,
      );
      expect(
        GuiControlCoordinator.requiresGuiLock(
          'phone_act',
          {'action': 'mediaControl', 'params': {'command': 'pause'}},
        ),
        isFalse,
      );
      expect(
        GuiControlCoordinator.requiresGuiLock('bash', {'command': 'ls'}),
        isFalse,
      );
      expect(
        GuiControlCoordinator.requiresGuiLock('phone_read', {'action': 'listNotifications'}),
        isFalse,
      );
    });

    test('serializes concurrent GUI sessions in FIFO order and supports cancellation while queued', () async {
      final coordinator = GuiControlCoordinator();
      final gate1 = Completer<void>();
      final order = <String>[];

      final run1 = coordinator.runExclusive<void>(
        ownerId: 'session-1',
        action: () async {
          order.add('s1-start');
          await gate1.future;
          order.add('s1-end');
        },
      );

      final cancelSignal2 = ToolCancellationSignal();
      final run2 = coordinator.runExclusive<void>(
        ownerId: 'session-2',
        cancellationSignal: cancelSignal2,
        action: () async {
          order.add('s2-should-not-run');
        },
      );

      final run3 = coordinator.runExclusive<void>(
        ownerId: 'session-3',
        action: () async {
          order.add('s3-start');
          order.add('s3-end');
        },
      );

      await Future<void>.delayed(Duration.zero);
      expect(coordinator.currentHolderOwnerId, 'session-1');
      expect(coordinator.pendingWaiterCount, 2);

      // Cancel session-2 while waiting -> rejects immediately without waiting for session-1.
      cancelSignal2.cancel();
      await expectLater(run2, throwsA(isA<ToolExecutionCancelledException>()));
      expect(coordinator.pendingWaiterCount, 1);

      gate1.complete();
      await Future.wait([run1, run3]);
      expect(order, ['s1-start', 's1-end', 's3-start', 's3-end']);
      expect(coordinator.currentHolderOwnerId, isNull);
    });
  });

  group('AgentLoopProtocolGuard', () {
    test('rejects tool batches on max_tokens, length, content_filter, and refusal', () {
      for (final bad in const ['max_tokens', 'length', 'content_filter', 'refusal']) {
        final decision = AgentLoopProtocolGuard.evaluate(
          stopReason: bad,
          toolCallCount: 1,
        );
        expect(decision.allowExecution, isFalse, reason: 'should block $bad');
        expect(decision.rejectionReason, isNotNull);
      }

      expect(
        AgentLoopProtocolGuard.evaluate(stopReason: 'tool_use', toolCallCount: 2)
            .allowExecution,
        isTrue,
      );
      expect(
        AgentLoopProtocolGuard.evaluate(stopReason: 'tool_calls', toolCallCount: 1)
            .allowExecution,
        isTrue,
      );
      expect(
        AgentLoopProtocolGuard.evaluate(stopReason: 'max_tokens', toolCallCount: 0)
            .allowExecution,
        isTrue,
      );
    });
  });
}
