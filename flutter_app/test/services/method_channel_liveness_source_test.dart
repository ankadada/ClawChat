import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final kotlinRoot = Directory(
    'android/app/src/main/kotlin/com/anka/clawbot',
  );
  final handlersDir = Directory('${kotlinRoot.path}/handlers');
  final libDir = Directory('lib');

  /// Security-broker and lifecycle APIs on [NativeBridge] that are intentionally
  /// exposed as public platform contract (and covered by unit/source tests) even
  /// when not directly invoked outside `native_bridge.dart`.
  const allowedUnreferencedBridgeMethods = <String>{
    'acknowledgeWorkspaceImport',
    'cancelImportOperation',
    'discardWorkspaceImport',
    'finishImportOperation',
    'getBatteryStatus',
    'listPendingWorkspaceImports',
    'readRootfsFileBounded',
    'stopAgentService',
  };

  test('Kotlin MethodChannel handlers and Dart callers stay in 1:1 parity', () {
    final kotlinFiles = <File>[
      File('${kotlinRoot.path}/MainActivity.kt'),
      if (handlersDir.existsSync())
        ...handlersDir
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.kt')),
    ];
    expect(kotlinFiles, isNotEmpty);

    final ktCasePattern = RegExp(
      r'^\s*"([a-zA-Z0-9_]+)"\s*->',
      multiLine: true,
    );
    final kotlinMethods = <String>{};
    for (final file in kotlinFiles) {
      final source = file.readAsStringSync();
      for (final match in ktCasePattern.allMatches(source)) {
        kotlinMethods.add(match.group(1)!);
      }
    }

    final dartInvokePattern = RegExp(
      r'''invoke(?:List|Map)?Method(?:<[^()]*>)?\s*\(\s*['"]([a-zA-Z0-9_]+)['"]''',
      dotAll: true,
    );
    final dartInvokedMethods = <String>{};
    for (final entity in libDir.listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final source = entity.readAsStringSync();
      for (final match in dartInvokePattern.allMatches(source)) {
        dartInvokedMethods.add(match.group(1)!);
      }
    }

    final orphanKotlinHandlers =
        (kotlinMethods.difference(dartInvokedMethods)).toList()..sort();
    final missingKotlinHandlers =
        (dartInvokedMethods.difference(kotlinMethods)).toList()..sort();

    expect(
      orphanKotlinHandlers,
      isEmpty,
      reason:
          'Found Kotlin MethodChannel case(s) with no Dart caller in lib/: '
          '$orphanKotlinHandlers. Remove dead native handlers or wire them up.',
    );
    expect(
      missingKotlinHandlers,
      isEmpty,
      reason:
          'Found Dart invokeMethod call(s) with no Kotlin MethodChannel '
          'handler: $missingKotlinHandlers.',
    );
    expect(kotlinMethods.length, greaterThanOrEqualTo(50));
  });

  test('NativeBridge public static methods have live callers in lib/', () {
    final bridgeFile = File('lib/services/native_bridge.dart');
    final bridgeSource = bridgeFile.readAsStringSync();
    final classStart = bridgeSource.indexOf('class NativeBridge {');
    expect(classStart, isNonNegative);
    final classBody = bridgeSource.substring(classStart);

    final methodDeclPattern = RegExp(
      r'^\s+static\s+(?:Future<[^;{]+>|Stream<[^;{]+>|void|bool|String|int|double|[A-Z][a-zA-Z0-9_<>?]*)\s+([a-zA-Z][a-zA-Z0-9_]*)\s*(?:\(|=>)',
      multiLine: true,
    );
    final publicMethods = <String>{};
    for (final match in methodDeclPattern.allMatches(classBody)) {
      final name = match.group(1)!;
      if (name.startsWith('_') || name.endsWith('ForTesting')) continue;
      publicMethods.add(name);
    }

    final otherLibBuffer = StringBuffer();
    for (final entity in libDir.listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      if (entity.path.endsWith('native_bridge.dart')) continue;
      otherLibBuffer.writeln(entity.readAsStringSync());
    }
    final otherLibSource = otherLibBuffer.toString();

    final deadBridgeMethods = <String>[];
    for (final method in publicMethods) {
      if (allowedUnreferencedBridgeMethods.contains(method)) continue;
      final wordPattern = RegExp('\\b${RegExp.escape(method)}\\b');
      if (wordPattern.hasMatch(otherLibSource)) continue;

      // Also allow internal helpers invoked by other methods inside
      // native_bridge.dart (e.g. `consumePending*(` or `readRootfsFileBounded(`).
      final internalCallPattern = RegExp(
        '(?<!static\\s)(?<!\\w)${RegExp.escape(method)}\\s*\\(',
      );
      final internalCalls = internalCallPattern.allMatches(classBody).length;
      if (internalCalls >= 2) continue;

      deadBridgeMethods.add(method);
    }
    deadBridgeMethods.sort();

    expect(
      deadBridgeMethods,
      isEmpty,
      reason:
          'Found NativeBridge public static method(s) with no live caller in '
          'lib/: $deadBridgeMethods.',
    );
  });
}
