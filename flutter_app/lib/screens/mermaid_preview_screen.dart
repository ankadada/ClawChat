import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../widgets/inline_chart_view.dart';

/// Parsed Mermaid diagram kind supported by the lightweight offline renderer.
enum MermaidDiagramKind { flowchart, sequence, unsupported }

enum MermaidNodeShape { rect, rounded, diamond, circle }

class MermaidFlowNode {
  const MermaidFlowNode({
    required this.id,
    required this.label,
    this.shape = MermaidNodeShape.rect,
  });

  final String id;
  final String label;
  final MermaidNodeShape shape;
}

class MermaidFlowEdge {
  const MermaidFlowEdge({
    required this.from,
    required this.to,
    this.label = '',
    this.dashed = false,
  });

  final String from;
  final String to;
  final String label;
  final bool dashed;
}

class MermaidSequenceMessage {
  const MermaidSequenceMessage({
    required this.from,
    required this.to,
    required this.label,
    this.dashed = false,
  });

  final String from;
  final String to;
  final String label;
  final bool dashed;
}

class ParsedMermaidDiagram {
  const ParsedMermaidDiagram({
    required this.kind,
    this.horizontal = false,
    this.nodes = const [],
    this.edges = const [],
    this.participants = const [],
    this.messages = const [],
  });

  final MermaidDiagramKind kind;
  final bool horizontal;
  final List<MermaidFlowNode> nodes;
  final List<MermaidFlowEdge> edges;
  final List<String> participants;
  final List<MermaidSequenceMessage> messages;
}

/// Parses common Mermaid `flowchart`/`graph` and `sequenceDiagram` blocks
/// offline with zero external JS bundle bloat.
ParsedMermaidDiagram parseMermaidDiagram(String raw) {
  final lines = raw
      .replaceAll('\r\n', '\n')
      .split('\n')
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty && !l.startsWith('%%'))
      .toList();
  if (lines.isEmpty) {
    return const ParsedMermaidDiagram(kind: MermaidDiagramKind.unsupported);
  }

  final header = lines.first;
  final flowMatch = RegExp(
    r'^(?:flowchart|graph)\s*(TD|TB|LR|RL|BT)?\b',
    caseSensitive: false,
  ).firstMatch(header);
  if (flowMatch != null) {
    final dir = (flowMatch.group(1) ?? 'TD').toUpperCase();
    final horizontal = dir == 'LR' || dir == 'RL';
    return _parseFlowchart(lines.skip(1), horizontal: horizontal);
  }

  if (RegExp(r'^sequenceDiagram\b', caseSensitive: false).hasMatch(header)) {
    return _parseSequence(lines.skip(1));
  }

  return const ParsedMermaidDiagram(kind: MermaidDiagramKind.unsupported);
}

ParsedMermaidDiagram _parseFlowchart(
  Iterable<String> lines, {
  required bool horizontal,
}) {
  final nodes = <String, MermaidFlowNode>{};
  final edges = <MermaidFlowEdge>[];

  MermaidFlowNode parseNodeToken(String token) {
    final t = token.trim().replaceAll(RegExp(r';+$'), '');
    final patterns = <(RegExp, MermaidNodeShape)>[
      (RegExp(r'^([A-Za-z0-9_.-]+)\(\((.+)\)\)$'), MermaidNodeShape.circle),
      (RegExp(r'^([A-Za-z0-9_.-]+)\(\[(.+)\]\)$'), MermaidNodeShape.rounded),
      (RegExp(r'^([A-Za-z0-9_.-]+)\{(.+)\}$'), MermaidNodeShape.diamond),
      (RegExp(r'^([A-Za-z0-9_.-]+)\[(.+)\]$'), MermaidNodeShape.rect),
      (RegExp(r'^([A-Za-z0-9_.-]+)\((.+)\)$'), MermaidNodeShape.rounded),
    ];
    for (final (re, shape) in patterns) {
      final m = re.firstMatch(t);
      if (m != null) {
        final id = m.group(1)!;
        final label = _unquote(m.group(2)!);
        final node = MermaidFlowNode(id: id, label: label, shape: shape);
        nodes[id] = node;
        return node;
      }
    }
    final id = t.split(RegExp(r'\s+')).first;
    return nodes.putIfAbsent(
      id,
      () => MermaidFlowNode(id: id, label: id),
    );
  }

  final edgeRegex = RegExp(
    r'^(.+?)\s*(--+>|-\.+->|==+>|---)\s*(?:\|([^|]+)\|\s*)?(.+)$',
  );
  final labeledArrowRegex = RegExp(
    r'^(.+?)\s*--\s*([^->]+?)\s*(--+>|-\.+->|==+>)\s*(.+)$',
  );

  for (final rawLine in lines) {
    final line = rawLine.replaceAll(RegExp(r';+$'), '').trim();
    if (line.isEmpty ||
        line.startsWith('subgraph ') ||
        line == 'end' ||
        line.startsWith('style ') ||
        line.startsWith('classDef ') ||
        line.startsWith('class ')) {
      continue;
    }

    final labeledMatch = labeledArrowRegex.firstMatch(line);
    if (labeledMatch != null) {
      final left = parseNodeToken(labeledMatch.group(1)!);
      final label = _unquote(labeledMatch.group(2)!);
      final op = labeledMatch.group(3)!;
      final right = parseNodeToken(labeledMatch.group(4)!);
      edges.add(MermaidFlowEdge(
        from: left.id,
        to: right.id,
        label: label,
        dashed: op.contains('.'),
      ));
      continue;
    }

    final edgeMatch = edgeRegex.firstMatch(line);
    if (edgeMatch != null) {
      final left = parseNodeToken(edgeMatch.group(1)!);
      final op = edgeMatch.group(2)!;
      final label = _unquote(edgeMatch.group(3) ?? '');
      final right = parseNodeToken(edgeMatch.group(4)!);
      edges.add(MermaidFlowEdge(
        from: left.id,
        to: right.id,
        label: label,
        dashed: op.contains('.'),
      ));
      continue;
    }

    if (RegExp(r'^[A-Za-z0-9_.-]+[\[\(\{]').hasMatch(line)) {
      parseNodeToken(line);
    }
  }

  if (nodes.isEmpty) {
    return const ParsedMermaidDiagram(kind: MermaidDiagramKind.unsupported);
  }

  return ParsedMermaidDiagram(
    kind: MermaidDiagramKind.flowchart,
    horizontal: horizontal,
    nodes: nodes.values.toList(growable: false),
    edges: edges,
  );
}

ParsedMermaidDiagram _parseSequence(Iterable<String> lines) {
  final participants = <String>[];
  final aliases = <String, String>{};
  final messages = <MermaidSequenceMessage>[];

  void ensureParticipant(String id) {
    if (!participants.contains(id)) participants.add(id);
  }

  final participantRe = RegExp(
    r'^(?:participant|actor)\s+([A-Za-z0-9_.-]+)(?:\s+as\s+(.+))?$',
    caseSensitive: false,
  );
  final msgRe = RegExp(
    r'^([A-Za-z0-9_.-]+?)\s*(-->>|->>|-->|->)\s*([A-Za-z0-9_.-]+?)\s*:\s*(.*)$',
  );

  for (final line in lines) {
    final pMatch = participantRe.firstMatch(line);
    if (pMatch != null) {
      final id = pMatch.group(1)!;
      final alias = pMatch.group(2)?.trim();
      ensureParticipant(id);
      if (alias != null && alias.isNotEmpty) {
        aliases[id] = _unquote(alias);
      }
      continue;
    }

    final mMatch = msgRe.firstMatch(line);
    if (mMatch != null) {
      final from = mMatch.group(1)!;
      final arrow = mMatch.group(2)!;
      final to = mMatch.group(3)!;
      final text = mMatch.group(4)!.trim();
      ensureParticipant(from);
      ensureParticipant(to);
      messages.add(MermaidSequenceMessage(
        from: aliases[from] ?? from,
        to: aliases[to] ?? to,
        label: text,
        dashed: arrow.startsWith('--'),
      ));
    }
  }

  if (participants.isEmpty || messages.isEmpty) {
    return const ParsedMermaidDiagram(kind: MermaidDiagramKind.unsupported);
  }

  return ParsedMermaidDiagram(
    kind: MermaidDiagramKind.sequence,
    participants: participants.map((id) => aliases[id] ?? id).toList(),
    messages: messages,
  );
}

String _unquote(String raw) {
  final t = raw.trim();
  if (t.length >= 2 &&
      ((t.startsWith('"') && t.endsWith('"')) ||
          (t.startsWith("'") && t.endsWith("'")))) {
    return t.substring(1, t.length - 1);
  }
  return t;
}

/// Generates a self-contained HTML preview document with an offline SVG diagram
/// (or clean preformatted Mermaid source fallback).
String buildMermaidPreviewHtml(String source) {
  final escapedSource = const HtmlEscape().convert(source.trim());
  final parsed = parseMermaidDiagram(source);
  final kindTitle = switch (parsed.kind) {
    MermaidDiagramKind.flowchart => 'Mermaid Flowchart',
    MermaidDiagramKind.sequence => 'Mermaid Sequence Diagram',
    MermaidDiagramKind.unsupported => 'Mermaid Source',
  };
  return '''<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1" />
<title>$kindTitle</title>
<style>
  body { font-family: system-ui, -apple-system, sans-serif; margin: 16px; background: #111827; color: #f3f4f6; }
  pre { background: #1f2937; padding: 12px; border-radius: 10px; overflow: auto; font-size: 13px; }
</style>
</head>
<body>
<h3>$kindTitle</h3>
<pre><code>$escapedSource</code></pre>
</body>
</html>''';
}

/// Lightweight, 100% offline Mermaid diagram viewer using native Flutter
/// vector painting inside an [InteractiveViewer] (zero WebView/CDN bloat).
class MermaidPreviewScreen extends StatefulWidget {
  const MermaidPreviewScreen({
    super.key,
    required this.mermaidSource,
    this.title = 'Mermaid 图表预览',
  });

  final String mermaidSource;
  final String title;

  @override
  State<MermaidPreviewScreen> createState() => _MermaidPreviewScreenState();
}

class _MermaidPreviewScreenState extends State<MermaidPreviewScreen> {
  bool _showSource = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final parsed = parseMermaidDiagram(widget.mermaidSource);
    final parsedChart = parsed.kind == MermaidDiagramKind.unsupported
        ? parseChartFromMermaid(widget.mermaidSource)
        : null;
    final canRenderDiagram =
        parsed.kind != MermaidDiagramKind.unsupported || parsedChart != null;

    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title),
        actions: [
          if (canRenderDiagram)
            IconButton(
              key: const ValueKey('mermaid-toggle-source-button'),
              tooltip: _showSource ? '查看图表' : '查看源码',
              icon: Icon(
                _showSource ? Icons.account_tree_outlined : Icons.code_rounded,
              ),
              onPressed: () => setState(() => _showSource = !_showSource),
            ),
          IconButton(
            tooltip: '复制 Mermaid 源码',
            icon: const Icon(Icons.copy_rounded),
            onPressed: () {
              Clipboard.setData(ClipboardData(text: widget.mermaidSource));
              ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                const SnackBar(
                  content: Text('已复制 Mermaid 源码'),
                  duration: Duration(seconds: 1),
                ),
              );
            },
          ),
        ],
      ),
      body: SafeArea(
        child: (!canRenderDiagram || _showSource)
            ? SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (!canRenderDiagram)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: Text(
                          '当前图表语法暂以源码模式展示（离线预览支持 flowchart / graph / sequenceDiagram / pie / xychart-beta）。',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: cs.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: SelectableText(
                        widget.mermaidSource.trim(),
                        style: const TextStyle(
                          fontFamily: 'DejaVuSansMono',
                          fontSize: 12.5,
                          height: 1.5,
                        ),
                      ),
                    ),
                  ],
                ),
              )
            : parsedChart != null
                ? SingleChildScrollView(
                    key: const ValueKey('mermaid-diagram-canvas'),
                    padding: const EdgeInsets.all(16),
                    child: InlineChartView(
                      data: parsedChart,
                      rawSource: widget.mermaidSource,
                      sourceLabel: 'mermaid',
                      fullscreen: true,
                    ),
                  )
                : InteractiveViewer(
                    key: const ValueKey('mermaid-diagram-canvas'),
                    minScale: 0.4,
                    maxScale: 3.0,
                    boundaryMargin: const EdgeInsets.all(80),
                    constrained: false,
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: parsed.kind == MermaidDiagramKind.flowchart
                          ? _FlowchartCanvas(diagram: parsed)
                          : _SequenceCanvas(diagram: parsed),
                    ),
                  ),
      ),
    );
  }
}

/// Compact inline card that renders Mermaid `flowchart`/`graph`/`sequenceDiagram`
/// directly inside chat replies with one-tap fullscreen zoom & source toggle.
class MermaidInlineCard extends StatefulWidget {
  const MermaidInlineCard({
    super.key,
    required this.mermaidSource,
    this.diagram,
  });

  final String mermaidSource;
  final ParsedMermaidDiagram? diagram;

  @override
  State<MermaidInlineCard> createState() => _MermaidInlineCardState();
}

class _MermaidInlineCardState extends State<MermaidInlineCard> {
  bool _showSource = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final parsed = widget.diagram ?? parseMermaidDiagram(widget.mermaidSource);
    final title = switch (parsed.kind) {
      MermaidDiagramKind.flowchart => '流程图 (Mermaid)',
      MermaidDiagramKind.sequence => '时序图 (Mermaid)',
      MermaidDiagramKind.unsupported => 'Mermaid',
    };

    return Container(
      key: const ValueKey('mermaid-inline-card'),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: cs.outlineVariant.withValues(alpha: 0.75),
          width: 0.8,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
            decoration: BoxDecoration(
              color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
              border: Border(
                bottom: BorderSide(
                  color: cs.outlineVariant.withValues(alpha: 0.55),
                  width: 0.8,
                ),
              ),
            ),
            child: Row(
              children: [
                Icon(
                  Icons.account_tree_outlined,
                  size: 15,
                  color: cs.primary,
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: cs.onSurface,
                    ),
                  ),
                ),
                IconButton(
                  key: const ValueKey('mermaid-inline-toggle-source'),
                  tooltip: _showSource ? '查看图表' : '查看源码',
                  icon: Icon(
                    _showSource
                        ? Icons.account_tree_outlined
                        : Icons.code_rounded,
                    size: 16,
                    color: cs.onSurfaceVariant,
                  ),
                  onPressed: () => setState(() => _showSource = !_showSource),
                  padding: EdgeInsets.zero,
                  visualDensity: VisualDensity.compact,
                  constraints:
                      const BoxConstraints(minWidth: 30, minHeight: 30),
                ),
                IconButton(
                  key: const ValueKey('mermaid-inline-fullscreen'),
                  tooltip: '全屏缩放查看',
                  icon: Icon(
                    Icons.open_in_full_rounded,
                    size: 15,
                    color: cs.onSurfaceVariant,
                  ),
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => MermaidPreviewScreen(
                          mermaidSource: widget.mermaidSource,
                          title: title,
                        ),
                      ),
                    );
                  },
                  padding: EdgeInsets.zero,
                  visualDensity: VisualDensity.compact,
                  constraints:
                      const BoxConstraints(minWidth: 30, minHeight: 30),
                ),
                IconButton(
                  tooltip: '复制 Mermaid 源码',
                  icon: Icon(
                    Icons.copy_rounded,
                    size: 15,
                    color: cs.onSurfaceVariant,
                  ),
                  onPressed: () {
                    Clipboard.setData(
                      ClipboardData(text: widget.mermaidSource),
                    );
                    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                      const SnackBar(
                        content: Text('已复制 Mermaid 源码'),
                        duration: Duration(seconds: 1),
                      ),
                    );
                  },
                  padding: EdgeInsets.zero,
                  visualDensity: VisualDensity.compact,
                  constraints:
                      const BoxConstraints(minWidth: 30, minHeight: 30),
                ),
              ],
            ),
          ),
          if (_showSource)
            Padding(
              padding: const EdgeInsets.all(10),
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest.withValues(alpha: 0.65),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: SelectableText(
                  widget.mermaidSource.trim(),
                  style: const TextStyle(
                    fontFamily: 'DejaVuSansMono',
                    fontSize: 12,
                    height: 1.45,
                  ),
                ),
              ),
            )
          else
            InkWell(
              onTap: () {
                Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => MermaidPreviewScreen(
                      mermaidSource: widget.mermaidSource,
                      title: title,
                    ),
                  ),
                );
              },
              child: SizedBox(
                height: 210,
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: FittedBox(
                    fit: BoxFit.contain,
                    alignment: Alignment.center,
                    child: parsed.kind == MermaidDiagramKind.flowchart
                        ? _FlowchartCanvas(diagram: parsed)
                        : _SequenceCanvas(diagram: parsed),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _FlowchartCanvas extends StatelessWidget {
  const _FlowchartCanvas({required this.diagram});

  final ParsedMermaidDiagram diagram;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final layout = _computeFlowLayout(diagram);
    return CustomPaint(
      size: layout.canvasSize,
      painter: _FlowchartPainter(
        diagram: diagram,
        positions: layout.positions,
        nodeSize: layout.nodeSize,
        colorScheme: cs,
      ),
    );
  }

  _FlowLayoutResult _computeFlowLayout(ParsedMermaidDiagram d) {
    const nodeW = 148.0;
    const nodeH = 54.0;
    const hGap = 56.0;
    const vGap = 62.0;

    final inDegree = <String, int>{for (final n in d.nodes) n.id: 0};
    final adj = <String, List<String>>{for (final n in d.nodes) n.id: []};
    for (final e in d.edges) {
      if (adj.containsKey(e.from) && inDegree.containsKey(e.to)) {
        adj[e.from]!.add(e.to);
        inDegree[e.to] = (inDegree[e.to] ?? 0) + 1;
      }
    }

    final level = <String, int>{};
    final queue = <String>[
      for (final n in d.nodes)
        if ((inDegree[n.id] ?? 0) == 0) n.id,
    ];
    if (queue.isEmpty && d.nodes.isNotEmpty) {
      queue.add(d.nodes.first.id);
    }
    for (final id in queue) {
      level[id] = 0;
    }

    var cursor = 0;
    while (cursor < queue.length) {
      final cur = queue[cursor++];
      final curLvl = level[cur] ?? 0;
      for (final next in adj[cur] ?? const <String>[]) {
        if (!level.containsKey(next)) {
          level[next] = curLvl + 1;
          queue.add(next);
        }
      }
    }
    for (final n in d.nodes) {
      level.putIfAbsent(n.id, () => 0);
    }

    final layers = <int, List<MermaidFlowNode>>{};
    for (final n in d.nodes) {
      layers.putIfAbsent(level[n.id] ?? 0, () => []).add(n);
    }
    final sortedKeys = layers.keys.toList()..sort();
    final maxPerLayer = layers.values.fold<int>(
      1,
      (prev, list) => math.max(prev, list.length),
    );

    final positions = <String, Offset>{};
    double maxX = nodeW + 40;
    double maxY = nodeH + 40;

    for (var li = 0; li < sortedKeys.length; li++) {
      final nodesInLayer = layers[sortedKeys[li]]!;
      for (var ni = 0; ni < nodesInLayer.length; ni++) {
        final offsetIndex = ni + (maxPerLayer - nodesInLayer.length) / 2.0;
        final double x;
        final double y;
        if (d.horizontal) {
          x = 20 + li * (nodeW + hGap);
          y = 20 + offsetIndex * (nodeH + vGap);
        } else {
          x = 20 + offsetIndex * (nodeW + hGap);
          y = 20 + li * (nodeH + vGap);
        }
        positions[nodesInLayer[ni].id] = Offset(x, y);
        maxX = math.max(maxX, x + nodeW + 40);
        maxY = math.max(maxY, y + nodeH + 40);
      }
    }

    return _FlowLayoutResult(
      canvasSize: Size(maxX, maxY),
      positions: positions,
      nodeSize: const Size(nodeW, nodeH),
    );
  }
}

class _FlowLayoutResult {
  const _FlowLayoutResult({
    required this.canvasSize,
    required this.positions,
    required this.nodeSize,
  });

  final Size canvasSize;
  final Map<String, Offset> positions;
  final Size nodeSize;
}

class _FlowchartPainter extends CustomPainter {
  const _FlowchartPainter({
    required this.diagram,
    required this.positions,
    required this.nodeSize,
    required this.colorScheme,
  });

  final ParsedMermaidDiagram diagram;
  final Map<String, Offset> positions;
  final Size nodeSize;
  final ColorScheme colorScheme;

  @override
  void paint(Canvas canvas, Size size) {
    final edgePaint = Paint()
      ..color = colorScheme.primary.withValues(alpha: 0.78)
      ..strokeWidth = 2
      ..style = PaintingStyle.stroke;

    // Draw edges first.
    for (final edge in diagram.edges) {
      final fromPos = positions[edge.from];
      final toPos = positions[edge.to];
      if (fromPos == null || toPos == null) continue;
      final fromCenter = fromPos + Offset(nodeSize.width / 2, nodeSize.height / 2);
      final toCenter = toPos + Offset(nodeSize.width / 2, nodeSize.height / 2);
      final start = _edgeAnchor(fromPos, nodeSize, toCenter);
      final end = _edgeAnchor(toPos, nodeSize, fromCenter);

      canvas.drawLine(start, end, edgePaint);
      _drawArrowHead(canvas, start, end, edgePaint);

      if (edge.label.isNotEmpty) {
        final mid = Offset((start.dx + end.dx) / 2, (start.dy + end.dy) / 2);
        _drawLabelPill(canvas, edge.label, mid);
      }
    }

    // Draw nodes on top.
    final fillPaint = Paint()
      ..color = colorScheme.surfaceContainerHigh
      ..style = PaintingStyle.fill;
    final borderPaint = Paint()
      ..color = colorScheme.primary
      ..strokeWidth = 1.6
      ..style = PaintingStyle.stroke;

    for (final node in diagram.nodes) {
      final pos = positions[node.id];
      if (pos == null) continue;
      final rect = Rect.fromLTWH(pos.dx, pos.dy, nodeSize.width, nodeSize.height);
      switch (node.shape) {
        case MermaidNodeShape.diamond:
          final path = Path()
            ..moveTo(rect.center.dx, rect.top)
            ..lineTo(rect.right, rect.center.dy)
            ..lineTo(rect.center.dx, rect.bottom)
            ..lineTo(rect.left, rect.center.dy)
            ..close();
          canvas.drawPath(path, fillPaint);
          canvas.drawPath(path, borderPaint);
        case MermaidNodeShape.circle:
          final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(27));
          canvas.drawRRect(rrect, fillPaint);
          canvas.drawRRect(rrect, borderPaint);
        case MermaidNodeShape.rounded:
          final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(14));
          canvas.drawRRect(rrect, fillPaint);
          canvas.drawRRect(rrect, borderPaint);
        case MermaidNodeShape.rect:
          final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(6));
          canvas.drawRRect(rrect, fillPaint);
          canvas.drawRRect(rrect, borderPaint);
      }

      final tp = TextPainter(
        text: TextSpan(
          text: node.label,
          style: TextStyle(
            color: colorScheme.onSurface,
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
          ),
        ),
        textDirection: TextDirection.ltr,
        textAlign: TextAlign.center,
        maxLines: 2,
        ellipsis: '…',
      )..layout(maxWidth: nodeSize.width - 18);
      tp.paint(
        canvas,
        Offset(
          rect.center.dx - tp.width / 2,
          rect.center.dy - tp.height / 2,
        ),
      );
    }
  }

  Offset _edgeAnchor(Offset topLeft, Size size, Offset target) {
    final center = topLeft + Offset(size.width / 2, size.height / 2);
    final dx = target.dx - center.dx;
    final dy = target.dy - center.dy;
    if (dx.abs() > dy.abs()) {
      return Offset(
        dx >= 0 ? topLeft.dx + size.width : topLeft.dx,
        center.dy,
      );
    }
    return Offset(
      center.dx,
      dy >= 0 ? topLeft.dy + size.height : topLeft.dy,
    );
  }

  void _drawArrowHead(Canvas canvas, Offset from, Offset to, Paint paint) {
    final angle = math.atan2(to.dy - from.dy, to.dx - from.dx);
    const len = 9.0;
    const spread = 0.48;
    final p1 = Offset(
      to.dx - len * math.cos(angle - spread),
      to.dy - len * math.sin(angle - spread),
    );
    final p2 = Offset(
      to.dx - len * math.cos(angle + spread),
      to.dy - len * math.sin(angle + spread),
    );
    canvas.drawLine(to, p1, paint);
    canvas.drawLine(to, p2, paint);
  }

  void _drawLabelPill(Canvas canvas, String text, Offset center) {
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: colorScheme.onSecondaryContainer,
          fontSize: 11,
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
      ellipsis: '…',
    )..layout(maxWidth: 110);
    final rect = Rect.fromCenter(
      center: center,
      width: tp.width + 12,
      height: tp.height + 6,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, const Radius.circular(6)),
      Paint()..color = colorScheme.secondaryContainer,
    );
    tp.paint(canvas, Offset(rect.left + 6, rect.top + 3));
  }

  @override
  bool shouldRepaint(covariant _FlowchartPainter oldDelegate) =>
      oldDelegate.diagram != diagram || oldDelegate.colorScheme != colorScheme;
}

class _SequenceCanvas extends StatelessWidget {
  const _SequenceCanvas({required this.diagram});

  final ParsedMermaidDiagram diagram;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final colCount = math.max(diagram.participants.length, 2);
    final width = colCount * 150.0 + 40;
    final height = 90.0 + diagram.messages.length * 56.0 + 40;
    return CustomPaint(
      size: Size(width, height),
      painter: _SequencePainter(diagram: diagram, colorScheme: cs),
    );
  }
}

class _SequencePainter extends CustomPainter {
  const _SequencePainter({
    required this.diagram,
    required this.colorScheme,
  });

  final ParsedMermaidDiagram diagram;
  final ColorScheme colorScheme;

  @override
  void paint(Canvas canvas, Size size) {
    const colSpacing = 150.0;
    const boxW = 112.0;
    const boxH = 38.0;
    final xByName = <String, double>{};

    final boxFill = Paint()..color = colorScheme.surfaceContainerHigh;
    final boxBorder = Paint()
      ..color = colorScheme.primary
      ..strokeWidth = 1.5
      ..style = PaintingStyle.stroke;
    final linePaint = Paint()
      ..color = colorScheme.outline.withAlpha(110)
      ..strokeWidth = 1.2;

    for (var i = 0; i < diagram.participants.length; i++) {
      final name = diagram.participants[i];
      final cx = 20 + i * colSpacing + boxW / 2;
      xByName[name] = cx;
      final rect = Rect.fromCenter(
        center: Offset(cx, 32),
        width: boxW,
        height: boxH,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, const Radius.circular(8)),
        boxFill,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, const Radius.circular(8)),
        boxBorder,
      );
      final tp = TextPainter(
        text: TextSpan(
          text: name,
          style: TextStyle(
            color: colorScheme.onSurface,
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
          ),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
        ellipsis: '…',
      )..layout(maxWidth: boxW - 12);
      tp.paint(
        canvas,
        Offset(cx - tp.width / 2, rect.center.dy - tp.height / 2),
      );
      canvas.drawLine(Offset(cx, rect.bottom), Offset(cx, size.height - 20), linePaint);
    }

    final arrowPaint = Paint()
      ..color = colorScheme.primary
      ..strokeWidth = 1.8;

    for (var i = 0; i < diagram.messages.length; i++) {
      final msg = diagram.messages[i];
      final x1 = xByName[msg.from];
      final x2 = xByName[msg.to];
      if (x1 == null || x2 == null) continue;
      final y = 94.0 + i * 56.0;
      canvas.drawLine(Offset(x1, y), Offset(x2, y), arrowPaint);
      final dir = x2 >= x1 ? 1.0 : -1.0;
      canvas.drawLine(
        Offset(x2, y),
        Offset(x2 - dir * 8, y - 5),
        arrowPaint,
      );
      canvas.drawLine(
        Offset(x2, y),
        Offset(x2 - dir * 8, y + 5),
        arrowPaint,
      );

      final tp = TextPainter(
        text: TextSpan(
          text: msg.label,
          style: TextStyle(
            color: colorScheme.onSurface,
            fontSize: 11.5,
          ),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
        ellipsis: '…',
      )..layout(maxWidth: (x2 - x1).abs().clamp(90.0, 260.0));
      tp.paint(
        canvas,
        Offset((x1 + x2) / 2 - tp.width / 2, y - tp.height - 5),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _SequencePainter oldDelegate) =>
      oldDelegate.diagram != diagram || oldDelegate.colorScheme != colorScheme;
}
