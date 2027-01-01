import 'dart:math' as math;

import 'dates.dart';
import 'evaluator.dart';
import 'lexer.dart';
import 'parser.dart';
import 'units.dart';
import 'values.dart';

class CompletionItem {
  final String token;
  final String insertText;
  final String? preview;
  final String kind;

  const CompletionItem({
    required this.token,
    required this.insertText,
    this.preview,
    required this.kind,
  });
}

class LineResult {
  final String text;
  final Value? value;
  final String? display;
  final String? error;

  /// A real [ErrorValue] from the evaluator (`1/0`). A line that has not
  /// been typed yet also has [error], but must not paint anything.
  final bool engineError;
  final bool isComment;
  final bool isHeading;
  final bool isSummary;
  final bool isGrandTotal;
  final String? tag;

  const LineResult({
    required this.text,
    this.value,
    this.display,
    this.error,
    this.engineError = false,
    this.isComment = false,
    this.isHeading = false,
    this.isSummary = false,
    this.isGrandTotal = false,
    this.tag,
  });

  bool get hasAnswer => display != null;
}

/// Evaluates a whole sheet top to bottom, carrying variables and line
/// references forward. Errors stay on their own line.
class SheetEngine {
  /// Whole-sheet totals. "total" alone stays the section total.
  static const _grandWords = {
    'grand total',
    'grandtotal',
    'grand-total',
    'total all',
    'sum all',
    '全部',
    '合共',
    '總共',
    '總計',
    '總和',
    // Simplified forms of the same totals.
    '合计',
    '总共',
    '总计',
    '总和',
    '加埋',
    '全部加埋',
    '全計',
  };

  static const _subtotalWords = {'subtotal', '小計', '小计'};

  final UnitRegistry units;
  final DateParser dates;

  /// Strict mode turns off the two forgiveness rules (reading past leading
  /// prose, answering a lone number). Agents want a real error instead.
  final bool strict;
  Map<String, double> rates;
  final String baseCurrency;
  final NumberFormat format;

  SheetEngine({
    UnitRegistry? units,
    DateTime? now,
    Map<String, double>? rates,
    this.strict = false,
    this.baseCurrency = 'HKD',
    this.format = NumberFormat.us,
  }) : units = units ?? UnitRegistry(),
       dates = DateParser(now: now),
       rates = rates ?? Map<String, double>.from(defaultExchangeRates);

  /// Walks the parsed expression and returns one line per operation, e.g.
  /// ["2.5 + 7.5 = 10", "10 * 1.11 = 11.1", ...]. Empty when the line is a
  /// single value or a phrase the parser does not own.
  List<String> explain(String line) {
    var body = normalizeMathSource(line.trim());
    if (body.isEmpty) return const [];
    final tag = _extractTag(body);
    if (tag != null) body = body.substring(0, body.lastIndexOf('#')).trim();

    final ctx = EvalContext(units: units, now: dates.now, rates: rates);
    final ev = Evaluator(ctx);
    final steps = <String>[];

    String walk(Node n) {
      switch (n) {
        case NumberNode(:final value, :final unit):
          return unit == null
              ? formatNumber(value, format: format)
              : '${formatNumber(value, format: format)} ${unit.id}';
        case MoneyNode(:final value, :final currency):
          return '${formatNumber(value, format: format)} $currency';
        case VarNode(:final name):
          return name;
        case PercentNode(:final operand):
          return '${walk(operand)}%';
        case UnaryNode(:final op, :final operand):
          return '$op${walk(operand)}';
        case BinNode(:final op, :final left, :final right):
          final l = walk(left);
          final r = walk(right);
          final v = ev.eval(n);
          steps.add('$l $op $r = ${_compact(v)}');
          return _compact(v);
        case CallNode(:final name, :final args):
          final a = args.map(walk).join(', ');
          final v = ev.eval(n);
          steps.add('$name($a) = ${_compact(v)}');
          return _compact(v);
        case ConvertNode(:final value, :final unit):
          final v = walk(value);
          final res = ev.eval(n);
          steps.add('$v → ${unit.id} = ${_compact(res)}');
          return _compact(res);
        case PercentOfNode(:final percent, :final of):
          final p = walk(percent);
          final o = walk(of);
          final v = ev.eval(n);
          steps.add('$p% of $o = ${_compact(v)}');
          return _compact(v);
      }
    }

    try {
      final phraseSteps = _explainPhrase(body, ctx);
      if (phraseSteps.isNotEmpty) return phraseSteps;

      // same read-past rule as evaluation, so a line that answers also explains
      Node? node;
      for (final candidate in _candidates(body).take(8)) {
        try {
          node = Parser.parseExpression(candidate, units, format: format);
          break;
        } on Object {
          // try next candidate
        }
      }
      if (node == null) return const <String>[];
      walk(node);
      if (steps.length >= 2) return steps;
      if (steps.length == 1 &&
          (node is ConvertNode || node is PercentOfNode || node is CallNode)) {
        if (node is ConvertNode) {
          final src = ev.eval(node.value);
          final dstCode = node.unit.id.toUpperCase();
          if (src is MoneyValue &&
              rates.containsKey(src.currency) &&
              rates.containsKey(dstCode)) {
            final r = rates[dstCode]! / rates[src.currency]!;
            return [
              '1 ${src.currency} = ${formatNumber(r, format: format)} $dstCode',
              steps.single,
            ];
          }
        }
        return steps;
      }
      return const <String>[];
    } on Object {
      return const <String>[];
    }
  }

  List<String> _explainPhrase(String body, EvalContext ctx) {
    final solved = _solveUnknown(
      body,
      ctx,
      values: const [],
      sectionStart: 0,
      current: 0,
    );
    if (solved != null && solved is! ErrorValue) {
      final isPctSlot = RegExp(r'\?\s*%').hasMatch(body);
      final lhsLabel = isPctSlot ? '?%' : '?';
      return [body, '$lhsLabel = ${_compact(solved)}'];
    }
    final pctChg = _percentChange(
      body,
      ctx,
      values: const [],
      sectionStart: 0,
      current: 0,
    );
    if (pctChg != null && pctChg is! ErrorValue) {
      return [body, '= ${_compact(pctChg)}'];
    }
    final discount = _zhDiscount(
      body,
      ctx,
      values: const [],
      sectionStart: 0,
      current: 0,
    );
    if (discount != null && discount is! ErrorValue) {
      return [body, '= ${_compact(discount)}'];
    }
    final surcharge = _zhSurcharge(
      body,
      ctx,
      values: const [],
      sectionStart: 0,
      current: 0,
    );
    if (surcharge != null && surcharge is! ErrorValue) {
      return [body, '= ${_compact(surcharge)}'];
    }
    final off = RegExp(
      r'^([\d.]+)\s*%\s+off\s+(.*)$',
      caseSensitive: false,
    ).firstMatch(body);
    if (off != null) {
      final p = double.tryParse(off.group(1)!);
      final res = evaluate([body]).first;
      if (p != null && res.display != null) {
        final keep = formatNumber(100 - p, format: format);
        return ['${off.group(2)!.trim()} × $keep%', '= ${res.display!}'];
      }
    }
    final ci = RegExp(
      r'^(?:compound\s+interest|compounding)\s+([\d.,]+)\s*(?:at|@)\s*([\d.]+)\s*%\s+(?:for|over)\s+(.+)$',
      caseSensitive: false,
    ).firstMatch(body);
    if (ci != null) {
      final res = evaluate([body]).first;
      if (res.display != null) {
        return [
          '${ci.group(1)} × (1 + ${ci.group(2)}%) ^ (${ci.group(3)!.trim()})',
          '= ${res.display!}',
        ];
      }
    }
    return const [];
  }

  String _compact(Value v) => formatValue(v, format: format);

  /// Two passes: the first collects values per tag so `total of #tag` can be
  /// answered on lines that appear above some of the tagged lines.
  List<LineResult> evaluate(List<String> lines) {
    final tags = <String, List<Value>>{};
    _run(lines, tags, collect: true);
    return _run(lines, tags, collect: false);
  }

  // A non-finite answer would poison later totals and cannot be JSON-encoded.
  bool _isFinite(Value? v) => switch (v) {
    NumValue(:final value) || MoneyValue(:final value) => value.isFinite,
    PercentValue(:final ratio) => ratio.isFinite,
    DurationValue(:final seconds) => seconds.isFinite,
    ListValue(:final items) => items.every(_isFinite),
    _ => true,
  };

  List<LineResult> _run(
    List<String> lines,
    Map<String, List<Value>> tags, {
    required bool collect,
  }) {
    final results = <LineResult>[];
    final vars = <String, Value>{};
    final values = <Value?>[];
    final labels = <String, Value>{};
    // answers that are not themselves totals, aligned with `values`.
    // A total must never count a subtotal on top of the lines it covers.
    final leafAt = <Value?>[];
    var sectionStart = 0;
    var subtotalStart = 0;

    for (var i = 0; i < lines.length; i++) {
      final raw = lines[i];
      final trimmed = raw.trim();

      // blank / comment / heading
      if (trimmed.isEmpty) {
        results.add(LineResult(text: raw));
        values.add(null);
        leafAt.add(null);
        // A blank line is spacing, not a new section: people leave one before
        // "total", and it used to make the total sum nothing at all.
        continue;
      }
      if (trimmed.startsWith('//') || _isComment(trimmed)) {
        results.add(
          LineResult(
            text: raw,
            isComment: true,
            isHeading: trimmed.startsWith('# '),
          ),
        );
        values.add(null);
        leafAt.add(null);
        if (trimmed.startsWith('# ')) {
          sectionStart = i + 1;
          subtotalStart = i + 1;
        }
        continue;
      }

      // "total of #food" is a command, not a line tagged #food
      final isTagTotal = RegExp(
        r'^(?:total|sum|subtotal)\s+of\s+#',
        caseSensitive: false,
      ).hasMatch(trimmed);
      final tag = isTagTotal ? null : _extractTag(trimmed);
      final body = tag == null
          ? trimmed
          : trimmed.substring(0, trimmed.lastIndexOf('#')).trim();

      try {
        final result = _evalLine(
          body,
          vars: vars,
          values: values,
          sectionStart: sectionStart,
          subtotalStart: subtotalStart,
          current: i,
          tag: tag,
          tags: tags,
          leafAt: leafAt,
          labels: labels,
        );
        final value = _isFinite(result)
            ? result
            : const ErrorValue('non-finite result');
        final lowerBody = normalizeMathSource(body).trim().toLowerCase();
        if (_subtotalWords.contains(lowerBody) && !vars.containsKey(lowerBody)) {
          subtotalStart = i + 1;
        }
        final isAgg = _isAggregateLine(lowerBody) || _isSummaryLabel(body);
        final isGrand = _grandWords.contains(lowerBody) && !vars.containsKey(lowerBody);
        values.add(value);
        final leaf = value is ErrorValue || isAgg ? null : value;
        leafAt.add(leaf);
        if (collect && tag != null && leaf != null) {
          tags.putIfAbsent(tag.toLowerCase(), () => []).add(leaf);
        }
        // the first word of a line names it for later references
        final label = isAgg ? null : labelOf(body);
        if (label != null && value != null && value is! ErrorValue) {
          labels.putIfAbsent(label, () => value);
        }
        final bad = value is ErrorValue;
        results.add(
          LineResult(
            text: raw,
            value: bad ? null : value,
            display: value == null || bad
                ? null
                : formatValue(value, format: format),
            error: bad ? value.message : null,
            engineError: bad,
            isSummary: isAgg,
            isGrandTotal: isGrand,
            tag: tag,
          ),
        );
      } on UnresolvedWord {
        // "午餐 120" is prose with a number in it: show the number.
        final fallback = strict ? null : _loneNumber(body);
        values.add(fallback);
        leafAt.add(fallback);
        if (collect && tag != null && fallback != null) {
          tags.putIfAbsent(tag.toLowerCase(), () => []).add(fallback);
        }
        results.add(
          LineResult(
            text: raw,
            value: fallback,
            display: fallback == null
                ? null
                : formatValue(fallback, format: format),
            tag: tag,
          ),
        );
      } on UnresolvedConversion {
        // "5000 usd 兌 hkd" with a word we cannot read: no answer at all, and
        // nothing to explain — the number would be the wrong answer.
        values.add(null);
        leafAt.add(null);
        results.add(LineResult(text: raw, tag: tag));
      } catch (e) {
        final fallback = strict ? null : _loneNumber(body);
        values.add(fallback);
        leafAt.add(fallback);
        if (collect && tag != null && fallback != null) {
          tags.putIfAbsent(tag.toLowerCase(), () => []).add(fallback);
        }
        results.add(
          LineResult(
            text: raw,
            value: fallback,
            display: fallback == null
                ? null
                : formatValue(fallback, format: format),
            error: fallback == null ? e.toString() : null,
            tag: tag,
          ),
        );
      }
    }
    return results;
  }

  // a line starting with '#' is a comment or heading; tags only count at the end
  /// The first word of a line, used as its name for references.
  /// "Tradeify: -$5,038.50" -> "tradeify"; "午餐 120" -> "午餐"; numbers -> null.
  static String? labelOf(String line) {
    final m = RegExp(r'^\s*([A-Za-z\u4e00-\u9fff][A-Za-z0-9_\u4e00-\u9fff]*)')
        .firstMatch(line);
    if (m == null) return null;
    final word = m.group(1)!;
    if (word.length < 2) return null;
    return word.toLowerCase();
  }

  static const _aggWords = {
    'sum',
    'total',
    'average',
    'avg',
    'count',
    'min',
    'max',
  };

  bool _isAggregateLine(String body) {
    final a = body.trim().toLowerCase();
    return _aggWords.contains(a) ||
        _subtotalWords.contains(a) ||
        _grandWords.contains(a) ||
        RegExp(r'^(?:total|sum|subtotal)\s+of\s+#').hasMatch(a);
  }

  /// "Total expenses: …", "Overall net: …" are summary lines: the grand total
  /// must not add them on top of the rows they summarise.
  static bool _isSummaryLabel(String body) {
    final i = body.indexOf(':');
    if (i <= 0) return false;
    final label = body.substring(0, i).toLowerCase();
    if (!RegExp(r'[a-z\u4e00-\u9fff]').hasMatch(label)) return false;
    return RegExp(r'total|subtotal|net\b|balance|合計|小計|總計|總額|淨|結餘|合计|总共|总计|总和')
        .hasMatch(label);
  }

  bool _isComment(String s) => s.startsWith('#');

  String? _extractTag(String s) {
    final m = RegExp(r'\s#([\w\u4e00-\u9fff]+)\s*$').firstMatch(s);
    return m?.group(1);
  }

  Value? _evalLine(
    String body, {
    required Map<String, Value> vars,
    required List<Value?> values,
    required int sectionStart,
    int subtotalStart = 0,
    required int current,
    required Map<String, List<Value>> tags,
    required List<Value?> leafAt,
    required Map<String, Value> labels,
    String? tag,
  }) {
    body = normalizeMathSource(body);
    final ctx = EvalContext(
      units: units,
      now: dates.now,
      vars: vars,
      rates: rates,
      labels: labels,
      prev: values.isEmpty ? null : values.last,
    );

    // "Topstep: −$10,408.52" — a label in front of the value
    final label = RegExp(r'^([^:]{1,60}):\s*(.+)$').firstMatch(body);
    if (label != null &&
        RegExp(r'[A-Za-z\u4e00-\u9fff]').hasMatch(label.group(1)!)) {
      final v = _parseValue(
        label.group(2)!.trim(),
        ctx,
        values: values,
        sectionStart: sectionStart,
        current: current,
      );
      if (v != null && v is! ErrorValue) return v;
    }

    // single-unknown linear equation: "? * 30% = 1290", "$2500 + ? = $3200"
    if (body.contains('?') && body.contains('=') && !body.contains('==')) {
      return _solveUnknown(
        body,
        ctx,
        values: values,
        sectionStart: sectionStart,
        current: current,
      );
    }

    // assignment: "rent = 2500", "total cost = $750"
    final assign = RegExp(r'^([^=<>!]+?)\s*=\s*([^=].*)$').firstMatch(body);
    if (assign != null && !body.contains('==')) {
      final name = assign.group(1)!.trim().toLowerCase();
      if (name.isNotEmpty && !RegExp(r'^\d').hasMatch(name)) {
        final v = _parseValue(
          assign.group(2)!.trim(),
          ctx,
          values: values,
          sectionStart: sectionStart,
          current: current,
        );
        if (v != null) {
          vars[name] = v;
          return v;
        }
      }
    }

    // aggregation
    final agg = body.toLowerCase();
    if (_subtotalWords.contains(agg) && !vars.containsKey(agg)) {
      final slice = leafAt.sublist(subtotalStart, current);
      return _aggregate('subtotal', slice.whereType<Value>().toList());
    }
    if (const {
      'sum',
      'total',
      'average',
      'avg',
      'count',
      'min',
      'max',
    }.contains(agg) && !vars.containsKey(agg)) {
      final slice = leafAt.sublist(sectionStart, current);
      return _aggregate(agg, slice.whereType<Value>().toList());
    }
    // grand total: every answer above this line, grouped by unit
    if (_grandWords.contains(agg) && !vars.containsKey(agg)) {
      return _grandTotal(
        leafAt.sublist(0, current).whereType<Value>().toList(),
      );
    }

    final tagged = RegExp(
      r'^(?:total|sum|subtotal)\s+of\s+#([\w\u4e00-\u9fff]+)$',
    ).firstMatch(agg);
    if (tagged != null) {
      final items = tags[tagged.group(1)!.toLowerCase()] ?? const <Value>[];
      if (items.isEmpty) {
        return ErrorValue('no lines tagged #${tagged.group(1)}');
      }
      return _aggregate('sum', items);
    }

    // "total * 7.8 + 16000": an aggregate word standing beside an operator is
    // the section total, not a variable that happens to be undefined. A word
    // followed by "of #tag", by a colon or by prose is left alone.
    body = body.replaceAllMapped(
      RegExp(
        r'(^|[+\-*/^%×÷\s(])(total|subtotal|sum)(?=\s*[+\-*/^%×÷])',
        caseSensitive: false,
      ),
      (m) {
        final word = m.group(2)!.toLowerCase();
        if (vars.containsKey(word)) return m.group(0)!;
        final start = word == 'subtotal' ? subtotalStart : sectionStart;
        final v = _aggregate(
          'sum',
          leafAt.sublist(start, current).whereType<Value>().toList(),
        );
        if (v is ErrorValue) return m.group(0)!;
        final lit = _literal(v);
        if (lit == null) return m.group(0)!;
        return '${m.group(1)}$lit';
      },
    );

    // rule of three: "9 is to 16 as 27 is to what"
    final r3 = RegExp(
      r'^(.*?)\s+is\s+to\s+(.*?)\s+as\s+(.*?)\s+is\s+to\s+(what|\?|.*)$',
      caseSensitive: false,
    ).firstMatch(body);
    if (r3 != null) {
      final a = _numOf(
        _parseValue(
          r3.group(1)!.trim(),
          ctx,
          values: values,
          sectionStart: sectionStart,
          current: current,
        ),
      );
      final b = _numOf(
        _parseValue(
          r3.group(2)!.trim(),
          ctx,
          values: values,
          sectionStart: sectionStart,
          current: current,
        ),
      );
      final c = _numOf(
        _parseValue(
          r3.group(3)!.trim(),
          ctx,
          values: values,
          sectionStart: sectionStart,
          current: current,
        ),
      );
      final dText = r3.group(4)!.trim().toLowerCase();
      if (a != null && b != null && c != null && a != 0) {
        if (dText == 'what' || dText == '?') return NumValue(c * b / a);
        final d = _numOf(
          _parseValue(
            r3.group(4)!.trim(),
            ctx,
            values: values,
            sectionStart: sectionStart,
            current: current,
          ),
        );
        if (d != null) {
          // solve for the missing first value instead
          if (dText.isNotEmpty && a == 0) return NumValue(c * b / d);
        }
      }
    }

    // if <cond> then <a> else <b>
    final cond = RegExp(
      r'^if\s+(.+?)\s+then\s+(.+?)\s+else\s+(.+)$',
      caseSensitive: false,
    ).firstMatch(body);
    if (cond != null) {
      final ok = _compare(
        cond.group(1)!,
        ctx,
        values: values,
        sectionStart: sectionStart,
        current: current,
      );
      final branch = ok == null ? null : (ok ? cond.group(2)! : cond.group(3)!);
      if (branch != null) {
        return _parseValue(
          branch.trim(),
          ctx,
          values: values,
          sectionStart: sectionStart,
          current: current,
        );
      }
    }

    // Splitting a bill, one share. The traditional forms stay:
    //   分帳 3 人 380 / 380 分 3 人 / 夾錢 / 攤分 / split
    // Plus the same shape in the other languages:
    //   分账 3 人 380 / 割り勘 3人 380 / 3人で割り勘 380 / 380を3人で割り勘
    //   더치페이 3명 380 / 3명 엔빵 380 / 380을 3명 엔빵
    // A particle (で / 으로 / 로 / 을 / を) is only accepted in these fixed
    // frames. A looser sentence is left unanswered.
    const splitVerb = '分帳|分账|夾錢|攤分|split|割り勘|더치페이|엔빵';
    const splitCounter = '人|명';
    const splitParticle = 'で|으로|로';
    final splitLead = RegExp(
      '^(?:$splitVerb)\\s*(\\d{1,3})\\s*(?:$splitCounter)\\s*(?:$splitParticle)?\\s*(.+)\$',
    ).firstMatch(body);
    final splitPeopleFirst = splitLead == null
        ? RegExp(
            '^(\\d{1,3})\\s*(?:$splitCounter)\\s*(?:$splitParticle)?\\s*(?:割り勘|더치페이|엔빵)\\s*(.+)\$',
          ).firstMatch(body)
        : null;
    final splitTail = splitLead == null && splitPeopleFirst == null
        ? RegExp(
            '^(.+?)\\s*(?:分账|分帳|割り勘|더치페이|엔빵|分|除)\\s*(\\d{1,3})\\s*(?:人|份|명)\$',
          ).firstMatch(body)
        : null;
    // 380を3人で割り勘 / 380을 3명 엔빵. Amount first, verb last.
    final splitObject =
        splitLead == null && splitPeopleFirst == null && splitTail == null
        ? (RegExp(r'^(.+?)を\s*(\d{1,3})\s*人で\s*割り勘$').firstMatch(body) ??
              RegExp(r'^(.+?)을\s*(\d{1,3})\s*명(?:이)?\s*(?:더치페이|엔빵)$')
                  .firstMatch(body))
        : null;
    final matched = splitLead ?? splitPeopleFirst ?? splitTail ?? splitObject;
    if (matched != null) {
      final peopleFirst = splitLead != null || splitPeopleFirst != null;
      final people = int.parse(matched.group(peopleFirst ? 1 : 2)!);
      final amountText = matched.group(peopleFirst ? 2 : 1)!;
      final amount = _parseValue(
        amountText.trim(),
        ctx,
        values: values,
        sectionStart: sectionStart,
        current: current,
      );
      if (people > 0) {
        if (amount is MoneyValue) {
          return MoneyValue(amount.value / people, amount.currency);
        }
        if (amount is NumValue) {
          return NumValue(amount.value / people, amount.unit);
        }
      }
      return null;
    }

    final discount = _zhDiscount(
      body,
      ctx,
      values: values,
      sectionStart: sectionStart,
      current: current,
    );
    if (discount != null) return discount;

    final surcharge = _zhSurcharge(
      body,
      ctx,
      values: values,
      sectionStart: sectionStart,
      current: current,
    );
    if (surcharge != null) return surcharge;

    final pctChg = _percentChange(
      body,
      ctx,
      values: values,
      sectionStart: sectionStart,
      current: current,
    );
    if (pctChg != null) return pctChg;

    final zhPct = _zhPercent(
      body,
      ctx,
      values: values,
      sectionStart: sectionStart,
      current: current,
    );
    if (zhPct != null) return zhPct;

    // "20 is what % of 80" / "20 is what percent of 80"
    final whatPct = RegExp(
      r'^(.*?)\s+is\s+what\s+(?:%|percent)\s+of\s+(.*)$',
      caseSensitive: false,
    ).firstMatch(body);
    if (whatPct != null) {
      final a = _numOf(
        _parseValue(
          whatPct.group(1)!,
          ctx,
          values: values,
          sectionStart: sectionStart,
          current: current,
        ),
      );
      final b = _numOf(
        _parseValue(
          whatPct.group(2)!,
          ctx,
          values: values,
          sectionStart: sectionStart,
          current: current,
        ),
      );
      if (a != null && b != null && b != 0) return PercentValue(a / b);
    }

    // "5% of what is 150"
    final pctWhat = RegExp(
      r'^([\d.]+)\s*%\s+of\s+what\s+is\s+(.*)$',
      caseSensitive: false,
    ).firstMatch(body);
    if (pctWhat != null) {
      final p = double.tryParse(pctWhat.group(1)!);
      final b = _numOf(
        _parseValue(
          pctWhat.group(2)!,
          ctx,
          values: values,
          sectionStart: sectionStart,
          current: current,
        ),
      );
      if (p != null && b != null && p != 0) return NumValue(b / (p / 100));
    }

    // "compound interest 5000 at 7.5% for 3 years"
    final ci = RegExp(
      r'^(?:compound\s+interest|compounding)\s+([\d.,]+)\s*(?:at|@)\s*([\d.]+)\s*%\s+(?:for|over)\s+(.+)$',
      caseSensitive: false,
    ).firstMatch(body);
    if (ci != null) {
      final principal = double.tryParse(ci.group(1)!.replaceAll(',', ''));
      final rate = double.tryParse(ci.group(2)!);
      final years = _years(ci.group(3)!);
      if (principal != null && rate != null && years != null) {
        return NumValue(principal * math.pow(1 + rate / 100, years).toDouble());
      }
    }

    // "25% off 159.99"
    final off = RegExp(
      r'^([\d.]+)\s*%\s+off\s+(.*)$',
      caseSensitive: false,
    ).firstMatch(body);
    if (off != null) {
      final p = double.tryParse(off.group(1)!);
      final v = _parseValue(
        off.group(2)!,
        ctx,
        values: values,
        sectionStart: sectionStart,
        current: current,
      );
      if (p != null && v is NumValue) {
        return NumValue(v.value * (1 - p / 100), v.unit);
      }
      if (p != null && v is MoneyValue) {
        return MoneyValue(v.value * (1 - p / 100), v.currency);
      }
    }

    // "days between A and B"
    final between = RegExp(
      r'^(?:how\s+many\s+)?(\w+)?\s*between\s+(.+?)\s+and\s+(.+)$',
      caseSensitive: false,
    ).firstMatch(body);
    if (between != null) {
      final a = dates.parse(between.group(2)!);
      final b = dates.parse(between.group(3)!);
      if (a != null && b != null) {
        final diff = b.difference(a).inSeconds.toDouble();
        final unit = (between.group(1) ?? 'day').toLowerCase();
        final u = units.lookup(unit == 'days' ? 'day' : unit);
        if (u != null) {
          return NumValue(diff / u.factor, u);
        }
        return DurationValue(diff);
      }
    }

    // "<date> - <date>" is the gap between them, not arithmetic on the digits.
    // Without this "2026-10-31 - 2026-01-01" read as 2026-10-31-2026-1-1 = -43.
    final gap = RegExp(r'\s+-\s+|\s+to\s+|\s+until\s+').firstMatch(body);
    if (gap != null) {
      final a = dates.parse(body.substring(0, gap.start));
      final b = dates.parse(body.substring(gap.end));
      if (a != null && b != null) {
        // "A - B" counts backwards from A; "A to B" counts forwards.
        final seconds = gap.group(0)!.trim() == '-'
            ? a.difference(b).inSeconds
            : b.difference(a).inSeconds;
        return DurationValue(seconds.toDouble());
      }
    }

    // "30 days from today", "3 weeks ago"
    final shift = RegExp(
      r'^(\d+(?:\.\d+)?)\s*(days?|weeks?|months?|years?)\s+(from|after|before|ago)\b\s*(.*)$',
      caseSensitive: false,
    ).firstMatch(body);
    if (shift != null) {
      final n = double.tryParse(shift.group(1)!);
      final unit = shift.group(2)!.toLowerCase();
      final dir = shift.group(3)!.toLowerCase();
      final rest = shift.group(4)!.trim();
      final base = rest.isEmpty ? dates.now : dates.parse(rest);
      if (n != null && base != null) {
        final days = switch (unit) {
          'week' || 'weeks' => n * 7,
          'month' || 'months' => n * 30,
          'year' || 'years' => n * 365,
          _ => n,
        };
        final signed = dir == 'before' || dir == 'ago' ? -days : days;
        return DateValue(base.add(Duration(seconds: (signed * 86400).round())));
      }
    }

    // "$30/day is what per year" — annualise a daily, weekly or monthly rate.
    // The other direction (year -> day) picks its own divisor, so it is refused
    // rather than guessed.
    final perWhat = RegExp(
      r'^(.*?)\s*/\s*(?:per\s+)?(day|week|month)\s+is\s+what\s+per\s+(year)$',
      caseSensitive: false,
    ).firstMatch(body);
    if (perWhat != null) {
      final amount = _parseValue(
        perWhat.group(1)!.trim(),
        ctx,
        values: values,
        sectionStart: sectionStart,
        current: current,
      );
      final factor = switch (perWhat.group(2)!.toLowerCase()) {
        'day' => 365.0,
        'week' => 52.0,
        _ => 12.0,
      };
      if (amount is MoneyValue) {
        return MoneyValue(amount.value * factor, amount.currency);
      }
      if (amount is NumValue) return NumValue(amount.value * factor, amount.unit);
      return const ErrorValue('rate conversion needs an amount');
    }
    // Any other "per X is what per Y" is not supported: answering the number
    // in front of the rate would be a wrong answer ("$30/day" -> $30.00).
    if (RegExp(r'\bis\s+what\s+per\s+(day|week|month|year)\b', caseSensitive: false)
        .hasMatch(body)) {
      return const ErrorValue('rate conversion is not supported');
    }

    // "days until December 25" / "days since December 1"
    final cone = RegExp(
      r'^(?:days?|日數)\s*(until|till|to|before|since|from)\s+(.+)$',
      caseSensitive: false,
    ).firstMatch(body);
    if (cone != null) {
      final target = dates.parse(cone.group(2)!);
      // A "days until" line answers a day count or nothing: falling through
      // would answer the bare number ("days until December 25" once said 25).
      if (target == null) return null;
      final dir = cone.group(1)!.toLowerCase();
      // Whole days between two dates, not a fraction of a Tuesday afternoon.
      final today = DateTime(dates.now.year, dates.now.month, dates.now.day);
      final day = DateTime(target.year, target.month, target.day);
      final diff = dir == 'since' || dir == 'from'
          ? today.difference(day).inDays
          : day.difference(today).inDays;
      return NumValue(diff.toDouble(), units.lookup('day'));
    }

    // "0.5 as percentage" / "0.5 as percent"
    final asPct = RegExp(
      r'^(.*?)\s+as\s+(?:percentage|percent|%)$',
      caseSensitive: false,
    ).firstMatch(body);
    if (asPct != null) {
      final v = _parseValue(
        asPct.group(1)!.trim(),
        ctx,
        values: values,
        sectionStart: sectionStart,
        current: current,
      );
      if (v is NumValue && v.value >= 0 && v.value <= 1) {
        return PercentValue(v.value);
      }
      return const ErrorValue('as percentage needs a value between 0 and 1');
    }
    // A format request we do not implement must not be answered as if the
    // request were not there: "0.2 as fraction" once answered 0.2.
    if (RegExp(r'\s+as\s+fraction$', caseSensitive: false).hasMatch(body)) {
      return const ErrorValue('fractions are not supported');
    }

    // dates: "<date> ± <duration>". Prefer the last *spaced* operator:
    // without it "2026-01-01 + 2 weeks" reads the dashes inside the date and
    // answers 2,026 weeks.
    final dateMath =
        RegExp(r'^(.*)\s+([+-])\s+(.+)$').firstMatch(body) ??
        RegExp(r'^(.*?)([+-])(.+)$').firstMatch(body);
    if (dateMath != null) {
      final left = dates.parse(dateMath.group(1)!);
      if (left != null) {
        // "today + 3 workdays" skips Saturday and Sunday.
        final wd = RegExp(
          r'^(\d{1,5})\s*(?:work|business)\s*days?$',
          caseSensitive: false,
        ).firstMatch(dateMath.group(3)!.trim());
        if (wd != null) {
          final step = dateMath.group(2) == '-' ? -1 : 1;
          var d = left;
          var leftToGo = int.parse(wd.group(1)!);
          while (leftToGo > 0) {
            d = d.add(Duration(days: step));
            if (d.weekday != DateTime.saturday &&
                d.weekday != DateTime.sunday) {
              leftToGo--;
            }
          }
          return DateValue(d, hasTime: left.hour != 0 || left.minute != 0);
        }
        final dur = dates.parseDuration(dateMath.group(3)!);
        if (dur != null) {
          final signed = dateMath.group(2) == '-'
              ? left.subtract(dur)
              : left.add(dur);
          return DateValue(
            signed,
            hasTime:
                body.contains(':') ||
                body.toLowerCase().contains('am') ||
                body.toLowerCase().contains('pm'),
          );
        }
      }
    }

    // "3pm HKT in New York"
    final zoneIn = RegExp(
      r'^(.*?)\s+in\s+(.+)$',
      caseSensitive: false,
    ).firstMatch(body);
    if (zoneIn != null) {
      final dst = DateParser.zoneFor(zoneIn.group(2)!);
      if (dst != null) {
        final srcText = zoneIn.group(1)!.trim();
        final src = _trailingZone(srcText) ?? 'Asia/Hong_Kong';
        final stripped = _trailingZone(srcText) == null
            ? srcText
            : srcText.substring(0, srcText.lastIndexOf(' ')).trim();
        final dt = dates.parse(stripped);
        if (dt != null) {
          final converted = dates.convertZone(dt, src, dst);
          if (converted != null) return DateValue(converted, hasTime: true);
        }
      }
    }

    // bare date
    final bare = dates.parse(body);
    if (bare != null) {
      return DateValue(
        bare,
        hasTime: RegExp(r'\d:\d|am|pm', caseSensitive: false).hasMatch(body),
      );
    }

    // A body that starts with a date-shaped number is a date, not arithmetic:
    // "2026-02-30" must not answer 1,994 because February has no 30th.
    if (RegExp(r'^\d{4}-\d{1,2}-\d{1,2}\b').hasMatch(body)) return null;

    // "2h 30m", "3 hours 20 minutes", "1h 2m 3s" — a duration, not a product
    // of a number and a unit.
    final span = _durationLine(body);
    if (span != null) return span;

    return _parseValue(
      body,
      ctx,
      values: values,
      sectionStart: sectionStart,
      current: current,
    );
  }

  String? _trailingZone(String s) {
    final parts = s.trim().split(RegExp(r'\s+'));
    if (parts.length < 2) return null;
    return DateParser.zoneFor(parts.last);
  }

  Value? _parseValue(
    String src,
    EvalContext ctx, {
    required List<Value?> values,
    required int sectionStart,
    required int current,
  }) {
    // line references: "line 3", "#3", "prev"
    var expanded = src.replaceAllMapped(
      RegExp(r'\b(?:line|ln)\s+(\d+)\b', caseSensitive: false),
      (m) {
        final idx = int.parse(m.group(1)!) - 1;
        final v = idx >= 0 && idx < values.length ? values[idx] : null;
        final lit = v == null ? null : _literal(v);
        return lit ?? m.group(0)!;
      },
    );
    expanded = expanded.replaceAllMapped(
      RegExp(r'\bprev\b', caseSensitive: false),
      (m) {
        final v = ctx.prev;
        final lit = v == null ? null : _literal(v);
        return lit ?? m.group(0)!;
      },
    );

    // A reference to a line that has no answer must not turn into its number.
    if (RegExp(r'\b(?:line|ln)\s+\d+\b', caseSensitive: false).hasMatch(expanded)) {
      throw UnresolvedWord(expanded);
    }

    // Soulver's "read past" behaviour: if the line starts with prose, retry
    // the expression starting at each later word boundary. "買嘢 4300 x 30%"
    // still answers.
    Object? lastError;
    final candidates = strict
        ? [expanded]
        : _candidates(expanded).take(8).toList();
    for (final candidate in candidates) {
      try {
        final node = Parser.parseExpression(candidate, units, format: format);
        return Evaluator(ctx).eval(node);
      } catch (e) {
        lastError = e;
      }
    }
    throw lastError ?? ParseError('empty');
  }

  /// Skips a leading *prose* prefix only. Once the prefix contains a digit or
  /// an operator we stop, so "4300 X 30%" is not rescued as "30%" — a wrong
  /// answer is worse than no answer.
  Iterable<String> _candidates(String src) sync* {
    yield src;
    for (var i = 1; i < src.length; i++) {
      if (src[i - 1] != ' ' || src[i] == ' ') continue;
      if (!_isProse(src.substring(0, i))) return;
      // "rent * 12" is a failed expression, not prose in front of a number:
      // skipping to "* 12" would answer 12. A leading minus is kept, because
      // "貸款 -500000" is a signed value in prose.
      if ('+*/^%×÷(),=<>'.contains(src[i])) return;
      yield src.substring(i);
    }
  }

  /// A leading clock time is a label, not arithmetic: "14:00 Tradeify 1000+2000"
  /// must still answer 3,000, while "4300 X 30%" stays unanswered.
  bool _isProse(String s) {
    final clock = RegExp(r'^\s*\d{1,2}:\d{2}(?::\d{2})?\s*').firstMatch(s);
    final rest = clock == null ? s : s.substring(clock.end);
    return !RegExp(r'[0-9+\-*/^%().$,=<>×÷:]').hasMatch(rest);
  }

  String? _literal(Value v) {
    if (v is NumValue) {
      if (!v.value.isFinite) return null;
      final numText = v.value.toString().replaceAll('.', format.decimal);
      final body = v.unit == null ? numText : '$numText ${v.unit!.id}';
      return _needsLiteralParens(numText) ? '($body)' : body;
    }
    if (v is MoneyValue) {
      if (!v.value.isFinite) return null;
      final numText = v.value.toString().replaceAll('.', format.decimal);
      final body = '$numText ${v.currency}';
      return _needsLiteralParens(numText) ? '($body)' : body;
    }
    if (v is DateValue) return '${v.date.year}-${v.date.month}-${v.date.day}';
    if (v is PercentValue) return '${v.ratio * 100}%';
    return null;
  }

  bool _needsLiteralParens(String numText) =>
      numText.startsWith('-') ||
      numText.contains('e') ||
      numText.contains('E');

  double? _numOf(Value? v) => v is NumValue ? v.value : null;


  /// Chinese retail discounts: 八折 pays 80% of the price, 八五折 pays 85%,
  /// 九五折 pays 95%. `打八折 100` and `100 打八折` both answer 80.
  ///
  /// A bare number before 折 is read the Chinese way (8折 = 80%), while 95折
  /// keeps its 95. Nothing else is guessed: no amount, no answer.
  ///
  /// Japanese N割引 is "N×10 percent off" — 八割引 pays 20%, the opposite of
  /// 八折. The 折 inside 割引 is not this rule, spaced or not (`八割引`,
  /// `八折 引`). Those lines stay ordinary prose.
  Value? _zhDiscount(
    String body,
    EvalContext ctx, {
    required List<Value?> values,
    required int sectionStart,
    required int current,
  }) {
    const digits = {
      '一': 1.0,
      '二': 2.0,
      '三': 3.0,
      '四': 4.0,
      '五': 5.0,
      '六': 6.0,
      '七': 7.0,
      '八': 8.0,
      '九': 9.0,
    };
    double? percentOf(String raw) {
      final t = raw.trim();
      final ascii = double.tryParse(t);
      if (ascii != null) return ascii >= 10 ? ascii : ascii * 10;
      if (t.length == 1) {
        final d = digits[t];
        return d == null ? null : d * 10;
      }
      if (t.length == 2) {
        final a = digits[t[0]];
        final b = digits[t[1]];
        if (a == null || b == null) return null;
        return a * 10 + b;
      }
      return null;
    }

    Value? apply(String amountText, String numeral) {
      final pct = percentOf(numeral);
      if (pct == null) return null;
      final amount = _parseValue(
        amountText.trim(),
        ctx,
        values: values,
        sectionStart: sectionStart,
        current: current,
      );
      final f = pct / 100;
      if (amount is NumValue) return NumValue(amount.value * f, amount.unit);
      if (amount is MoneyValue) return MoneyValue(amount.value * f, amount.currency);
      return null;
    }

    const numeral = r'([0-9]+(?:\.[0-9]+)?|[一二三四五六七八九]{1,2})';
    // `(?!引)` keeps 割引 from matching 折. A space (`八折 引100`) is the
    // same word, so an amount that starts with 引 is refused too.
    final prefix = RegExp('^(?:打)?\\s*$numeral\\s*折(?!引)\\s*(?:價|錢)?\\s*(.+)\$')
        .firstMatch(body);
    if (prefix != null && !prefix.group(2)!.trimLeft().startsWith('引')) {
      return apply(prefix.group(2)!, prefix.group(1)!);
    }
    final suffix = RegExp('^(.+?)\\s*(?:打)?\\s*$numeral\\s*折(?!引)\$')
        .firstMatch(body);
    if (suffix != null) {
      return apply(suffix.group(1)!, suffix.group(2)!);
    }
    return null;
  }

  /// Hong Kong 10% dining service charge (`480 加一`, `加一 480`) and Chinese
  /// tenths (`100 加二成` -> 120, `100 減一成` -> 90).
  Value? _zhSurcharge(
    String body,
    EvalContext ctx, {
    required List<Value?> values,
    required int sectionStart,
    required int current,
  }) {
    const digits = {
      '一': 1.0,
      '二': 2.0,
      '三': 3.0,
      '四': 4.0,
      '五': 5.0,
      '六': 6.0,
      '七': 7.0,
      '八': 8.0,
      '九': 9.0,
    };
    Value? scaleAmount(String amountText, double factor) {
      final amount = _parseValue(
        amountText.trim(),
        ctx,
        values: values,
        sectionStart: sectionStart,
        current: current,
      );
      if (amount is NumValue) return NumValue(amount.value * factor, amount.unit);
      if (amount is MoneyValue) {
        return MoneyValue(amount.value * factor, amount.currency);
      }
      return null;
    }

    final hkLead = RegExp(
      r'^加一(?:服務費|服务费)?\s+(.+)$',
    ).firstMatch(body);
    if (hkLead != null) return scaleAmount(hkLead.group(1)!, 1.1);

    final hkTail = RegExp(
      r'^(.+?)\s+加一(?:服務費|服务费)?$',
    ).firstMatch(body);
    if (hkTail != null) return scaleAmount(hkTail.group(1)!, 1.1);

    final cheng = RegExp(
      r'^(.+?)\s*(加|減|减)\s*([0-9]+(?:\.[0-9]+)?|[一二三四五六七八九])\s*成(半)?$',
    ).firstMatch(body);
    if (cheng != null) {
      final rawN = cheng.group(3)!;
      var tenths = double.tryParse(rawN) ?? digits[rawN];
      if (tenths == null) return null;
      if (cheng.group(4) != null) tenths += 0.5;
      final sign = cheng.group(2) == '加' ? 1.0 : -1.0;
      return scaleAmount(cheng.group(1)!, 1.0 + sign * (tenths * 0.1));
    }
    return null;
  }

  /// Single-unknown linear solver (`? * 30% = 1290`, `$2500 + ? = $3200`,
  /// `480 * ?% = 384`, `5 kg + ? = 8 kg`).
  ///
  /// Uses 3-point collinearity verification (`x = 0, 1, 2`) plus residual
  /// back-substitution. Non-linear equations (`? * ? = 9`, `100 / ? = 5`) and
  /// multi-`?` lines stay unanswered (`null`) per "No answer beats a wrong answer".
  Value? _solveUnknown(
    String body,
    EvalContext ctx, {
    required List<Value?> values,
    required int sectionStart,
    required int current,
  }) {
    if ('?'.allMatches(body).length != 1) return null;
    final eq = RegExp(r'^([^=<>!]+)=([^=<>!]+)$').firstMatch(body);
    if (eq == null) return null;
    final lhsRaw = eq.group(1)!.trim();
    final rhsRaw = eq.group(2)!.trim();
    if (lhsRaw.isEmpty || rhsRaw.isEmpty) return null;

    final isPctSlot = RegExp(r'\?\s*%').hasMatch(body);

    String numLiteral(double x) {
      if (x == x.roundToDouble() && x.abs() < 1e15) {
        return x.toStringAsFixed(0);
      }
      var s = x.toStringAsFixed(10);
      s = s.replaceFirst(RegExp(r'0+$'), '').replaceFirst(RegExp(r'\.$'), '');
      return s.replaceAll('.', format.decimal);
    }

    Value? evalSide(String side, String replacement) {
      final expr = side.replaceFirst('?', replacement);
      try {
        return _parseValue(
          expr,
          ctx,
          values: values,
          sectionStart: sectionStart,
          current: current,
        );
      } catch (_) {
        return null;
      }
    }

    double? diffOf(Value? l, Value? r, {String? ccy, Unit? unit}) {
      if (l == null || r == null || l is ErrorValue || r is ErrorValue) {
        return null;
      }
      if (ccy != null) {
        if (l is! MoneyValue || r is! MoneyValue) return null;
        final fl = rates[l.currency];
        final fr = rates[r.currency];
        final fc = rates[ccy];
        if (fl == null || fr == null || fc == null) return null;
        final lv = l.value / fl * fc;
        final rv = r.value / fr * fc;
        return lv - rv;
      }
      if (unit != null) {
        if (l is! NumValue || r is! NumValue) return null;
        if (l.unit == null || r.unit == null) return null;
        final lv = units.convert(l.value, l.unit!, unit);
        final rv = units.convert(r.value, r.unit!, unit);
        if (lv == null || rv == null) return null;
        return lv - rv;
      }
      if (l is NumValue && r is NumValue && l.unit == null && r.unit == null) {
        return l.value - r.value;
      }
      if (l is PercentValue && r is PercentValue) {
        return l.ratio - r.ratio;
      }
      return null;
    }

    Value? trySolveSlot({String? ccy, Unit? unit}) {
      String wrap(double x) {
        final lit = numLiteral(x);
        if (ccy != null) return '($lit $ccy)';
        if (unit != null) return '($lit ${unit.id})';
        return '($lit)';
      }

      final f0 = diffOf(
        evalSide(lhsRaw, wrap(0)),
        evalSide(rhsRaw, wrap(0)),
        ccy: ccy,
        unit: unit,
      );
      final f1 = diffOf(
        evalSide(lhsRaw, wrap(1)),
        evalSide(rhsRaw, wrap(1)),
        ccy: ccy,
        unit: unit,
      );
      final f2 = diffOf(
        evalSide(lhsRaw, wrap(2)),
        evalSide(rhsRaw, wrap(2)),
        ccy: ccy,
        unit: unit,
      );
      if (f0 == null || f1 == null || f2 == null) return null;
      if (!f0.isFinite || !f1.isFinite || !f2.isFinite) return null;

      final m1 = f1 - f0;
      final m2 = f2 - f1;
      final scale = [1.0, f0.abs(), f1.abs(), f2.abs()].reduce(math.max);
      // Strict collinearity guard: rejects quadratic, reciprocal, and trig forms
      if ((m2 - m1).abs() > 1e-9 * scale) return null;
      if (m1.abs() <= 1e-12) return null;

      final root = -f0 / m1;
      if (!root.isFinite) return null;

      // Back-substitution verification
      final checkL = evalSide(lhsRaw, wrap(root));
      final checkR = evalSide(rhsRaw, wrap(root));
      final residual = diffOf(checkL, checkR, ccy: ccy, unit: unit);
      if (residual == null || residual.abs() > 1e-6 * math.max(1.0, scale)) {
        return null;
      }

      final snapped = (root - root.roundToDouble()).abs() < 1e-9
          ? root.roundToDouble()
          : double.parse(root.toStringAsPrecision(12));
      if (isPctSlot) return PercentValue(snapped / 100);
      if (ccy != null) return MoneyValue(snapped, ccy);
      if (unit != null) return NumValue(snapped, unit);
      return NumValue(snapped);
    }

    // 1. Try dimensionless / percent slot first (`? * 30% = 1290`, `480 * ?% = 384`)
    final plain = trySolveSlot();
    if (plain != null) return plain;
    if (isPctSlot) return null;

    // 2. Inspect tokens for currency or physical unit context
    final toks = Lexer(body, format: format).tokenize();
    final seenCcy = <String>{};
    final seenUnits = <Unit>[];
    for (final t in toks) {
      if (t.type == TokType.currency) {
        final ccy = t.text == '¥'
            ? format.yen
            : (currencyAliases[t.text] ?? t.text.replaceAll(r'$', ''));
        if (currencyCodes.contains(ccy)) seenCcy.add(ccy);
      } else if (t.type == TokType.word) {
        final upper = t.text.toUpperCase();
        if (currencyCodes.contains(upper)) {
          seenCcy.add(upper);
        } else {
          final u = units.lookup(t.text);
          if (u != null && !u.dims.containsKey('currency')) {
            seenUnits.add(u);
          }
        }
      }
    }
    // Also include currencies/units from referenced variables on the line
    for (final t in toks) {
      if (t.type == TokType.word) {
        final v = ctx.vars[t.text.toLowerCase()] ?? ctx.labels[t.text.toLowerCase()];
        if (v is MoneyValue) seenCcy.add(v.currency);
        if (v is NumValue && v.unit != null) seenUnits.add(v.unit!);
      }
    }

    for (final ccy in seenCcy) {
      final solved = trySolveSlot(ccy: ccy);
      if (solved != null) return solved;
    }
    for (final u in seenUnits) {
      final solved = trySolveSlot(unit: u);
      if (solved != null) return solved;
    }
    return null;
  }

  /// Relative percentage change (`from 80 to 100 in %`, `change from $80 to $100`,
  /// `80 到 100 升跌`).
  Value? _percentChange(
    String body,
    EvalContext ctx, {
    required List<Value?> values,
    required int sectionStart,
    required int current,
  }) {
    final m =
        RegExp(
          r'^from\s+(.+?)\s+to\s+(.+?)\s+(?:in|as)\s+(?:%|percent|percentage)$',
          caseSensitive: false,
        ).firstMatch(body) ??
        RegExp(
          r'^(?:percent(?:age)?\s+|%\s*)?change\s+from\s+(.+?)\s+to\s+(.+)$',
          caseSensitive: false,
        ).firstMatch(body) ??
        RegExp(
          r'^(.+?)\s*(?:到|至)\s*(.+?)\s*(?:升跌|變化|变化|漲跌|涨跌)(?:率)?$',
        ).firstMatch(body);
    if (m == null) return null;

    Value? evalPart(String s) {
      try {
        return _parseValue(
          s.trim(),
          ctx,
          values: values,
          sectionStart: sectionStart,
          current: current,
        );
      } catch (_) {
        return null;
      }
    }

    final a = evalPart(m.group(1)!);
    final b = evalPart(m.group(2)!);
    if (a == null || b == null) return null;

    if (a is NumValue && b is NumValue) {
      if (a.unit == null && b.unit == null) {
        if (a.value == 0) return const ErrorValue('divide by zero');
        return PercentValue((b.value - a.value) / a.value);
      }
      if (a.unit != null && b.unit != null) {
        final bv = units.convert(b.value, b.unit!, a.unit!);
        if (bv == null) return const ErrorValue('incompatible units');
        if (a.value == 0) return const ErrorValue('divide by zero');
        return PercentValue((bv - a.value) / a.value);
      }
      return null;
    }
    if (a is MoneyValue && b is MoneyValue) {
      final fa = rates[a.currency];
      final fb = rates[b.currency];
      if (fa == null || fb == null) return const ErrorValue('no rate');
      final bv = b.value / fb * fa;
      if (a.value == 0) return const ErrorValue('divide by zero');
      return PercentValue((bv - a.value) / a.value);
    }
    return null;
  }

  /// Chinese forms of the two Core percent questions.
  ///
  /// "20是80的百分之幾" / "20係80嘅百分之几" → 25%.
  /// "5%的幾多是150" / "百分之5的幾是150" → 3000.
  Value? _zhPercent(
    String body,
    EvalContext ctx, {
    required List<Value?> values,
    required int sectionStart,
    required int current,
  }) {
    double? numAt(String src) {
      final v = _parseValue(
        src.trim(),
        ctx,
        values: values,
        sectionStart: sectionStart,
        current: current,
      );
      return _numOf(v);
    }

    final what = RegExp(r'^(.*?)\s*(?:是|係)\s*(.*?)\s*(?:的|嘅)\s*百分之\s*[幾几]\s*$')
        .firstMatch(body);
    if (what != null) {
      final a = numAt(what.group(1)!);
      final b = numAt(what.group(2)!);
      if (a != null && b != null && b != 0) return PercentValue(a / b);
      return null;
    }

    final inverse = RegExp(
      r'^(?:百分之\s*([\d.]+)|([\d.]+)\s*%)\s*(?:的|嘅)\s*[幾几]多?\s*(?:是|係)\s*(.+)$',
    ).firstMatch(body);
    if (inverse != null) {
      final p = double.tryParse(inverse.group(1) ?? inverse.group(2)!);
      final b = numAt(inverse.group(3)!);
      if (p != null && b != null && p != 0) return NumValue(b / (p / 100));
    }
    return null;
  }

  double? _years(String s) {
    final m = RegExp(
      r'([\d.]+)\s*(years?|months?|weeks?|days?)',
      caseSensitive: false,
    ).firstMatch(s);
    if (m == null) return double.tryParse(s.trim());
    final n = double.tryParse(m.group(1)!);
    if (n == null) return null;
    return switch (m.group(2)!.toLowerCase()) {
      'year' || 'years' => n,
      'month' || 'months' => n / 12,
      'week' || 'weeks' => n / 52,
      _ => n / 365,
    };
  }

  bool? _compare(
    String expr,
    EvalContext ctx, {
    required List<Value?> values,
    required int sectionStart,
    required int current,
  }) {
    final m = RegExp(r'^(.*?)\s*(>=|<=|==|!=|>|<)\s*(.*)$').firstMatch(expr);
    if (m == null) return null;
    Value? evalSide(String side) {
      try {
        return _parseValue(
          side.trim(),
          ctx,
          values: values,
          sectionStart: sectionStart,
          current: current,
        );
      } on Object {
        return null;
      }
    }

    final left = evalSide(m.group(1)!);
    final right = evalSide(m.group(3)!);
    if (left == null || right == null) return null;

    double a;
    double b;
    if (left is NumValue && right is NumValue) {
      if (left.unit == null && right.unit == null) {
        a = left.value;
        b = right.value;
      } else if (left.unit != null && right.unit != null) {
        if (!left.unit!.sameDimension(right.unit!)) return null;
        final converted = units.convert(right.value, right.unit!, left.unit!);
        if (converted == null) return null;
        a = left.value;
        b = converted;
      } else {
        return null;
      }
    } else if (left is MoneyValue && right is MoneyValue) {
      if (left.currency == right.currency) {
        a = left.value;
        b = right.value;
      } else {
        final from = rates[right.currency];
        final to = rates[left.currency];
        if (from == null || to == null) return null;
        a = left.value;
        b = right.value / from * to;
      }
    } else {
      return null;
    }

    return switch (m.group(2)) {
      '>' => a > b,
      '<' => a < b,
      '>=' => a >= b,
      '<=' => a <= b,
      '==' => a == b,
      _ => a != b,
    };
  }

  /// Total already evaluated rows without re-parsing rounded display strings.
  String? totalDisplay(Iterable<LineResult> rows, {bool allowMixed = true}) {
    final total = _grandTotal([
      for (final row in rows)
        if (!row.isSummary && row.value != null) row.value!,
    ]);
    if (total is ErrorValue || !_isFinite(total)) return null;
    if (!allowMixed && total is ListValue) return null;
    return formatValue(total, format: format);
  }

  /// Every answer above the line, grouped by unit. Mixed dimensions come back
  /// as a list ("6.36 kg, 2 m") instead of a fake single number.
  Value _grandTotal(List<Value> items) {
    final nums = items.whereType<NumValue>().toList();
    final money = items.whereType<MoneyValue>().toList();
    final out = <Value>[];

    if (money.isNotEmpty) {
      final total = _aggregate('sum', money);
      if (total is ErrorValue) return total;
      out.add(total);
    }

    final groups = <String, List<NumValue>>{};
    for (final n in nums) {
      final key = n.unit == null
          ? 'plain'
          : (n.unit!.dims.entries.toList()
                  ..sort((a, b) => a.key.compareTo(b.key)))
                .map((e) => '${e.key}:${e.value}')
                .join(',');
      groups.putIfAbsent(key, () => []).add(n);
    }
    for (final list in groups.values) {
      final unit = list.first.unit;
      var total = 0.0;
      for (final n in list) {
        if (unit == null) {
          total += n.value;
        } else {
          final c = units.convert(n.value, n.unit!, unit);
          if (c != null) total += c;
        }
      }
      out.add(NumValue(total, unit));
    }

    if (out.isEmpty) return const ErrorValue('nothing to total');
    return out.length == 1 ? out.first : ListValue(out);
  }

  Value _aggregate(String op, List<Value> items) {
    final nums = items.whereType<NumValue>().toList();
    final money = items.whereType<MoneyValue>().toList();

    if (op == 'count') return NumValue(items.length.toDouble());

    if (money.isNotEmpty && nums.isNotEmpty) {
      return const ErrorValue('mixed units');
    }

    if (money.isNotEmpty) {
      final base = money.first.currency;
      final vals = <double>[];
      for (final m in money) {
        if (m.currency == base) {
          vals.add(m.value);
          continue;
        }
        final from = rates[m.currency];
        final to = rates[base];
        if (from == null || to == null || from <= 0 || to <= 0) {
          return const ErrorValue('no rate');
        }
        vals.add(m.value / from * to);
      }
      final total = vals.fold<double>(0, (a, b) => a + b);
      switch (op) {
        case 'sum' || 'total' || 'subtotal':
          return MoneyValue(total, base);
        case 'average' || 'avg':
          return MoneyValue(total / vals.length, base);
        case 'min':
          return MoneyValue(vals.reduce((a, b) => a < b ? a : b), base);
        case 'max':
          return MoneyValue(vals.reduce((a, b) => a > b ? a : b), base);
      }
      return const ErrorValue('unknown aggregate');
    }

    if (nums.isEmpty) return const ErrorValue('nothing to sum');
    final unit = nums.first.unit;
    final vals = <double>[];
    for (final n in nums) {
      if (unit == null) {
        if (n.unit != null) return const ErrorValue('mixed units');
        vals.add(n.value);
      } else {
        if (n.unit == null) return const ErrorValue('mixed units');
        final c = units.convert(n.value, n.unit!, unit);
        if (c == null) return const ErrorValue('mixed units');
        vals.add(c);
      }
    }
    final total = vals.fold<double>(0, (a, b) => a + b);
    switch (op) {
      case 'sum' || 'total' || 'subtotal':
        return NumValue(total, unit);
      case 'average' || 'avg':
        return NumValue(total / vals.length, unit);
      case 'min':
        return NumValue(vals.reduce((a, b) => a < b ? a : b), unit);
      case 'max':
        return NumValue(vals.reduce((a, b) => a > b ? a : b), unit);
    }
    return const ErrorValue('unknown aggregate');
  }

  /// Time written the way people say it: `2h 30m`, `3 hours 20 minutes`,
  /// `1h 2m 3s`, and sums of those (`2h 30m + 45m`).
  ///
  /// An hour component is required, so a lone `45m` keeps meaning 45 metres
  /// and `5 s` keeps meaning five seconds of a unit answer, not a duration.
  Value? _durationLine(String body) {
    final into = RegExp(
      r'^(.*?)\s+in\s+(seconds?|minutes?|hours?|days?)$',
      caseSensitive: false,
    ).firstMatch(body);
    if (into != null) {
      final left = _durationLine(into.group(1)!);
      if (left is DurationValue) {
        final unit = switch (into.group(2)!.toLowerCase()) {
          'seconds' || 'second' => 's',
          'hours' || 'hour' => 'h',
          'days' || 'day' => 'day',
          _ => 'min',
        };
        final u = units.lookup(unit);
        if (u != null) {
          return NumValue(left.seconds / u.factor, u);
        }
      }
      return null;
    }

    final token = RegExp(
      r'(\d+(?:\.\d+)?)\s*(h|hr|hrs|hours?|m|min|mins|minutes?|s|sec|secs|seconds?)\b|([+-])',
      caseSensitive: false,
    );
    final all = token.allMatches(body).toList();
    if (all.isEmpty) return null;
    if (body.replaceAll(token, '').replaceAll(RegExp(r'\s'), '').isNotEmpty) {
      return null;
    }
    double? secondsOf(String unit) => switch (unit.toLowerCase()) {
      'h' || 'hr' || 'hrs' || 'hour' || 'hours' => 3600,
      'm' || 'min' || 'mins' || 'minute' || 'minutes' => 60,
      's' || 'sec' || 'secs' || 'second' || 'seconds' => 1,
      _ => null,
    };
    final time = all.where((m) => m.group(1) != null);
    if (!time.any((m) => secondsOf(m.group(2)!) == 3600)) return null;

    var total = 0.0;
    var sign = 1.0;
    for (final m in all) {
      final op = m.group(3);
      if (op != null && m.group(1) == null) {
        sign = op == '-' ? -1 : 1;
        continue;
      }
      final n = double.tryParse(m.group(1)!);
      final unit = secondsOf(m.group(2)!);
      if (n == null || unit == null) return null;
      total += sign * n * unit;
      sign = 1;
    }
    return DurationValue(total);
  }

  /// One number, read the way the lexer would read it. A grouping mark that
  /// is not exactly three digits (`1,23` in US, `1.23` in EU) must not be
  /// rewritten into a different integer.
  Value? _loneNumber(String s) {
    // A line reference that did not resolve, or `prev` on a line with nothing
    // before it, must not fall back to quoting a number out of the line.
    if (RegExp(r'\b(?:line|ln|prev)\b', caseSensitive: false).hasMatch(s)) {
      return null;
    }
    final tokens = Lexer(s, format: format).tokenize();
    // A number beside an operator is an expression we could not parse, not
    // prose to quote back: answering "rent * 12" as 12 is a wrong answer.
    for (var i = 0; i < tokens.length; i++) {
      final t = tokens[i];
      if (t.type != TokType.op) continue;
      final unary = i == 0 || tokens[i - 1].type == TokType.lparen;
      if (unary && (t.text == '-' || t.text == '+')) continue;
      return null;
    }
    final at = [
      for (var i = 0; i < tokens.length; i++)
        if (tokens[i].type == TokType.number) i,
    ];
    if (at.length != 1) return null;
    final i = at.single;
    final v = tokens[i].num;
    if (v == null || !v.isFinite) return null;
    // the sign is its own token; a minus on the first token or right after
    // an opening paren is unary
    if (i > 0 &&
        tokens[i - 1].type == TokType.op &&
        tokens[i - 1].text == '-') {
      if (i == 1 || tokens[i - 2].type == TokType.lparen) return NumValue(-v);
    }
    return NumValue(v);
  }

  /// Live completion candidates at [currentLine] for [prefix] (`rent`, `#trip`,
  /// `subtotal`). Only variables/labels defined *above* [currentLine] are
  /// offered, matching evaluation scoping.
  static List<CompletionItem> completionsFor(
    List<LineResult> results,
    int currentLine,
    String prefix,
  ) {
    final q = prefix.trim().toLowerCase();
    if (q.isEmpty) return const [];
    final out = <CompletionItem>[];
    final seen = <String>{};

    if (q.startsWith('#')) {
      for (final r in results) {
        final t = r.tag;
        if (t == null || t.isEmpty) continue;
        final token = '#$t';
        final key = token.toLowerCase();
        if (key.startsWith(q) && key != q && seen.add(key)) {
          out.add(CompletionItem(token: token, insertText: token, kind: 'tag'));
        }
      }
      return out.take(6).toList(growable: false);
    }

    final isCjk = q.runes.any((c) => c >= 0x4E00 && c <= 0x9FFF);
    if (q.length < 2 && !isCjk) return const [];

    final limit = currentLine.clamp(0, results.length);
    final varMap = <String, CompletionItem>{};
    for (var i = 0; i < limit; i++) {
      final r = results[i];
      if (r.display == null || r.isSummary) continue;
      final assign = RegExp(r'^\s*([^=<>!]+?)\s*=\s*[^=]').firstMatch(r.text);
      if (assign != null) {
        final rawName = assign.group(1)!.trim();
        if (rawName.isNotEmpty && !RegExp(r'^\d').hasMatch(rawName)) {
          final key = rawName.toLowerCase();
          varMap[key] = CompletionItem(
            token: rawName,
            insertText: rawName,
            preview: r.display,
            kind: 'var',
          );
          continue;
        }
      }
      final lbl = labelOf(r.text);
      if (lbl != null) {
        varMap.putIfAbsent(
          lbl,
          () => CompletionItem(
            token: lbl,
            insertText: lbl,
            preview: r.display,
            kind: 'label',
          ),
        );
      }
    }

    for (final entry in varMap.entries) {
      if (entry.key.startsWith(q) && entry.key != q && seen.add(entry.key)) {
        out.add(entry.value);
      }
    }

    const keywords = [
      'subtotal',
      'sum',
      'total',
      'average',
      'count',
      'grand total',
      'prev',
      '小計',
      '合共',
    ];
    for (final kw in keywords) {
      if (kw.startsWith(q) && kw != q && seen.add(kw)) {
        out.add(CompletionItem(token: kw, insertText: kw, kind: 'keyword'));
      }
    }
    return out.take(6).toList(growable: false);
  }
}
