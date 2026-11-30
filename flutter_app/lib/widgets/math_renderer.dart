import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

const Map<String, String> _latexSymbols = {
  // Greek lowercase
  r'\alpha': 'α',
  r'\beta': 'β',
  r'\gamma': 'γ',
  r'\delta': 'δ',
  r'\epsilon': 'ε',
  r'\varepsilon': 'ε',
  r'\zeta': 'ζ',
  r'\eta': 'η',
  r'\theta': 'θ',
  r'\vartheta': 'ϑ',
  r'\iota': 'ι',
  r'\kappa': 'κ',
  r'\lambda': 'λ',
  r'\mu': 'μ',
  r'\nu': 'ν',
  r'\xi': 'ξ',
  r'\pi': 'π',
  r'\rho': 'ρ',
  r'\sigma': 'σ',
  r'\tau': 'τ',
  r'\upsilon': 'υ',
  r'\phi': 'φ',
  r'\varphi': 'ϕ',
  r'\chi': 'χ',
  r'\psi': 'ψ',
  r'\omega': 'ω',
  // Greek uppercase
  r'\Gamma': 'Γ',
  r'\Delta': 'Δ',
  r'\Theta': 'Θ',
  r'\Lambda': 'Λ',
  r'\Xi': 'Ξ',
  r'\Pi': 'Π',
  r'\Sigma': 'Σ',
  r'\Phi': 'Φ',
  r'\Psi': 'Ψ',
  r'\Omega': 'Ω',
  // Operators & relations
  r'\infty': '∞',
  r'\sum': '∑',
  r'\prod': '∏',
  r'\int': '∫',
  r'\iint': '∬',
  r'\oint': '∮',
  r'\partial': '∂',
  r'\nabla': '∇',
  r'\pm': '±',
  r'\mp': '∓',
  r'\times': '×',
  r'\cdot': '·',
  r'\div': '÷',
  r'\leq': '≤',
  r'\le': '≤',
  r'\geq': '≥',
  r'\ge': '≥',
  r'\neq': '≠',
  r'\ne': '≠',
  r'\approx': '≈',
  r'\equiv': '≡',
  r'\sim': '∼',
  r'\propto': '∝',
  r'\rightarrow': '→',
  r'\to': '→',
  r'\leftarrow': '←',
  r'\leftrightarrow': '↔',
  r'\Rightarrow': '⇒',
  r'\Leftarrow': '⇐',
  r'\Leftrightarrow': '⇔',
  r'\mapsto': '↦',
  r'\in': '∈',
  r'\notin': '∉',
  r'\subset': '⊂',
  r'\subseteq': '⊆',
  r'\supset': '⊃',
  r'\supseteq': '⊇',
  r'\cup': '∪',
  r'\cap': '∩',
  r'\emptyset': '∅',
  r'\forall': '∀',
  r'\exists': '∃',
  r'\neg': '¬',
  r'\land': '∧',
  r'\lor': '∨',
  r'\oplus': '⊕',
  r'\otimes': '⊗',
  r'\perp': '⊥',
  r'\parallel': '∥',
  r'\angle': '∠',
  r'\degree': '°',
  r'\dots': '…',
  r'\ldots': '…',
  r'\cdots': '⋯',
  r'\vdots': '⋮',
  r'\therefore': '∴',
  r'\because': '∵',
  r'\mathbb{R}': 'ℝ',
  r'\mathbb{N}': 'ℕ',
  r'\mathbb{Z}': 'ℤ',
  r'\mathbb{Q}': 'ℚ',
  r'\mathbb{C}': 'ℂ',
};

const Map<String, String> _superscriptMap = {
  '0': '⁰',
  '1': '¹',
  '2': '²',
  '3': '³',
  '4': '⁴',
  '5': '⁵',
  '6': '⁶',
  '7': '⁷',
  '8': '⁸',
  '9': '⁹',
  '+': '⁺',
  '-': '⁻',
  '=': '⁼',
  '(': '⁽',
  ')': '⁾',
  'n': 'ⁿ',
  'i': 'ⁱ',
  'x': 'ˣ',
  'y': 'ʸ',
  'T': 'ᵀ',
};

const Map<String, String> _subscriptMap = {
  '0': '₀',
  '1': '₁',
  '2': '₂',
  '3': '₃',
  '4': '₄',
  '5': '₅',
  '6': '₆',
  '7': '₇',
  '8': '₈',
  '9': '₉',
  '+': '₊',
  '-': '₋',
  '=': '₌',
  '(': '₍',
  ')': '₎',
  'a': 'ₐ',
  'e': 'ₑ',
  'h': 'ₕ',
  'i': 'ᵢ',
  'j': 'ⱼ',
  'k': 'ₖ',
  'l': 'ₗ',
  'm': 'ₘ',
  'n': 'ₙ',
  'o': 'ₒ',
  'p': 'ₚ',
  'r': 'ᵣ',
  's': 'ₛ',
  't': 'ₜ',
  'u': 'ᵤ',
  'v': 'ᵥ',
  'x': 'ₓ',
};

/// Returns true when [candidate] inside `$ ... $` looks like inline math rather
/// than currency text like `$10 and $20`.
bool looksLikeInlineMath(String candidate) {
  final trimmed = candidate.trim();
  if (trimmed.isEmpty || trimmed.contains('\n')) return false;
  if (candidate.startsWith(' ') || candidate.endsWith(' ')) return false;
  // Pure numbers/currency without operators or LaTeX commands.
  if (RegExp(r'^[\d,.\s]+$').hasMatch(trimmed)) return false;
  // Must contain a LaTeX backslash, superscript/subscript, math operator,
  // or a short variable/function expression like `x`, `f(x)`, `O(n)`.
  if (trimmed.contains(r'\') ||
      trimmed.contains('^') ||
      trimmed.contains('_') ||
      RegExp(r'[=<>+\-*/()]').hasMatch(trimmed)) {
    return true;
  }
  return RegExp(r'^[a-zA-Z]{1,4}$').hasMatch(trimmed);
}

/// Converts lightweight LaTeX math expressions to crisp readable Unicode math
/// text with zero external dependencies and 100% offline support.
String formatLatexToUnicode(String raw) {
  var out = raw.trim();
  if (out.isEmpty) return '';

  // Remove sizing/spacing decorators.
  out = out
      .replaceAll(r'\left', '')
      .replaceAll(r'\right', '')
      .replaceAll(r'\displaystyle', '')
      .replaceAll(r'\,', ' ')
      .replaceAll(r'\;', ' ')
      .replaceAll(r'\:', ' ')
      .replaceAll(r'\!', '')
      .replaceAll(r'\quad', '  ')
      .replaceAll(r'\qquad', '    ')
      .replaceAll(r'\\', '\n');

  // Unwrap \text{...}, \mathrm{...}, \mathbf{...}, \mathit{...}, \operatorname{...}.
  out = _unwrapSingleArgCommand(
    out,
    RegExp(r'\\(?:text|mathrm|mathbf|mathit|mathsf|mathcal|operatorname)\s*\{'),
  );

  // Convert \frac{a}{b} (iteratively for nested fractions).
  for (var pass = 0; pass < 4; pass++) {
    final next = _replaceFrac(out);
    if (next == out) break;
    out = next;
  }

  // Convert \sqrt[n]{x} and \sqrt{x}.
  out = _replaceSqrt(out);

  // Replace \mathbb{R} etc. before generic symbol replacements.
  for (final entry in _latexSymbols.entries) {
    if (entry.key.contains('{')) {
      out = out.replaceAll(entry.key, entry.value);
    }
  }

  // Replace command symbols (\alpha, \sum, etc.) respecting identifier boundaries.
  final symbolKeys = _latexSymbols.keys
      .where((k) => !k.contains('{'))
      .toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  for (final key in symbolKeys) {
    final escaped = RegExp.escape(key);
    out = out.replaceAll(
      RegExp('$escaped(?![a-zA-Z])'),
      _latexSymbols[key]!,
    );
  }

  // Common math functions (\sin, \cos, \log, \ln, \lim, \max, \min, \exp).
  out = out.replaceAllMapped(
    RegExp(
      r'\\(sin|cos|tan|cot|sec|csc|arcsin|arccos|arctan|sinh|cosh|tanh|log|ln|lg|lim|max|min|sup|inf|exp|det|mod|arg)\b',
    ),
    (m) => m.group(1)!,
  );

  // Convert ^{...} / ^x and _{...} / _x to Unicode scripts where supported.
  out = _replaceScripts(out, '^', _superscriptMap);
  out = _replaceScripts(out, '_', _subscriptMap);

  // Clean up remaining bare braces that only grouped arguments.
  out = out.replaceAll('{', '').replaceAll('}', '');
  // Normalize excessive horizontal spaces per line.
  out = out
      .split('\n')
      .map((line) => line.replaceAll(RegExp(r'[ \t]{2,}'), ' ').trim())
      .join('\n');

  return out;
}

String _unwrapSingleArgCommand(String input, RegExp commandStart) {
  var text = input;
  for (var guard = 0; guard < 16; guard++) {
    final match = commandStart.firstMatch(text);
    if (match == null) break;
    final openBrace = match.end - 1;
    final closeBrace = _findMatchingBrace(text, openBrace);
    if (closeBrace < 0) break;
    final inner = text.substring(openBrace + 1, closeBrace);
    text = text.substring(0, match.start) + inner + text.substring(closeBrace + 1);
  }
  return text;
}

String _replaceFrac(String input) {
  final fracRegex = RegExp(r'\\(?:d|t)?frac\s*\{');
  final match = fracRegex.firstMatch(input);
  if (match == null) return input;
  final numOpen = match.end - 1;
  final numClose = _findMatchingBrace(input, numOpen);
  if (numClose < 0) return input;
  var idx = numClose + 1;
  while (idx < input.length && input[idx] == ' ') {
    idx++;
  }
  if (idx >= input.length || input[idx] != '{') return input;
  final denClose = _findMatchingBrace(input, idx);
  if (denClose < 0) return input;

  final num = input.substring(numOpen + 1, numClose).trim();
  final den = input.substring(idx + 1, denClose).trim();
  final simpleNum = RegExp(r'^[a-zA-Z0-9\\]+$').hasMatch(num);
  final simpleDen = RegExp(r'^[a-zA-Z0-9\\]+$').hasMatch(den);
  final formatted =
      '${simpleNum ? num : '($num)'}/${simpleDen ? den : '($den)'}';
  return input.substring(0, match.start) + formatted + input.substring(denClose + 1);
}

String _replaceSqrt(String input) {
  var text = input;
  for (var guard = 0; guard < 12; guard++) {
    final match = RegExp(r'\\sqrt(?:\[([^\]]+)\])?\s*\{').firstMatch(text);
    if (match == null) break;
    final openBrace = match.end - 1;
    final closeBrace = _findMatchingBrace(text, openBrace);
    if (closeBrace < 0) break;
    final inner = text.substring(openBrace + 1, closeBrace).trim();
    final degree = match.group(1)?.trim();
    final prefix = switch (degree) {
      '3' => '∛',
      '4' => '∜',
      null || '' => '√',
      _ => '${_mapScript(degree, _superscriptMap) ?? '^($degree)'}√',
    };
    final simple = inner.length <= 2 && !inner.contains(' ');
    final formatted = simple ? '$prefix$inner' : '$prefix($inner)';
    text = text.substring(0, match.start) + formatted + text.substring(closeBrace + 1);
  }
  return text;
}

String _replaceScripts(
  String input,
  String marker,
  Map<String, String> table,
) {
  final buf = StringBuffer();
  var i = 0;
  while (i < input.length) {
    if (input[i] == marker && i + 1 < input.length) {
      if (input[i + 1] == '{') {
        final close = _findMatchingBrace(input, i + 1);
        if (close > i + 1) {
          final content = input.substring(i + 2, close).trim();
          final mapped = _mapScript(content, table);
          if (mapped != null) {
            buf.write(mapped);
          } else {
            buf.write('$marker($content)');
          }
          i = close + 1;
          continue;
        }
      } else {
        final ch = input[i + 1];
        final mapped = table[ch];
        if (mapped != null) {
          buf.write(mapped);
          i += 2;
          continue;
        }
      }
    }
    buf.write(input[i]);
    i++;
  }
  return buf.toString();
}

String? _mapScript(String raw, Map<String, String> table) {
  if (raw.isEmpty) return null;
  final sb = StringBuffer();
  for (final rune in raw.runes) {
    final ch = String.fromCharCode(rune);
    if (ch == ' ') continue;
    final mapped = table[ch];
    if (mapped == null) return null;
    sb.write(mapped);
  }
  return sb.toString();
}

int _findMatchingBrace(String text, int openIndex) {
  if (openIndex < 0 || openIndex >= text.length || text[openIndex] != '{') {
    return -1;
  }
  var depth = 0;
  for (var i = openIndex; i < text.length; i++) {
    if (text[i] == '{') {
      depth++;
    } else if (text[i] == '}') {
      depth--;
      if (depth == 0) return i;
    }
  }
  return -1;
}

/// Display block widget for `$$ ... $$` math equations.
class MathFormulaBlock extends StatelessWidget {
  const MathFormulaBlock({
    super.key,
    required this.rawLatex,
  });

  final String rawLatex;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final formatted = formatLatexToUnicode(rawLatex);

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: cs.outline.withAlpha(45)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: SelectableText(
                formatted,
                style: theme.textTheme.bodyLarge?.copyWith(
                  fontStyle: FontStyle.italic,
                  fontSize: 16,
                  height: 1.5,
                  letterSpacing: 0.3,
                  color: cs.onSurface,
                ),
              ),
            ),
          ),
          IconButton(
            tooltip: '复制 LaTeX',
            icon: Icon(
              Icons.copy_rounded,
              size: 16,
              color: cs.onSurfaceVariant,
            ),
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
            padding: EdgeInsets.zero,
            onPressed: () {
              Clipboard.setData(ClipboardData(text: rawLatex.trim()));
              ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                const SnackBar(
                  content: Text('已复制 LaTeX 公式'),
                  duration: Duration(seconds: 1),
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}
