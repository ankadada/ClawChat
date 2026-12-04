part of '../../model_api_settings_screen.dart';

class _MultiModelPickerDialog extends StatefulWidget {
  const _MultiModelPickerDialog({
    required this.initialSelected,
    required this.initialAvailable,
    required this.apiFormat,
    required this.apiKey,
    required this.baseUrl,
    required this.modelFetcher,
    required this.onCatalogFetched,
    this.title = '选择该代理下的模型',
    this.singleSelect = false,
    this.allowEmpty = false,
  });

  final List<String> initialSelected;
  final List<String> initialAvailable;
  final String apiFormat;
  final String apiKey;
  final String baseUrl;
  final ModelListFetcher modelFetcher;
  final ValueChanged<List<String>> onCatalogFetched;
  final String title;
  final bool singleSelect;
  final bool allowEmpty;

  @override
  State<_MultiModelPickerDialog> createState() =>
      _MultiModelPickerDialogState();
}

class _MultiModelPickerDialogState extends State<_MultiModelPickerDialog> {
  final _searchController = TextEditingController();
  final _customController = TextEditingController();
  late List<String> _selectedOrder;
  late Set<String> _selectedSet;
  late List<String> _catalog;
  bool _fetching = false;
  String? _fetchError;

  @override
  void initState() {
    super.initState();
    _selectedOrder = List<String>.from(widget.initialSelected);
    _selectedSet = _selectedOrder.toSet();
    _catalog = List<String>.from(widget.initialAvailable);
    if (_catalog.isEmpty && widget.apiKey.isNotEmpty) {
      unawaited(_fetchCatalog());
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    _customController.dispose();
    super.dispose();
  }

  Future<void> _fetchCatalog() async {
    if (_fetching) return;
    if (widget.apiKey.isEmpty &&
        widget.apiFormat != ProviderProfile.anthropicFormat) {
      setState(() => _fetchError = AppStrings.apiKeyRequiredToUse);
      return;
    }
    setState(() {
      _fetching = true;
      _fetchError = null;
    });
    try {
      final fetched = await widget.modelFetcher(
        apiFormat: widget.apiFormat,
        apiKey: widget.apiKey,
        baseUrl: widget.baseUrl.isNotEmpty ? widget.baseUrl : null,
      );
      if (!mounted) return;
      final dedup = ProviderProfile.normalizeSavedModels(fetched);
      setState(() {
        _catalog = dedup;
        _fetching = false;
      });
      widget.onCatalogFetched(dedup);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _fetching = false;
        _fetchError = '拉取模型列表失败，可直接手动输入模型 ID 添加';
      });
    }
  }

  void _toggleModel(String model) {
    if (widget.singleSelect) {
      Navigator.pop(context, [model]);
      return;
    }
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
    if (widget.singleSelect) {
      Navigator.pop(context, [id]);
      return;
    }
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

  @override
  Widget build(BuildContext context) {
    final query = _searchController.text.trim().toLowerCase();
    final combined = ProviderProfile.normalizeSavedModels([
      ..._selectedOrder,
      ..._catalog,
    ]);
    final filtered = query.isEmpty
        ? combined
        : combined.where((m) => m.toLowerCase().contains(query)).toList();

    return AlertDialog(
      title: Row(
        children: [
          Expanded(
            child: Text(
              widget.title,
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
            onPressed: _fetching ? null : _fetchCatalog,
          ),
        ],
      ),
      content: SizedBox(
        width: 440,
        height: 420,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              key: const ValueKey('multi-model-search-input'),
              controller: _searchController,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                isDense: true,
                hintText: '搜索模型名（如 claude / gpt / gemini）',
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
                    key: const ValueKey('multi-model-custom-input'),
                    controller: _customController,
                    textInputAction: TextInputAction.done,
                    onSubmitted: (_) => _addCustomModel(),
                    decoration: const InputDecoration(
                      isDense: true,
                      hintText: '手动添加自定义模型 ID',
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                IconButton.filledTonal(
                  key: const ValueKey('multi-model-custom-add'),
                  tooltip: '添加模型',
                  onPressed: _addCustomModel,
                  icon: const Icon(Icons.add_rounded, size: 18),
                ),
              ],
            ),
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
                        if (widget.singleSelect) {
                          return ListTile(
                            dense: true,
                            contentPadding:
                                const EdgeInsets.symmetric(horizontal: 6),
                            leading: Icon(
                              checked
                                  ? Icons.radio_button_checked_rounded
                                  : Icons.radio_button_unchecked_rounded,
                              size: 20,
                              color: checked
                                  ? Theme.of(context).colorScheme.primary
                                  : Theme.of(context)
                                      .colorScheme
                                      .onSurfaceVariant,
                            ),
                            title: Text(
                              model,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 13),
                            ),
                            onTap: () => _toggleModel(model),
                          );
                        }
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
                          onChanged: (_) => _toggleModel(model),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
      actions: [
        if (widget.singleSelect && widget.allowEmpty && _selectedOrder.isNotEmpty)
          TextButton(
            key: const ValueKey('multi-model-clear-button'),
            onPressed: () => Navigator.pop(context, const <String>[]),
            child: const Text('清空'),
          ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text(AppStrings.cancel),
        ),
        if (!widget.singleSelect)
          FilledButton(
            key: const ValueKey('multi-model-confirm-button'),
            onPressed: (!widget.allowEmpty && _selectedOrder.isEmpty)
                ? null
                : () => Navigator.pop(context, _selectedOrder),
            child: Text('确定（已选 ${_selectedOrder.length}）'),
          ),
      ],
    );
  }
}

