import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'app.dart' show ClawChatApp, initThemeFromPreferences;
import 'l10n/app_strings.dart';
import 'services/app_http.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();

  FlutterError.onError = (FlutterErrorDetails details) {
    FlutterError.presentError(details);
    if (kDebugMode) {
      debugPrint('FlutterError: ${details.exception}');
    }
  };

  ErrorWidget.builder = (FlutterErrorDetails details) {
    if (kDebugMode) {
      return ErrorWidget(details.exception);
    }
    return Material(
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Text(
            AppStrings.renderError,
            style: TextStyle(color: Colors.red.shade700),
          ),
        ),
      ),
    );
  };

  runZonedGuarded(() async {
    final runtimeInfo = await AppRuntimeInfo.load();
    AppHttpOverrides.install(runtimeInfo);
    final httpRegistry = AppHttpClientRegistry(runtimeInfo: runtimeInfo);
    AppHttpClientRegistry.installForApp(httpRegistry);
    await initThemeFromPreferences();
    runApp(ClawChatApp(
      runtimeInfo: runtimeInfo,
      httpRegistry: httpRegistry,
    ));
  }, (error, stackTrace) {
    debugPrint('Uncaught error: $error');
    if (kDebugMode) {
      debugPrint('$stackTrace');
    }
  });
}
