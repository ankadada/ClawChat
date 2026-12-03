import 'dart:convert';
import 'dart:io' show FileSystemException;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:uuid/uuid.dart';
import '../constants.dart';
import '../models/workspace_import_receipt.dart';
import 'attachment_budget.dart';
import 'bounded_file_reader.dart';
import 'floating_assist_service.dart';
import 'shared_content.dart';

typedef HostFileImportBroker = Future<Map<String, dynamic>> Function(
  String path,
  String destinationPath,
  String operationId,
  int maxBytes,
);

typedef RootfsBoundedReadBroker = Future<Uint8List?> Function(
  String path,
  String operationId,
  int maxBytes,
);

typedef WorkspaceImportLifecycleBroker = Future<bool> Function(
  WorkspaceImportReceipt receipt,
  bool discard,
);

typedef PendingWorkspaceImportLister = Future<List<WorkspaceImportReceipt>>
    Function();

typedef PickedContentUriStager = Future<String> Function(
  String contentUri,
  String displayName,
  int maxBytes,
);

typedef PickedContentCacheDisposer = Future<void> Function(String path);

typedef AccessibilityActionBroker = Future<Map<String, dynamic>> Function(
  String action,
  Map<String, dynamic> params,
);

class NativeBridge {
  static const _backgroundTaskOwnerKind = 'backgroundTask';
  static const _channel = MethodChannel(AppConstants.channelName);
  static const _agentCallbackChannel =
      MethodChannel('${AppConstants.channelName}/agent_callbacks');
  static const _shareCallbackChannel =
      MethodChannel('${AppConstants.channelName}/share_callbacks');
  static const _floatingCallbackChannel =
      MethodChannel('${AppConstants.channelName}/floating_callbacks');
  static void Function({String? sessionId})? _agentStopRequestedHandler;
  static Future<bool> Function({
    required String sessionId,
    required String approvalId,
    required bool approved,
  })? _toolApprovalDecisionHandler;
  static Future<bool> Function({
    required String taskId,
    required String sessionId,
    required String reasonCode,
  })? _backgroundTaskLeaseInterruptedHandler;
  static void Function(String sessionId)? _navigateToSessionHandler;
  static void Function()? _scheduledTasksDueHandler;
  static Future<void> Function(SharedContent content)? _shareIntentHandler;
  static Future<void> Function(FloatingAssistRequest request)?
      _floatingRequestHandler;
  static Future<void> Function(String requestId)? _floatingCancelHandler;
  static Future<void> Function(FloatingAssistHandoff handoff)?
      _floatingHandoffHandler;
  static VoidCallback? _floatingStoppedByUserHandler;
  static Future<void> Function(Map<String, dynamic> payload)?
      _floatingPendingPayloadHandler;
  static bool _agentCallbackInitialized = false;
  static bool _nativeCallbackInitialized = false;
  static bool _floatingCallbackInitialized = false;
  static Stream<List<int>> Function(String path)? _importReadStreamForTesting;
  static BoundedFileIdentityProbe? _importIdentityProbeForTesting;
  static HostFileImportBroker? _hostFileImportBrokerForTesting;
  static RootfsBoundedReadBroker? _rootfsBoundedReadBrokerForTesting;
  static WorkspaceImportLifecycleBroker?
      _workspaceImportLifecycleBrokerForTesting;
  static PendingWorkspaceImportLister? _pendingWorkspaceImportListerForTesting;
  static PickedContentUriStager? _pickedContentUriStagerForTesting;
  static PickedContentCacheDisposer? _pickedContentCacheDisposerForTesting;
  static AccessibilityActionBroker? _accessibilityActionBrokerForTesting;
  static final Set<String> _testWorkspaceImportOperations = {};

  static void setShareIntentHandler(
    Future<void> Function(SharedContent content)? handler,
  ) {
    _shareIntentHandler = handler;
    if (handler == null) return;
    _ensureNativeCallbackHandler();
    consumePendingShareIntent().then((content) {
      if (content != null && content.hasPayload) {
        _shareIntentHandler?.call(content);
      }
    }).catchError((_) => null);
  }

  static void _ensureNativeCallbackHandler() {
    if (_nativeCallbackInitialized) return;
    _nativeCallbackInitialized = true;
    _shareCallbackChannel.setMethodCallHandler((call) async {
      if (call.method == 'onShareIntent') {
        final args = call.arguments;
        final content = SharedContent.fromNative(args is Map ? args : null);
        if (!content.hasPayload) return false;
        final handler = _shareIntentHandler;
        if (handler == null) return false;
        await handler(content);
        return true;
      }
      return null;
    });
  }

  @visibleForTesting
  static void resetShareIntentHandlerForTesting() {
    _shareIntentHandler = null;
    if (_nativeCallbackInitialized) {
      _shareCallbackChannel.setMethodCallHandler(null);
      _nativeCallbackInitialized = false;
    }
  }

  static void setAgentStopRequestedHandler(
    void Function({String? sessionId})? handler,
  ) {
    _agentStopRequestedHandler = handler;
    _ensureAgentCallbackHandler();
  }

  static void setToolApprovalDecisionHandler(
    Future<bool> Function({
      required String sessionId,
      required String approvalId,
      required bool approved,
    })? handler,
  ) {
    _toolApprovalDecisionHandler = handler;
    _ensureAgentCallbackHandler();
  }

  static void setBackgroundTaskLeaseInterruptedHandler(
    Future<bool> Function({
      required String taskId,
      required String sessionId,
      required String reasonCode,
    })? handler,
  ) {
    _backgroundTaskLeaseInterruptedHandler = handler;
    _ensureAgentCallbackHandler();
  }

  static void setNavigateToSessionHandler(
    void Function(String sessionId)? handler,
  ) {
    _navigateToSessionHandler = handler;
    _ensureAgentCallbackHandler();
    if (handler != null) {
      consumePendingNavigateToSession().then((sessionId) {
        if (sessionId != null && sessionId.isNotEmpty) {
          _navigateToSessionHandler?.call(sessionId);
        }
      }).catchError((_) => null);
    }
  }

  static void setScheduledTasksDueHandler(void Function()? handler) {
    _scheduledTasksDueHandler = handler;
    _ensureAgentCallbackHandler();
    if (handler != null) {
      consumePendingDueScheduleTrigger().then((triggered) {
        if (triggered) {
          _scheduledTasksDueHandler?.call();
        }
      }).catchError((_) => null);
    }
  }

  static void _ensureAgentCallbackHandler() {
    if (_agentCallbackInitialized) return;
    _agentCallbackInitialized = true;
    _agentCallbackChannel.setMethodCallHandler((call) async {
      if (call.method == 'onAgentStopRequested') {
        final args = call.arguments;
        final sessionId = args is Map ? args['sessionId'] as String? : null;
        _agentStopRequestedHandler?.call(sessionId: sessionId);
      } else if (call.method == 'onToolApprovalDecision') {
        final args = call.arguments;
        if (args is! Map) return false;
        final sessionId = args['sessionId'] as String?;
        final approvalId = args['approvalId'] as String?;
        final approved = args['approved'] as bool?;
        final handler = _toolApprovalDecisionHandler;
        if (sessionId == null ||
            sessionId.isEmpty ||
            approvalId == null ||
            approvalId.isEmpty ||
            approved == null ||
            handler == null) {
          return false;
        }
        return handler(
          sessionId: sessionId,
          approvalId: approvalId,
          approved: approved,
        );
      } else if (call.method == 'onBackgroundTaskLeaseInterrupted') {
        final args = call.arguments;
        if (args is! Map) return false;
        final taskId = args['taskId'] as String?;
        final sessionId = args['sessionId'] as String?;
        final reasonCode = args['reasonCode'] as String?;
        final handler = _backgroundTaskLeaseInterruptedHandler;
        if (taskId == null ||
            taskId.isEmpty ||
            sessionId == null ||
            sessionId.isEmpty ||
            reasonCode == null ||
            reasonCode.isEmpty ||
            handler == null) {
          return false;
        }
        return handler(
          taskId: taskId,
          sessionId: sessionId,
          reasonCode: reasonCode,
        );
      } else if (call.method == 'navigateToSession') {
        final args = call.arguments;
        final sessionId = args is Map ? args['sessionId'] as String? : null;
        if (sessionId != null && sessionId.isNotEmpty) {
          _navigateToSessionHandler?.call(sessionId);
        }
      } else if (call.method == 'scheduledTasksDue') {
        _scheduledTasksDueHandler?.call();
      }
    });
  }

  static Future<String> getProotPath() async {
    return (await _channel.invokeMethod<String>('getProotPath'))!;
  }

  static Future<String> getArch() async {
    return (await _channel.invokeMethod<String>('getArch'))!;
  }

  static Future<String> getAbiDir() async {
    try {
      final abi = await _channel.invokeMethod<String>('getAbiDir');
      if (abi != null && abi.isNotEmpty) return abi;
    } catch (_) {}
    final arch = await getArch().catchError((_) => 'aarch64');
    return switch (arch) {
      'aarch64' => 'arm64-v8a',
      'arm' => 'armeabi-v7a',
      'x86_64' => 'x86_64',
      _ => 'arm64-v8a',
    };
  }

  static Future<String> getUpdateCacheDir() async {
    return (await _channel.invokeMethod<String>('getUpdateCacheDir'))!;
  }

  static Future<bool> canRequestPackageInstalls() async {
    try {
      return await _channel.invokeMethod<bool>('canRequestPackageInstalls') ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> openUnknownAppSourcesSettings() async {
    try {
      return await _channel
              .invokeMethod<bool>('openUnknownAppSourcesSettings') ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> handoffVerifiedApk({
    required String path,
    required int size,
    required String sha256,
  }) async {
    return await _channel.invokeMethod<bool>('handoffVerifiedApk', {
          'path': path,
          'size': size,
          'sha256': sha256,
        }) ??
        false;
  }

  static Future<String> getFilesDir() async {
    return (await _channel.invokeMethod<String>('getFilesDir'))!;
  }

  /// Copies an Android SAF content URI to an app-private bounded cache file.
  /// The URI itself and file bytes never cross the Dart/native bridge together.
  /// Platform error code for a picked document above the caller's limit.
  /// Mirrors `PickedContentLimits.ERROR_TOO_LARGE` on the Android side.
  static const String pickedContentTooLargeCode = 'PICKED_CONTENT_TOO_LARGE';

  static Future<String> stagePickedContentUri({
    required String contentUri,
    required String displayName,
    int maxBytes = AttachmentBudget.maxWorkspaceImportBytes,
  }) async {
    if (!contentUri.startsWith('content://') || contentUri.length > 4096) {
      throw const FormatException('Picked content URI is invalid.');
    }
    if (displayName.trim().isEmpty || displayName.length > 256) {
      throw const FormatException('Picked content name is invalid.');
    }
    if (maxBytes <= 0 || maxBytes > AttachmentBudget.maxWorkspaceImportBytes) {
      throw ArgumentError.value(maxBytes, 'maxBytes');
    }
    final stager = _pickedContentUriStagerForTesting;
    final String? path;
    try {
      path = stager != null
          ? await stager(contentUri, displayName, maxBytes)
          : await _channel.invokeMethod<String>('stagePickedContentUri', {
              'uri': contentUri,
              'displayName': displayName,
              'maxBytes': maxBytes,
            });
    } on PlatformException catch (error) {
      // A size rejection must stay a size rejection: the caller turns this
      // into a user-readable "too large (60.0MB, limit 50.0MB)" message.
      if (error.code == pickedContentTooLargeCode) {
        final details = error.details;
        final limit = details is Map && details['limitBytes'] is num
            ? (details['limitBytes'] as num).toInt()
            : maxBytes;
        final actual = details is Map && details['actualBytes'] is num
            ? (details['actualBytes'] as num).toInt()
            : null;
        throw AttachmentBudgetException(
          AttachmentBudget.workspaceImportTooLargeMessage(
            actualBytes: actual ?? maxBytes,
            limitBytes: limit,
          ),
          actualBytes: actual ?? maxBytes,
          limitBytes: limit,
        );
      }
      rethrow;
    }
    if (path == null ||
        path.isEmpty ||
        !path.startsWith('/') ||
        (stager == null && !path.contains('/clawchat_picked_content/'))) {
      throw const FileSystemException('Picked content staging failed.');
    }
    return path;
  }

  static Future<void> discardPickedContentCache(String path) async {
    if (!path.startsWith('/')) return;
    final disposer = _pickedContentCacheDisposerForTesting;
    if (disposer != null) {
      await disposer(path);
      return;
    }
    await _channel.invokeMethod<bool>('discardPickedContentCache', {
      'path': path,
    });
  }

  static Future<String> getNativeLibDir() async {
    return (await _channel.invokeMethod<String>('getNativeLibDir'))!;
  }

  // ── Android Accessibility Service UI Automation ─────────────────

  static Future<bool> isAccessibilityServiceEnabled() async {
    try {
      return await _channel.invokeMethod<bool>(
            'isAccessibilityServiceEnabled',
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> openAccessibilitySettings() async {
    try {
      return await _channel.invokeMethod<bool>('openAccessibilitySettings') ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<Map<String, dynamic>> accessibilityAction(
    String action,
    Map<String, dynamic> params,
  ) async {
    final broker = _accessibilityActionBrokerForTesting;
    if (broker != null) return broker(action, params);
    final result = await _channel.invokeMethod<Map>('accessibilityAction', {
      'action': action,
      'params': params,
    });
    return result == null ? const {} : Map<String, dynamic>.from(result);
  }

  @visibleForTesting
  static void setAccessibilityActionBrokerForTesting(
    AccessibilityActionBroker? broker,
  ) {
    _accessibilityActionBrokerForTesting = broker;
  }

  static Future<bool> isBootstrapComplete() async {
    return (await _channel.invokeMethod<bool>('isBootstrapComplete'))!;
  }

  static Future<String?> consumePendingNavigateToSession() async {
    return _channel.invokeMethod<String>('consumePendingNavigateToSession');
  }

  static Future<SharedContent?> consumePendingShareIntent() async {
    final result = await _channel.invokeMethod<dynamic>(
      'consumePendingShareIntent',
    );
    if (result is! Map) return null;
    final content = SharedContent.fromNative(result);
    return content.hasPayload ? content : null;
  }

  static Future<Map<String, dynamic>> getBootstrapStatus() async {
    final result = await _channel.invokeMethod<Map>('getBootstrapStatus');
    return Map<String, dynamic>.from(result!);
  }

  static Future<bool> extractRootfs(String tarPath) async {
    return (await _channel
        .invokeMethod<bool>('extractRootfs', {'tarPath': tarPath}))!;
  }

  static Future<String> runInProot(
    String command, {
    int timeout = 900,
    bool mountStorage = false,
    String? operationId,
    String? continuationSessionId,
    bool requireBackgroundContinuation = false,
    bool larkCliCredentialScope = false,
    Map<String, String>? scopedEnvironment,
    Map<String, String>? skillEnvironment,
  }) async {
    return (await _channel.invokeMethod<String>('runInProot', {
      'command': command,
      'timeout': timeout,
      'mountStorage': mountStorage,
      if (operationId != null) 'operationId': operationId,
      if (continuationSessionId != null)
        'continuationSessionId': continuationSessionId,
      'requireBackgroundContinuation': requireBackgroundContinuation,
      'larkCliCredentialScope': larkCliCredentialScope,
      if (scopedEnvironment != null && scopedEnvironment.isNotEmpty)
        'scopedEnvironment': Map<String, String>.from(scopedEnvironment),
      if (skillEnvironment != null && skillEnvironment.isNotEmpty)
        'skillEnvironment': Map<String, String>.from(skillEnvironment),
    }))!;
  }

  static Future<void> cancelProotOperation({
    required String operationId,
    required String sessionId,
    bool requireBackgroundContinuation = false,
  }) async {
    await _channel.invokeMethod<bool>('cancelProotOperation', {
      'operationId': operationId,
      'sessionId': sessionId,
      'requireBackgroundContinuation': requireBackgroundContinuation,
    });
  }

  static Future<void> cancelImportOperation(String operationId) async {
    try {
      await _channel.invokeMethod<bool>('cancelImportOperation', {
        'operationId': operationId,
      });
    } on MissingPluginException {
      // Test and non-Android runtimes have no cancellable native operation.
    }
  }

  static Future<void> finishImportOperation(String operationId) async {
    try {
      await _channel.invokeMethod<bool>('finishImportOperation', {
        'operationId': operationId,
      });
    } on MissingPluginException {
      // Test and non-Android runtimes have no native operation registry.
    }
  }

  static Future<bool> setupDirs() async {
    return (await _channel.invokeMethod<bool>('setupDirs'))!;
  }

  static Future<bool> writeResolv() async {
    return (await _channel.invokeMethod<bool>('writeResolv'))!;
  }

  static Future<Map<String, Object?>> replaceTerminalSession({
    required String operationId,
    required String sessionId,
    required String candidateId,
    required Duration timeout,
  }) async {
    final value =
        await _channel.invokeMethod<Object?>('replaceTerminalSession', {
      'operationId': operationId,
      'sessionId': sessionId,
      'candidateId': candidateId,
      'timeoutSeconds': timeout.inSeconds,
    });
    if (value is String) {
      return <String, Object?>{'outcome': value, 'reason': null};
    }
    if (value is Map) {
      return <String, Object?>{
        'outcome': value['outcome'] as String? ?? 'CONFLICT',
        'reason': value['reason'] as String?,
      };
    }
    return <String, Object?>{'outcome': 'CONFLICT', 'reason': null};
  }

  static Future<String> attachTerminalProcess({
    required String operationId,
    required String sessionId,
    required String candidateId,
    required String attemptId,
    required String launchToken,
    required int processId,
  }) async {
    return await _channel.invokeMethod<String>('attachTerminalProcess', {
          'operationId': operationId,
          'sessionId': sessionId,
          'candidateId': candidateId,
          'attemptId': attemptId,
          'launchToken': launchToken,
          'processId': processId,
        }) ??
        'UNKNOWN';
  }

  static Future<Map<String, Object?>> prepareTerminalLaunch({
    required String operationId,
    required String sessionId,
    required String candidateId,
  }) async {
    final value = await _channel.invokeMapMethod<String, dynamic>(
      'prepareTerminalLaunch',
      {
        'operationId': operationId,
        'sessionId': sessionId,
        'candidateId': candidateId,
      },
    );
    return <String, Object?>{
      'outcome': value?['outcome'] as String?,
      'failureReason': value?['failureReason'] as String?,
      'wrapperPath': value?['wrapperPath'] as String?,
      'attemptDirectoryPath': value?['attemptDirectoryPath'] as String?,
      'stagingPath': value?['stagingPath'] as String?,
      'goPath': value?['goPath'] as String?,
      'parentProcessId': value?['parentProcessId'] as int?,
      'appUid': value?['appUid'] as int?,
      'attemptId': value?['attemptId'] as String?,
      'launchToken': value?['launchToken'] as String?,
    };
  }

  static Future<bool> validateTerminalLaunchCapability({
    required String operationId,
    required String sessionId,
    required String candidateId,
    required String attemptId,
    required String launchToken,
  }) async {
    return await _channel.invokeMethod<bool>(
          'validateTerminalLaunchCapability',
          {
            'operationId': operationId,
            'sessionId': sessionId,
            'candidateId': candidateId,
            'attemptId': attemptId,
            'launchToken': launchToken,
          },
        ) ??
        false;
  }

  static Future<bool> acknowledgeTerminalLaunchAbandoned({
    required String operationId,
    required String sessionId,
    required String candidateId,
    required String attemptId,
    required String launchToken,
  }) async {
    return await _channel.invokeMethod<bool>(
          'acknowledgeTerminalLaunchAbandoned',
          {
            'operationId': operationId,
            'sessionId': sessionId,
            'candidateId': candidateId,
            'attemptId': attemptId,
            'launchToken': launchToken,
          },
        ) ??
        false;
  }

  static Future<bool> isTerminalOperationCurrent({
    required String operationId,
    required String sessionId,
    required String candidateId,
  }) async {
    return await _channel.invokeMethod<bool>('isTerminalOperationCurrent', {
          'operationId': operationId,
          'sessionId': sessionId,
          'candidateId': candidateId,
        }) ??
        false;
  }

  static Future<String> terminalCandidateReceipt({
    required String operationId,
    required String sessionId,
    required String candidateId,
    required int processId,
  }) async {
    return await _channel.invokeMethod<String>('terminalCandidateReceipt', {
          'operationId': operationId,
          'sessionId': sessionId,
          'candidateId': candidateId,
          'processId': processId,
        }) ??
        'UNKNOWN';
  }

  static Future<String> disposeTerminalProcessCandidate({
    required String operationId,
    required String sessionId,
    required String candidateId,
    required int processId,
  }) async {
    return await _channel.invokeMethod<String>(
          'disposeTerminalProcessCandidate',
          {
            'operationId': operationId,
            'sessionId': sessionId,
            'candidateId': candidateId,
            'processId': processId,
          },
        ) ??
        'UNKNOWN';
  }

  static Future<String> finishTerminalService({
    required String operationId,
    required String sessionId,
    required String candidateId,
  }) async {
    return await _channel.invokeMethod<String>('finishTerminalService', {
          'operationId': operationId,
          'sessionId': sessionId,
          'candidateId': candidateId,
        }) ??
        'UNKNOWN';
  }

  static Future<String> cancelTerminalService({
    required String operationId,
    required String sessionId,
    required String candidateId,
  }) async {
    return await _channel.invokeMethod<String>('cancelTerminalService', {
          'operationId': operationId,
          'sessionId': sessionId,
          'candidateId': candidateId,
        }) ??
        'UNKNOWN';
  }

  static Future<String> acknowledgeTerminalFinalReceipt({
    required String operationId,
    required String sessionId,
    required String candidateId,
    required String expectedReceipt,
  }) async {
    return await _channel.invokeMethod<String>(
          'acknowledgeTerminalFinalReceipt',
          {
            'operationId': operationId,
            'sessionId': sessionId,
            'candidateId': candidateId,
            'expectedReceipt': expectedReceipt,
          },
        ) ??
        'UNKNOWN';
  }

  static Future<bool> startTerminalService() async {
    return (await _channel.invokeMethod<bool>('startTerminalService'))!;
  }

  static Future<bool> stopTerminalService({String? sessionId}) async {
    return (await _channel.invokeMethod<bool>('stopTerminalService', {
      if (sessionId != null) 'sessionId': sessionId,
    }))!;
  }

  static Future<bool> isTerminalServiceRunning() async {
    return (await _channel.invokeMethod<bool>('isTerminalServiceRunning'))!;
  }

  static Future<bool> startAgentService({
    required String sessionId,
    required String sessionTitle,
    String text = 'AI 正在执行任务...',
  }) async {
    return (await _channel.invokeMethod<bool>(
      'startAgentService',
      {
        'text': text,
        'sessionId': sessionId,
        'sessionTitle': sessionTitle,
      },
    ))!;
  }

  static Future<bool> stopAgentService() async {
    return (await _channel.invokeMethod<bool>('stopAgentService'))!;
  }

  static Future<bool> stopAgentServiceForSession(String sessionId) async {
    return (await _channel.invokeMethod<bool>(
      'stopAgentServiceForSession',
      {'sessionId': sessionId},
    ))!;
  }

  static Future<bool> updateAgentNotification({
    required String sessionId,
    required String sessionTitle,
    required String status,
    String previewText = '',
    String? toolName,
    bool overlayVisible = false,
  }) async {
    return await _channel.invokeMethod<bool>('updateAgentNotification', {
          'sessionId': sessionId,
          'sessionTitle': sessionTitle,
          'status': status,
          'previewText': previewText,
          if (toolName != null) 'toolName': toolName,
          'overlayVisible': overlayVisible,
        }) ??
        false;
  }

  /// Starts a native foreground-service lease for an already-authorized Dart
  /// task. The bridge intentionally carries no preview, payload, target,
  /// receipt, or execution command.
  static Future<bool> startBackgroundTaskLease({
    required String taskId,
    required String sessionId,
  }) async {
    return await _channel.invokeMethod<bool>('startBackgroundTaskLease', {
          'taskId': taskId,
          'executionOwnerId': taskId,
          'sessionId': sessionId,
          'ownerKind': _backgroundTaskOwnerKind,
        }) ??
        false;
  }

  static Future<bool> updateBackgroundTaskLease({
    required String taskId,
    required String sessionId,
    required String status,
  }) async {
    return await _channel.invokeMethod<bool>('updateBackgroundTaskLease', {
          'taskId': taskId,
          'executionOwnerId': taskId,
          'sessionId': sessionId,
          'status': status,
          'ownerKind': _backgroundTaskOwnerKind,
        }) ??
        false;
  }

  static Future<bool> stopBackgroundTaskLease({
    required String taskId,
    required String sessionId,
  }) async {
    return await _channel.invokeMethod<bool>('stopBackgroundTaskLease', {
          'taskId': taskId,
          'executionOwnerId': taskId,
          'sessionId': sessionId,
          'ownerKind': _backgroundTaskOwnerKind,
        }) ??
        false;
  }

  static Future<bool> showToolApprovalNotification({
    required String sessionId,
    required String sessionTitle,
    required String approvalId,
    required String toolName,
    required String risk,
    String? detail,
  }) async {
    return await _channel.invokeMethod<bool>('showToolApprovalNotification', {
          'sessionId': sessionId,
          'sessionTitle': sessionTitle,
          'approvalId': approvalId,
          'toolName': toolName,
          'risk': risk,
          if (detail != null && detail.isNotEmpty) 'detail': detail,
        }) ??
        false;
  }

  static Future<bool> clearToolApprovalNotification({
    required String sessionId,
    required String approvalId,
  }) async {
    return await _channel.invokeMethod<bool>('clearToolApprovalNotification', {
          'sessionId': sessionId,
          'approvalId': approvalId,
        }) ??
        false;
  }

  static Future<bool> hasAgentOverlayPermission() async {
    return await _channel.invokeMethod<bool>('hasAgentOverlayPermission') ??
        false;
  }

  /// Opens the OS App details screen for this package so the user can grant a
  /// denied runtime permission. Returns false (never throws) when no handler
  /// exists, so the call site can fall back to the text path.
  static Future<bool> openAppDetailsSettings() async {
    try {
      return await _channel.invokeMethod<bool>('openAppDetailsSettings') ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> requestAgentOverlayPermissionIfNeeded() async {
    return await _channel
            .invokeMethod<bool>('requestAgentOverlayPermissionIfNeeded') ??
        false;
  }

  static Future<bool> setAgentOverlayVisible(bool visible) async {
    return await _channel.invokeMethod<bool>(
          'setAgentOverlayVisible',
          {'visible': visible},
        ) ??
        false;
  }

  static Future<Map<String, dynamic>> getBatteryStatus() async {
    final result = await _channel.invokeMethod<Map>('getBatteryStatus');
    return Map<String, dynamic>.from(result!);
  }

  static Future<bool> requestBatteryOptimization() async {
    return (await _channel.invokeMethod<bool>('requestBatteryOptimization'))!;
  }

  static Future<bool> isBatteryOptimized() async {
    return (await _channel.invokeMethod<bool>('isBatteryOptimized'))!;
  }

  static Future<bool> startSetupService() async {
    return (await _channel.invokeMethod<bool>('startSetupService'))!;
  }

  static Future<bool> updateSetupNotification(String text,
      {int progress = -1}) async {
    return (await _channel.invokeMethod<bool>(
        'updateSetupNotification', {'text': text, 'progress': progress}))!;
  }

  static Future<bool> showToolAutoApprovedNotification(String toolName) async {
    return await _channel.invokeMethod<bool>(
          'showToolAutoApprovedNotification',
          {'toolName': toolName},
        ) ??
        false;
  }

  @visibleForTesting
  static Future<void> Function({
    required String sessionId,
    required String sessionTitle,
    required String preview,
  })? showAgentCompleteNotificationForTesting;

  @visibleForTesting
  static Future<bool> Function({
    int? nextRunAtMs,
    String? taskTitle,
    String? taskId,
  })? syncScheduledTaskWakeupForTesting;

  static Future<void> showAgentCompleteNotification({
    required String sessionId,
    required String sessionTitle,
    required String preview,
  }) async {
    final override = showAgentCompleteNotificationForTesting;
    if (override != null) {
      await override(
        sessionId: sessionId,
        sessionTitle: sessionTitle,
        preview: preview,
      );
      return;
    }
    await _channel.invokeMethod<void>(
      'showAgentCompleteNotification',
      {
        'sessionId': sessionId,
        'sessionTitle': sessionTitle,
        'preview': preview,
        'summary': preview,
      },
    );
  }

  static Future<bool> syncScheduledTaskWakeup({
    int? nextRunAtMs,
    String? taskTitle,
    String? taskId,
  }) async {
    final override = syncScheduledTaskWakeupForTesting;
    if (override != null) {
      return override(
        nextRunAtMs: nextRunAtMs,
        taskTitle: taskTitle,
        taskId: taskId,
      );
    }
    return await _channel.invokeMethod<bool>(
          'syncScheduledTaskWakeup',
          {
            'nextRunAtMs': nextRunAtMs,
            'taskTitle': taskTitle,
            'taskId': taskId,
          },
        ) ??
        false;
  }

  static Future<bool> consumePendingDueScheduleTrigger() async {
    return await _channel.invokeMethod<bool>(
          'consumePendingDueScheduleTrigger',
        ) ??
        false;
  }

  static Future<NotificationReadinessStatus?> getNotificationStatus() async {
    final raw = await _channel
        .invokeMethod<Map<Object?, Object?>>('getNotificationStatus');
    if (raw == null) return null;
    return NotificationReadinessStatus(
      granted: raw['granted'] as bool? ?? true,
      notificationsEnabled: raw['notificationsEnabled'] as bool? ?? true,
      completionChannelEnabled:
          raw['completionChannelEnabled'] as bool? ?? true,
      completionChannelHigh: raw['completionChannelHigh'] as bool? ?? true,
      canScheduleExactAlarms: raw['canScheduleExactAlarms'] as bool? ?? true,
    );
  }

  static Future<bool> openNotificationSettings({
    bool openCompletionChannel = false,
  }) async {
    return await _channel.invokeMethod<bool>(
          'openNotificationSettings',
          {'openCompletionChannel': openCompletionChannel},
        ) ??
        false;
  }

  static Future<bool> openExactAlarmSettings() async {
    return await _channel.invokeMethod<bool>('openExactAlarmSettings') ?? false;
  }

  static Future<bool> stopSetupService() async {
    return (await _channel.invokeMethod<bool>('stopSetupService'))!;
  }

  static Future<bool> requestStoragePermission() async {
    return (await _channel.invokeMethod<bool>('requestStoragePermission'))!;
  }

  static Future<bool> hasStoragePermission() async {
    return (await _channel.invokeMethod<bool>('hasStoragePermission'))!;
  }

  static Future<String> getExternalStoragePath() async {
    return (await _channel.invokeMethod<String>('getExternalStoragePath'))!;
  }

  /// Writes a redacted diagnostic line to Android `Log.w("ClawChatDiag", ...)`
  /// and app-private external diagnostic log. Silently no-ops in unit tests.
  static void logDiagnostic(String message, {bool reset = false}) {
    final trimmed = message.trim();
    if (trimmed.isEmpty) return;
    try {
      _channel
          .invokeMethod<bool>('logDiag', {
            'message': trimmed,
            if (reset) 'reset': true,
          })
          .catchError((_) => false);
    } catch (_) {}
  }

  /// Reads the redacted diagnostic log written by [logDiagnostic].
  static Future<String> readDiagnosticLog() async {
    try {
      return await _channel.invokeMethod<String>('readDiagLog') ?? '';
    } catch (_) {
      return '';
    }
  }

  /// Saves image bytes into Android system gallery (`Pictures/ClawChat/`).
  /// Returns the saved display path on success, or throws on failure.
  static Future<String> saveImageToGallery({
    required Uint8List bytes,
    required String fileName,
    String mimeType = 'image/png',
  }) async {
    final res = await _channel.invokeMethod<Map>('saveImageToGallery', {
      'bytes': bytes,
      'fileName': fileName,
      'mimeType': mimeType,
    });
    if (res == null || res['saved'] != true) {
      throw StateError('无法保存图片到系统相册');
    }
    return res['path']?.toString() ?? 'Pictures/ClawChat/$fileName';
  }

  static Future<String?> startRecording(String operationId) async {
    final res = await _channel.invokeMethod<Map>('startRecording', {
      'operationId': operationId,
    });
    return res?['path']?.toString();
  }

  static Future<String?> stopRecording(String operationId) async {
    final res = await _channel.invokeMethod<Map>('stopRecording', {
      'operationId': operationId,
    });
    if (res?['stopped'] != true) return null;
    return res?['path']?.toString();
  }

  static Future<String?> readRootfsFile(
    String path, {
    Iterable<String>? allowedRoots,
  }) async {
    return await _channel.invokeMethod<String?>('readRootfsFile', {
      'path': path,
      if (allowedRoots != null) 'allowedRoots': allowedRoots.toList(),
    });
  }

  /// Read a file inside the rootfs as raw bytes, bounded by [maxBytes].
  ///
  /// Used for tool-result images. A missing, symlinked, non-regular, or
  /// oversized file returns null so the caller keeps the text form.
  static Future<Uint8List?> readRootfsFileBytes(
    String path, {
    Iterable<String>? allowedRoots,
    int maxBytes = 2 * 1024 * 1024,
  }) async {
    return await _channel.invokeMethod<Uint8List>('readRootfsFileBytes', {
      'path': path,
      if (allowedRoots != null) 'allowedRoots': allowedRoots.toList(),
      'maxBytes': maxBytes,
    });
  }

  /// Lists one directory inside the granted scope. Throws when the native side
  /// rejects the path (outside the scope, symlinked component, not a directory).
  static Future<Map<String, dynamic>> listRootfsDirectory({
    required String path,
    Iterable<String>? allowedRoots,
    int maxEntries = 200,
  }) async {
    final listing = await _channel.invokeMethod<Map>('listRootfsDirectory', {
      'path': path,
      if (allowedRoots != null) 'allowedRoots': allowedRoots.toList(),
      'maxEntries': maxEntries,
    });
    return listing == null ? const {} : Map<String, dynamic>.from(listing);
  }

  static Future<bool> writeRootfsFile(
    String path,
    String content, {
    Iterable<String>? allowedRoots,
    bool createNew = false,
  }) async {
    return (await _channel.invokeMethod<bool>('writeRootfsFile', {
      'path': path,
      'content': content,
      if (allowedRoots != null) 'allowedRoots': allowedRoots.toList(),
      'createNew': createNew,
    }))!;
  }

  /// Creates a directory (every missing level) inside the granted scope.
  ///
  /// The native broker resolves the same scoped root as the other rootfs
  /// operations and creates each level descriptor-relative with mkdirat +
  /// O_NOFOLLOW and a directory-identity check, so a linked or swapped
  /// component fails closed. An existing directory counts as success; false
  /// means the path is unsafe or a component is not a real directory.
  static Future<bool> createRootfsDirectory(
    String path, {
    Iterable<String>? allowedRoots,
  }) async {
    return (await _channel.invokeMethod<bool>('createRootfsDirectory', {
      'path': path,
      if (allowedRoots != null) 'allowedRoots': allowedRoots.toList(),
    }))!;
  }

  /// Delete one file inside the granted scope. The parent is walked with
  /// memory trust-flag file after migrating it to app-private storage.
  static Future<bool> deleteRootfsFile(
    String path, {
    Iterable<String>? allowedRoots,
  }) async {
    return (await _channel.invokeMethod<bool>('deleteRootfsFile', {
      'path': path,
      if (allowedRoots != null) 'allowedRoots': allowedRoots.toList(),
    }))!;
  }

  static Future<bool> writeRootfsBytes(
    String path,
    Uint8List bytes, {
    Iterable<String>? allowedRoots,
    bool createNew = false,
  }) async {
    return (await _channel.invokeMethod<bool>('writeRootfsBytes', {
      'path': path,
      'bytes': bytes,
      if (allowedRoots != null) 'allowedRoots': allowedRoots.toList(),
      'createNew': createNew,
    }))!;
  }

  static Future<Map<String, dynamic>> phoneIntent(
      String action, Map<String, dynamic> params,
      {bool allowed = false}) async {
    final result = await _channel.invokeMethod<Map>('phoneIntent', {
      'action': action,
      'params': params,
      'allowed': allowed,
    });
    return Map<String, dynamic>.from(result ?? {});
  }

  static Future<bool> hasAudioPermission() async {
    return await _channel.invokeMethod<bool>('hasAudioPermission') ?? false;
  }

  static Future<bool> requestAudioPermission() async {
    return await _channel.invokeMethod<bool>('requestAudioPermission') ?? false;
  }

  static Future<String?> startSpeechRecognition({
    String language = 'zh-CN',
  }) async {
    return await _channel.invokeMethod<String>('startSpeechRecognition', {
      'language': language,
    });
  }

  static Future<bool> stopSpeechRecognition() async {
    try {
      return await _channel.invokeMethod<bool>('stopSpeechRecognition') ??
          false;
    } on PlatformException {
      return false;
    }
  }

  static Future<bool> cancelSpeechRecognition() async {
    try {
      return await _channel.invokeMethod<bool>('cancelSpeechRecognition') ??
          false;
    } on PlatformException {
      // A destroyed activity/engine already cancelled the native capture; a
      // best-effort cancel must not surface as an unhandled async error.
      return false;
    }
  }

  /// Speaks [text] aloud via Android's built-in offline TextToSpeech engine.
  static Future<bool> speakText(
    String text, {
    String language = 'zh-CN',
  }) async {
    try {
      return await _channel.invokeMethod<bool>('speakText', {
            'text': text,
            'language': language,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Stops any active Android TextToSpeech utterance.
  static Future<bool> stopSpeaking() async {
    try {
      return await _channel.invokeMethod<bool>('stopSpeaking') ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> shareText({
    required String text,
    String? subject,
  }) async {
    return await _channel.invokeMethod<bool>('shareText', {
          'text': text,
          if (subject != null) 'subject': subject,
        }) ??
        false;
  }

  static Future<bool> openHtmlFile(String path) async {
    return await _channel.invokeMethod<bool>('openHtmlFile', {'path': path}) ??
        false;
  }

  static Future<bool> bringToForeground() async {
    return (await _channel.invokeMethod<bool>('bringToForeground'))!;
  }

  /// Copy a host file into the proot workspace.
  ///
  /// Production copies are performed entirely by the Android descriptor
  /// broker. Raw bytes never cross the MethodChannel or return to Dart.
  ///
  /// [sourcePath] is the absolute path on the host filesystem (e.g. from file_picker cache).
  /// [destFilename] is the desired filename inside /root/workspace/uploads/.
  /// Returns an unacknowledged receipt. The caller must acknowledge only after
  /// a durable reference exists, or discard when the draft/import is abandoned.
  static Future<WorkspaceImportReceipt> importFileToWorkspace(
    String sourcePath,
    String destFilename, {
    String? operationId,
  }) async {
    final normalizedName =
        destFilename.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
    final safeName = normalizedName.isEmpty ? 'attachment' : normalizedName;
    const destDir = 'root/workspace/uploads';
    final effectiveOperationId = operationId ?? _newOperationId();
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(effectiveOperationId)) {
      throw ArgumentError.value(operationId, 'operationId');
    }
    final storedName = _operationScopedFileName(safeName, effectiveOperationId);
    final destPath = '$destDir/$storedName';
    final testRead = _importReadStreamForTesting != null ||
        _importIdentityProbeForTesting != null;
    if (testRead) {
      final bytes = await _importFileToWorkspaceForTesting(
        sourcePath,
        safeName,
        destPath,
      );
      final receipt = WorkspaceImportReceipt(
        operationId: effectiveOperationId,
        storedPath: '/root/workspace/uploads/$storedName',
        size: bytes.length,
        sha256: crypto.sha256.convert(bytes).toString(),
        displayName: safeName.substring(
          0,
          safeName.length.clamp(0, 180).toInt(),
        ),
      );
      _testWorkspaceImportOperations.add(receipt.operationId);
      return receipt;
    }

    final broker = _hostFileImportBrokerForTesting;
    final response = broker == null
        ? await _channel.invokeMethod<Map<Object?, Object?>>(
            'importHostFileToWorkspace',
            {
              'path': sourcePath,
              'destinationPath': destPath,
              'allowedRoot': '/root/workspace/uploads',
              'operationId': effectiveOperationId,
              'maxBytes': AttachmentBudget.maxWorkspaceImportBytes,
            },
          )
        : await broker(
            sourcePath,
            destPath,
            effectiveOperationId,
            AttachmentBudget.maxWorkspaceImportBytes,
          );
    if (response == null) {
      throw FileSystemException(
        'Descriptor-bound workspace import is unavailable',
        sourcePath,
      );
    }
    final metadata = Map<String, dynamic>.from(response);
    final storedPath = metadata['storedPath'] as String?;
    final size = metadata['size'] as int?;
    final sha256 = metadata['sha256'] as String?;
    final sourceIdentity = metadata['sourceIdentity'] as String?;
    if (storedPath != '/$destPath' ||
        size == null ||
        size < 0 ||
        size > AttachmentBudget.maxWorkspaceImportBytes ||
        sha256 == null ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(sha256) ||
        sourceIdentity == null ||
        sourceIdentity.isEmpty) {
      throw FileSystemException(
        'Descriptor-bound workspace import metadata is invalid',
        sourcePath,
      );
    }
    return WorkspaceImportReceipt(
      operationId: effectiveOperationId,
      storedPath: storedPath!,
      size: size,
      sha256: sha256,
      displayName: safeName.substring(
        0,
        safeName.length.clamp(0, 180).toInt(),
      ),
    );
  }

  static Future<void> acknowledgeWorkspaceImport(
    WorkspaceImportReceipt receipt,
  ) async {
    if (_testWorkspaceImportOperations.remove(receipt.operationId)) return;
    final broker = _workspaceImportLifecycleBrokerForTesting;
    final acknowledged = broker == null
        ? await _channel.invokeMethod<bool>('acknowledgeHostFileImport', {
            'operationId': receipt.operationId,
            'storedPath': receipt.storedPath,
            'size': receipt.size,
            'sha256': receipt.sha256,
          })
        : await broker(receipt, false);
    if (acknowledged != true) {
      throw FileSystemException(
        'Workspace import acknowledgement failed',
        receipt.storedPath,
      );
    }
  }

  static Future<void> discardWorkspaceImport(
    WorkspaceImportReceipt receipt,
  ) async {
    if (_testWorkspaceImportOperations.remove(receipt.operationId)) return;
    final broker = _workspaceImportLifecycleBrokerForTesting;
    final discarded = broker == null
        ? await _channel.invokeMethod<bool>('discardHostFileImport', {
            'operationId': receipt.operationId,
            'storedPath': receipt.storedPath,
            'size': receipt.size,
            'sha256': receipt.sha256,
          })
        : await broker(receipt, true);
    if (discarded != true) {
      throw FileSystemException(
        'Workspace import discard failed',
        receipt.storedPath,
      );
    }
  }

  static Future<List<WorkspaceImportReceipt>>
      listPendingWorkspaceImports() async {
    final testLister = _pendingWorkspaceImportListerForTesting;
    if (testLister != null) return testLister();
    const limit = 64;
    final receipts = <String, WorkspaceImportReceipt>{};
    try {
      for (var batchIndex = 0; batchIndex < 4; batchIndex++) {
        final raw = await _channel.invokeMethod<List<Object?>>(
              'listPendingWorkspaceImports',
              {'limit': limit},
            ) ??
            const [];
        var added = 0;
        for (final item in raw) {
          if (item is! Map) continue;
          final map = Map<String, dynamic>.from(item);
          final operationId = map['operationId'] as String? ?? '';
          final storedPath = map['storedPath'] as String? ?? '';
          final component = storedPath.split('/').last;
          final marker = '_$operationId';
          final markerIndex = component.lastIndexOf(marker);
          if (markerIndex <= 0) continue;
          final displayName =
              '${component.substring(0, markerIndex)}${component.substring(markerIndex + marker.length)}';
          final receipt = WorkspaceImportReceipt(
            operationId: operationId,
            storedPath: storedPath,
            size: map['size'] as int? ?? -1,
            sha256: map['sha256'] as String? ?? '',
            displayName: displayName.substring(
              0,
              displayName.length.clamp(0, 180).toInt(),
            ),
          );
          if (!receipts.containsKey(operationId)) added++;
          receipts[operationId] = receipt;
        }
        if (raw.length < limit || added == 0) break;
      }
    } on MissingPluginException {
      return const [];
    } on PlatformException {
      return const [];
    } catch (_) {
      return const [];
    }
    return List.unmodifiable(receipts.values);
  }

  static Future<Uint8List?> readRootfsFileBounded(
    String path, {
    required String operationId,
    required int maxBytes,
  }) async {
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(operationId) ||
        maxBytes < 0 ||
        maxBytes > 1024 * 1024) {
      throw ArgumentError('Invalid bounded rootfs read arguments');
    }
    final broker = _rootfsBoundedReadBrokerForTesting;
    final bytes = broker == null
        ? await _channel.invokeMethod<Uint8List>('readRootfsFileBounded', {
            'path': path,
            'allowedRoot': '/root/workspace/.skill-import-staging',
            'operationId': operationId,
            'maxBytes': maxBytes,
          })
        : await broker(path, operationId, maxBytes);
    if (bytes != null && bytes.length > maxBytes) {
      throw FileSystemException('Bounded rootfs read exceeded its limit', path);
    }
    return bytes;
  }

  static String _newOperationId() => const Uuid().v4().replaceAll('-', '');

  static String _operationScopedFileName(
    String safeName,
    String operationId,
  ) {
    final dot = safeName.lastIndexOf('.');
    final hasExtension = dot > 0 && dot < safeName.length - 1;
    final rawStem = hasExtension ? safeName.substring(0, dot) : safeName;
    final rawExtension = hasExtension ? safeName.substring(dot) : '';
    final stem = rawStem.substring(0, rawStem.length.clamp(0, 159).toInt());
    final extension =
        rawExtension.substring(0, rawExtension.length.clamp(0, 20).toInt());
    return '${stem}_$operationId$extension';
  }

  static Future<Uint8List> _importFileToWorkspaceForTesting(
    String sourcePath,
    String safeName,
    String destPath,
  ) async {
    final bytes = await BoundedFileReader.readBytes(
      sourcePath,
      validateBytes: (byteLength) {
        const AttachmentBudget().checkWorkspaceImportBytes(
          byteLength,
          fileName: safeName,
        );
      },
      streamFactory: _importReadStreamForTesting,
      identityProbe: _importIdentityProbeForTesting,
    );
    const AttachmentBudget().checkWorkspaceImportBytes(
      bytes.length,
      fileName: safeName,
    );
    final extension = safeName.split('.').last.toLowerCase();
    const textExtensions = {
      'txt',
      'md',
      'json',
      'yaml',
      'yml',
      'xml',
      'csv',
      'py',
      'js',
      'ts',
      'dart',
      'sh',
      'html',
      'css',
      'toml',
      'cfg',
      'ini',
      'log',
      'sql',
    };
    String? decodedUtf8;
    if (textExtensions.contains(extension)) {
      try {
        decodedUtf8 = utf8.decode(bytes);
      } on FormatException {
        decodedUtf8 = null;
      }
    }
    if (decodedUtf8 != null) {
      await writeRootfsFile(
        destPath,
        decodedUtf8,
        allowedRoots: const ['/root/workspace/uploads'],
        createNew: true,
      );
    } else {
      await writeRootfsBytes(
        destPath,
        bytes,
        allowedRoots: const ['/root/workspace/uploads'],
        createNew: true,
      );
    }
    return bytes;
  }

  @visibleForTesting
  static void resetImportReadStreamForTesting() {
    _importReadStreamForTesting = null;
    _importIdentityProbeForTesting = null;
    _hostFileImportBrokerForTesting = null;
    _rootfsBoundedReadBrokerForTesting = null;
    _workspaceImportLifecycleBrokerForTesting = null;
    _pendingWorkspaceImportListerForTesting = null;
    _pickedContentUriStagerForTesting = null;
    _pickedContentCacheDisposerForTesting = null;
    _testWorkspaceImportOperations.clear();
  }

  @visibleForTesting
  static void setImportReadStreamForTesting(
    Stream<List<int>> Function(String path) streamFactory,
  ) {
    _importReadStreamForTesting = streamFactory;
  }

  @visibleForTesting
  static void setImportIdentityProbeForTesting(
    BoundedFileIdentityProbe identityProbe,
  ) {
    _importIdentityProbeForTesting = identityProbe;
  }

  @visibleForTesting
  static void setHostFileImportBrokerForTesting(
    HostFileImportBroker broker,
  ) {
    _hostFileImportBrokerForTesting = broker;
  }

  @visibleForTesting
  static void setWorkspaceImportLifecycleBrokerForTesting(
    WorkspaceImportLifecycleBroker broker,
  ) {
    _workspaceImportLifecycleBrokerForTesting = broker;
  }

  @visibleForTesting
  static void setPendingWorkspaceImportListerForTesting(
    PendingWorkspaceImportLister lister,
  ) {
    _pendingWorkspaceImportListerForTesting = lister;
  }

  @visibleForTesting
  static void setRootfsBoundedReadBrokerForTesting(
    RootfsBoundedReadBroker broker,
  ) {
    _rootfsBoundedReadBrokerForTesting = broker;
  }

  static void setFloatingAssistHandlers({
    Future<void> Function(FloatingAssistRequest request)? onRequest,
    Future<void> Function(String requestId)? onCancel,
    Future<void> Function(FloatingAssistHandoff handoff)? onHandoff,
    VoidCallback? onStoppedByUser,
    Future<void> Function(Map<String, dynamic> payload)? onPendingPayload,
  }) {
    _floatingRequestHandler = onRequest;
    _floatingCancelHandler = onCancel;
    _floatingHandoffHandler = onHandoff;
    _floatingStoppedByUserHandler = onStoppedByUser;
    _floatingPendingPayloadHandler = onPendingPayload;
    final hasAny = onRequest != null ||
        onCancel != null ||
        onHandoff != null ||
        onStoppedByUser != null ||
        onPendingPayload != null;
    if (!hasAny) return;
    _ensureFloatingCallbackHandler();
    if (onPendingPayload != null) {
      consumePendingFloatingPayload().then((payload) {
        if (payload != null && payload.isNotEmpty) {
          _floatingPendingPayloadHandler?.call(payload);
        }
      }).catchError((_) => null);
    }
  }

  static void _ensureFloatingCallbackHandler() {
    if (_floatingCallbackInitialized) return;
    _floatingCallbackInitialized = true;
    _floatingCallbackChannel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'onFloatingRequest':
          if (call.arguments is Map) {
            final req = FloatingAssistRequest.fromNative(call.arguments as Map);
            final handler = _floatingRequestHandler;
            if (handler != null) {
              handler(req).catchError((_) {});
            }
            return true;
          }
          return false;
        case 'onFloatingCancel':
          final reqId = call.arguments is Map
              ? (call.arguments as Map)['requestId']?.toString() ?? ''
              : '';
          if (reqId.isNotEmpty) {
            await _floatingCancelHandler?.call(reqId);
          }
          return true;
        case 'onFloatingHandoff':
          if (call.arguments is Map) {
            final handoff =
                FloatingAssistHandoff.fromNative(call.arguments as Map);
            await _floatingHandoffHandler?.call(handoff);
            return true;
          }
          return false;
        case 'onFloatingStoppedByUser':
          _floatingStoppedByUserHandler?.call();
          return true;
        case 'onFloatingPendingPayload':
          if (call.arguments is Map) {
            final map = Map<String, dynamic>.from(call.arguments as Map);
            await _floatingPendingPayloadHandler?.call(map);
            return true;
          }
          return false;
        default:
          return null;
      }
    });
  }

  @visibleForTesting
  static void resetFloatingAssistHandlersForTesting() {
    _floatingRequestHandler = null;
    _floatingCancelHandler = null;
    _floatingHandoffHandler = null;
    _floatingStoppedByUserHandler = null;
    _floatingPendingPayloadHandler = null;
    if (_floatingCallbackInitialized) {
      _floatingCallbackChannel.setMethodCallHandler(null);
      _floatingCallbackInitialized = false;
    }
  }

  // ── System Floating Assist Ball ────────────────────────────────

  static Future<bool> hasOverlayPermission() async {
    try {
      return await _channel.invokeMethod<bool>('hasOverlayPermission') ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> openOverlayPermissionSettings() async {
    try {
      return await _channel
              .invokeMethod<bool>('openOverlayPermissionSettings') ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> startFloatingAssist({
    required String themeMode,
    required String themeAccent,
    required String modelLabel,
  }) async {
    try {
      return await _channel.invokeMethod<bool>('startFloatingAssist', {
            'themeMode': themeMode,
            'themeAccent': themeAccent,
            'modelLabel': modelLabel,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> stopFloatingAssist() async {
    try {
      return await _channel.invokeMethod<bool>('stopFloatingAssist') ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> isFloatingAssistRunning() async {
    try {
      return await _channel.invokeMethod<bool>('isFloatingAssistRunning') ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> updateFloatingAssistAppearance({
    String? themeMode,
    String? themeAccent,
    String? modelLabel,
  }) async {
    try {
      return await _channel
              .invokeMethod<bool>('updateFloatingAssistAppearance', {
            if (themeMode != null) 'themeMode': themeMode,
            if (themeAccent != null) 'themeAccent': themeAccent,
            if (modelLabel != null) 'modelLabel': modelLabel,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> pushFloatingAssistEvent({
    required String requestId,
    required String type,
    required String text,
    String? modelLabel,
  }) async {
    try {
      return await _channel.invokeMethod<bool>('pushFloatingAssistEvent', {
            'requestId': requestId,
            'type': type,
            'text': text,
            if (modelLabel != null) 'modelLabel': modelLabel,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<Map<String, dynamic>?> consumePendingFloatingPayload() async {
    try {
      final raw = await _channel
          .invokeMethod<dynamic>('consumePendingFloatingPayload');
      if (raw is Map) {
        return Map<String, dynamic>.from(raw);
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  @visibleForTesting
  static void setPickedContentStagersForTesting({
    PickedContentUriStager? stager,
    PickedContentCacheDisposer? disposer,
  }) {
    _pickedContentUriStagerForTesting = stager;
    _pickedContentCacheDisposerForTesting = disposer;
  }
}

class NotificationReadinessStatus {
  const NotificationReadinessStatus({
    required this.granted,
    required this.notificationsEnabled,
    required this.completionChannelEnabled,
    required this.completionChannelHigh,
    required this.canScheduleExactAlarms,
  });

  final bool granted;
  final bool notificationsEnabled;
  final bool completionChannelEnabled;
  final bool completionChannelHigh;
  final bool canScheduleExactAlarms;

  bool get canNotify =>
      granted && notificationsEnabled && completionChannelEnabled;
  bool get hasBannerAlert => canNotify && completionChannelHigh;
}
