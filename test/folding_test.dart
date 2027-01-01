import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallynote/data/document.dart';
import 'package:tallynote/engine/engine.dart';
import 'package:tallynote/ui/editor_pane.dart';
import 'package:tallynote/ui/folding.dart';

void main() {
  const doc = ['# A', '100', '200', '# B', '300'];

  PaneState paneWith(String content) {
    final store = DocumentStore();
    final sheet = store.create()..content = content;
    final pane = PaneState(
      store: store,
      sheetId: sheet.id,
      makeEngine: SheetEngine.new,
      answerW: 212,
    )..load(sheet.id);
    addTearDown(store.dispose);
    addTearDown(pane.dispose);
    return pane;
  }

  test('folding preserves references and totals across section boundaries', () {
    const text = '# A\n**rent** = 100\n20\n# B\nrent + line 3\ngrand total';
    final pane = paneWith(text);
    expect(pane.sheetTotalDisplay, '240');
    pane.toggleFold(0);
    expect(pane.dirty, isFalse);
    expect(pane.results[1].display, isNull);
    expect(pane.results[3].display, '120');
    expect(pane.results.last.display, '240');
    expect(pane.sheetTotalDisplay, '240');
    pane.toggleFold(3);
    pane.rebuildEngine();
    expect(pane.controller.text.split('\n').last, endsWith('· 120'));
    expect(pane.sheetTotalDisplay, '240');
    pane.toggleAllFolds();
    expect(pane.controller.text, text);
    expect(pane.results.last.display, '240');
  });

  test('selection totals use unrounded amounts and an exclusive end', () {
    const text = '\$1 / 3\n\$1 / 3\n\$1 / 3\n\$500';
    final pane = paneWith(text);
    pane.controller.selection = TextSelection(
      baseOffset: 0,
      extentOffset: text.indexOf(r'$500'),
    );
    expect(pane.selectionSummary, (3, r'$1.00'));
  });

  test('folding replaces a section body with one summary line', () {
    final r = foldDocument(doc, {0});
    expect(r.visibleLines.length, 4);
    expect(r.visibleLines[0], '# A');
    expect(r.visibleLines[1], contains('2 lines'));
    expect(r.visibleLines[2], '# B');
    expect(r.visibleLines[3], '300');
    // the summary carries the section total
    expect(r.visibleLines[1], contains('300'));
    // map: summary has no original line
    expect(r.map[1], -1);
    expect(r.map[3], 4);
  });

  test('unfolded sections keep every line', () {
    final r = foldDocument(doc, {});
    expect(r.visibleLines, doc);
    expect(r.map, [0, 1, 2, 3, 4]);
    expect(r.foldable, {0, 3});
  });

  test('an empty section has nothing to fold', () {
    final r = foldDocument(['# A', '# B', '1'], {0});
    expect(r.visibleLines, ['# A', '# B', '1']);
  });

  test('folding the last section works', () {
    final r = foldDocument(doc, {3});
    // one body line is replaced by one summary line: same length, no loss
    expect(r.visibleLines.length, doc.length);
    expect(r.visibleLines.last, contains('1 line'));
    expect(r.map.last, -1);
  });
}
