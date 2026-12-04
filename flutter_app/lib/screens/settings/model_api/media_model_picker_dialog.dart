part of '../../model_api_settings_screen.dart';

enum _MediaKind {
  image,
  tts,
  stt,
  video;

  String get title => switch (this) {
        _MediaKind.image => '选择图像生成模型',
        _MediaKind.tts => '选择语音合成 (TTS) 模型',
        _MediaKind.stt => '选择语音转写 (STT) 模型',
        _MediaKind.video => '选择视频生成模型',
      };

  String get hint => switch (this) {
        _MediaKind.image => '如 gpt-image-2 / gemini-3-pro-image / seedream',
        _MediaKind.tts => '如 qwen-audio-3.1-tts-plus / eleven_multilingual_v2',
        _MediaKind.stt => '如 elevenlabs/scribe_v2 / whisper-1',
        _MediaKind.video => '如 doubao-seedance / minimax-h3 / wan-3.0',
      };

  bool matchesCategory(String modelId) {
    final lower = modelId.toLowerCase();
    return switch (this) {
      _MediaKind.image => RegExp(
          r'image|banana|seedream|dall|flux|imagen|ideogram|midjourney|kolors',
        ).hasMatch(lower),
      _MediaKind.tts =>
        RegExp(r'tts|eleven|speech|audio|voice').hasMatch(lower) &&
            !lower.contains('scribe') &&
            !lower.contains('whisper'),
      _MediaKind.stt =>
        RegExp(r'scribe|whisper|stt|transcrib|asr').hasMatch(lower),
      _MediaKind.video => RegExp(
          r'video|seedance|minimax-h|wan-|wan_|wan\.|sora|veo|kling|runway|luma|hailuo',
        ).hasMatch(lower),
    };
  }
}

class _MediaModelPickerDialog extends StatefulWidget {
  final _MediaKind kind;
  final List<String> initialSelected;
  final List<String> initialCatalog;
  final Future<List<String>> Function() fetchCatalog;

  const _MediaModelPickerDialog({
    required this.kind,
    required this.initialSelected,
    required this.initialCatalog,
    required this.fetchCatalog,
  });

  @override
  State<_MediaModelPickerDialog> createState() =>
      _MediaModelPickerDialogState();
}

class _MediaModelPickerDialogState extends State<_MediaModelPickerDialog> {
  final _searchController = TextEditingController();
  final _customController = TextEditingController();
  late List<String> _catalog;
  late List<String> _selectedOrder;
  late Set<String> _selectedSet;
  bool _recommendedOnly = true;
  bool _fetching = false;
  String? _fetchError;

  @override
  void initState() {
    super.initState();
    _selectedOrder = ProviderProfile.normalizeSavedModels(
      widget.initialSelected,
    );
    _selectedSet = _selectedOrder.toSet();
    _catalog = List<String>.from(widget.initialCatalog);
    if (_catalog.isEmpty) {
      unawaited(_loadCatalog());
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    _customController.dispose();
    super.dispose();
  }

  Future<void> _loadCatalog() async {
    if (_fetching) return;
    setState(() {
      _fetching = true;
      _fetchError = null;
    });
    try {
      final fetched = await widget.fetchCatalog();
      if (!mounted) return;
      setState(() {
        _catalog = List<String>.from(fetched);
        _fetching = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _fetching = false;
        _fetchError = '拉取失败，可直接手动添加模型 ID';
      });
    }
  }

  void _toggleModel(String model) {
    setState(() {
      if (_selectedSet.contains(model)) {
        _selectedSet.remove(model);
        _selectedOrder.remove(model);
      } else {
        _selectedSet.add(model);
        _selectedOrder.add(model);
      }
    });
  }

  void _addCustomModel() {
    final id = _customController.text.trim();
    if (id.isEmpty) return;
    setState(() {
      if (_selectedSet.add(id)) {
        _selectedOrder.add(id);
      }
      if (!_catalog.contains(id)) {
        _catalog.insert(0, id);
      }
      _customController.clear();
    });
  }

  void _confirm() {
    final pendingCustom = _customController.text.trim();
    final result = List<String>.from(_selectedOrder);
    if (pendingCustom.isNotEmpty && !result.contains(pendingCustom)) {
      result.add(pendingCustom);
    }
    Navigator.pop(
      context,
      (models: result, catalog: _catalog),
    );
  }

  @override
  Widget build(BuildContext context) {
    final query = _searchController.text.trim().toLowerCase();
    final recommended = _catalog
        .where((m) => widget.kind.matchesCategory(m))
        .toList(growable: false);
    final baseList = (_recommendedOnly && recommended.isNotEmpty)
        ? ProviderProfile.normalizeSavedModels([
            ..._selectedOrder,
            ...recommended,
          ])
        : ProviderProfile.normalizeSavedModels([
            ..._selectedOrder,
            ..._catalog,
          ]);
    final filtered = query.isEmpty
        ? baseList
        : baseList.where((m) => m.toLowerCase().contains(query)).toList();

    return AlertDialog(
      title: Row(
        children: [
          Expanded(
            child: Text(
              widget.kind.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          IconButton(
            tooltip: '拉取代理模型列表',
            icon: _fetching
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh_rounded, size: 20),
            onPressed: _fetching ? null : _loadCatalog,
          ),
        ],
      ),
      content: SizedBox(
        width: 440,
        height: 430,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              key: const ValueKey('media-model-search-input'),
              controller: _searchController,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                isDense: true,
                hintText: '搜索代理返回的模型...',
                prefixIcon: const Icon(Icons.search_rounded, size: 18),
                suffixIcon: _searchController.text.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.clear_rounded, size: 16),
                        onPressed: () {
                          _searchController.clear();
                          setState(() {});
                        },
                      ),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('media-model-custom-input'),
                    controller: _customController,
                    textInputAction: TextInputAction.done,
                    onSubmitted: (_) => _addCustomModel(),
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: '手动添加（${widget.kind.hint}）',
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                IconButton.filledTonal(
                  key: const ValueKey('media-model-custom-add'),
                  tooltip: '添加模型',
                  onPressed: _addCustomModel,
                  icon: const Icon(Icons.add_rounded, size: 18),
                ),
              ],
            ),
            if (recommended.isNotEmpty) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                children: [
                  ChoiceChip(
                    label: Text('推荐分类 (${recommended.length})'),
                    selected: _recommendedOnly,
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) => setState(() => _recommendedOnly = true),
                  ),
                  ChoiceChip(
                    label: Text('全部模型 (${_catalog.length})'),
                    selected: !_recommendedOnly,
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) => setState(() => _recommendedOnly = false),
                  ),
                ],
              ),
            ],
            if (_fetchError != null) ...[
              const SizedBox(height: 6),
              Text(
                _fetchError!,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.error,
                    ),
              ),
            ],
            const SizedBox(height: 8),
            Expanded(
              child: filtered.isEmpty
                  ? Center(
                      child: Text(
                        _fetching ? '正在拉取模型列表...' : '暂无匹配模型，可在上方手动添加',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    )
                  : ListView.builder(
                      itemCount: filtered.length,
                      itemBuilder: (_, index) {
                        final model = filtered[index];
                        final checked = _selectedSet.contains(model);
                        final orderIndex = _selectedOrder.indexOf(model);
                        return CheckboxListTile(
                          dense: true,
                          contentPadding:
                              const EdgeInsets.symmetric(horizontal: 4),
                          controlAffinity: ListTileControlAffinity.leading,
                          value: checked,
                          title: Text(
                            model,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 13),
                          ),
                          subtitle: orderIndex == 0
                              ? Text(
                                  '默认首选',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color:
                                        Theme.of(context).colorScheme.primary,
                                  ),
                                )
                              : orderIndex > 0
                                  ? Text(
                                      '备选 #$orderIndex（失败自动回退）',
                                      style: const TextStyle(fontSize: 11),
                                    )
                                  : null,
                          onChanged: (_) => _toggleModel(model),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text(AppStrings.cancel),
        ),
        FilledButton(
          key: const ValueKey('media-model-confirm-button'),
          onPressed: _confirm,
          child: Text('确定（已选 ${_selectedOrder.length}）'),
        ),
      ],
    );
  }
}
