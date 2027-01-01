import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tallynote/engine/engine.dart';
import 'package:tallynote/engine/mcp_server.dart';
import 'package:tallynote/engine/values.dart';

void main() {
  test('SheetEngine uses built-in fallback exchange rates by default', () {
    final engine = SheetEngine(now: DateTime(2026, 10, 30, 9));
    final eur = engine.evaluate(['100 USD in EUR']).first;
    expect(eur.display, '€92.00');
    expect((eur.value as MoneyValue).currency, 'EUR');

    final twd = engine.evaluate(['100 USD in TWD']).first;
    expect(twd.display, r'NT$3,220.00');
    expect((twd.value as MoneyValue).currency, 'TWD');
  });

  test('MCP convert works with default built-in exchange rates', () {
    const server = McpServer();
    final resp = server.handleMessage({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'tools/call',
      'params': {
        'name': 'convert',
        'arguments': {'amount': '100 USD', 'to': 'EUR'},
      },
    });
    expect(resp, isNotNull);
    final result = resp!['result'] as Map<String, Object?>;
    expect(result['isError'], isNot(true));
    final content = (result['content'] as List).first as Map<String, Object?>;
    final payload = jsonDecode(content['text'] as String) as Map<String, Object?>;
    expect(payload['display'], '€92.00');
  });

  test('non-finite answers are isolated before CLI and MCP JSON encoding', () {
    final rows = SheetEngine().evaluate(['10^400', 'sqrt(-1)', '3', 'sum']);
    for (final row in rows.take(2)) {
      expect(row.engineError, isTrue);
      expect(row.value, isNull);
    }
    expect(rows.last.display, '3');
    expect(
      () => jsonEncode(rows.map((r) => valueToJson(r.value)).toList()),
      returnsNormally,
    );
  });

  test('MCP eval_sheet defaults to non-strict while calc defaults to strict', () {
    const server = McpServer();

    final sheetResp = server.handleMessage({
      'jsonrpc': '2.0',
      'id': 2,
      'method': 'tools/call',
      'params': {
        'name': 'eval_sheet',
        'arguments': {
          'lines': ['午餐 120'],
        },
      },
    });
    final sheetResult = sheetResp!['result'] as Map<String, Object?>;
    final sheetContent =
        (sheetResult['content'] as List).first as Map<String, Object?>;
    final sheetPayload =
        jsonDecode(sheetContent['text'] as String) as Map<String, Object?>;
    final rows = sheetPayload['lines'] as List;
    expect((rows.single as Map<String, Object?>)['display'], '120');

    final calcResp = server.handleMessage({
      'jsonrpc': '2.0',
      'id': 3,
      'method': 'tools/call',
      'params': {
        'name': 'calc',
        'arguments': {'expression': '午餐 120'},
      },
    });
    final calcResult = calcResp!['result'] as Map<String, Object?>;
    final calcContent =
        (calcResult['content'] as List).first as Map<String, Object?>;
    final calcPayload =
        jsonDecode(calcContent['text'] as String) as Map<String, Object?>;
    expect(calcPayload['display'], isNull);
  });

  test('MCP tool call catches internal errors and returns JSON-RPC -32603', () {
    const server = McpServer();
    final resp = server.handleMessage({
      'jsonrpc': '2.0',
      'id': 4,
      'method': 'tools/call',
      'params': {
        'name': 'calc',
        'arguments': {'expression': '1+1', 'format': 123},
      },
    });
    expect(resp, isNotNull);
    final error = resp!['error'] as Map<String, Object?>;
    expect(error['code'], -32603);
    expect(resp['id'], 4);
  });
}
