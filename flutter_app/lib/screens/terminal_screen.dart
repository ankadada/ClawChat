import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_pty/flutter_pty.dart';
import 'package:xterm/xterm.dart';
import 'package:url_launcher/url_launcher.dart';
import '../services/native_bridge.dart';
import '../services/preferences_service.dart';
import '../services/terminal_service.dart';
import '../l10n/app_strings.dart';
import '../widgets/smooth_page_transitions.dart';
import 'browser_screen.dart';

class TerminalScreen extends StatefulWidget {
  const TerminalScreen({super.key});

  static final _ansiEscapeRegex = RegExp(r'\x1B\[[0-9;?]*[ -/]*[@-~]');
  static final _loopbackUrlRegex = RegExp(
    r'''https?://(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1\]):(\d{2,5})(?:/[^\s<>\[\]"'\)\x00-\x1f]*)?''',
    caseSensitive: false,
  );

  /// Extracts loopback dev-server URLs (`localhost`, `127.0.0.1`, `0.0.0.0`,
  /// `[::1]`) from raw PTY terminal output, stripping ANSI codes and
  /// normalizing `0.0.0.0`/`[::1]` to `127.0.0.1` so WebView can open them.
  @visibleForTesting
  static List<String> extractLoopbackUrls(String raw) {
    if (raw.isEmpty) return const [];
    final cleaned = raw
        .replaceAll(_ansiEscapeRegex, '')
        .replaceAll(RegExp(r'[│┤├┬┴┼╮╯╰╭─╌╴╶┌┐└┘◇◆]+'), ' ');
    final seen = <String>{};
    final result = <String>[];
    for (final match in _loopbackUrlRegex.allMatches(cleaned)) {
      var candidate = match.group(0) ?? '';
      candidate = candidate.replaceAll(RegExp(r'[.,;:!?\]\)]+$'), '');
      if (candidate.isEmpty) continue;
      final normalized = candidate
          .replaceFirst(
            RegExp(r'://0\.0\.0\.0:', caseSensitive: false),
            '://127.0.0.1:',
          )
          .replaceFirst(
            RegExp(r'://\[::1\]:', caseSensitive: false),
            '://127.0.0.1:',
          );
      if (seen.add(normalized)) {
        result.add(normalized);
      }
    }
    return result;
  }

  @override
  State<TerminalScreen> createState() => _TerminalScreenState();
}

class _TerminalScreenState extends State<TerminalScreen> {
  late final Terminal _terminal;
  late final TerminalController _controller;
  Pty? _pty;
  StreamSubscription<List<int>>? _ptySubscription;
  bool _loading = true;
  String? _error;
  final _ctrlNotifier = ValueNotifier<bool>(false);
  final _altNotifier = ValueNotifier<bool>(false);
  final _screenshotKey = GlobalKey();
  final _prefs = PreferencesService();
  double? _terminalFontSizeOverride;
  bool _scheduledPostTransitionStart = false;
  final List<String> _detectedDevUrls = [];
  String _ptyTailBuffer = '';
  static final _anyUrlRegex = RegExp(r'https?://[^\s<>\[\]"' "'" r'\)]+');

  /// Box-drawing and other TUI characters that break URLs when copied
  static final _boxDrawing = RegExp(r'[│┤├┬┴┼╮╯╰╭─╌╴╶┌┐└┘◇◆]+');

  static const _fontFallback = [
    'monospace',
    'Noto Sans Mono',
    'Noto Sans Mono CJK SC',
    'Noto Sans Mono CJK TC',
    'Noto Sans Mono CJK JP',
    'Noto Color Emoji',
    'Noto Sans Symbols',
    'Noto Sans Symbols 2',
    'sans-serif',
  ];

  @override
  void initState() {
    super.initState();
    _terminal = Terminal(maxLines: 10000);
    _controller = TerminalController();
    _loadTerminalPreferences();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_scheduledPostTransitionStart) return;
    _scheduledPostTransitionStart = true;
    // Defer PTY and foreground service startup until the page push transition
    // completes so the slide animation stays at 120fps and TerminalView has
    // settled to its real screen dimensions before PRoot launches.
    runAfterRouteTransition(context, () {
      if (!mounted) return;
      NativeBridge.startTerminalService().catchError((_) => false);
      _startPty();
    });
  }

  Future<void> _loadTerminalPreferences() async {
    await _prefs.init();
    if (!mounted) return;
    setState(() => _terminalFontSizeOverride = _prefs.terminalFontSize);
  }

  double _adaptiveTerminalFontSize(double width) {
    if (width >= 920) return 16;
    if (width >= 700) return 14.5;
    return 13;
  }

  double _effectiveTerminalFontSize(double width) {
    return _terminalFontSizeOverride ?? _adaptiveTerminalFontSize(width);
  }

  Future<void> _startPty() async {
    _pty?.kill();
    _pty = null;
    try {
      // Historical direct path: service/filesystem setup is best effort and
      // never an admission gate before the real PRoot PTY is launched.
      try {
        await NativeBridge.setupDirs();
      } catch (_) {
        // Directories may already exist.
      }
      try {
        await NativeBridge.writeResolv();
      } catch (_) {
        // resolv.conf may already be configured.
      }
      try {
        final filesDir = await NativeBridge.getFilesDir();
        const resolvContent = 'nameserver 8.8.8.8\nnameserver 8.8.4.4\n';
        final resolvFile = File('$filesDir/config/resolv.conf');
        if (!resolvFile.existsSync()) {
          Directory('$filesDir/config').createSync(recursive: true);
          resolvFile.writeAsStringSync(resolvContent);
        }
        final rootfsResolv = File('$filesDir/rootfs/alpine/etc/resolv.conf');
        if (!rootfsResolv.existsSync()) {
          rootfsResolv.parent.createSync(recursive: true);
          rootfsResolv.writeAsStringSync(resolvContent);
        }
      } catch (_) {
        // Filesystem fallback remains best effort.
      }
      await _prefs.init();
      final mountStorage = _prefs.mountSharedStorage;
      final config = await TerminalService.getProotShellConfig(
        mountStorage: mountStorage,
      );
      final args = TerminalService.buildProotArgs(
        config,
        columns: _terminal.viewWidth,
        rows: _terminal.viewHeight,
        mountStorage: mountStorage,
      );

      _pty = Pty.start(
        config['executable']!,
        arguments: args,
        environment: TerminalService.buildHostEnv(config),
        columns: _terminal.viewWidth,
        rows: _terminal.viewHeight,
      );

      await _ptySubscription?.cancel();
      _ptySubscription = _pty!.output.cast<List<int>>().listen((data) {
        final decoded = utf8.decode(data, allowMalformed: true);
        _terminal.write(decoded);
        _scanPtyChunkForDevUrls(decoded);
      });
      _pty!.exitCode.then((code) {
        _terminal.write('\r\n[Process exited with code $code]\r\n');
      });
      _terminal.onOutput = (data) {
        if (_ctrlNotifier.value && data.length == 1) {
          final code = data.toLowerCase().codeUnitAt(0);
          if (code >= 97 && code <= 122) {
            _write([code - 96]);
            _ctrlNotifier.value = false;
            return;
          }
        }
        if (_altNotifier.value && data.isNotEmpty) {
          _write(utf8.encode('\x1b$data'));
          _altNotifier.value = false;
          return;
        }
        _write(utf8.encode(data));
      };
      _terminal.onResize = (w, h, pw, ph) => _pty?.resize(h, w);
      if (mounted) {
        setState(() {
          _loading = false;
          _error = null;
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = 'Failed to start terminal: $error';
        });
      }
    }
  }

  void _write(List<int> data) => _pty?.write(Uint8List.fromList(data));

  void _scanPtyChunkForDevUrls(String chunk) {
    final combined = '$_ptyTailBuffer$chunk';
    _ptyTailBuffer = combined.length > 256
        ? combined.substring(combined.length - 256)
        : combined;
    final found = TerminalScreen.extractLoopbackUrls(combined);
    if (found.isEmpty) return;
    var changed = false;
    for (final url in found) {
      if (!_detectedDevUrls.contains(url)) {
        _detectedDevUrls.insert(0, url);
        if (_detectedDevUrls.length > 6) {
          _detectedDevUrls.removeLast();
        }
        changed = true;
      }
    }
    if (changed && mounted) {
      setState(() {});
    }
  }

  void _openInBuiltInBrowser(String url) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => BrowserScreen(initialUrl: url),
      ),
    );
  }

  @override
  void dispose() {
    _ptySubscription?.cancel();
    _ctrlNotifier.dispose();
    _altNotifier.dispose();
    _controller.dispose();
    _pty?.kill();
    NativeBridge.stopTerminalService().ignore();
    super.dispose();
  }

  String? _getSelectedText() {
    final selection = _controller.selection;
    if (selection == null || selection.isCollapsed) return null;

    final range = selection.normalized;
    final sb = StringBuffer();
    for (int y = range.begin.y; y <= range.end.y; y++) {
      if (y >= _terminal.buffer.lines.length) break;
      final line = _terminal.buffer.lines[y];
      final from = (y == range.begin.y) ? range.begin.x : 0;
      final to = (y == range.end.y) ? range.end.x : null;
      sb.write(line.getText(from, to));
      if (y < range.end.y) sb.writeln();
    }
    final text = sb.toString().trim();
    return text.isEmpty ? null : text;
  }

  /// Extract a clean URL from selected text by stripping box-drawing
  /// chars and rejoining lines, but splitting on `http` boundaries
  /// so concatenated URLs don't merge into one.
  String? _extractUrl(String text) {
    final clean =
        text.replaceAll(_boxDrawing, '').replaceAll(RegExp(r'\s+'), '');
    // Split before each http(s):// so concatenated URLs become separate
    final parts = clean.split(RegExp(r'(?=https?://)'));
    // Return the longest URL match (token URLs are longest)
    String? best;
    for (final part in parts) {
      final match = _anyUrlRegex.firstMatch(part);
      if (match != null) {
        final url = match.group(0)!;
        if (best == null || url.length > best.length) {
          best = url;
        }
      }
    }
    return best;
  }

  void _copySelection() {
    final text = _getSelectedText();
    if (text == null) return;

    Clipboard.setData(ClipboardData(text: text));

    // If the copied text contains a URL, offer "Open" action
    final url = _extractUrl(text);
    if (url != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text(AppStrings.copiedToClipboard),
          duration: const Duration(seconds: 3),
          action: SnackBarAction(
            label: AppStrings.open,
            onPressed: () {
              final uri = Uri.tryParse(url);
              if (uri != null) {
                launchUrl(uri, mode: LaunchMode.externalApplication);
              }
            },
          ),
        ),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(AppStrings.copiedToClipboard),
          duration: Duration(seconds: 1),
        ),
      );
    }
  }

  void _openSelection() {
    final text = _getSelectedText();
    if (text == null) return;

    final url = _extractUrl(text);
    if (url != null) {
      final uri = Uri.tryParse(url);
      if (uri != null) {
        launchUrl(uri, mode: LaunchMode.externalApplication);
        return;
      }
    }
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text(AppStrings.noUrlFound),
        duration: Duration(seconds: 1),
      ),
    );
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (data?.text != null && data!.text!.isNotEmpty) {
      _write(utf8.encode(data.text!));
    }
  }

  Future<void> _takeScreenshot() async {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text(AppStrings.screenshotUnavailable)),
    );
  }

  /// Detect URLs in terminal at tap position. Joins adjacent lines
  /// and strips box-drawing chars to handle wrapped URLs.
  void _handleTap(TapUpDetails details, CellOffset offset) {
    final totalLines = _terminal.buffer.lines.length;
    final scrollbackOffset =
        _terminal.buffer.cursorY - _terminal.viewHeight + 1;
    final absoluteY = offset.y + scrollbackOffset;
    final startRow = (absoluteY - 2).clamp(0, totalLines - 1);
    final endRow = (absoluteY + 2).clamp(0, totalLines - 1);

    final sb = StringBuffer();
    for (int row = startRow; row <= endRow; row++) {
      sb.write(_getLineText(row).trimRight());
    }
    final url = _extractUrl(sb.toString());
    if (url != null) {
      _openUrl(url);
    }
  }

  String _getLineText(int row) {
    try {
      final line = _terminal.buffer.lines[row];
      final sb = StringBuffer();
      for (int i = 0; i < line.length; i++) {
        final char = line.getCodePoint(i);
        if (char != 0) {
          sb.writeCharCode(char);
        }
      }
      return sb.toString();
    } catch (_) {
      return '';
    }
  }

  Future<void> _openUrl(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return;

    final shouldOpen = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text(AppStrings.openLink),
        content: Text(url),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text(AppStrings.cancel),
          ),
          TextButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: url));
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text(AppStrings.linkCopied),
                  duration: Duration(seconds: 1),
                ),
              );
              Navigator.pop(ctx, false);
            },
            child: const Text(AppStrings.copy),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text(AppStrings.open),
          ),
        ],
      ),
    );

    if (shouldOpen == true) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text(AppStrings.terminalTitle),
        actions: [
          IconButton(
            icon: const Icon(Icons.camera_alt_outlined),
            tooltip: AppStrings.screenshot,
            onPressed: _takeScreenshot,
          ),
          IconButton(
            icon: const Icon(Icons.copy),
            tooltip: AppStrings.copy,
            onPressed: _copySelection,
          ),
          IconButton(
            icon: const Icon(Icons.open_in_browser),
            tooltip: AppStrings.openUrl,
            onPressed: _openSelection,
          ),
          IconButton(
            icon: const Icon(Icons.paste),
            tooltip: AppStrings.paste,
            onPressed: _paste,
          ),
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: AppStrings.restart,
            onPressed: () {
              setState(() {
                _loading = true;
                _error = null;
                _detectedDevUrls.clear();
                _ptyTailBuffer = '';
              });
              _startPty();
            },
          ),
        ],
      ),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return const Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            CircularProgressIndicator(),
            SizedBox(height: 16),
            Text(AppStrings.startingTerminal),
          ],
        ),
      );
    }

    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                Icons.error_outline,
                size: 48,
                color: Theme.of(context).colorScheme.error,
              ),
              const SizedBox(height: 16),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: () {
                  setState(() {
                    _loading = true;
                    _error = null;
                  });
                  _startPty();
                },
                icon: const Icon(Icons.refresh),
                label: const Text(AppStrings.retry),
              ),
            ],
          ),
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final terminalFontSize =
            _effectiveTerminalFontSize(constraints.maxWidth);
        return Column(
          children: [
            Expanded(
              child: RepaintBoundary(
                key: _screenshotKey,
                child: TerminalView(
                  _terminal,
                  controller: _controller,
                  textStyle: TerminalStyle(
                    fontSize: terminalFontSize,
                    height: 1.15,
                    fontFamily: 'DejaVuSansMono',
                    fontFamilyFallback: _fontFallback,
                  ),
                  onTapUp: _handleTap,
                ),
              ),
            ),
            if (_detectedDevUrls.isNotEmpty) _buildDevServersBar(),
            _buildSimpleToolbar(),
          ],
        );
      },
    );
  }

  Widget _buildDevServersBar() {
    final cs = Theme.of(context).colorScheme;
    return Container(
      key: const ValueKey('terminal-dev-servers-bar'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: cs.secondaryContainer.withValues(alpha: 0.45),
        border: Border(
          top: BorderSide(color: cs.outline.withAlpha(45)),
        ),
      ),
      child: Row(
        children: [
          Icon(Icons.public_rounded, size: 16, color: cs.primary),
          const SizedBox(width: 6),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final url in _detectedDevUrls)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: ActionChip(
                        avatar: const Icon(Icons.open_in_browser_rounded,
                            size: 15),
                        label: Text(
                          url.replaceFirst(RegExp(r'^https?://'), ''),
                          style: const TextStyle(fontSize: 12),
                        ),
                        visualDensity: VisualDensity.compact,
                        onPressed: () => _openInBuiltInBrowser(url),
                      ),
                    ),
                ],
              ),
            ),
          ),
          IconButton(
            tooltip: '关闭提示',
            icon: const Icon(Icons.close, size: 16),
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
            onPressed: () => setState(() => _detectedDevUrls.clear()),
          ),
        ],
      ),
    );
  }

  Future<void> _showFontSizeSheet() async {
    await _prefs.init();
    if (!mounted) return;
    final width = MediaQuery.sizeOf(context).width;
    var selectedSize = _effectiveTerminalFontSize(width);
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) {
        final theme = Theme.of(ctx);
        return SafeArea(
          child: StatefulBuilder(
            builder: (ctx, setSheetState) {
              return Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      AppStrings.terminalFontSize,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        const Icon(Icons.format_size),
                        Expanded(
                          child: Slider(
                            min: 12,
                            max: 18,
                            divisions: 12,
                            value: selectedSize,
                            label: selectedSize.toStringAsFixed(1),
                            onChanged: (value) {
                              setSheetState(() => selectedSize = value);
                              setState(() => _terminalFontSizeOverride = value);
                              _prefs.terminalFontSize = value;
                            },
                          ),
                        ),
                        SizedBox(
                          width: 44,
                          child: Text(
                            selectedSize.toStringAsFixed(1),
                            textAlign: TextAlign.end,
                          ),
                        ),
                      ],
                    ),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton(
                        onPressed: () {
                          final autoSize = _adaptiveTerminalFontSize(width);
                          setSheetState(() => selectedSize = autoSize);
                          setState(() => _terminalFontSizeOverride = null);
                          _prefs.terminalFontSize = null;
                        },
                        child: const Text(AppStrings.terminalFontAuto),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        );
      },
    );
  }

  Widget _buildSimpleToolbar() {
    return SafeArea(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surface,
          border: Border(
            top: BorderSide(
                color: Theme.of(context).colorScheme.outline.withAlpha(50)),
          ),
        ),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              _toolbarIconButton(
                icon: Icons.keyboard_tab,
                tooltip: 'Tab',
                onTap: () => _write(utf8.encode('\t')),
              ),
              _toolbarIconButton(
                icon: Icons.keyboard,
                tooltip: 'Esc',
                onTap: () => _write(utf8.encode('\x1b')),
              ),
              _toolbarDivider(),
              _toolbarToggleButton(
                label: 'Ctrl',
                notifier: _ctrlNotifier,
              ),
              _toolbarToggleButton(
                label: 'Alt',
                notifier: _altNotifier,
              ),
              _toolbarIconButton(
                icon: Icons.format_size,
                tooltip: AppStrings.terminalFontSize,
                onTap: _showFontSizeSheet,
              ),
              _toolbarDivider(),
              _toolbarIconButton(
                icon: Icons.keyboard_arrow_up,
                tooltip: 'Up',
                onTap: () => _write(utf8.encode('\x1b[A')),
              ),
              _toolbarIconButton(
                icon: Icons.keyboard_arrow_down,
                tooltip: 'Down',
                onTap: () => _write(utf8.encode('\x1b[B')),
              ),
              _toolbarIconButton(
                icon: Icons.keyboard_arrow_left,
                tooltip: 'Left',
                onTap: () => _write(utf8.encode('\x1b[D')),
              ),
              _toolbarIconButton(
                icon: Icons.keyboard_arrow_right,
                tooltip: 'Right',
                onTap: () => _write(utf8.encode('\x1b[C')),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _toolbarIconButton({
    required IconData icon,
    required String tooltip,
    required VoidCallback onTap,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: IconButton(
        icon: Icon(icon, size: 20),
        tooltip: tooltip,
        onPressed: onTap,
        style: IconButton.styleFrom(
          minimumSize: const Size(44, 44),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        ),
      ),
    );
  }

  Widget _toolbarToggleButton({
    required String label,
    required ValueNotifier<bool> notifier,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: ValueListenableBuilder<bool>(
        valueListenable: notifier,
        builder: (context, active, _) {
          return Tooltip(
            message: label,
            child: SizedBox(
              height: 44,
              child: FilledButton.tonal(
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  backgroundColor: active
                      ? Theme.of(context).colorScheme.primaryContainer
                      : Theme.of(context).colorScheme.surfaceContainerHighest,
                  foregroundColor: active
                      ? Theme.of(context).colorScheme.onPrimaryContainer
                      : Theme.of(context).colorScheme.onSurfaceVariant,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
                onPressed: () => notifier.value = !notifier.value,
                child: Text(label, style: const TextStyle(fontSize: 13)),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _toolbarDivider() {
    return Container(
      width: 1,
      height: 28,
      margin: const EdgeInsets.symmetric(horizontal: 8),
      color: Theme.of(context).colorScheme.outline.withAlpha(80),
    );
  }
}
