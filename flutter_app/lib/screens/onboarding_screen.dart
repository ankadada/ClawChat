import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app.dart';
import '../constants.dart';
import '../models/setup_state.dart';
import '../providers/chat_provider.dart';
import '../services/bootstrap_service.dart';
import '../services/preferences_service.dart';

class _ProviderPreset {
  final String name;
  final String apiFormat;
  final String baseUrl;
  final String defaultModel;

  const _ProviderPreset({
    required this.name,
    required this.apiFormat,
    required this.baseUrl,
    required this.defaultModel,
  });
}

const _presets = [
  _ProviderPreset(
    name: 'Anthropic Claude',
    apiFormat: 'anthropic',
    baseUrl: 'https://api.anthropic.com',
    defaultModel: AppConstants.defaultModel,
  ),
  _ProviderPreset(
    name: 'OpenAI',
    apiFormat: 'openai',
    baseUrl: 'https://api.openai.com/v1',
    defaultModel: 'gpt-4o',
  ),
  _ProviderPreset(
    name: 'DeepSeek',
    apiFormat: 'openai',
    baseUrl: 'https://api.deepseek.com/v1',
    defaultModel: 'deepseek-chat',
  ),
  _ProviderPreset(
    name: 'OpenRouter',
    apiFormat: 'openai',
    baseUrl: 'https://openrouter.ai/api/v1',
    defaultModel: 'anthropic/claude-sonnet-4',
  ),
];

/// Streamlined 2-step pocket-agent onboarding:
/// 1) Alpine Linux PRoot sandbox bootstrap (one tap, skippable if already ready)
/// 2) Bring Your Own Model API Key configuration
class OnboardingScreen extends StatefulWidget {
  const OnboardingScreen({
    super.key,
    this.initiallyBootstrapped = false,
  });

  final bool initiallyBootstrapped;

  @override
  State<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends State<OnboardingScreen> {
  final BootstrapService _bootstrap = BootstrapService();
  final _apiKeyController = TextEditingController();
  final _baseUrlController = TextEditingController();
  final _modelController = TextEditingController();

  late int _step;
  bool _bootstrapped = false;
  bool _installingLinux = false;
  SetupState _setupState = const SetupState();
  int _selectedPreset = 0;
  bool _obscureKey = true;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _bootstrapped = widget.initiallyBootstrapped;
    _step = _bootstrapped ? 1 : 0;
    _applyPreset(0);
  }

  void _applyPreset(int index) {
    _selectedPreset = index;
    final preset = _presets[index];
    _baseUrlController.text = preset.baseUrl;
    _modelController.text = preset.defaultModel;
  }

  @override
  void dispose() {
    _apiKeyController.dispose();
    _baseUrlController.dispose();
    _modelController.dispose();
    super.dispose();
  }

  Future<void> _installLinux() async {
    if (_installingLinux) return;
    setState(() {
      _installingLinux = true;
      _setupState = const SetupState(
        step: SetupStep.downloadingRootfs,
        message: '正在准备 Alpine Linux 运行环境...',
      );
    });

    await _bootstrap.runFullSetup(
      onProgress: (state) {
        if (!mounted) return;
        setState(() => _setupState = state);
      },
    );

    if (!mounted) return;
    final ok = _setupState.step == SetupStep.complete;
    setState(() {
      _installingLinux = false;
      _bootstrapped = ok;
      if (ok) _step = 1;
    });
  }

  Future<void> _finish({bool skipKey = false}) async {
    if (_saving) return;
    setState(() => _saving = true);

    final prefs = PreferencesService();
    await prefs.init();

    if (!skipKey) {
      final apiKey = _apiKeyController.text.trim();
      final preset = _presets[_selectedPreset];
      final updated = prefs.activeProfile.copyWith(
        name: preset.name,
        apiFormat: preset.apiFormat,
        baseUrl: _baseUrlController.text.trim(),
        model: _modelController.text.trim().isEmpty
            ? preset.defaultModel
            : _modelController.text.trim(),
        apiKey: apiKey,
      );
      await prefs.updateActiveProfile(updated);
      if (mounted) {
        await context.read<ChatProvider>().switchProfile(updated.id);
      }
    }

    prefs.setupComplete = true;
    if (!mounted) return;
    Navigator.of(context).pushReplacement(
      MaterialPageRoute(builder: (_) => const ResponsiveHomeShell()),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 28),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 44,
                        height: 44,
                        decoration: BoxDecoration(
                          color: cs.primary.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: Icon(
                          Icons.terminal_rounded,
                          color: cs.primary,
                          size: 24,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'ClawChat',
                            style: Theme.of(context)
                                .textTheme
                                .titleLarge
                                ?.copyWith(fontWeight: FontWeight.w700),
                          ),
                          Text(
                            '手机本地 AI Agent 客户端',
                            style: Theme.of(context)
                                .textTheme
                                .bodySmall
                                ?.copyWith(color: AppColors.mutedText),
                          ),
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: 28),
                  if (_step == 0) _buildLinuxStep(cs) else _buildModelStep(cs),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildLinuxStep(ColorScheme cs) {
    final hasError = _setupState.step == SetupStep.error;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '1 / 2 · 初始化本地 Alpine Linux',
              style: Theme.of(context)
                  .textTheme
                  .titleMedium
                  ?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            Text(
              '在手机内构建隔离的 Alpine Linux 沙箱（PRoot），让 Agent 可以安全运行脚本、管理工作区文件和执行终端命令。',
              style: Theme.of(context)
                  .textTheme
                  .bodyMedium
                  ?.copyWith(color: AppColors.mutedText, height: 1.45),
            ),
            const SizedBox(height: 20),
            if (_installingLinux) ...[
              LinearProgressIndicator(
                value: _setupState.progress > 0 ? _setupState.progress : null,
                borderRadius: BorderRadius.circular(8),
              ),
              const SizedBox(height: 10),
              Text(
                _setupState.message.isNotEmpty
                    ? _setupState.message
                    : '正在下载并解压 Alpine minirootfs...',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 16),
            ],
            if (hasError) ...[
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: AppColors.statusRed.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(AppRadii.s),
                ),
                child: Text(
                  '初始化失败：${_setupState.error ?? '请检查网络与存储空间'}',
                  style: const TextStyle(
                    color: AppColors.statusRed,
                    fontSize: 13,
                  ),
                ),
              ),
              const SizedBox(height: 14),
            ],
            FilledButton.icon(
              onPressed: _installingLinux ? null : _installLinux,
              icon: const Icon(Icons.download_rounded),
              label: Text(hasError ? '重试初始化' : '一键安装 Alpine 环境'),
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 14),
              ),
            ),
            const SizedBox(height: 8),
            TextButton(
              onPressed: _installingLinux ? null : () => setState(() => _step = 1),
              child: const Text('稍后配置，先进入下一步'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildModelStep(ColorScheme cs) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '2 / 2 · 连接你的 AI 模型（BYOM）',
              style: Theme.of(context)
                  .textTheme
                  .titleMedium
                  ?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            Text(
              'API Key 仅加密保存在你的本机设备中，请求直连你选择的模型服务商。',
              style: Theme.of(context)
                  .textTheme
                  .bodySmall
                  ?.copyWith(color: AppColors.mutedText),
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (var i = 0; i < _presets.length; i++)
                  ChoiceChip(
                    label: Text(_presets[i].name),
                    selected: _selectedPreset == i,
                    onSelected: (_) => setState(() => _applyPreset(i)),
                  ),
              ],
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _apiKeyController,
              obscureText: _obscureKey,
              decoration: InputDecoration(
                labelText: 'API Key',
                hintText: 'sk-...',
                suffixIcon: IconButton(
                  icon: Icon(
                    _obscureKey ? Icons.visibility_off : Icons.visibility,
                  ),
                  onPressed: () => setState(() => _obscureKey = !_obscureKey),
                ),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _baseUrlController,
              decoration: const InputDecoration(labelText: 'Base URL'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _modelController,
              decoration: const InputDecoration(labelText: '默认模型'),
            ),
            const SizedBox(height: 20),
            FilledButton(
              onPressed: _saving ? null : () => _finish(skipKey: false),
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 14),
              ),
              child: Text(_saving ? '保存中...' : '开始使用 ClawChat'),
            ),
            const SizedBox(height: 6),
            TextButton(
              onPressed: _saving ? null : () => _finish(skipKey: true),
              child: const Text('暂不填写，先逛逛'),
            ),
          ],
        ),
      ),
    );
  }
}
