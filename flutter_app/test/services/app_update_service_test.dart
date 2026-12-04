import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clawchat/providers/chat_provider.dart';
import 'package:clawchat/screens/settings_screen.dart';
import 'package:clawchat/services/app_update_service.dart';
import 'package:clawchat/services/browser_service.dart';
import 'package:clawchat/services/draft_store.dart';
import 'package:clawchat/services/skill_service.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MemDraftStorage implements DraftProtectedStorage {
  String? _val;
  @override
  Future<String?> read(String key) async => _val;
  @override
  Future<void> write(String key, String value) async => _val = value;
  @override
  Future<void> delete(String key) async => _val = null;
}

class _RecordingUpdateKeepAlive implements AppUpdateKeepAlive {
  int startCalls = 0;
  int progressCalls = 0;
  int stopCalls = 0;
  int readyCalls = 0;
  String? lastTitle;
  String? lastReadyTitle;
  String? lastReadyText;

  @override
  Future<void> start(String title, String statusText) async {
    startCalls++;
    lastTitle = title;
  }

  @override
  Future<void> updateProgress(
    String title,
    int received,
    int total, {
    String? statusNote,
  }) async {
    progressCalls++;
    lastTitle = title;
  }

  @override
  Future<void> stop() async {
    stopCalls++;
  }

  @override
  Future<void> notifyReady(String title, String text) async {
    readyCalls++;
    lastReadyTitle = title;
    lastReadyText = text;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');

  late Directory tempDir;

  setUp(() {
    AppUpdateDownloadManager.instance.resetForTesting();
    SharedPreferences.setMockInitialValues({});
    tempDir = Directory.systemTemp.createTempSync('clawchat_update_test_');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(secureStorageChannel, (_) async => null);
    messenger.setMockMethodCallHandler(
      pathProviderChannel,
      (_) async => tempDir.path,
    );
  });

  tearDown(() {
    AppUpdateDownloadManager.instance.resetForTesting();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(secureStorageChannel, null);
    messenger.setMockMethodCallHandler(pathProviderChannel, null);
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  group('AppUpdateService pure helpers', () {
    test('compareSemanticVersions handles numeric parts, v-prefix, build metadata, and prereleases', () {
      expect(AppUpdateService.compareSemanticVersions('3.4.14', '3.4.9'), greaterThan(0));
      expect(AppUpdateService.compareSemanticVersions('v3.10.0', '3.4.13'), greaterThan(0));
      expect(AppUpdateService.compareSemanticVersions('v3.4.14+55', '3.4.14'), 0);
      expect(AppUpdateService.compareSemanticVersions('3.4.14', '3.4.14-rc.1'), greaterThan(0));
      expect(AppUpdateService.compareSemanticVersions('3.4.13', '3.4.14'), lessThan(0));
    });

    test('selectBestApkAsset prefers universal, falls back to device ABI, skips foreign ABIs', () {
      const arm64 = ReleaseApkAsset(
        name: 'ClawChat-v3.4.14-arm64-v8a.apk',
        downloadUrl: 'https://github.com/ankadada/ClawChat/releases/download/v3.4.14/ClawChat-v3.4.14-arm64-v8a.apk',
        size: 25000000,
      );
      const universal = ReleaseApkAsset(
        name: 'ClawChat-v3.4.14-universal.apk',
        downloadUrl: 'https://github.com/ankadada/ClawChat/releases/download/v3.4.14/ClawChat-v3.4.14-universal.apk',
        size: 43000000,
      );
      const x86 = ReleaseApkAsset(
        name: 'ClawChat-v3.4.14-x86_64.apk',
        downloadUrl: 'https://github.com/ankadada/ClawChat/releases/download/v3.4.14/ClawChat-v3.4.14-x86_64.apk',
        size: 26000000,
      );

      expect(
        AppUpdateService.selectBestApkAsset([arm64, universal, x86], 'arm64-v8a')?.name,
        universal.name,
      );
      expect(
        AppUpdateService.selectBestApkAsset(
          [arm64, universal, x86],
          'arm64-v8a',
          installedBuildNumber: 57,
        )?.name,
        universal.name,
      );
      expect(
        AppUpdateService.selectBestApkAsset(
          [arm64, universal, x86],
          'arm64-v8a',
          installedBuildNumber: 2057,
        )?.name,
        arm64.name,
      );
      expect(
        AppUpdateService.selectBestApkAsset([arm64, x86], 'arm64-v8a')?.name,
        arm64.name,
      );
      expect(
        AppUpdateService.selectBestApkAsset([x86], 'arm64-v8a'),
        isNull,
      );
    });

    test('parseSha256Sums extracts matching file digest', () {
      final digestA = 'a' * 64;
      final digestB = 'b' * 64;
      final content = '''
# checksums
$digestA  ClawChat-v3.4.14-arm64-v8a.apk
$digestB *artifacts/ClawChat-v3.4.14-universal.apk
''';
      expect(
        AppUpdateService.parseSha256Sums(content, 'ClawChat-v3.4.14-universal.apk'),
        digestB,
      );
      expect(
        AppUpdateService.parseSha256Sums(content, 'missing.apk'),
        isNull,
      );
    });

    test('isTrustedGitHubUrl allows GitHub HTTPS hosts and rejects HTTP or untrusted hosts', () {
      expect(
        AppUpdateService.isTrustedGitHubUrl(
          Uri.parse('https://github.com/ankadada/ClawChat/releases/download/v3.4.14/app.apk'),
        ),
        isTrue,
      );
      expect(
        AppUpdateService.isTrustedGitHubUrl(
          Uri.parse('https://objects.githubusercontent.com/some/path.apk'),
        ),
        isTrue,
      );
      expect(
        AppUpdateService.isTrustedGitHubUrl(
          Uri.parse('http://github.com/ankadada/ClawChat/releases/download/v3.4.14/app.apk'),
        ),
        isFalse,
      );
      expect(
        AppUpdateService.isTrustedGitHubUrl(
          Uri.parse('https://evil.example.com/app.apk'),
        ),
        isFalse,
      );
    });

    test('parseTagFromReleaseUrl extracts safe tags and rejects untrusted or malformed redirects', () {
      expect(
        AppUpdateService.parseTagFromReleaseUrl(
          Uri.parse('https://github.com/ankadada/ClawChat/releases/tag/v3.4.16'),
        ),
        'v3.4.16',
      );
      expect(
        AppUpdateService.parseTagFromReleaseUrl(
          Uri.parse('https://github.com/ankadada/ClawChat/releases'),
        ),
        isNull,
      );
      expect(
        AppUpdateService.parseTagFromReleaseUrl(
          Uri.parse('http://github.com/ankadada/ClawChat/releases/tag/v3.4.16'),
        ),
        isNull,
      );
      expect(
        AppUpdateService.parseTagFromReleaseUrl(
          Uri.parse('https://evil.example.com/ankadada/ClawChat/releases/tag/v3.4.16'),
        ),
        isNull,
      );
      expect(
        AppUpdateService.parseTagFromReleaseUrl(
          Uri.parse('https://github.com/ankadada/ClawChat/releases/tag/v1..2'),
        ),
        isNull,
      );
    });
  });

  group('AppUpdateService network, verification, and caching', () {
    test('checkForUpdate + downloadUpdate follows HTTPS redirect, verifies SHA256SUMS, cleans stale files, and reuses cached APK', () async {
      final apkBytes = utf8.encode('fake-verified-apk-binary-payload-v3.5.0');
      final apkSha256 = sha256.convert(apkBytes).toString();
      var apkDownloadHits = 0;

      final client = MockClient.streaming((request, _) async {
        final url = request.url.toString();
        if (url.endsWith('/releases/latest')) {
          final body = jsonEncode({
            'tag_name': 'v3.5.0',
            'name': 'ClawChat v3.5.0',
            'body': '- Foldable sidebar toggle\n- In-app GitHub updater',
            'html_url': 'https://github.com/ankadada/ClawChat/releases/tag/v3.5.0',
            'published_at': '2026-12-01T00:00:00Z',
            'assets': [
              {
                'name': 'ClawChat-v3.5.0-universal.apk',
                'browser_download_url':
                    'https://github.com/ankadada/ClawChat/releases/download/v3.5.0/ClawChat-v3.5.0-universal.apk',
                'size': apkBytes.length,
              },
              {
                'name': 'SHA256SUMS.txt',
                'browser_download_url':
                    'https://github.com/ankadada/ClawChat/releases/download/v3.5.0/SHA256SUMS.txt',
                'size': 100,
              },
            ],
          });
          return http.StreamedResponse(Stream.value(utf8.encode(body)), 200);
        }
        if (url.endsWith('/SHA256SUMS.txt')) {
          final sums = '$apkSha256  ClawChat-v3.5.0-universal.apk\n';
          return http.StreamedResponse(Stream.value(utf8.encode(sums)), 200);
        }
        if (url.contains('github.com/ankadada/ClawChat/releases/download/')) {
          return http.StreamedResponse(
            const Stream.empty(),
            302,
            headers: {
              'location':
                  'https://objects.githubusercontent.com/releases/ClawChat-v3.5.0-universal.apk',
            },
          );
        }
        if (url.contains('objects.githubusercontent.com')) {
          apkDownloadHits++;
          return http.StreamedResponse(
            Stream.value(apkBytes),
            200,
            contentLength: apkBytes.length,
          );
        }
        return http.StreamedResponse(const Stream.empty(), 404);
      });

      final cacheDir = Directory('${tempDir.path}/updates')..createSync();
      final staleFile = File('${cacheDir.path}/ClawChat-v3.4.0-universal.apk')
        ..writeAsStringSync('old');

      final service = AppUpdateService(
        client: client,
        currentVersionProvider: () async => '3.4.14',
        deviceAbiProvider: () async => 'arm64-v8a',
        updateCacheDirProvider: () async => cacheDir,
      );

      final check = await service.checkForUpdate();
      expect(check.hasUpdate, isTrue);
      expect(check.latestVersion, '3.5.0');
      expect(check.asset?.name, 'ClawChat-v3.5.0-universal.apk');

      final progressEvents = <(int, int)>[];
      final downloaded = await service.downloadUpdate(
        check,
        onProgress: (r, t) => progressEvents.add((r, t)),
      );
      expect(downloaded.sha256, apkSha256);
      expect(downloaded.size, apkBytes.length);
      expect(downloaded.checksumVerified, isTrue);
      expect(File(downloaded.path).existsSync(), isTrue);
      expect(staleFile.existsSync(), isFalse);
      expect(apkDownloadHits, 1);
      expect(progressEvents.last, (apkBytes.length, apkBytes.length));

      // Second call reuses cached verified APK without hitting network again.
      final cached = await service.downloadUpdate(check);
      expect(cached.path, downloaded.path);
      expect(apkDownloadHits, 1);
    });

    test('downloadUpdate rejects tampered APK SHA-256 and deletes temp file', () async {
      final apkBytes = utf8.encode('tampered-bytes');
      final expectedWrongHash = 'f' * 64;

      final client = MockClient.streaming((request, _) async {
        return http.StreamedResponse(
          Stream.value(apkBytes),
          200,
          contentLength: apkBytes.length,
        );
      });

      final cacheDir = Directory('${tempDir.path}/updates_tamper')..createSync();
      final service = AppUpdateService(
        client: client,
        updateCacheDirProvider: () async => cacheDir,
      );

      final update = AppUpdateCheckResult(
        currentVersion: '3.4.14',
        latestVersion: '3.5.0',
        tagName: 'v3.5.0',
        releaseName: 'ClawChat v3.5.0',
        releaseNotes: '',
        releaseUrl: AppUpdateService.releasesPageUrl,
        hasUpdate: true,
        deviceAbi: 'arm64-v8a',
        asset: ReleaseApkAsset(
          name: 'ClawChat-v3.5.0-universal.apk',
          downloadUrl:
              'https://github.com/ankadada/ClawChat/releases/download/v3.5.0/ClawChat-v3.5.0-universal.apk',
          size: apkBytes.length,
          sha256: expectedWrongHash,
        ),
      );

      await expectLater(
        () => service.downloadUpdate(update),
        throwsA(isA<AppUpdateException>()),
      );
      expect(cacheDir.listSync(), isEmpty);
    });

    test('downloadUpdate rejects insecure HTTP redirect downgrade', () async {
      final client = MockClient.streaming((request, _) async {
        return http.StreamedResponse(
          const Stream.empty(),
          302,
          headers: {'location': 'http://insecure.example.com/app.apk'},
        );
      });

      final cacheDir = Directory('${tempDir.path}/updates_http')..createSync();
      final service = AppUpdateService(
        client: client,
        updateCacheDirProvider: () async => cacheDir,
      );

      const update = AppUpdateCheckResult(
        currentVersion: '3.4.14',
        latestVersion: '3.5.0',
        tagName: 'v3.5.0',
        releaseName: 'ClawChat v3.5.0',
        releaseNotes: '',
        releaseUrl: AppUpdateService.releasesPageUrl,
        hasUpdate: true,
        deviceAbi: 'arm64-v8a',
        asset: ReleaseApkAsset(
          name: 'ClawChat-v3.5.0-universal.apk',
          downloadUrl:
              'https://github.com/ankadada/ClawChat/releases/download/v3.5.0/ClawChat-v3.5.0-universal.apk',
          size: 16,
        ),
      );

      await expectLater(
        () => service.downloadUpdate(update),
        throwsA(
          isA<AppUpdateException>().having(
            (e) => e.message,
            'message',
            contains('HTTPS'),
          ),
        ),
      );
    });

    test('checkForUpdate falls back seamlessly to zero-quota web redirect + SHA256SUMS when api.github.com returns 403 rate limit', () async {
      final apkBytes = utf8.encode('fallback-verified-universal-apk-v3.5.0');
      final apkSha256 = sha256.convert(apkBytes).toString();
      final armSha256 = 'a' * 64;

      final client = MockClient.streaming((request, _) async {
        final url = request.url.toString();
        if (request.url.host == 'api.github.com') {
          return http.StreamedResponse(
            Stream.value(utf8.encode('{"message":"API rate limit exceeded"}')),
            403,
          );
        }
        if (url == 'https://github.com/ankadada/ClawChat/releases/latest' &&
            request.method == 'HEAD') {
          return http.StreamedResponse(
            const Stream.empty(),
            302,
            headers: {
              'location':
                  'https://github.com/ankadada/ClawChat/releases/tag/v3.5.0',
            },
          );
        }
        if (url ==
            'https://github.com/ankadada/ClawChat/releases/download/v3.5.0/SHA256SUMS.txt') {
          final sums = '''
$armSha256  ClawChat-v3.5.0-arm64-v8a.apk
$apkSha256  ClawChat-v3.5.0-universal.apk
''';
          return http.StreamedResponse(Stream.value(utf8.encode(sums)), 200);
        }
        if (url ==
            'https://github.com/ankadada/ClawChat/releases/download/v3.5.0/ClawChat-v3.5.0-universal.apk') {
          return http.StreamedResponse(
            const Stream.empty(),
            302,
            headers: {
              'location':
                  'https://objects.githubusercontent.com/releases/ClawChat-v3.5.0-universal.apk',
            },
          );
        }
        if (url ==
            'https://objects.githubusercontent.com/releases/ClawChat-v3.5.0-universal.apk') {
          if (request.method == 'HEAD') {
            return http.StreamedResponse(
              const Stream.empty(),
              200,
              headers: {'content-length': '${apkBytes.length}'},
              contentLength: apkBytes.length,
            );
          }
          return http.StreamedResponse(
            Stream.value(apkBytes),
            200,
            contentLength: apkBytes.length,
          );
        }
        return http.StreamedResponse(const Stream.empty(), 404);
      });

      final cacheDir = Directory('${tempDir.path}/updates_fallback')
        ..createSync();
      final service = AppUpdateService(
        client: client,
        currentVersionProvider: () async => '3.4.15',
        deviceAbiProvider: () async => 'arm64-v8a',
        updateCacheDirProvider: () async => cacheDir,
      );

      final check = await service.checkForUpdate();
      expect(check.hasUpdate, isTrue);
      expect(check.latestVersion, '3.5.0');
      expect(check.tagName, 'v3.5.0');
      expect(
        check.releaseUrl,
        'https://github.com/ankadada/ClawChat/releases/tag/v3.5.0',
      );
      expect(check.asset?.name, 'ClawChat-v3.5.0-universal.apk');
      expect(check.asset?.sha256, apkSha256);
      expect(check.asset?.size, apkBytes.length);

      final downloaded = await service.downloadUpdate(check);
      expect(downloaded.sha256, apkSha256);
      expect(downloaded.checksumVerified, isTrue);
      expect(downloaded.size, apkBytes.length);
    });

    test('rate-limit web fallback short-circuits without fetching SHA256SUMS when already up to date', () async {
      var fetchedChecksums = false;
      final client = MockClient.streaming((request, _) async {
        if (request.url.host == 'api.github.com') {
          return http.StreamedResponse(const Stream.empty(), 429);
        }
        if (request.url.toString() ==
            'https://github.com/ankadada/ClawChat/releases/latest') {
          return http.StreamedResponse(
            const Stream.empty(),
            302,
            headers: {'location': '/ankadada/ClawChat/releases/tag/v3.4.16'},
          );
        }
        if (request.url.path.endsWith('SHA256SUMS.txt')) {
          fetchedChecksums = true;
        }
        return http.StreamedResponse(const Stream.empty(), 404);
      });

      final service = AppUpdateService(
        client: client,
        currentVersionProvider: () async => '3.4.16',
        deviceAbiProvider: () async => 'arm64-v8a',
      );

      final check = await service.checkForUpdate();
      expect(check.hasUpdate, isFalse);
      expect(check.latestVersion, '3.4.16');
      expect(fetchedChecksums, isFalse);
    });

    test('rate-limit web fallback handles 405 HEAD -> GET JSON and missing SHA256SUMS via canonical APK HEAD probe', () async {
      final client = MockClient.streaming((request, _) async {
        final url = request.url.toString();
        if (request.url.host == 'api.github.com') {
          return http.StreamedResponse(const Stream.empty(), 403);
        }
        if (url == 'https://github.com/ankadada/ClawChat/releases/latest') {
          if (request.method == 'HEAD') {
            return http.StreamedResponse(const Stream.empty(), 405);
          }
          return http.StreamedResponse(
            Stream.value(utf8.encode(jsonEncode({'tag_name': 'v3.6.0'}))),
            200,
          );
        }
        if (url.endsWith('SHA256SUMS.txt')) {
          return http.StreamedResponse(const Stream.empty(), 404);
        }
        if (url.endsWith('ClawChat-v3.6.0-universal.apk') &&
            request.method == 'HEAD') {
          return http.StreamedResponse(
            const Stream.empty(),
            200,
            headers: {'content-length': '44000000'},
            contentLength: 44000000,
          );
        }
        return http.StreamedResponse(const Stream.empty(), 404);
      });

      final service = AppUpdateService(
        client: client,
        currentVersionProvider: () async => '3.4.16',
        deviceAbiProvider: () async => 'arm64-v8a',
      );

      final check = await service.checkForUpdate();
      expect(check.hasUpdate, isTrue);
      expect(check.latestVersion, '3.6.0');
      expect(check.asset?.name, 'ClawChat-v3.6.0-universal.apk');
      expect(check.asset?.size, 44000000);
    });
  });

  testWidgets(
    'SettingsScreen check-update flow handles update discovery, permission prompt, and verified install handoff at 353dp @ 1.3x',
    (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(353.3, 792.0);
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final apkBytes = utf8.encode('signed-release-apk-bytes-v3.5.0');
      final apkHash = sha256.convert(apkBytes).toString();
      var installAllowed = false;
      var openedPermSettings = false;
      DownloadedUpdateApk? handedOff;

      final client = MockClient.streaming((request, _) async {
        if (request.url.toString().endsWith('/releases/latest')) {
          return http.StreamedResponse(
            Stream.value(
              utf8.encode(
                jsonEncode({
                  'tag_name': 'v3.5.0',
                  'name': 'ClawChat v3.5.0',
                  'body': '新增折叠屏侧栏收起与应用内检查更新',
                  'html_url':
                      'https://github.com/ankadada/ClawChat/releases/tag/v3.5.0',
                  'assets': [
                    {
                      'name': 'ClawChat-v3.5.0-universal.apk',
                      'browser_download_url':
                          'https://github.com/ankadada/ClawChat/releases/download/v3.5.0/ClawChat-v3.5.0-universal.apk',
                      'size': apkBytes.length,
                      'digest': 'sha256:$apkHash',
                    },
                  ],
                }),
              ),
            ),
            200,
          );
        }
        return http.StreamedResponse(
          Stream.value(apkBytes),
          200,
          contentLength: apkBytes.length,
        );
      });

      final cacheDir = Directory('${tempDir.path}/updates_ui')..createSync();
      final updateService = AppUpdateService(
        client: client,
        currentVersionProvider: () async => '3.4.14',
        deviceAbiProvider: () async => 'arm64-v8a',
        updateCacheDirProvider: () async => cacheDir,
        canInstallProvider: () async => installAllowed,
        openInstallSettingsProvider: () async {
          openedPermSettings = true;
          return true;
        },
        handoffInstaller: (apk) async {
          handedOff = apk;
          return true;
        },
      );

      final provider = (await tester.runAsync(() async {
        final p = ChatProvider(
          draftStore: DraftStore(storage: _MemDraftStorage()),
          browserService: BrowserService(),
          skillService: SkillService(
            userSkillsDirProvider: () async =>
                Directory('${tempDir.path}/skills')..createSync(recursive: true),
            extraScanDirsProvider: () async => const [],
            assetLoader: (_) async => throw StateError('skip'),
          ),
        );
        await p.init();
        return p;
      }))!;
      addTearDown(provider.dispose);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ChatProvider>.value(value: provider),
            ChangeNotifierProvider<BrowserService>.value(
              value: provider.browserService,
            ),
          ],
          child: MaterialApp(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: const TextScaler.linear(1.3),
              ),
              child: child ?? const SizedBox.shrink(),
            ),
            home: SettingsScreen(updateService: updateService),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final entry = find.byKey(const ValueKey('settings-check-update-entry'));
      await tester.scrollUntilVisible(entry, 250);
      await tester.ensureVisible(entry);
      await tester.pumpAndSettle();
      expect(entry, findsOneWidget);

      await tester.tap(entry);
      await tester.pumpAndSettle();

      expect(find.text('发现新版本 v3.5.0'), findsOneWidget);
      final notesWidget =
          tester.widget<SelectableText>(find.byType(SelectableText));
      expect(notesWidget.data, contains('新增折叠屏侧栏收起'));
      expect(tester.takeException(), isNull);

      // Start download -> completes & prompts for install-unknown-apps permission.
      await tester.tap(find.byKey(const ValueKey('update-download-button')));
      for (var i = 0;
          i < 20 &&
              find
                  .byKey(const ValueKey('update-open-install-permission-button'))
                  .evaluate()
                  .isEmpty;
          i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('update-open-install-permission-button')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey('update-open-install-permission-button')),
      );
      await tester.pump();
      expect(openedPermSettings, isTrue);

      // Grant permission and tap install now -> hands off verified APK.
      installAllowed = true;
      await tester.tap(find.byKey(const ValueKey('update-install-now-button')));
      await tester.pumpAndSettle();

      expect(handedOff, isNotNull);
      expect(handedOff!.sha256, apkHash);
      expect(handedOff!.checksumVerified, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  group('Cross-version lineage, stream timeout, and cache pruning', () {
    test('cross-version jump v3.4.16 -> v3.4.18 via web redirect selects split ABI for split installs and universal for universal installs', () async {
      final sumUniversal = '1' * 64;
      final sumArm64 = '2' * 64;
      final client = MockClient.streaming((request, _) async {
        final url = request.url.toString();
        if (url.contains('api.github.com')) {
          return http.StreamedResponse(Stream.value(utf8.encode('{}')), 403);
        }
        if (url == 'https://github.com/ankadada/ClawChat/releases/latest') {
          return http.StreamedResponse(
            const Stream.empty(),
            302,
            headers: {
              'location': 'https://github.com/ankadada/ClawChat/releases/tag/v3.4.18',
            },
          );
        }
        if (url.endsWith('/SHA256SUMS.txt')) {
          final body = utf8.encode(
            '$sumArm64  ClawChat-v3.4.18-arm64-v8a.apk\n'
            '$sumUniversal  ClawChat-v3.4.18-universal.apk\n',
          );
          return http.StreamedResponse(Stream.value(body), 200);
        }
        if (request.method == 'HEAD') {
          return http.StreamedResponse(
            const Stream.empty(),
            200,
            contentLength: url.contains('universal') ? 44500000 : 26100000,
          );
        }
        return http.StreamedResponse(const Stream.empty(), 404);
      });

      final universalSvc = AppUpdateService(
        client: client,
        currentVersionProvider: () async => '3.4.16',
        currentBuildNumberProvider: () async => 57,
        deviceAbiProvider: () async => 'arm64-v8a',
        updateCacheDirProvider: () async =>
            Directory('${tempDir.path}/updates_u')..createSync(),
      );
      final uRes = await universalSvc.checkForUpdate();
      expect(uRes.hasUpdate, isTrue);
      expect(uRes.latestVersion, '3.4.18');
      expect(uRes.asset?.name, 'ClawChat-v3.4.18-universal.apk');
      expect(uRes.asset?.sha256, sumUniversal);

      final splitSvc = AppUpdateService(
        client: client,
        currentVersionProvider: () async => '3.4.16',
        currentBuildNumberProvider: () async => 2057,
        deviceAbiProvider: () async => 'arm64-v8a',
        updateCacheDirProvider: () async =>
            Directory('${tempDir.path}/updates_s')..createSync(),
      );
      final sRes = await splitSvc.checkForUpdate();
      expect(sRes.hasUpdate, isTrue);
      expect(sRes.latestVersion, '3.4.18');
      expect(sRes.asset?.name, 'ClawChat-v3.4.18-arm64-v8a.apk');
      expect(sRes.asset?.sha256, sumArm64);
    });

    test('downloadUpdate aborts cleanly and deletes temp file on stream idle timeout', () async {
      final stalledController = StreamController<List<int>>();
      addTearDown(stalledController.close);

      final client = MockClient.streaming((request, _) async {
        stalledController.add([1, 2, 3, 4]);
        return http.StreamedResponse(
          stalledController.stream,
          200,
          contentLength: 1000,
        );
      });
      final cacheDir = Directory('${tempDir.path}/updates_stall')..createSync();
      final service = AppUpdateService(
        client: client,
        currentVersionProvider: () async => '3.4.16',
        deviceAbiProvider: () async => 'arm64-v8a',
        updateCacheDirProvider: () async => cacheDir,
        streamIdleTimeout: const Duration(milliseconds: 60),
      );
      const check = AppUpdateCheckResult(
        currentVersion: '3.4.16',
        latestVersion: '3.4.18',
        tagName: 'v3.4.18',
        releaseName: 'ClawChat v3.4.18',
        releaseNotes: '',
        releaseUrl: 'https://github.com/ankadada/ClawChat/releases/tag/v3.4.18',
        hasUpdate: true,
        deviceAbi: 'arm64-v8a',
        asset: ReleaseApkAsset(
          name: 'ClawChat-v3.4.18-universal.apk',
          downloadUrl:
              'https://github.com/ankadada/ClawChat/releases/download/v3.4.18/ClawChat-v3.4.18-universal.apk',
          size: 1000,
        ),
      );

      await expectLater(
        service.downloadUpdate(check),
        throwsA(
          isA<AppUpdateException>().having(
            (e) => e.message,
            'message',
            contains('超时'),
          ),
        ),
      );
      expect(cacheDir.listSync(), isEmpty);
    });

    test('pruneStaleCachedApks removes installed/older APKs and temp files while keeping newer pending APK', () async {
      final cacheDir = Directory('${tempDir.path}/updates_prune')..createSync();
      final older = File('${cacheDir.path}/ClawChat-v3.4.16-universal.apk')
        ..writeAsBytesSync([1, 2, 3]);
      final current = File('${cacheDir.path}/ClawChat-v3.4.18-universal.apk')
        ..writeAsBytesSync([4, 5, 6]);
      final newer = File('${cacheDir.path}/ClawChat-v3.4.19-universal.apk')
        ..writeAsBytesSync([7, 8, 9]);
      final temp = File('${cacheDir.path}/ClawChat-v3.4.19-universal.apk.tmp')
        ..writeAsBytesSync([0]);

      final service = AppUpdateService(
        currentVersionProvider: () async => '3.4.18',
        updateCacheDirProvider: () async => cacheDir,
      );

      await service.pruneStaleCachedApks();

      expect(older.existsSync(), isFalse);
      expect(current.existsSync(), isFalse);
      expect(temp.existsSync(), isFalse);
      expect(newer.existsSync(), isTrue);
    });
  });

  group('Resumable background/lock-screen downloads & manager', () {
    test('AppUpdateContentRange.parse validates strict and wildcard ranges', () {
      final exact = AppUpdateContentRange.parse('bytes 100-199/200');
      expect(exact, isNotNull);
      expect(exact!.start, 100);
      expect(exact.end, 199);
      expect(exact.total, 200);

      final open = AppUpdateContentRange.parse('bytes 0-511/*');
      expect(open, isNotNull);
      expect(open!.start, 0);
      expect(open.end, 511);
      expect(open.total, isNull);

      expect(AppUpdateContentRange.parse(null), isNull);
      expect(AppUpdateContentRange.parse('bytes 200-100/300'), isNull);
      expect(AppUpdateContentRange.parse('bytes */100'), isNull);
    });

    test('downloadUpdate resumes via HTTP 206 Range after mid-stream SocketException and manages keep-alive', () async {
      final fullBytes = List<int>.generate(1024, (i) => (i * 17 + 3) & 0xff);
      final expectedHash = sha256.convert(fullBytes).toString();
      final seenRanges = <String?>[];
      final statuses = <String>[];
      var attempt = 0;

      final client = MockClient.streaming((request, _) async {
        attempt++;
        seenRanges.add(request.headers['range']);
        if (attempt == 1) {
          Stream<List<int>> brokenStream() async* {
            yield fullBytes.sublist(0, 400);
            throw const SocketException('Software caused connection abort');
          }

          return http.StreamedResponse(
            brokenStream(),
            200,
            contentLength: fullBytes.length,
          );
        }
        final range = request.headers['range'] ?? '';
        expect(range, 'bytes=400-');
        final tail = fullBytes.sublist(400);
        return http.StreamedResponse(
          Stream.value(tail),
          206,
          contentLength: tail.length,
          headers: {
            'content-range':
                'bytes 400-${fullBytes.length - 1}/${fullBytes.length}',
          },
        );
      });

      final keepAlive = _RecordingUpdateKeepAlive();
      final cacheDir = Directory('${tempDir.path}/updates_resume')..createSync();
      final service = AppUpdateService(
        client: client,
        currentVersionProvider: () async => '3.5.1',
        deviceAbiProvider: () async => 'arm64-v8a',
        updateCacheDirProvider: () async => cacheDir,
        keepAlive: keepAlive,
        streamIdleTimeout: const Duration(milliseconds: 50),
      );
      final check = AppUpdateCheckResult(
        currentVersion: '3.5.1',
        latestVersion: '3.5.2',
        tagName: 'v3.5.2',
        releaseName: 'ClawChat v3.5.2',
        releaseNotes: '',
        releaseUrl: 'https://github.com/ankadada/ClawChat/releases/tag/v3.5.2',
        hasUpdate: true,
        deviceAbi: 'arm64-v8a',
        asset: ReleaseApkAsset(
          name: 'ClawChat-v3.5.2-universal.apk',
          downloadUrl:
              'https://github.com/ankadada/ClawChat/releases/download/v3.5.2/ClawChat-v3.5.2-universal.apk',
          size: fullBytes.length,
          sha256: expectedHash,
        ),
      );

      final downloaded = await service.downloadUpdate(
        check,
        onStatus: statuses.add,
      );

      expect(attempt, 2);
      expect(seenRanges, [null, 'bytes=400-']);
      expect(downloaded.size, fullBytes.length);
      expect(downloaded.sha256, expectedHash);
      expect(downloaded.checksumVerified, isTrue);
      expect(File(downloaded.path).readAsBytesSync(), fullBytes);
      expect(statuses.any((s) => s.contains('断点续传')), isTrue);
      expect(keepAlive.startCalls, 1);
      expect(keepAlive.progressCalls, greaterThan(0));
      expect(keepAlive.stopCalls, 1);
    });

    test('downloadUpdate recovers from lock-screen TimeoutException and falls back cleanly on 200 or 416', () async {
      final fullBytes = List<int>.generate(600, (i) => (i * 31) & 0xff);
      final expectedHash = sha256.convert(fullBytes).toString();
      var attempt = 0;

      final client = MockClient.streaming((request, _) async {
        attempt++;
        if (attempt == 1) {
          final ctrl = StreamController<List<int>>();
          ctrl.add(fullBytes.sublist(0, 200));
          // Stall intentionally to trigger TimeoutException.
          return http.StreamedResponse(
            ctrl.stream,
            200,
            contentLength: fullBytes.length,
          );
        }
        if (attempt == 2) {
          // Server rejects Range with 416 -> downloader must clean .tmp and retry from 0.
          expect(request.headers['range'], 'bytes=200-');
          return http.StreamedResponse(const Stream.empty(), 416);
        }
        // Attempt 3: server sends full 200 OK without Range.
        expect(request.headers['range'], isNull);
        return http.StreamedResponse(
          Stream.value(fullBytes),
          200,
          contentLength: fullBytes.length,
        );
      });

      final keepAlive = _RecordingUpdateKeepAlive();
      final cacheDir = Directory('${tempDir.path}/updates_416')..createSync();
      final service = AppUpdateService(
        client: client,
        currentVersionProvider: () async => '3.5.1',
        deviceAbiProvider: () async => 'arm64-v8a',
        updateCacheDirProvider: () async => cacheDir,
        keepAlive: keepAlive,
        streamIdleTimeout: const Duration(milliseconds: 60),
      );
      final check = AppUpdateCheckResult(
        currentVersion: '3.5.1',
        latestVersion: '3.5.2',
        tagName: 'v3.5.2',
        releaseName: 'ClawChat v3.5.2',
        releaseNotes: '',
        releaseUrl: 'https://github.com/ankadada/ClawChat/releases/tag/v3.5.2',
        hasUpdate: true,
        deviceAbi: 'arm64-v8a',
        asset: ReleaseApkAsset(
          name: 'ClawChat-v3.5.2-universal.apk',
          downloadUrl:
              'https://github.com/ankadada/ClawChat/releases/download/v3.5.2/ClawChat-v3.5.2-universal.apk',
          size: fullBytes.length,
          sha256: expectedHash,
        ),
      );

      final downloaded = await service.downloadUpdate(check);
      expect(attempt, 3);
      expect(downloaded.sha256, expectedHash);
      expect(keepAlive.startCalls, 1);
      expect(keepAlive.stopCalls, 1);
    });

    test('AppUpdateDownloadManager defers install and posts notification when finished in background', () async {
      final apkBytes = utf8.encode('PK\x03\x04bg-apk-bytes');
      final apkHash = sha256.convert(apkBytes).toString();
      final keepAlive = _RecordingUpdateKeepAlive();
      final client = MockClient.streaming((request, _) async {
        return http.StreamedResponse(
          Stream.value(apkBytes),
          200,
          contentLength: apkBytes.length,
        );
      });
      final cacheDir = Directory('${tempDir.path}/updates_bg')..createSync();
      final service = AppUpdateService(
        client: client,
        currentVersionProvider: () async => '3.5.1',
        deviceAbiProvider: () async => 'arm64-v8a',
        updateCacheDirProvider: () async => cacheDir,
        keepAlive: keepAlive,
      );
      final check = AppUpdateCheckResult(
        currentVersion: '3.5.1',
        latestVersion: '3.5.2',
        tagName: 'v3.5.2',
        releaseName: 'ClawChat v3.5.2',
        releaseNotes: '',
        releaseUrl: 'https://github.com/ankadada/ClawChat/releases/tag/v3.5.2',
        hasUpdate: true,
        deviceAbi: 'arm64-v8a',
        asset: ReleaseApkAsset(
          name: 'ClawChat-v3.5.2-universal.apk',
          downloadUrl:
              'https://github.com/ankadada/ClawChat/releases/download/v3.5.2/ClawChat-v3.5.2-universal.apk',
          size: apkBytes.length,
          sha256: apkHash,
        ),
      );

      final manager = AppUpdateDownloadManager();
      final result = await manager.startDownload(
        service,
        check,
        isAppResumed: () => false,
      );

      expect(result, isNotNull);
      expect(manager.isDownloading, isFalse);
      expect(manager.downloaded?.sha256, apkHash);
      expect(manager.pendingInstallOnResume, isTrue);
      expect(keepAlive.readyCalls, 1);
      expect(keepAlive.stopCalls, 1);

      manager.consumePendingInstallOnResume();
      expect(manager.pendingInstallOnResume, isFalse);

      // Even when app is resumed, finishing with no update sheet attached
      // notifies the user and arms pendingInstallOnResume; when a sheet IS
      // attached in foreground, it skips the background notification.
      final fgDetached = AppUpdateDownloadManager();
      await fgDetached.startDownload(service, check, isAppResumed: () => true);
      expect(fgDetached.pendingInstallOnResume, isTrue);
      expect(keepAlive.readyCalls, 2);
      expect(keepAlive.lastReadyTitle, 'ClawChat v3.5.2');

      final fgAttached = AppUpdateDownloadManager()..attachSheet();
      await fgAttached.startDownload(service, check, isAppResumed: () => true);
      expect(fgAttached.pendingInstallOnResume, isFalse);
      expect(keepAlive.readyCalls, 2);
      fgAttached.detachSheet();
    });

    testWidgets(
      'AppUpdateSheet survives dismissal in background and defers install until app resumes',
      (tester) async {
        final apkBytes = utf8.encode('PK\x03\x04deferred-apk-payload');
        final apkHash = sha256.convert(apkBytes).toString();
        final releaseGate = Completer<void>();
        DownloadedUpdateApk? handedOff;

        final client = MockClient.streaming((request, _) async {
          if (request.url.host == 'api.github.com') {
            return http.StreamedResponse(
              Stream.value(
                utf8.encode(
                  jsonEncode({
                    'tag_name': 'v3.5.2',
                    'name': 'ClawChat v3.5.2',
                    'body': '- 支持后台与锁屏断点续传下载',
                    'html_url':
                        'https://github.com/ankadada/ClawChat/releases/tag/v3.5.2',
                    'assets': [
                      {
                        'name': 'ClawChat-v3.5.2-universal.apk',
                        'browser_download_url':
                            'https://github.com/ankadada/ClawChat/releases/download/v3.5.2/ClawChat-v3.5.2-universal.apk',
                        'size': apkBytes.length,
                        'digest': 'sha256:$apkHash',
                      },
                    ],
                  }),
                ),
              ),
              200,
            );
          }
          Stream<List<int>> gatedStream() async* {
            yield apkBytes.sublist(0, 6);
            await releaseGate.future;
            yield apkBytes.sublist(6);
          }

          return http.StreamedResponse(
            gatedStream(),
            200,
            contentLength: apkBytes.length,
          );
        });

        final keepAlive = _RecordingUpdateKeepAlive();
        final cacheDir = Directory('${tempDir.path}/updates_sheet_bg')
          ..createSync();
        final updateService = AppUpdateService(
          client: client,
          currentVersionProvider: () async => '3.5.1',
          deviceAbiProvider: () async => 'arm64-v8a',
          updateCacheDirProvider: () async => cacheDir,
          keepAlive: keepAlive,
          canInstallProvider: () async => true,
          handoffInstaller: (apk) async {
            handedOff = apk;
            return true;
          },
        );
        final downloadManager = AppUpdateDownloadManager();

        final provider = (await tester.runAsync(() async {
          final p = ChatProvider(
            draftStore: DraftStore(storage: _MemDraftStorage()),
            browserService: BrowserService(),
            skillService: SkillService(
              userSkillsDirProvider: () async => Directory(
                '${tempDir.path}/skills_bg',
              )..createSync(recursive: true),
              extraScanDirsProvider: () async => const [],
              assetLoader: (_) async => throw StateError('skip'),
            ),
          );
          await p.init();
          return p;
        }))!;
        addTearDown(provider.dispose);

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<ChatProvider>.value(value: provider),
              ChangeNotifierProvider<BrowserService>.value(
                value: provider.browserService,
              ),
            ],
            child: MaterialApp(
              home: SettingsScreen(
                updateService: updateService,
                updateDownloadManager: downloadManager,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final entry = find.byKey(const ValueKey('settings-check-update-entry'));
        await tester.scrollUntilVisible(entry, 250);
        await tester.ensureVisible(entry);
        await tester.pumpAndSettle();
        await tester.tap(entry);
        await tester.pumpAndSettle();

        // Start download and then put sheet in background via '后台下载'.
        await tester.tap(find.byKey(const ValueKey('update-download-button')));
        await tester.pump();
        expect(downloadManager.isDownloading, isTrue);

        await tester.tap(
          find.byKey(const ValueKey('update-background-download-button')),
        );
        await tester.pumpAndSettle();

        // Closing the sheet must NOT cancel the download, and Settings shows live status.
        expect(downloadManager.isDownloading, isTrue);
        expect(find.textContaining('正在后台下载 v3.5.2'), findsOneWidget);

        // Simulate app going to background / lock screen before download finishes.
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        releaseGate.complete();
        for (var i = 0; i < 40 && downloadManager.isDownloading; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
        await tester.pump();

        expect(downloadManager.isDownloading, isFalse);
        expect(downloadManager.downloaded?.sha256, apkHash);
        expect(downloadManager.pendingInstallOnResume, isTrue);
        expect(keepAlive.readyCalls, 1);
        // Must NOT call PackageInstaller while backgrounded.
        expect(handedOff, isNull);

        // Return to foreground: Settings renders the ready-to-install subtitle,
        // and tapping the update entry resumes straight to verified install!
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pump();
        expect(find.textContaining('v3.5.2 已下载就绪'), findsOneWidget);

        await tester.tap(entry);
        await tester.pumpAndSettle();

        expect(handedOff, isNotNull);
        expect(handedOff!.sha256, apkHash);
        expect(downloadManager.pendingInstallOnResume, isFalse);
      },
    );
  });
}
