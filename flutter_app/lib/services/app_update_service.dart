import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:convert/convert.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';

import '../constants.dart';
import 'app_http.dart';
import 'native_bridge.dart';

class AppUpdateException implements Exception {
  const AppUpdateException(this.message);
  final String message;

  @override
  String toString() => message;
}

class AppUpdateCancellationToken {
  bool _cancelled = false;
  bool get isCancelled => _cancelled;
  void cancel() => _cancelled = true;
}

class ReleaseApkAsset {
  const ReleaseApkAsset({
    required this.name,
    required this.downloadUrl,
    required this.size,
    this.sha256,
  });

  final String name;
  final String downloadUrl;
  final int size;
  final String? sha256;

  String get abiLabel {
    final lower = name.toLowerCase();
    if (lower.contains('arm64-v8a')) return 'arm64-v8a';
    if (lower.contains('armeabi-v7a')) return 'armeabi-v7a';
    if (lower.contains('x86_64')) return 'x86_64';
    if (lower.contains('universal')) return '通用版';
    return 'APK';
  }
}

class AppUpdateCheckResult {
  const AppUpdateCheckResult({
    required this.currentVersion,
    required this.latestVersion,
    required this.tagName,
    required this.releaseName,
    required this.releaseNotes,
    required this.releaseUrl,
    required this.hasUpdate,
    required this.deviceAbi,
    this.publishedAt,
    this.asset,
    this.checksumAssetUrl,
  });

  final String currentVersion;
  final String latestVersion;
  final String tagName;
  final String releaseName;
  final String releaseNotes;
  final String releaseUrl;
  final DateTime? publishedAt;
  final bool hasUpdate;
  final String deviceAbi;
  final ReleaseApkAsset? asset;
  final String? checksumAssetUrl;
}

class DownloadedUpdateApk {
  const DownloadedUpdateApk({
    required this.path,
    required this.fileName,
    required this.size,
    required this.sha256,
    required this.checksumVerified,
  });

  final String path;
  final String fileName;
  final int size;
  final String sha256;
  final bool checksumVerified;
}

/// Checks GitHub Releases for newer ClawChat APKs, downloads the best matching
/// ABI build into the app's verified updates cache, checks SHA-256 integrity,
/// and hands it off to Android's package installer via FileProvider.
class AppUpdateService {
  AppUpdateService({
    http.Client? client,
    String? latestReleaseApiUrl,
    String? latestReleaseWebUrl,
    Future<String> Function()? currentVersionProvider,
    Future<int?> Function()? currentBuildNumberProvider,
    Future<String> Function()? deviceAbiProvider,
    Future<Directory> Function()? updateCacheDirProvider,
    Future<bool> Function()? canInstallProvider,
    Future<bool> Function()? openInstallSettingsProvider,
    Future<bool> Function(DownloadedUpdateApk apk)? handoffInstaller,
    Duration streamIdleTimeout = const Duration(seconds: 30),
  })  : _client = client,
        _latestReleaseApiUrl = latestReleaseApiUrl ?? defaultLatestReleaseApiUrl,
        _latestReleaseWebUrl = latestReleaseWebUrl ?? defaultLatestReleaseWebUrl,
        _currentVersionProvider = currentVersionProvider,
        _currentBuildNumberProvider = currentBuildNumberProvider,
        _deviceAbiProvider = deviceAbiProvider,
        _updateCacheDirProvider = updateCacheDirProvider,
        _canInstallProvider = canInstallProvider,
        _openInstallSettingsProvider = openInstallSettingsProvider,
        _handoffInstaller = handoffInstaller,
        _streamIdleTimeout = streamIdleTimeout;

  static const String releasesPageUrl = '${AppConstants.githubUrl}/releases';
  static const String defaultLatestReleaseApiUrl =
      'https://api.github.com/repos/ankadada/ClawChat/releases/latest';
  static const String defaultLatestReleaseWebUrl =
      '${AppConstants.githubUrl}/releases/latest';
  static const int _maxApkBytes = 250 * 1024 * 1024;
  static const int _maxChecksumBytes = 64 * 1024;
  static const int _maxRedirects = 5;

  final http.Client? _client;
  final String _latestReleaseApiUrl;
  final String _latestReleaseWebUrl;
  final Future<String> Function()? _currentVersionProvider;
  final Future<int?> Function()? _currentBuildNumberProvider;
  final Future<String> Function()? _deviceAbiProvider;
  final Future<Directory> Function()? _updateCacheDirProvider;
  final Future<bool> Function()? _canInstallProvider;
  final Future<bool> Function()? _openInstallSettingsProvider;
  final Future<bool> Function(DownloadedUpdateApk apk)? _handoffInstaller;
  final Duration _streamIdleTimeout;

  http.Client get _httpClient => _client ?? AppHttpClientRegistry.instance.client;

  static final RegExp _sha256HexRe = RegExp(r'^[a-f0-9]{64}$');
  static final RegExp _safeTagRe = RegExp(r'^[A-Za-z0-9._+-]+$');

  /// Normalizes a version string like `v3.4.14+55` -> `3.4.14`.
  static String normalizeVersion(String raw) {
    var trimmed = raw.trim();
    if (trimmed.startsWith('v') || trimmed.startsWith('V')) {
      trimmed = trimmed.substring(1).trim();
    }
    final plusIdx = trimmed.indexOf('+');
    if (plusIdx > 0) {
      trimmed = trimmed.substring(0, plusIdx).trim();
    }
    return trimmed;
  }

  /// Compares two semantic versions (e.g. `v3.4.14` vs `3.4.9`).
  /// Returns > 0 if [a] > [b], 0 if equal, < 0 if [a] < [b].
  static int compareSemanticVersions(String a, String b) {
    final normA = normalizeVersion(a);
    final normB = normalizeVersion(b);

    final partsA = normA.split('-');
    final partsB = normB.split('-');

    final coreA = partsA.first.split('.').map((p) => int.tryParse(p) ?? 0).toList();
    final coreB = partsB.first.split('.').map((p) => int.tryParse(p) ?? 0).toList();
    final maxLen = coreA.length > coreB.length ? coreA.length : coreB.length;
    for (var i = 0; i < maxLen; i++) {
      final va = i < coreA.length ? coreA[i] : 0;
      final vb = i < coreB.length ? coreB[i] : 0;
      if (va != vb) return va.compareTo(vb);
    }

    final preA = partsA.length > 1 ? partsA.sublist(1).join('-') : '';
    final preB = partsB.length > 1 ? partsB.sublist(1).join('-') : '';
    if (preA.isEmpty && preB.isEmpty) return 0;
    if (preA.isEmpty) return 1; // stable > prerelease
    if (preB.isEmpty) return -1;
    return preA.compareTo(preB);
  }

  /// Validates that an initial release asset URL comes from GitHub over HTTPS.
  static bool isTrustedGitHubUrl(Uri uri) {
    if (uri.scheme != 'https') return false;
    final host = uri.host.toLowerCase();
    return host == 'github.com' ||
        host == 'api.github.com' ||
        host.endsWith('.githubusercontent.com');
  }

  /// Flutter `--split-per-abi` offsets `versionCode` by `abiCode * 1000`
  /// (e.g. `1058` for armeabi-v7a, `2058` for arm64-v8a, `4058` for x86_64),
  /// whereas universal builds use the raw pubspec build number (`< 1000`).
  static bool isSplitAbiBuildCode(int? buildNumber) =>
      buildNumber != null && buildNumber >= 1000;

  /// Picks the best APK asset for [deviceAbi] while preserving Android's
  /// monotonic `versionCode` upgrade lineage:
  /// - Universal installs (`installedBuildNumber == null` or `< 1000`) prefer
  ///   the universal APK first so local `scripts/build-apk.sh` and in-app
  ///   updates stay on the same `< 1000` lineage.
  /// - Split-ABI installs (`installedBuildNumber >= 1000`, e.g. manually
  ///   installed `arm64-v8a` APK with `versionCode = 2057`) prefer the exact
  ///   [deviceAbi] split APK first so Android never rejects the update as a
  ///   version downgrade (`58 < 2057`).
  static ReleaseApkAsset? selectBestApkAsset(
    List<ReleaseApkAsset> assets,
    String deviceAbi, {
    int? installedBuildNumber,
  }) {
    final apkAssets = assets
        .where((a) => a.name.toLowerCase().endsWith('.apk'))
        .toList();
    if (apkAssets.isEmpty) return null;

    final targetAbi = deviceAbi.trim().toLowerCase();
    final preferSplitAbi = isSplitAbiBuildCode(installedBuildNumber);

    if (preferSplitAbi && targetAbi.isNotEmpty) {
      for (final asset in apkAssets) {
        if (asset.name.toLowerCase().contains(targetAbi)) {
          return asset;
        }
      }
    }

    for (final asset in apkAssets) {
      if (asset.name.toLowerCase().contains('universal')) {
        return asset;
      }
    }

    if (!preferSplitAbi && targetAbi.isNotEmpty) {
      for (final asset in apkAssets) {
        if (asset.name.toLowerCase().contains(targetAbi)) {
          return asset;
        }
      }
    }

    const knownAbis = ['arm64-v8a', 'armeabi-v7a', 'x86_64', 'x86'];
    for (final asset in apkAssets) {
      final lower = asset.name.toLowerCase();
      final isOtherAbi =
          knownAbis.any((abi) => abi != targetAbi && lower.contains(abi));
      if (!isOtherAbi) return asset;
    }

    return null;
  }

  /// Parses all valid `<64-hex>  <filename>` entries from a standard
  /// `SHA256SUMS.txt` file, keyed by sanitized basename.
  static Map<String, String> parseAllSha256Sums(String content) {
    final entries = <String, String>{};
    for (final rawLine in const LineSplitter().convert(content)) {
      final line = rawLine.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      final match = RegExp(r'^([a-fA-F0-9]{64})\s+\*?(.+)$').firstMatch(line);
      if (match == null) continue;
      final digest = match.group(1)!.toLowerCase();
      final rawName = match.group(2)!.trim();
      final baseName = rawName.split('/').last.split('\\').last.trim();
      if (baseName.isEmpty || baseName.contains('..')) continue;
      entries[baseName] = digest;
    }
    return entries;
  }

  /// Extracts a lowercase 64-hex SHA-256 digest for [targetFileName] from a
  /// standard `SHA256SUMS.txt` file.
  static String? parseSha256Sums(String content, String targetFileName) {
    final wanted = targetFileName.trim();
    if (wanted.isEmpty) return null;
    return parseAllSha256Sums(content)[wanted];
  }

  /// Extracts a validated GitHub release tag name from a redirect URI like
  /// `https://github.com/ankadada/ClawChat/releases/tag/v3.4.15`.
  static String? parseTagFromReleaseUrl(Uri uri) {
    if (!isTrustedGitHubUrl(uri)) return null;
    final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    final tagIdx = segments.indexOf('tag');
    if (tagIdx < 1 ||
        segments[tagIdx - 1] != 'releases' ||
        tagIdx + 1 >= segments.length) {
      return null;
    }
    final rawTag = Uri.decodeComponent(segments[tagIdx + 1]).trim();
    if (rawTag.isEmpty ||
        rawTag.contains('..') ||
        !_safeTagRe.hasMatch(rawTag)) {
      return null;
    }
    return rawTag;
  }

  static String? _parseDigestField(Object? raw) {
    if (raw is! String) return null;
    final trimmed = raw.trim().toLowerCase();
    const prefix = 'sha256:';
    if (!trimmed.startsWith(prefix)) return null;
    final hex = trimmed.substring(prefix.length).trim();
    return _sha256HexRe.hasMatch(hex) ? hex : null;
  }

  Future<String> resolveCurrentVersion() async {
    if (_currentVersionProvider != null) {
      return normalizeVersion(await _currentVersionProvider());
    }
    try {
      final info = await PackageInfo.fromPlatform();
      final v = normalizeVersion(info.version);
      if (v.isNotEmpty) return v;
    } catch (_) {}
    return normalizeVersion(AppConstants.version);
  }

  Future<int?> resolveCurrentBuildNumber() async {
    if (_currentBuildNumberProvider != null) {
      return _currentBuildNumberProvider();
    }
    if (_currentVersionProvider != null) {
      // Caller injected a test/custom version without a build number; do not
      // mix it with host PackageInfo or block FakeAsync widget tests.
      return null;
    }
    try {
      final info = await PackageInfo.fromPlatform();
      return int.tryParse(info.buildNumber.trim());
    } catch (_) {
      return null;
    }
  }

  static final RegExp _cachedApkVersionRe = RegExp(
    r'^ClawChat-v([0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?)-.*\.apk$',
    caseSensitive: false,
  );

  /// Deletes stale `.tmp` files and cached APKs whose version is `<=` the
  /// currently installed version while preserving any *newer* verified APK
  /// (e.g. downloaded right before Android restarted the app after granting
  /// "Install unknown apps").
  Future<void> pruneStaleCachedApks() async {
    try {
      final currentVersion = await resolveCurrentVersion();
      final cacheDir = await _resolveUpdateCacheDir();
      if (!cacheDir.existsSync()) return;
      for (final entity in cacheDir.listSync()) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.isEmpty
            ? ''
            : entity.uri.pathSegments.last;
        if (name.endsWith('.tmp')) {
          try {
            entity.deleteSync();
          } catch (_) {}
          continue;
        }
        final match = _cachedApkVersionRe.firstMatch(name);
        if (match == null) continue;
        final cachedVer = match.group(1)!;
        if (compareSemanticVersions(cachedVer, currentVersion) <= 0) {
          try {
            entity.deleteSync();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  Future<String> _resolveDeviceAbi() async {
    if (_deviceAbiProvider != null) {
      return (await _deviceAbiProvider()).trim();
    }
    try {
      return await NativeBridge.getAbiDir();
    } catch (_) {
      return 'arm64-v8a';
    }
  }

  Future<Directory> _resolveUpdateCacheDir() async {
    if (_updateCacheDirProvider != null) {
      final dir = await _updateCacheDirProvider();
      if (!dir.existsSync()) dir.createSync(recursive: true);
      return dir;
    }
    final path = await NativeBridge.getUpdateCacheDir();
    final dir = Directory(path);
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return dir;
  }

  Future<bool> canRequestPackageInstalls() async {
    if (_canInstallProvider != null) return _canInstallProvider();
    return NativeBridge.canRequestPackageInstalls();
  }

  Future<bool> openUnknownAppSourcesSettings() async {
    if (_openInstallSettingsProvider != null) {
      return _openInstallSettingsProvider();
    }
    return NativeBridge.openUnknownAppSourcesSettings();
  }

  Future<bool> installDownloadedApk(DownloadedUpdateApk apk) async {
    if (_handoffInstaller != null) {
      return _handoffInstaller(apk);
    }
    return NativeBridge.handoffVerifiedApk(
      path: apk.path,
      size: apk.size,
      sha256: apk.sha256,
    );
  }

  /// Queries GitHub's latest release endpoint and compares it to the installed
  /// version.
  Future<AppUpdateCheckResult> checkForUpdate() async {
    final currentVersion = await resolveCurrentVersion();
    final currentBuildNumber = await resolveCurrentBuildNumber();
    final deviceAbi = await _resolveDeviceAbi();

    final uri = Uri.parse(_latestReleaseApiUrl);
    http.Response response;
    try {
      response = await _httpClient.get(
        uri,
        headers: const {
          'Accept': 'application/vnd.github+json',
          'X-GitHub-Api-Version': '2022-11-28',
        },
      ).timeout(const Duration(seconds: 15));
    } on TimeoutException {
      throw const AppUpdateException('连接 GitHub 超时，请检查网络或使用浏览器下载');
    } on SocketException {
      throw const AppUpdateException('无法连接 GitHub，请检查网络或代理设置');
    } catch (e) {
      throw AppUpdateException('检查更新失败：$e');
    }

    if (response.statusCode == 404) {
      throw const AppUpdateException('GitHub 仓库暂未发布正式 Release');
    }
    if (response.statusCode == 403 ||
        response.statusCode == 429 ||
        response.statusCode >= 500) {
      // Unauthenticated `api.github.com` shares a strict 60 req/hr quota per
      // exit IP (often exhausted on corporate Wi-Fi, carrier CGNAT, or VPNs).
      // Fall back to GitHub's zero-quota web redirect + `SHA256SUMS.txt`.
      return _checkViaLatestReleaseWeb(
        currentVersion: currentVersion,
        currentBuildNumber: currentBuildNumber,
        deviceAbi: deviceAbi,
      );
    }
    if (response.statusCode != 200) {
      throw AppUpdateException('GitHub 返回异常状态码 (${response.statusCode})');
    }

    final dynamic decoded;
    try {
      decoded = jsonDecode(utf8.decode(response.bodyBytes));
    } catch (_) {
      throw const AppUpdateException('GitHub Release 响应解析失败');
    }
    if (decoded is! Map<String, dynamic>) {
      throw const AppUpdateException('GitHub Release 数据格式异常');
    }

    final tagName = (decoded['tag_name'] as String? ?? '').trim();
    if (tagName.isEmpty) {
      throw const AppUpdateException('最新 Release 缺少版本号标签');
    }
    final latestVersion = normalizeVersion(tagName);
    final releaseName = (decoded['name'] as String? ?? '').trim().isNotEmpty
        ? (decoded['name'] as String).trim()
        : 'ClawChat v$latestVersion';
    final releaseNotes = (decoded['body'] as String? ?? '').trim();
    final releaseUrl = (decoded['html_url'] as String? ?? '').trim().isNotEmpty
        ? (decoded['html_url'] as String).trim()
        : releasesPageUrl;
    final publishedAt = DateTime.tryParse(
      (decoded['published_at'] as String? ?? '').trim(),
    );

    final rawAssets = decoded['assets'];
    final apkAssets = <ReleaseApkAsset>[];
    String? checksumAssetUrl;
    if (rawAssets is List) {
      for (final item in rawAssets) {
        if (item is! Map) continue;
        final name = (item['name'] as String? ?? '').trim();
        final url = (item['browser_download_url'] as String? ?? '').trim();
        final size = (item['size'] as num?)?.toInt() ?? 0;
        if (name.isEmpty || url.isEmpty) continue;
        final lower = name.toLowerCase();
        if (lower == 'sha256sums.txt' || lower == 'checksums.txt') {
          checksumAssetUrl = url;
          continue;
        }
        if (lower.endsWith('.apk')) {
          apkAssets.add(
            ReleaseApkAsset(
              name: name,
              downloadUrl: url,
              size: size,
              sha256: _parseDigestField(item['digest']),
            ),
          );
        }
      }
    }

    final bestAsset = selectBestApkAsset(
      apkAssets,
      deviceAbi,
      installedBuildNumber: currentBuildNumber,
    );
    final hasUpdate =
        compareSemanticVersions(latestVersion, currentVersion) > 0;
    if (!hasUpdate) {
      unawaited(pruneStaleCachedApks());
    }

    return AppUpdateCheckResult(
      currentVersion: currentVersion,
      latestVersion: latestVersion,
      tagName: tagName,
      releaseName: releaseName,
      releaseNotes: releaseNotes,
      releaseUrl: releaseUrl,
      publishedAt: publishedAt,
      hasUpdate: hasUpdate,
      deviceAbi: deviceAbi,
      asset: bestAsset,
      checksumAssetUrl: checksumAssetUrl,
    );
  }

  Future<AppUpdateCheckResult> _checkViaLatestReleaseWeb({
    required String currentVersion,
    required int? currentBuildNumber,
    required String deviceAbi,
  }) async {
    final webUri = Uri.parse(_latestReleaseWebUrl);
    if (!isTrustedGitHubUrl(webUri)) {
      throw const AppUpdateException('GitHub 更新地址不受信任');
    }

    final tagName = await _resolveLatestTagFromWeb(webUri);
    final latestVersion = normalizeVersion(tagName);
    final encodedTag = Uri.encodeComponent(tagName);
    final releaseUrl = '${AppConstants.githubUrl}/releases/tag/$encodedTag';
    final checksumUrl =
        '${AppConstants.githubUrl}/releases/download/$encodedTag/SHA256SUMS.txt';
    final hasUpdate =
        compareSemanticVersions(latestVersion, currentVersion) > 0;

    if (!hasUpdate) {
      unawaited(pruneStaleCachedApks());
      return AppUpdateCheckResult(
        currentVersion: currentVersion,
        latestVersion: latestVersion,
        tagName: tagName,
        releaseName: 'ClawChat v$latestVersion',
        releaseNotes: '',
        releaseUrl: releaseUrl,
        hasUpdate: false,
        deviceAbi: deviceAbi,
        checksumAssetUrl: checksumUrl,
      );
    }

    final apkAssets = <ReleaseApkAsset>[];
    final sumsText = await _fetchTextAsset(Uri.parse(checksumUrl));
    if (sumsText != null) {
      final parsed = parseAllSha256Sums(sumsText);
      for (final entry in parsed.entries) {
        final name = entry.key;
        if (!name.toLowerCase().endsWith('.apk')) continue;
        final downloadUrl =
            '${AppConstants.githubUrl}/releases/download/$encodedTag/${Uri.encodeComponent(name)}';
        apkAssets.add(
          ReleaseApkAsset(
            name: name,
            downloadUrl: downloadUrl,
            size: 0,
            sha256: entry.value,
          ),
        );
      }
    }

    var bestAsset = selectBestApkAsset(
      apkAssets,
      deviceAbi,
      installedBuildNumber: currentBuildNumber,
    );
    if (bestAsset != null) {
      final probedSize =
          await _probeContentLength(Uri.parse(bestAsset.downloadUrl));
      if (probedSize != null && probedSize > 0) {
        bestAsset = ReleaseApkAsset(
          name: bestAsset.name,
          downloadUrl: bestAsset.downloadUrl,
          size: probedSize,
          sha256: bestAsset.sha256,
        );
      }
    } else {
      // Fallback for older releases without `SHA256SUMS.txt`: probe canonical
      // APK matching the installed versionCode lineage first.
      final preferSplit = isSplitAbiBuildCode(currentBuildNumber);
      final splitCandidate = deviceAbi.trim().isNotEmpty
          ? 'ClawChat-$tagName-${deviceAbi.trim()}.apk'
          : null;
      final candidates = <String>[
        if (preferSplit && splitCandidate != null) splitCandidate,
        'ClawChat-$tagName-universal.apk',
        if (!preferSplit && splitCandidate != null) splitCandidate,
      ];
      for (final name in candidates) {
        final url =
            '${AppConstants.githubUrl}/releases/download/$encodedTag/${Uri.encodeComponent(name)}';
        final probed = await _probeHeadStatusAndLength(Uri.parse(url));
        if (probed != null && probed.statusCode == 200) {
          bestAsset = ReleaseApkAsset(
            name: name,
            downloadUrl: url,
            size: probed.contentLength ?? 0,
          );
          break;
        }
      }
    }

    return AppUpdateCheckResult(
      currentVersion: currentVersion,
      latestVersion: latestVersion,
      tagName: tagName,
      releaseName: 'ClawChat v$latestVersion',
      releaseNotes: '',
      releaseUrl: releaseUrl,
      hasUpdate: true,
      deviceAbi: deviceAbi,
      asset: bestAsset,
      checksumAssetUrl: checksumUrl,
    );
  }

  Future<String> _resolveLatestTagFromWeb(Uri webUri) async {
    Future<http.StreamedResponse> sendProbe(String method) async {
      final req = http.Request(method, webUri)
        ..followRedirects = false
        ..headers['Accept'] = 'application/json';
      return _httpClient.send(req).timeout(const Duration(seconds: 15));
    }

    http.StreamedResponse response;
    try {
      response = await sendProbe('HEAD');
      if (response.statusCode == 405) {
        unawaited(response.stream.drain<void>().catchError((_) {}));
        response = await sendProbe('GET');
      }
    } on TimeoutException {
      throw const AppUpdateException('连接 GitHub 超时，请检查网络或使用浏览器下载');
    } on SocketException {
      throw const AppUpdateException('无法连接 GitHub，请检查网络或代理设置');
    } catch (e) {
      throw AppUpdateException('检查更新失败：$e');
    }

    final code = response.statusCode;
    if (code == 301 || code == 302 || code == 303 || code == 307 || code == 308) {
      final location = response.headers['location']?.trim() ?? '';
      unawaited(response.stream.drain<void>().catchError((_) {}));
      if (location.isEmpty) {
        throw const AppUpdateException('GitHub 发布页重定向无效，请稍后再试');
      }
      final resolved = webUri.resolve(location);
      final tag = parseTagFromReleaseUrl(resolved);
      if (tag != null) return tag;
      if (resolved.path.endsWith('/releases') ||
          resolved.path.endsWith('/releases/')) {
        throw const AppUpdateException('GitHub 仓库暂未发布正式 Release');
      }
      throw const AppUpdateException('无法从 GitHub 发布页识别最新版本号');
    }

    if (code == 200) {
      final bytes = <int>[];
      try {
        await for (final chunk in response.stream) {
          bytes.addAll(chunk);
          if (bytes.length > _maxChecksumBytes) break;
        }
      } catch (_) {}
      try {
        final decoded = jsonDecode(utf8.decode(bytes, allowMalformed: true));
        if (decoded is Map<String, dynamic>) {
          final rawTag = (decoded['tag_name'] as String? ?? '').trim();
          if (rawTag.isNotEmpty &&
              !rawTag.contains('..') &&
              _safeTagRe.hasMatch(rawTag)) {
            return rawTag;
          }
        }
      } catch (_) {}
      throw const AppUpdateException('无法从 GitHub 解析最新版本号，请使用浏览器下载');
    }

    unawaited(response.stream.drain<void>().catchError((_) {}));
    if (code == 404) {
      throw const AppUpdateException('GitHub 仓库暂未发布正式 Release');
    }
    throw AppUpdateException('GitHub 暂时不可用 ($code)，请稍后再试或通过浏览器下载');
  }

  Future<String?> _fetchTextAsset(Uri uri) async {
    if (!isTrustedGitHubUrl(uri)) return null;
    try {
      final response = await _sendWithSafeRedirects(
        uri,
        timeout: const Duration(seconds: 10),
      );
      if (response.statusCode != 200) {
        unawaited(response.stream.drain<void>().catchError((_) {}));
        return null;
      }
      final bytes = <int>[];
      await for (final chunk in response.stream) {
        bytes.addAll(chunk);
        if (bytes.length > _maxChecksumBytes) return null;
      }
      return utf8.decode(bytes, allowMalformed: true);
    } catch (_) {
      return null;
    }
  }

  Future<({int statusCode, int? contentLength})?> _probeHeadStatusAndLength(
    Uri uri,
  ) async {
    if (!isTrustedGitHubUrl(uri)) return null;
    try {
      final response = await _sendWithSafeRedirects(
        uri,
        method: 'HEAD',
        timeout: const Duration(seconds: 8),
      );
      unawaited(response.stream.drain<void>().catchError((_) {}));
      final headerLen = int.tryParse(response.headers['content-length'] ?? '');
      final len = response.contentLength ?? headerLen;
      return (statusCode: response.statusCode, contentLength: len);
    } catch (_) {
      return null;
    }
  }

  Future<int?> _probeContentLength(Uri uri) async {
    final res = await _probeHeadStatusAndLength(uri);
    if (res == null || res.statusCode != 200) return null;
    return res.contentLength;
  }

  Future<String?> _fetchExpectedSha256(AppUpdateCheckResult update) async {
    final asset = update.asset;
    if (asset == null) return null;
    if (asset.sha256 != null && _sha256HexRe.hasMatch(asset.sha256!)) {
      return asset.sha256;
    }
    final checksumUrl = update.checksumAssetUrl;
    if (checksumUrl == null || checksumUrl.isEmpty) return null;
    final uri = Uri.tryParse(checksumUrl);
    if (uri == null || !isTrustedGitHubUrl(uri)) return null;
    final text = await _fetchTextAsset(uri);
    if (text == null) return null;
    return parseSha256Sums(text, asset.name);
  }

  Future<http.StreamedResponse> _sendWithSafeRedirects(
    Uri initialUri, {
    String method = 'GET',
    required Duration timeout,
  }) async {
    var currentUri = initialUri;
    for (var hop = 0; hop <= _maxRedirects; hop++) {
      if (currentUri.scheme != 'https') {
        throw const AppUpdateException('拒绝不安全的非 HTTPS 下载地址');
      }
      final request = http.Request(method, currentUri)..followRedirects = false;
      final response = await _httpClient.send(request).timeout(timeout);
      final code = response.statusCode;
      if (code == 301 ||
          code == 302 ||
          code == 303 ||
          code == 307 ||
          code == 308) {
        final location = response.headers['location'];
        // Drain/cancel redirect body stream before following.
        unawaited(response.stream.drain<void>().catchError((_) {}));
        if (location == null || location.trim().isEmpty) {
          throw const AppUpdateException('下载重定向地址无效');
        }
        currentUri = currentUri.resolve(location.trim());
        continue;
      }
      return response;
    }
    throw const AppUpdateException('下载重定向次数过多');
  }

  static String _sanitizeApkFileName(String rawName) {
    final base = rawName.split('/').last.split('\\').last.trim();
    final safe = base.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    if (safe.isEmpty || safe.startsWith('.')) {
      return 'ClawChat-update.apk';
    }
    return safe.toLowerCase().endsWith('.apk') ? safe : '$safe.apk';
  }

  Future<String> _computeFileSha256(File file) async {
    final sink = AccumulatorSink<Digest>();
    final input = sha256.startChunkedConversion(sink);
    await for (final chunk in file.openRead()) {
      input.add(chunk);
    }
    input.close();
    return sink.events.single.toString().toLowerCase();
  }

  /// Downloads the release APK into `<cacheDir>/updates/`, verifies exact size
  /// and SHA-256 (when available from GitHub asset digest or `SHA256SUMS.txt`),
  /// and returns verified metadata ready for [installDownloadedApk].
  Future<DownloadedUpdateApk> downloadUpdate(
    AppUpdateCheckResult update, {
    void Function(int received, int total)? onProgress,
    AppUpdateCancellationToken? cancellationToken,
  }) async {
    final asset = update.asset;
    if (asset == null) {
      throw const AppUpdateException('当前 Release 未找到适配该机型的 APK 安装包');
    }
    final downloadUri = Uri.tryParse(asset.downloadUrl);
    if (downloadUri == null || !isTrustedGitHubUrl(downloadUri)) {
      throw const AppUpdateException('安装包下载地址不受信任，已取消下载');
    }

    final expectedSha256 = await _fetchExpectedSha256(update);
    if (cancellationToken?.isCancelled ?? false) {
      throw const AppUpdateException('已取消下载');
    }

    final cacheDir = await _resolveUpdateCacheDir();
    final safeName = _sanitizeApkFileName(asset.name);
    final finalFile = File('${cacheDir.path}/$safeName');

    // Reuse an already-downloaded verified APK (e.g. after returning from
    // Android's "Install unknown apps" permission settings).
    if (finalFile.existsSync() &&
        !FileSystemEntity.isLinkSync(finalFile.path)) {
      final cachedSize = finalFile.lengthSync();
      final sizeMatches =
          asset.size <= 0 ? cachedSize > 0 : cachedSize == asset.size;
      if (sizeMatches) {
        final cachedHash = await _computeFileSha256(finalFile);
        if (expectedSha256 == null || cachedHash == expectedSha256) {
          onProgress?.call(cachedSize, cachedSize);
          return DownloadedUpdateApk(
            path: finalFile.path,
            fileName: safeName,
            size: cachedSize,
            sha256: cachedHash,
            checksumVerified: expectedSha256 != null,
          );
        }
      }
      try {
        finalFile.deleteSync();
      } catch (_) {}
    }

    // Remove stale previous APKs / temp files from the updates cache directory.
    try {
      for (final entity in cacheDir.listSync()) {
        if (entity is File && entity.path != finalFile.path) {
          try {
            entity.deleteSync();
          } catch (_) {}
        }
      }
    } catch (_) {}

    final tmpFile = File('${cacheDir.path}/$safeName.tmp');
    if (tmpFile.existsSync()) {
      try {
        tmpFile.deleteSync();
      } catch (_) {}
    }

    http.StreamedResponse response;
    try {
      response = await _sendWithSafeRedirects(
        downloadUri,
        timeout: const Duration(seconds: 30),
      );
    } on AppUpdateException {
      rethrow;
    } on TimeoutException {
      throw const AppUpdateException('下载连接超时，请检查网络或使用浏览器下载');
    } on SocketException {
      throw const AppUpdateException('网络连接中断，请检查网络后重试');
    } catch (e) {
      throw AppUpdateException('下载失败：$e');
    }

    if (response.statusCode != 200) {
      unawaited(response.stream.drain<void>().catchError((_) {}));
      throw AppUpdateException('下载失败，服务器返回 ${response.statusCode}');
    }

    final totalBytes = asset.size > 0
        ? asset.size
        : (response.contentLength ?? 0);
    if (totalBytes > _maxApkBytes) {
      unawaited(response.stream.drain<void>().catchError((_) {}));
      throw const AppUpdateException('安装包体积超出安全限制');
    }

    final digestSink = AccumulatorSink<Digest>();
    final hashInput = sha256.startChunkedConversion(digestSink);
    final fileSink = tmpFile.openWrite();
    var received = 0;

    try {
      await for (final chunk in response.stream.timeout(_streamIdleTimeout)) {
        if (cancellationToken?.isCancelled ?? false) {
          throw const AppUpdateException('已取消下载');
        }
        received += chunk.length;
        if (received > _maxApkBytes) {
          throw const AppUpdateException('安装包体积超出安全限制');
        }
        fileSink.add(chunk);
        hashInput.add(chunk);
        onProgress?.call(received, totalBytes);
      }
      await fileSink.flush();
      await fileSink.close();
      hashInput.close();
    } catch (e) {
      try {
        await fileSink.close();
      } catch (_) {}
      try {
        if (tmpFile.existsSync()) tmpFile.deleteSync();
      } catch (_) {}
      if (e is AppUpdateException) rethrow;
      if (e is TimeoutException) {
        throw const AppUpdateException('下载连接超时，请检查网络或使用浏览器下载');
      }
      throw AppUpdateException('下载中断：$e');
    }

    if (received <= 0) {
      try {
        tmpFile.deleteSync();
      } catch (_) {}
      throw const AppUpdateException('下载的安装包为空');
    }
    if (asset.size > 0 && received != asset.size) {
      try {
        tmpFile.deleteSync();
      } catch (_) {}
      throw AppUpdateException(
        '安装包大小校验失败（期望 ${formatBytes(asset.size)}，实际 ${formatBytes(received)}）',
      );
    }

    final actualSha256 = digestSink.events.single.toString().toLowerCase();
    if (expectedSha256 != null && actualSha256 != expectedSha256) {
      try {
        tmpFile.deleteSync();
      } catch (_) {}
      throw const AppUpdateException('安装包 SHA-256 校验未通过，已自动删除');
    }

    final saved = await tmpFile.rename(finalFile.path);
    onProgress?.call(received, received);
    return DownloadedUpdateApk(
      path: saved.path,
      fileName: safeName,
      size: received,
      sha256: actualSha256,
      checksumVerified: expectedSha256 != null,
    );
  }

  static String formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
}
