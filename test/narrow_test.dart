import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tallynote/main.dart';
import 'package:tallynote/ui/editor_view.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  Future<void> bootAt(WidgetTester tester, Size size) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const TallynoteApp());
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump(const Duration(milliseconds: 60));
  }

  testWidgets('long answers do not overflow a phone-width layout', (
    tester,
  ) async {
    await bootAt(tester, const Size(360, 720));
    final editor = find.descendant(
      of: find.byType(EditorView),
      matching: find.byType(TextField),
    );
    await tester.enterText(editor, '123456789*987654321\n100/3\n-\$12,345.67');
    await tester.pump(const Duration(milliseconds: 80));

    expect(tester.takeException(), isNull);
  });

  testWidgets('answers fit inside the column when it is dragged narrow', (
    tester,
  ) async {
    await bootAt(tester, const Size(1280, 800));
    final editor = find.descendant(
      of: find.byType(EditorView),
      matching: find.byType(TextField),
    );
    await tester.enterText(editor, '123456789*987654321');
    await tester.pump(const Duration(milliseconds: 60));

    // drag the divider far to the right, shrinking the answer column
    final splitter = find.byType(GestureDetector).last;
    await tester.drag(splitter, const Offset(600, 0));
    await tester.pump(const Duration(milliseconds: 80));

    expect(tester.takeException(), isNull);
  });

  testWidgets('closing phone drawer via sidebar close button succeeds cleanly', (
    tester,
  ) async {
    await bootAt(tester, const Size(400, 800));
    await tester.tap(find.byIcon(Icons.menu).first);
    await tester.pumpAndSettle();

    final scaffold = tester.state<ScaffoldState>(find.byType(Scaffold));
    expect(scaffold.isDrawerOpen, isTrue);

    await tester.tap(find.byIcon(Icons.keyboard_double_arrow_left));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(scaffold.isDrawerOpen, isFalse);
  });
}
