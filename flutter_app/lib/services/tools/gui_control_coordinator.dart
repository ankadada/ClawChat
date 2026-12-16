import 'dart:async';
import 'dart:collection';

import 'tool_registry.dart';

class _GuiLockWaiter {
  _GuiLockWaiter(this.ownerId);

  final String ownerId;
  final Completer<void> ready = Completer<void>();
  bool cancelled = false;
}

/// FIFO exclusive coordinator for physical-screen GUI actions so concurrent
/// chat sessions and background scheduled tasks never fight over the Android
/// screen simultaneously. Non-GUI tools (`bash`, `read_file`, `web_search`,
/// `phone_read`, etc.) bypass this lock completely.
class GuiControlCoordinator {
  static final GuiControlCoordinator instance = GuiControlCoordinator();

  static const Set<String> _foregroundSwitchingPhoneActActions = {
    'launchApp',
    'playMusic',
    'openDeepLink',
    'mapsNavigate',
  };

  String? _holderOwnerId;
  int _holderDepth = 0;
  final Queue<_GuiLockWaiter> _waiters = Queue<_GuiLockWaiter>();

  String? get currentHolderOwnerId => _holderOwnerId;
  int get pendingWaiterCount => _waiters.where((w) => !w.cancelled).length;

  /// Returns true when executing [toolName] with [arguments] takes control of
  /// the physical phone display and must be serialized across concurrent runs.
  static bool requiresGuiLock(
    String toolName,
    Map<String, dynamic> arguments,
  ) {
    if (toolName == 'android_ui') {
      final action = (arguments['action'] as String? ?? '').trim().toLowerCase();
      return action != 'status';
    }
    if (toolName == 'phone_act') {
      final action = (arguments['action'] as String? ?? '').trim();
      return _foregroundSwitchingPhoneActActions.contains(action);
    }
    return false;
  }

  /// Runs [action] with exclusive physical-screen GUI ownership for [ownerId].
  /// Supports re-entrancy for the same [ownerId] and immediate cancellation
  /// while queued via [cancellationSignal].
  Future<T> runExclusive<T>({
    required String ownerId,
    required Future<T> Function() action,
    ToolCancellationSignal? cancellationSignal,
  }) async {
    if (cancellationSignal?.isCancellationRequested ?? false) {
      throw const ToolExecutionCancelledException(sideEffectsPrevented: true);
    }

    if (_holderOwnerId == ownerId) {
      _holderDepth++;
      try {
        return await action();
      } finally {
        _release(ownerId);
      }
    }

    if (_holderOwnerId == null) {
      _holderOwnerId = ownerId;
      _holderDepth = 1;
    } else {
      final waiter = _GuiLockWaiter(ownerId);
      _waiters.addLast(waiter);
      var listening = true;

      void onCancel() {
        if (!listening || waiter.cancelled || waiter.ready.isCompleted) return;
        waiter.cancelled = true;
        _waiters.remove(waiter);
        waiter.ready.completeError(
          const ToolExecutionCancelledException(sideEffectsPrevented: true),
        );
      }

      if (cancellationSignal != null) {
        unawaited(cancellationSignal.whenCancelled.then((_) => onCancel()));
      }
      try {
        await waiter.ready.future;
      } finally {
        listening = false;
      }
      if (cancellationSignal?.isCancellationRequested ?? false) {
        _release(ownerId);
        throw const ToolExecutionCancelledException(sideEffectsPrevented: true);
      }
    }

    try {
      return await action();
    } finally {
      _release(ownerId);
    }
  }

  void _release(String ownerId) {
    if (_holderOwnerId != ownerId) return;
    _holderDepth--;
    if (_holderDepth > 0) return;

    while (_waiters.isNotEmpty) {
      final next = _waiters.removeFirst();
      if (next.cancelled || next.ready.isCompleted) continue;
      _holderOwnerId = next.ownerId;
      _holderDepth = 1;
      next.ready.complete();
      return;
    }
    _holderOwnerId = null;
    _holderDepth = 0;
  }

  void resetForTesting() {
    while (_waiters.isNotEmpty) {
      final w = _waiters.removeFirst();
      w.cancelled = true;
      if (!w.ready.isCompleted) {
        w.ready.completeError(
          const ToolExecutionCancelledException(sideEffectsPrevented: true),
        );
      }
    }
    _holderOwnerId = null;
    _holderDepth = 0;
  }
}
