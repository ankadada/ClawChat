import 'dart:async';

import 'package:flutter/widgets.dart';

/// Test seam and production clock/lifecycle abstraction for LLM timeouts.
///
/// Production uses [LlmLifecycleBridge.instance] via [BridgeLlmTimeoutScheduler],
/// whose clock is monotonic and whose lifecycle state stays synchronized with
/// [WidgetsBindingObserver] and explicit `AppLifecycleState` updates pushed by
/// the app root.
abstract interface class LlmTimeoutScheduler {
  DateTime now();

  Timer schedule(Duration duration, void Function() callback);

  Future<void> delay(Duration duration);

  void Function()? registerLifecycleListener(
    void Function(LlmLifecycleTransition transition) listener,
  );
}

@immutable
final class LlmLifecycleTransition {
  const LlmLifecycleTransition({
    required this.isInBackground,
    required this.timestamp,
  });

  final bool isInBackground;
  final DateTime timestamp;
}

/// Process-wide observable bridge carrying live background/foreground state and
/// monotonic timestamps into [LlmService] timeout accounting.
///
/// `app.dart` can call `LlmLifecycleBridge.instance.updateAppLifecycleState(state)`
/// on every [AppLifecycleState] change, and the bridge also registers itself as
/// a [WidgetsBindingObserver] when a Flutter binding is active. Default
/// [LlmService] instances subscribe automatically so idle and request timeouts
/// pause while backgrounded while still enforcing the 30-minute wall-clock cap.
final class LlmLifecycleBridge with WidgetsBindingObserver {
  LlmLifecycleBridge({
    DateTime Function()? clock,
    bool autoObserveBinding = true,
    bool initialIsBackground = false,
  })  : _customClock = clock,
        _autoObserveBinding = autoObserveBinding,
        _origin = DateTime.now(),
        _clock = Stopwatch()..start(),
        _isBackground = initialIsBackground;

  static final LlmLifecycleBridge instance = LlmLifecycleBridge();

  final DateTime Function()? _customClock;
  final bool _autoObserveBinding;
  final DateTime _origin;
  final Stopwatch _clock;
  final Set<void Function(LlmLifecycleTransition)> _listeners = {};
  final StreamController<LlmLifecycleTransition> _controller =
      StreamController<LlmLifecycleTransition>.broadcast();

  bool _observing = false;
  bool _isBackground;
  bool _hasExplicitState = false;

  /// Whether the app is currently backgrounded.
  bool get isBackground {
    _ensureBindingObserved();
    return _isBackground;
  }

  /// Alias matching [LlmLifecycleTransition.isInBackground].
  bool get isInBackground => isBackground;

  /// Broadcast stream of background/foreground transitions.
  Stream<LlmLifecycleTransition> get transitions => _controller.stream;

  /// Monotonic timestamp in the timeout scheduler clock domain.
  DateTime now() => _customClock?.call() ?? _origin.add(_clock.elapsed);

  /// Whether this bridge uses an injected test clock.
  bool get hasCustomClock => _customClock != null;

  /// Active listener count (useful for verifying cleanup on settle/dispose).
  @visibleForTesting
  int get listenerCount => _listeners.length;

  /// Maps an [AppLifecycleState] to background (`true`), foreground (`false`),
  /// or `null` when the state is transitional (`inactive`) and should preserve
  /// the prior background flag.
  static bool? backgroundFlagForLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        return false;
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.detached:
        return true;
      case AppLifecycleState.inactive:
        return null;
    }
  }

  /// Pushes a Flutter [AppLifecycleState] transition into the bridge.
  void updateAppLifecycleState(AppLifecycleState state) {
    final flag = backgroundFlagForLifecycleState(state);
    if (flag == null) return;
    setBackground(flag);
  }

  /// Updates the live background state and emits a [LlmLifecycleTransition]
  /// whenever the state actually changes.
  void setBackground(bool isBackground, {DateTime? timestamp}) {
    _hasExplicitState = true;
    if (_isBackground == isBackground) return;
    _isBackground = isBackground;
    final transition = LlmLifecycleTransition(
      isInBackground: isBackground,
      timestamp: timestamp ?? now(),
    );
    for (final listener in _listeners.toList(growable: false)) {
      listener(transition);
    }
    if (!_controller.isClosed) {
      _controller.add(transition);
    }
  }

  /// Registers a synchronous lifecycle listener and returns its disposer.
  void Function() registerListener(
    void Function(LlmLifecycleTransition transition) listener,
  ) {
    _ensureBindingObserved();
    _listeners.add(listener);
    return () => _listeners.remove(listener);
  }

  /// Creates a default [LlmTimeoutScheduler] backed by this bridge.
  LlmTimeoutScheduler createScheduler() => BridgeLlmTimeoutScheduler(this);

  void _ensureBindingObserved() {
    if (_observing || !_autoObserveBinding) return;
    late final WidgetsBinding binding;
    try {
      binding = WidgetsBinding.instance;
    } on FlutterError {
      // Pure Dart/VM tests without a Flutter binding still receive explicit
      // updates via [setBackground] / [updateAppLifecycleState].
      return;
    }
    binding.addObserver(this);
    _observing = true;
    if (!_hasExplicitState) {
      final current = binding.lifecycleState;
      if (current != null) {
        final flag = backgroundFlagForLifecycleState(current);
        if (flag != null) {
          _isBackground = flag;
        }
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    updateAppLifecycleState(state);
  }

  /// Detaches the binding observer and resets state for isolated tests.
  @visibleForTesting
  void resetForTesting({bool isBackground = false}) {
    if (_observing) {
      try {
        WidgetsBinding.instance.removeObserver(this);
      } on FlutterError {
        // Ignore if binding is no longer available.
      }
      _observing = false;
    }
    _listeners.clear();
    _isBackground = isBackground;
    _hasExplicitState = false;
  }

  /// Releases resources for non-singleton test bridge instances.
  void dispose() {
    resetForTesting();
    if (!_controller.isClosed) {
      unawaited(_controller.close());
    }
  }
}

/// Default [LlmTimeoutScheduler] backed by an [LlmLifecycleBridge].
final class BridgeLlmTimeoutScheduler implements LlmTimeoutScheduler {
  BridgeLlmTimeoutScheduler(this._bridge);

  final LlmLifecycleBridge _bridge;

  @override
  DateTime now() => _bridge.now();

  @override
  Timer schedule(Duration duration, void Function() callback) {
    return Timer(duration, callback);
  }

  @override
  Future<void> delay(Duration duration) => Future<void>.delayed(duration);

  @override
  void Function()? registerLifecycleListener(
    void Function(LlmLifecycleTransition transition) listener,
  ) {
    return _bridge.registerListener(listener);
  }
}
