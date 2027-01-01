import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tallynote/data/document.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.flutter.io/shared_preferences');
  const key = 'flutter.tallynote.sheets.v1';
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    SharedPreferences.resetStatic();
  });

  for (final throws in [false, true]) {
    test('protects the original when backup fails (throws = $throws)', () async {
      final writes = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getAll') return {key: '{"sheets":['};
        final target = call.arguments['key'] as String;
        writes.add(target);
        if (target == '$key.bak') {
          if (throws) throw PlatformException(code: 'quota');
          return false;
        }
        return true;
      });

      final store = DocumentStore();
      await store.load();
      store.update(store.activeId!, content: 'new text');
      await Future<void>.delayed(Duration.zero);
      expect(writes, ['$key.bak']);
      expect(store.saveFailed, isTrue);
    });
  }

  test('a failed document write does not advance the active sheet', () async {
    final writes = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getAll') return <String, Object>{};
      writes.add(call.arguments['key'] as String);
      return false;
    });
    final store = DocumentStore();
    await store.load();
    store.create();
    await Future<void>.delayed(Duration.zero);
    expect(writes, [key]);
    expect(store.saveFailed, isTrue);
  });

  test('active sheet write errors clear on the next successful save', () async {
    var reject = true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getAll') return <String, Object>{};
      if (reject && call.arguments['key'] == 'flutter.tallynote.active.v1') {
        throw PlatformException(code: 'quota');
      }
      return true;
    });
    final store = DocumentStore();
    await store.load();
    final sheet = store.create();
    await Future<void>.delayed(Duration.zero);
    expect(store.saveFailed, isTrue);
    reject = false;
    store.update(sheet.id, content: 'retry');
    await Future<void>.delayed(Duration.zero);
    expect(store.saveFailed, isFalse);
  });
}
