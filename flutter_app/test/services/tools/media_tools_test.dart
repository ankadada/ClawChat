import 'dart:convert';
import 'dart:io';

import 'package:clawchat/models/provider_profile.dart';
import 'package:clawchat/services/preferences_service.dart';
import 'package:clawchat/services/tool_result_images.dart';
import 'package:clawchat/services/tools/media_tools.dart';
import 'package:clawchat/services/tools/tool_registry.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _secureStorageChannel =
    MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

final _samplePngBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8AARAAE/AP/'
  'CoKpBwAAAABJRU5ErkJggg==',
);

Future<PreferencesService> _buildPrefs({
  String imageModel = 'gpt-image-2',
  String ttsModel = 'qwen/qwen-audio-3.1-tts-plus',
  String sttModel = 'elevenlabs/scribe_v2',
  String videoModel = 'doubao-seedance-2-0-260128',
}) async {
  SharedPreferences.setMockInitialValues({});
  PreferencesService.resetForTesting();
  final prefs = PreferencesService();
  await prefs.init();
  await prefs.updateActiveProfile(
    prefs.activeProfile.copyWith(
      apiFormat: ProviderProfile.openaiFormat,
      baseUrl: 'https://proxy.corp.test/v1',
      apiKey: 'sk-media-secret-777',
      model: 'deepseek-chat',
    ),
  );
  prefs.imageGenModel = imageModel;
  prefs.ttsModel = ttsModel;
  prefs.sttModel = sttModel;
  prefs.videoGenModel = videoModel;
  return prefs;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tempRootfs;

  setUp(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_secureStorageChannel, (call) async => null);
    tempRootfs = await Directory.systemTemp.createTemp('clawchat_media_test_');
    await Directory('${tempRootfs.path}/root/workspace')
        .create(recursive: true);
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_secureStorageChannel, null);
    if (tempRootfs.existsSync()) {
      await tempRootfs.delete(recursive: true);
    }
  });

  group('ImageGenTool', () {
    test('uses /v1/images/generations for gpt-image models and saves PNG',
        () async {
      final prefs = await _buildPrefs(imageModel: 'gpt-image-2');
      Uri? capturedUri;
      Map<String, dynamic>? capturedBody;

      final client = MockClient((req) async {
        capturedUri = req.url;
        capturedBody = jsonDecode(req.body) as Map<String, dynamic>;
        expect(req.headers['Authorization'], 'Bearer sk-media-secret-777');
        return http.Response(
          jsonEncode({
            'data': [
              {
                'b64_json': base64Encode(_samplePngBytes),
                'revised_prompt': 'A sunny seaside lighthouse',
              }
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

      final tool = ImageGenTool(
        prefs,
        httpClient: client,
        rootfsDirProvider: () async => tempRootfs.path,
      );
      final result = await tool.execute({
        'prompt': 'draw a lighthouse',
        'size': '1024x1024',
      });

      expect(
        capturedUri.toString(),
        'https://proxy.corp.test/v1/images/generations',
      );
      expect(capturedBody?['model'], 'gpt-image-2');
      expect(result, contains('/root/workspace/generated/img_'));
      expect(result, contains('.png'));
      expect(result, contains('sunny seaside lighthouse'));

      // Output path must be automatically picked up by ToolResultImageResolver.
      final extracted = extractToolResultImages(result);
      expect(extracted, hasLength(1));
      expect(extracted.single.kind, ToolResultImageKind.path);
      final savedHostFile = File('${tempRootfs.path}${extracted.single.value}');
      expect(savedHostFile.existsSync(), isTrue);
      expect(savedHostFile.readAsBytesSync(), _samplePngBytes);
    });

    test('prefers /v1/chat/completions for gemini / nano-banana image models',
        () async {
      final prefs = await _buildPrefs(imageModel: 'gemini-3-pro-image');
      final requestedPaths = <String>[];

      final client = MockClient((req) async {
        requestedPaths.add(req.url.path);
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        expect(body['modalities'], ['image', 'text']);
        return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {
                  'content': 'Generated your cat portrait.',
                  'images': [
                    {
                      'type': 'image_url',
                      'image_url': {
                        'url':
                            'data:image/png;base64,${base64Encode(_samplePngBytes)}',
                      },
                    }
                  ],
                },
              }
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

      final tool = ImageGenTool(
        prefs,
        httpClient: client,
        rootfsDirProvider: () async => tempRootfs.path,
      );
      final result = await tool.execute({'prompt': 'a watercolor cat'});
      expect(requestedPaths, ['/v1/chat/completions']);
      expect(result, contains('/root/workspace/generated/img_'));
      expect(result, contains('Generated your cat portrait.'));
    });

    test('blocks path traversal and redacts API key on HTTP errors', () async {
      final prefs = await _buildPrefs(imageModel: 'gpt-image-2');
      final client = MockClient((req) async {
        return http.Response(
          'Upstream error with sk-media-secret-777 leaked',
          500,
        );
      });

      final tool = ImageGenTool(
        prefs,
        httpClient: client,
        rootfsDirProvider: () async => tempRootfs.path,
      );
      final err = await tool.execute({'prompt': 'test'});
      expect(err, startsWith('Error:'));
      expect(err, isNot(contains('sk-media-secret-777')));

      final okClient = MockClient((req) async => http.Response(
            jsonEncode({
              'data': [
                {'b64_json': base64Encode(_samplePngBytes)}
              ],
            }),
            200,
          ));
      final traversalTool = ImageGenTool(
        prefs,
        httpClient: okClient,
        rootfsDirProvider: () async => tempRootfs.path,
      );
      final traversalRes = await traversalTool.execute({
        'prompt': 'test',
        'output_path': '/root/workspace/../../etc/evil.png',
      });
      expect(traversalRes, contains('路径不合法'));
    });
  });

  group('TextToSpeechTool & TranscribeAudioTool', () {
    test('synthesizes audio via /v1/audio/speech and saves file', () async {
      final prefs = await _buildPrefs();
      final fakeMp3 = <int>[0x49, 0x44, 0x33, 0x03, 0x00, 0x00, 0x00, 0x01];
      Uri? capturedUri;

      final client = MockClient((req) async {
        capturedUri = req.url;
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        expect(body['model'], 'qwen/qwen-audio-3.1-tts-plus');
        expect(body['input'], '你好世界');
        return http.Response.bytes(
          fakeMp3,
          200,
          headers: {'content-type': 'audio/mpeg'},
        );
      });

      final tool = TextToSpeechTool(
        prefs,
        httpClient: client,
        rootfsDirProvider: () async => tempRootfs.path,
      );
      final res = await tool.execute({'text': '你好世界'});
      expect(capturedUri.toString(), 'https://proxy.corp.test/v1/audio/speech');
      expect(res, contains('/root/workspace/generated/tts_'));
      expect(res, contains('.mp3'));
    });

    test('transcribes workspace audio via multipart /v1/audio/transcriptions',
        () async {
      final prefs = await _buildPrefs();
      final sampleFile =
          File('${tempRootfs.path}/root/workspace/voice_note.mp3');
      await sampleFile.writeAsBytes([1, 2, 3, 4, 5]);

      String? capturedPath;
      String? capturedContentType;
      final client = MockClient((req) async {
        capturedPath = req.url.path;
        capturedContentType = req.headers['content-type'];
        expect(req.body, contains('elevenlabs/scribe_v2'));
        expect(req.body, contains('voice_note.mp3'));
        return http.Response(
          jsonEncode({'text': '明天上午十点开项目评审会'}),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

      final tool = TranscribeAudioTool(
        prefs,
        httpClient: client,
        rootfsDirProvider: () async => tempRootfs.path,
      );
      final res = await tool.execute({
        'file_path': '/root/workspace/voice_note.mp3',
        'language': 'zh',
      });
      expect(capturedPath, '/v1/audio/transcriptions');
      expect(capturedContentType, contains('multipart/form-data'));
      expect(res, contains('明天上午十点开项目评审会'));

      // Traversal rejected.
      final bad = await tool.execute({'file_path': '/etc/passwd'});
      expect(bad, contains('路径不合法'));
    });
  });

  group('VideoGenTool', () {
    test('submits /v1/videos, polls to completion, and downloads MP4',
        () async {
      final prefs = await _buildPrefs();
      var pollCount = 0;
      final fakeMp4 = <int>[0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70];

      final client = MockClient((req) async {
        if (req.method == 'POST' && req.url.path == '/v1/videos') {
          return http.Response(
            jsonEncode({'id': 'vid_42', 'status': 'queued'}),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (req.method == 'GET' && req.url.path == '/v1/videos/vid_42') {
          pollCount++;
          return http.Response(
            jsonEncode({
              'id': 'vid_42',
              'status': pollCount >= 2 ? 'completed' : 'in_progress',
              'progress': pollCount >= 2 ? 100 : 40,
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (req.method == 'GET' && req.url.path == '/v1/videos/vid_42/content') {
          return http.Response.bytes(
            fakeMp4,
            200,
            headers: {'content-type': 'video/mp4'},
          );
        }
        return http.Response('not found', 404);
      });

      final tool = VideoGenTool(
        prefs,
        httpClient: client,
        rootfsDirProvider: () async => tempRootfs.path,
        pollInterval: const Duration(milliseconds: 5),
      );
      final res = await tool.execute({
        'prompt': 'sunset over ocean waves',
        'seconds': 5,
      });

      expect(pollCount, 2);
      expect(res, contains('/root/workspace/generated/video_'));
      expect(res, contains('.mp4'));
      expect(res, contains('vid_42'));
    });

    test('aborts video polling cleanly when cancelled', () async {
      final prefs = await _buildPrefs();
      final client = MockClient((req) async {
        if (req.method == 'POST') {
          return http.Response(
            jsonEncode({'id': 'vid_cancel', 'status': 'in_progress'}),
            200,
          );
        }
        return http.Response(
          jsonEncode({'id': 'vid_cancel', 'status': 'in_progress'}),
          200,
        );
      });

      final tool = VideoGenTool(
        prefs,
        httpClient: client,
        rootfsDirProvider: () async => tempRootfs.path,
        pollInterval: const Duration(seconds: 10),
      );
      final signal = ToolCancellationSignal();
      Future<void>.delayed(const Duration(milliseconds: 20), signal.cancel);

      await expectLater(
        () => tool.executeResultWithOperationAndCancellation(
          const {'prompt': 'slow render'},
          operationId: 'op-cancel',
          cancellationSignal: signal,
        ),
        throwsA(isA<ToolExecutionCancelledException>()),
      );
    });
  });

  test('ToolRegistry hides media tools until configured in PreferencesService',
      () async {
    final prefs = await _buildPrefs(
      imageModel: '',
      ttsModel: '',
      sttModel: '',
      videoModel: '',
    );
    final registry = ToolRegistry.withDefaults(prefs: prefs);
    expect(registry.availableTools, isNot(contains('generate_image')));
    expect(registry.availableTools, isNot(contains('text_to_speech')));
    expect(registry.availableTools, isNot(contains('transcribe_audio')));
    expect(registry.availableTools, isNot(contains('generate_video')));

    prefs.imageGenModel = 'gpt-image-2';
    prefs.ttsModel = 'elevenlabs/eleven_v3';
    prefs.sttModel = 'elevenlabs/scribe_v2';
    prefs.videoGenModel = 'alibaba/wan-3.0';

    expect(
      registry.availableTools,
      containsAll([
        'generate_image',
        'text_to_speech',
        'transcribe_audio',
        'generate_video',
      ]),
    );
  });
}
