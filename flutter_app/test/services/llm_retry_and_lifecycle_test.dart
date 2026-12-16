import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:clawchat/services/llm_service.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

class _RecordingScheduler implements LlmTimeoutScheduler {
  _RecordingScheduler({DateTime? start})
      : _now = start ?? DateTime.utc(2026, 12, 16, 12),
        blockDelayGate = null;

  DateTime _now;
  final List<Duration> recordedDelays = [];
  final List<_FakeTimer> _timers = [];
  final Set<void Function(LlmLifecycleTransition)> _listeners = {};
  final Completer<void>? blockDelayGate;

  _RecordingScheduler.blocking(this.blockDelayGate)
      : _now = DateTime.utc(2026, 12, 16, 12);

  int get activeTimerCount => _timers.where((t) => t.isActive).length;
  int get lifecycleListenerCount => _listeners.length;

  @override
  DateTime now() => _now;

  @override
  Timer schedule(Duration duration, void Function() callback) {
    final normalized = duration.isNegative ? Duration.zero : duration;
    final timer = _FakeTimer(dueAt: _now.add(normalized), callback: callback);
    _timers.add(timer);
    return timer;
  }

  @override
  Future<void> delay(Duration duration) async {
    recordedDelays.add(duration);
    if (blockDelayGate != null) {
      await blockDelayGate!.future;
      return;
    }
    _now = _now.add(duration);
  }

  @override
  void Function()? registerLifecycleListener(
    void Function(LlmLifecycleTransition transition) listener,
  ) {
    _listeners.add(listener);
    return () => _listeners.remove(listener);
  }

  void emitLifecycle(bool isInBackground) {
    final transition = LlmLifecycleTransition(
      isInBackground: isInBackground,
      timestamp: _now,
    );
    for (final listener in _listeners.toList(growable: false)) {
      listener(transition);
    }
  }

  void elapse(Duration duration) {
    final target = _now.add(duration);
    while (true) {
      _FakeTimer? next;
      for (final timer in _timers) {
        if (!timer.isActive || timer.dueAt.isAfter(target)) continue;
        if (next == null || timer.dueAt.isBefore(next.dueAt)) {
          next = timer;
        }
      }
      if (next == null) break;
      _now = next.dueAt;
      next.fire();
    }
    _now = target;
  }
}

final class _FakeTimer implements Timer {
  _FakeTimer({required this.dueAt, required void Function() callback})
      : _callback = callback;

  final DateTime dueAt;
  final void Function() _callback;
  bool _isActive = true;
  int _tick = 0;

  @override
  bool get isActive => _isActive;

  @override
  int get tick => _tick;

  @override
  void cancel() => _isActive = false;

  void fire() {
    if (!_isActive) return;
    _isActive = false;
    _tick = 1;
    _callback();
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LlmLifecycleBridge.instance.resetForTesting();
  });

  tearDown(() {
    LlmLifecycleBridge.instance.resetForTesting();
  });

  group('LlmRetryPolicy & shared HTTP 429 budget', () {
    test('persistent HTTP 429 on OpenAI stream sends <= 4 requests and 0 resets',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var requests = 0;
      server.listen((req) async {
        await req.drain<void>();
        requests += 1;
        req.response.statusCode = 429;
        req.response.headers.set('Retry-After', '5');
        req.response.write('rate limited');
        await req.response.close();
      });

      final scheduler = _RecordingScheduler();
      final service = LlmService(
        LlmConfig.openai(
          apiKey: 'test',
          model: 'gpt-4o-mini',
          baseUrl: 'http://127.0.0.1:${server.port}',
        ),
        timeoutScheduler: scheduler,
        retryPolicy: LlmRetryPolicy(random: math.Random(42)),
      );

      try {
        final events = await service
            .chatStream(system: '', messages: const [], tools: const [])
            .toList();
        expect(requests, 4);
        expect(events.whereType<StreamReset>(), isEmpty);
        expect(events.last, isA<StreamError>());
        // All 3 retry waits must honor Retry-After: 5s plus positive jitter.
        expect(scheduler.recordedDelays, hasLength(3));
        for (final delay in scheduler.recordedDelays) {
          expect(delay, greaterThanOrEqualTo(const Duration(seconds: 5)));
          expect(delay, lessThanOrEqualTo(const Duration(seconds: 6)));
        }
      } finally {
        service.dispose();
        await server.close(force: true);
      }
    });

    test('persistent HTTP 429 on Anthropic stream sends <= 4 requests and 0 resets',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var requests = 0;
      server.listen((req) async {
        await req.drain<void>();
        requests += 1;
        req.response.statusCode = 429;
        req.response.write('rate limited');
        await req.response.close();
      });

      final scheduler = _RecordingScheduler();
      final service = LlmService(
        LlmConfig.anthropic(
          apiKey: 'test',
          model: 'claude-sonnet-4-20250514',
          baseUrl: 'http://127.0.0.1:${server.port}',
        ),
        timeoutScheduler: scheduler,
      );

      try {
        final events = await service
            .chatStream(system: '', messages: const [], tools: const [])
            .toList();
        expect(requests, 4);
        expect(events.whereType<StreamReset>(), isEmpty);
        expect(events.last, isA<StreamError>());
      } finally {
        service.dispose();
        await server.close(force: true);
      }
    });

    test('parses HTTP-date Retry-After headers and caps extreme values', () {
      final policy = LlmRetryPolicy(random: math.Random(7));
      final now = DateTime.utc(2026, 12, 16, 12, 0, 0);

      final parsedDate = policy.parseRetryAfter(
        HttpDate.format(now.add(const Duration(seconds: 12))),
        now: now,
      );
      expect(parsedDate, const Duration(seconds: 12));

      final capped = policy.parseRetryAfter('999999', now: now);
      expect(capped, LlmRetryPolicy.defaultMaxRetryAfter);
    });

    test('shared budget caps connect retries + stream reconnects at 4 total requests',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var requests = 0;
      server.listen((req) async {
        await req.drain<void>();
        requests += 1;
        if (requests <= 2) {
          // 2 failed connects (2 retries consumed).
          req.response.statusCode = 429;
          req.response.write('busy');
          await req.response.close();
          return;
        }
        // 3rd request opens 200 stream, emits partial data, then drops ->
        // 1 stream reconnect left -> 4th request also drops -> budget spent.
        req.response.statusCode = 200;
        req.response.headers.contentType =
            ContentType('text', 'event-stream', charset: 'utf-8');
        req.response.bufferOutput = false;
        req.response.contentLength = 4096;
        req.response.write(
          'data: ${jsonEncode({'choices': [{'delta': {'content': 'part'}, 'finish_reason': null}]})}\n\n',
        );
        await req.response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 30));
        try {
          await req.response.close();
        } on HttpException {
          // Expected incomplete response drop.
        }
      });

      final scheduler = _RecordingScheduler();
      final service = LlmService(
        LlmConfig.openai(
          apiKey: 'test',
          model: 'gpt-4o-mini',
          baseUrl: 'http://127.0.0.1:${server.port}',
        ),
        timeoutScheduler: scheduler,
      );

      try {
        final events = await service
            .chatStream(system: '', messages: const [], tools: const [])
            .toList();
        expect(requests, 4);
        expect(events.whereType<StreamReset>().length, 1);
        expect(events.last, isA<StreamError>());
      } finally {
        service.dispose();
        await server.close(force: true);
      }
    });

    test('zero-token HTTP 200 stream drop reconnects with 0 StreamReset events',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var requests = 0;
      server.listen((req) async {
        await req.drain<void>();
        requests += 1;
        req.response.statusCode = 200;
        req.response.headers.contentType =
            ContentType('text', 'event-stream', charset: 'utf-8');
        if (requests == 1) {
          // Drop HTTP 200 stream before emitting any content/tool tokens.
          req.response.contentLength = 1024;
          req.response.write(': keepalive\n\n');
          await req.response.flush();
          try {
            await req.response.close();
          } on HttpException {
            // Expected incomplete stream drop.
          }
          return;
        }
        req.response.write(
          'data: ${jsonEncode({'choices': [{'delta': {'content': 'clean'}, 'finish_reason': null}]})}\n\n',
        );
        req.response.write(
          'data: ${jsonEncode({'choices': [{'delta': {}, 'finish_reason': 'stop'}]})}\n\n',
        );
        req.response.write('data: [DONE]\n\n');
        await req.response.close();
      });

      final scheduler = _RecordingScheduler();
      final service = LlmService(
        LlmConfig.openai(
          apiKey: 'test',
          model: 'gpt-4o-mini',
          baseUrl: 'http://127.0.0.1:${server.port}',
        ),
        timeoutScheduler: scheduler,
      );

      try {
        final events = await service
            .chatStream(system: '', messages: const [], tools: const [])
            .toList();
        expect(requests, 2);
        expect(events.whereType<StreamReset>(), isEmpty);
        expect(events.whereType<StreamError>(), isEmpty);
        final done = events.whereType<StreamDone>().single;
        expect(done.response.content.single.text, 'clean');
      } finally {
        service.dispose();
        await server.close(force: true);
      }
    });

    test('dispose halts immediately during 429 retry backoff', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var requests = 0;
      final firstRequestSeen = Completer<void>();
      server.listen((req) async {
        await req.drain<void>();
        requests += 1;
        if (!firstRequestSeen.isCompleted) firstRequestSeen.complete();
        req.response.statusCode = 429;
        req.response.headers.set('Retry-After', '30');
        req.response.write('rate limited');
        await req.response.close();
      });

      final gate = Completer<void>();
      final scheduler = _RecordingScheduler.blocking(gate);
      final service = LlmService(
        LlmConfig.openai(
          apiKey: 'test',
          model: 'gpt-4o-mini',
          baseUrl: 'http://127.0.0.1:${server.port}',
        ),
        timeoutScheduler: scheduler,
      );

      try {
        final future = service
            .chatStream(system: '', messages: const [], tools: const [])
            .toList();
        await firstRequestSeen.future.timeout(const Duration(seconds: 2));
        // Wait until backoff delay has been entered.
        for (var i = 0; i < 100 && scheduler.recordedDelays.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(scheduler.recordedDelays, hasLength(1));

        // Disposing must abort immediately without releasing `gate`.
        service.dispose();
        final events = await future.timeout(const Duration(seconds: 2));
        expect(requests, 1);
        expect(events.whereType<StreamReset>(), isEmpty);
        expect(events.last, isA<StreamError>());
      } finally {
        if (!gate.isCompleted) gate.complete();
        service.dispose();
        await server.close(force: true);
      }
    });
  });

  group('LlmLifecycleBridge default LlmService integration', () {
    test('bridge translates AppLifecycleState and ignores inactive', () async {
      final bridge = LlmLifecycleBridge(autoObserveBinding: false);
      addTearDown(bridge.dispose);

      final seen = <bool>[];
      final sub = bridge.transitions.listen((t) => seen.add(t.isInBackground));
      addTearDown(sub.cancel);

      expect(bridge.isBackground, isFalse);
      bridge.updateAppLifecycleState(AppLifecycleState.inactive);
      expect(bridge.isBackground, isFalse);

      bridge.updateAppLifecycleState(AppLifecycleState.paused);
      expect(bridge.isBackground, isTrue);

      bridge.updateAppLifecycleState(AppLifecycleState.inactive);
      expect(bridge.isBackground, isTrue);

      bridge.updateAppLifecycleState(AppLifecycleState.resumed);
      expect(bridge.isBackground, isFalse);

      await Future<void>.delayed(Duration.zero);
      expect(seen, [true, false]);
    });

    test('default LlmService started in background pauses timeout until resume',
        () async {
      final nowBox = [DateTime.utc(2026, 12, 16, 12)];
      final bridge = LlmLifecycleBridge(
        clock: () => nowBox[0],
        autoObserveBinding: false,
        initialIsBackground: true,
      );
      addTearDown(bridge.dispose);

      final scheduler = _RecordingScheduler(start: nowBox[0]);
      final service = LlmService(
        LlmConfig.openai(
          apiKey: 'test',
          model: 'gpt-4o-mini',
          baseUrl: 'http://127.0.0.1:9',
        ),
        lifecycleBridge: bridge,
        timeoutScheduler: scheduler,
        requestTimeout: const Duration(seconds: 10),
        requestMaxWallClock: const Duration(minutes: 30),
      );
      addTearDown(service.dispose);

      final result = Completer<String>();
      final wrapped = service.withForegroundTimeoutForTesting((abort) {
        unawaited(abort.then((_) {
          if (!result.isCompleted) {
            result.completeError(http.RequestAbortedException());
          }
        }));
        return result.future;
      });

      // Spend 5 minutes in background: must NOT trigger 10s foreground timeout.
      scheduler.elapse(const Duration(minutes: 5));
      nowBox[0] = scheduler.now();
      expect(result.isCompleted, isFalse);

      // Resume to foreground and spend 9s: still alive.
      bridge.setBackground(false, timestamp: scheduler.now());
      scheduler.emitLifecycle(false);
      scheduler.elapse(const Duration(seconds: 9));
      expect(result.isCompleted, isFalse);

      // Complete before hitting 10s foreground budget.
      result.complete('ok-after-bg');
      expect(await wrapped, 'ok-after-bg');
      expect(scheduler.activeTimerCount, 0);
      expect(scheduler.lifecycleListenerCount, 0);
    });

    test('background request still enforces 30-min wall-clock cap', () async {
      final bridge = LlmLifecycleBridge(
        autoObserveBinding: false,
        initialIsBackground: true,
      );
      addTearDown(bridge.dispose);

      final scheduler = _RecordingScheduler();
      final service = LlmService(
        LlmConfig.openai(
          apiKey: 'test',
          model: 'gpt-4o-mini',
          baseUrl: 'http://127.0.0.1:9',
        ),
        lifecycleBridge: bridge,
        timeoutScheduler: scheduler,
        requestTimeout: const Duration(seconds: 10),
        requestMaxWallClock: const Duration(minutes: 30),
      );
      addTearDown(service.dispose);

      final pending = service.withForegroundTimeoutForTesting((abort) async {
        await abort;
        throw http.RequestAbortedException();
      });

      scheduler.elapse(const Duration(minutes: 29));
      // Still within 30-min wall clock.
      expect(scheduler.activeTimerCount, 1);

      scheduler.elapse(const Duration(minutes: 1));
      await expectLater(
        pending,
        throwsA(isA<TimeoutException>().having(
          (e) => e.message,
          'message',
          contains('maximum wall-clock timeout'),
        )),
      );
      expect(scheduler.activeTimerCount, 0);
      expect(scheduler.lifecycleListenerCount, 0);
    });

    test('airplane-mode socket drop cleans up listeners and timers cleanly',
        () async {
      final bridge = LlmLifecycleBridge(
        autoObserveBinding: false,
        initialIsBackground: true,
      );
      addTearDown(bridge.dispose);

      final scheduler = _RecordingScheduler();
      final service = LlmService(
        LlmConfig.openai(
          apiKey: 'test',
          model: 'gpt-4o-mini',
          baseUrl: 'http://127.0.0.1:9',
        ),
        lifecycleBridge: bridge,
        timeoutScheduler: scheduler,
        requestTimeout: const Duration(seconds: 30),
      );
      addTearDown(service.dispose);

      final input = StreamController<List<int>>();
      final streamFuture =
          service.linesWithForegroundTimeoutForTesting(input.stream).toList();
      await Future<void>.delayed(Duration.zero);

      expect(scheduler.lifecycleListenerCount, 1);
      // Simulate airplane-mode drop while backgrounded.
      input.addError(const SocketException('Network is unreachable'));
      await expectLater(streamFuture, throwsA(isA<SocketException>()));

      expect(scheduler.activeTimerCount, 0);
      expect(scheduler.lifecycleListenerCount, 0);
      await input.close();
    });

    test('default LlmService without injected scheduler auto-subscribes to LlmLifecycleBridge.instance',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final reqStarted = Completer<void>();
      final releaseResp = Completer<void>();
      server.listen((req) async {
        await req.drain<void>();
        if (!reqStarted.isCompleted) reqStarted.complete();
        await releaseResp.future;
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'choices': [
            {
              'message': {'content': 'resumed'},
              'finish_reason': 'stop',
            }
          ],
        }));
        await req.response.close();
      });

      // Push background state BEFORE creating default LlmService.
      LlmLifecycleBridge.instance
          .updateAppLifecycleState(AppLifecycleState.paused);

      final service = LlmService(
        LlmConfig.openai(
          apiKey: 'test',
          model: 'gpt-4o-mini',
          baseUrl: 'http://127.0.0.1:${server.port}',
        ),
        requestTimeout: const Duration(milliseconds: 60),
      );

      try {
        final respFuture =
            service.chat(system: '', messages: const [], tools: const []);
        await reqStarted.future.timeout(const Duration(seconds: 2));
        expect(LlmLifecycleBridge.instance.listenerCount, greaterThanOrEqualTo(1));

        // Sleep longer than 60ms requestTimeout while backgrounded.
        await Future<void>.delayed(const Duration(milliseconds: 140));
        LlmLifecycleBridge.instance
            .updateAppLifecycleState(AppLifecycleState.resumed);
        releaseResp.complete();

        final resp = await respFuture.timeout(const Duration(seconds: 2));
        expect(resp.content.single.text, 'resumed');
        expect(LlmLifecycleBridge.instance.listenerCount, 0);
      } finally {
        if (!releaseResp.isCompleted) releaseResp.complete();
        service.dispose();
        await server.close(force: true);
      }
    });
  });
}
