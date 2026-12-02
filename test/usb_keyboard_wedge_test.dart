import 'package:cubip_scan/rfid/usb_keyboard_wedge.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

KeyDownEvent _keyDown(LogicalKeyboardKey key, {String? character}) {
  return KeyDownEvent(
    physicalKey: PhysicalKeyboardKey.keyA,
    logicalKey: key,
    character: character,
    timeStamp: Duration.zero,
  );
}

KeyUpEvent _keyUp(LogicalKeyboardKey key) {
  return KeyUpEvent(
    physicalKey: PhysicalKeyboardKey.keyA,
    logicalKey: key,
    timeStamp: Duration.zero,
  );
}

void main() {
  test('captura EPC en minúsculas terminado en Enter y lo normaliza a mayúsculas', () {
    final captured = <String>[];
    final wedge = UsbKeyboardWedge(onEpc: captured.add)..start();

    for (final ch in 'e280117000000201'.split('')) {
      final handled = wedge.handleKeyEvent(
        _keyDown(LogicalKeyboardKey(ch.codeUnitAt(0)), character: ch),
      );
      expect(handled, isTrue);
    }

    expect(wedge.handleKeyEvent(_keyDown(LogicalKeyboardKey.enter)), isTrue);
    expect(wedge.handleKeyEvent(_keyUp(LogicalKeyboardKey.enter)), isTrue);
    expect(captured, ['E280117000000201']);

    wedge.dispose();
  });

  test('captura EPC tras timeout de 200ms cuando el lector no envía Enter', () async {
    final captured = <String>[];
    final wedge = UsbKeyboardWedge(
      onEpc: captured.add,
      flushTimeout: const Duration(milliseconds: 40),
    )..start();

    for (final ch in 'E200ABCD'.split('')) {
      wedge.handleKeyEvent(
        _keyDown(LogicalKeyboardKey(ch.codeUnitAt(0)), character: ch),
      );
    }
    expect(captured, isEmpty);

    await Future<void>.delayed(const Duration(milliseconds: 70));
    expect(captured, ['E200ABCD']);

    wedge.dispose();
  });

  test('descarta ruido corto y permanece inactivo tras stop()', () {
    final captured = <String>[];
    final wedge = UsbKeyboardWedge(onEpc: captured.add)..start();

    for (final ch in 'AB1'.split('')) {
      wedge.handleKeyEvent(
        _keyDown(LogicalKeyboardKey(ch.codeUnitAt(0)), character: ch),
      );
    }
    wedge.handleKeyEvent(_keyDown(LogicalKeyboardKey.enter));
    expect(captured, isEmpty);

    wedge.stop();
    expect(
      wedge.handleKeyEvent(_keyDown(LogicalKeyboardKey.keyE, character: 'E')),
      isFalse,
    );
    expect(wedge.handleKeyEvent(_keyDown(LogicalKeyboardKey.enter)), isFalse);
    expect(captured, isEmpty);

    wedge.dispose();
  });
}
