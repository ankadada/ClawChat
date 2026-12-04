import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../../providers/chat_provider.dart';
import '../../services/skill_service.dart';

class ImportSkillDialog extends StatefulWidget {
  const ImportSkillDialog({super.key, required this.provider});

  final ChatProvider provider;

  @override
  State<ImportSkillDialog> createState() => ImportSkillDialogState();
}

class ImportSkillDialogState extends State<ImportSkillDialog> {
  final TextEditingController _idController = TextEditingController();
  final TextEditingController _contentController = TextEditingController(
    text:
        '---\nname: my-skill\ndescription: 简短描述何时使用此技能\n---\n\n## 步骤\n1. ...\n',
  );
  String? _errorText;
  bool _saving = false;

  @override
  void dispose() {
    _idController.dispose();
    _contentController.dispose();
    super.dispose();
  }

  Future<void> _pickMarkdownFile() async {
    try {
      final result = await FilePicker.pickFiles(
        type: FileType.any,
        withData: true,
      );
      if (result == null || result.files.isEmpty || !mounted) return;
      final picked = result.files.first;
      String? content;
      if (picked.bytes != null && picked.bytes!.isNotEmpty) {
        content = utf8.decode(picked.bytes!, allowMalformed: true);
      } else if (picked.path != null && picked.path!.isNotEmpty) {
        final file = File(picked.path!);
        if (await file.exists()) {
          final bytes = await file.readAsBytes();
          content = utf8.decode(bytes, allowMalformed: true);
        }
      }
      if (!mounted) return;
      if (content == null || content.trim().isEmpty) {
        setState(() => _errorText = '所选文件为空或无法读取，请改用粘贴 SKILL.md 内容。');
        return;
      }
      _contentController.text = content;
      if (_idController.text.trim().isEmpty) {
        final inferred = SkillService.inferIdFromMarkdown(content);
        if (inferred != null) {
          _idController.text = inferred;
        } else {
          final base = picked.name.replaceFirst(RegExp(r'\.[^.]+$'), '');
          final fromName = SkillService.sanitizeId(base);
          if (fromName != null && fromName.toLowerCase() != 'skill') {
            _idController.text = fromName;
          }
        }
      }
      setState(() => _errorText = null);
    } catch (_) {
      if (!mounted) return;
      setState(() => _errorText = '读取文件失败，可直接粘贴 SKILL.md 内容。');
    }
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _errorText = null;
    });
    try {
      final imported = await widget.provider.importSkill(
        id: _idController.text,
        markdownContent: _contentController.text,
      );
      if (mounted) Navigator.pop(context, imported.id);
    } on ArgumentError catch (e) {
      if (!mounted) return;
      setState(() {
        _errorText = e.message?.toString() ?? '技能 ID 或内容无效';
        _saving = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorText = '导入失败：$e';
        _saving = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      title: const Text('导入本地 SKILL.md'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                key: const ValueKey('import-skill-pick-file-button'),
                onPressed: _saving ? null : _pickMarkdownFile,
                icon: const Icon(Icons.upload_file_outlined, size: 18),
                label: const Text('从本地文件读取 .md'),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('import-skill-id-field'),
              controller: _idController,
              decoration: const InputDecoration(
                labelText: 'Skill ID（可留空，默认取头部 name）',
                hintText: 'daily-brief',
              ),
              onChanged: (_) {
                if (_errorText != null) setState(() => _errorText = null);
              },
            ),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('import-skill-content-field'),
              controller: _contentController,
              maxLines: 9,
              style: const TextStyle(
                fontFamily: 'DejaVuSansMono',
                fontSize: 12,
              ),
              decoration: const InputDecoration(
                labelText: 'SKILL.md 内容',
                alignLabelWithHint: true,
              ),
              onChanged: (_) {
                if (_errorText != null) setState(() => _errorText = null);
              },
            ),
            if (_errorText != null) ...[
              const SizedBox(height: 10),
              Text(
                _errorText!,
                key: const ValueKey('import-skill-error-text'),
                style: TextStyle(fontSize: 12, color: cs.error),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('import-skill-save-button'),
          onPressed: _saving ? null : _save,
          child: const Text('保存'),
        ),
      ],
    );
  }
}


class EnvVarEditorDialog extends StatefulWidget {
  const EnvVarEditorDialog({super.key, 
    required this.provider,
    required this.namePattern,
    required this.protectedNames,
    required this.maxCount,
    this.existingKey,
  });

  final ChatProvider provider;
  final String? existingKey;
  final RegExp namePattern;
  final Set<String> protectedNames;
  final int maxCount;

  @override
  State<EnvVarEditorDialog> createState() => EnvVarEditorDialogState();
}

class EnvVarEditorDialogState extends State<EnvVarEditorDialog> {
  late final TextEditingController _keyController;
  final TextEditingController _valueController = TextEditingController();
  bool _obscure = true;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    _keyController = TextEditingController(text: widget.existingKey ?? '');
  }

  @override
  void dispose() {
    _keyController.dispose();
    _valueController.dispose();
    super.dispose();
  }

  void _save() {
    final name = _keyController.text.trim();
    final value = _valueController.text;
    if (name.isEmpty) {
      setState(() => _errorText = '变量名必填');
      return;
    }
    if (name.length > 128 || !widget.namePattern.hasMatch(name)) {
      setState(() => _errorText = '变量名只能包含字母、数字和下划线，且不能以数字开头');
      return;
    }
    final upper = name.toUpperCase();
    if (widget.protectedNames.contains(upper) ||
        upper.startsWith('PROOT_') ||
        upper.startsWith('CLAWCHAT_')) {
      setState(() => _errorText = '$name 为系统保留变量名，不能覆盖');
      return;
    }
    if (value.isEmpty) {
      setState(() => _errorText = '变量值不能为空');
      return;
    }
    if (value.length > 8192 ||
        value.codeUnits.any((u) => u < 0x20 || u == 0x7f)) {
      setState(() => _errorText = '变量值不能包含换行/控制字符，且不超过 8192 字符');
      return;
    }
    final updated = Map<String, String>.from(widget.provider.prefs.envVars);
    if (!updated.containsKey(name) && updated.length >= widget.maxCount) {
      setState(() => _errorText = '环境变量数量已达上限（${widget.maxCount} 个）');
      return;
    }
    updated[name] = value;
    widget.provider.prefs.envVars = updated;
    Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) {
    final isEditing = widget.existingKey != null;
    return AlertDialog(
      title: Text(isEditing ? '更新 ${widget.existingKey}' : '添加环境变量'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              key: const ValueKey('env-var-name-field'),
              controller: _keyController,
              readOnly: isEditing,
              autocorrect: false,
              enableSuggestions: false,
              decoration: const InputDecoration(
                labelText: '变量名',
                hintText: '例如 GITHUB_TOKEN',
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('env-var-value-field'),
              controller: _valueController,
              obscureText: _obscure,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(
                labelText: isEditing ? '新变量值（不显示旧值）' : '变量值',
                suffixIcon: IconButton(
                  tooltip: _obscure ? '显示' : '隐藏',
                  icon: Icon(
                    _obscure
                        ? Icons.visibility_outlined
                        : Icons.visibility_off_outlined,
                    size: 18,
                  ),
                  onPressed: () => setState(() => _obscure = !_obscure),
                ),
              ),
            ),
            if (_errorText != null) ...[
              const SizedBox(height: 8),
              Text(
                _errorText!,
                style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(context).colorScheme.error,
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('env-var-save-button'),
          onPressed: _save,
          child: const Text('保存'),
        ),
      ],
    );
  }
}

