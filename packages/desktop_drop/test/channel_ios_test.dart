import 'dart:async';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

const _channel = MethodChannel('desktop_drop');
const _photo = {'id': 7, 'name': 'IMG_1', 'isDirectory': false};

/// Plays one call from the iOS plugin and returns Dart's answer to it.
Future<Object?> _fromIOS(String method, [Object? arguments]) async {
  final answer = Completer<ByteData?>();
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(
    _channel.name,
    _channel.codec.encodeMethodCall(MethodCall(method, arguments)),
    answer.complete,
  );
  return _channel.codec.decodeEnvelope((await answer.future)!);
}

void main() {
  late List<DropDoneDetails> drops;

  Future<void> pumpTarget(WidgetTester tester) async {
    drops = [];
    await tester.pumpWidget(
      Align(
        alignment: Alignment.topLeft,
        child: DropTarget(
          onDragDone: drops.add,
          child: const SizedBox.square(dimension: 100),
        ),
      ),
    );
  }

  void answerLoads(
    WidgetTester tester,
    Future<Object?> Function(MethodCall) f,
  ) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, f);
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        _channel,
        null,
      ),
    );
  }

  testWidgets('tells iOS whether a target is under the drag', (tester) async {
    await pumpTarget(tester);

    expect(await _fromIOS('entered', [300.0, 300.0]), isFalse);
    expect(await _fromIOS('updated', [50.0, 50.0]), isTrue);
    expect(await _fromIOS('updated', [300.0, 300.0]), isFalse);
    expect(await _fromIOS('performOperation_ios', [_photo]), isFalse);
    expect(drops, isEmpty);
  });

  testWidgets('delivers a drop at once and its file when it arrives', (
    tester,
  ) async {
    await pumpTarget(tester);
    final arrival = Completer<Object?>();
    final asked = <Object?>[];
    answerLoads(tester, (call) {
      asked.add(call.arguments);
      return arrival.future;
    });

    await _fromIOS('entered', [50.0, 50.0]);
    expect(await _fromIOS('performOperation_ios', [_photo]), isTrue);

    final item = drops.single.files.single as DropItemPromise;
    expect(item.name, 'IMG_1');
    expect(item.path, isEmpty);
    expect(item.isDirectory, isFalse);

    DropItem? loaded;
    unawaited(item.loaded.then((value) => loaded = value));
    await tester.pump();
    expect(loaded, isNull);

    arrival.complete({
      'path': '/cache/desktop_drop/1/IMG_1.HEIC',
      'isDirectory': false,
    });
    await tester.pump();
    expect(loaded, isA<DropItemFile>());
    expect(loaded!.path, '/cache/desktop_drop/1/IMG_1.HEIC');
    expect(loaded!.fromPromise, isTrue);
    // Asked for once, however often it is awaited.
    await item.loaded;
    expect(asked, [7]);
  });

  testWidgets('a folder arrives as one, and a canceled item as null', (
    tester,
  ) async {
    await pumpTarget(tester);
    answerLoads(
      tester,
      (call) async => call.arguments == 1
          ? {'path': '/cache/desktop_drop/2/Trip', 'isDirectory': true}
          : null,
    );

    await _fromIOS('entered', [50.0, 50.0]);
    await _fromIOS('performOperation_ios', [
      {'id': 1, 'name': 'Trip', 'isDirectory': true},
      {'id': 2, 'name': 'Long video', 'isDirectory': false},
    ]);

    final items = drops.single.files.cast<DropItemPromise>();
    expect(await items.first.loaded, isA<DropItemDirectory>());
    expect(await items.last.loaded, isNull);
  });

  testWidgets('a target removed mid-drag no longer counts', (tester) async {
    await pumpTarget(tester);
    expect(await _fromIOS('entered', [50.0, 50.0]), isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(await _fromIOS('updated', [50.0, 50.0]), isFalse);
  });
}
