import 'dart:async';

import 'package:flutter/services.dart';

class UsbKeyboardWedge {
  UsbKeyboardWedge({
    required this.onEpc,
    this.flushTimeout = const Duration(milliseconds: 200),
    this.minLength = 4,
  });

  final void Function(String epc) onEpc;
  final Duration flushTimeout;
  final int minLength;

  final StringBuffer _buffer = StringBuffer();
  Timer? _timer;
  bool _active = false;

  bool get isActive => _active;

  void start() {
    _active = true;
    _resetBuffer();
  }

  void stop() {
    _active = false;
    _resetBuffer();
  }

  void dispose() {
    stop();
  }

  bool handleKeyEvent(KeyEvent event) {
    if (!_active) return false;

    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.tab) {
      if (event is KeyDownEvent) {
        _flush();
      }
      return true;
    }

    if (event is! KeyDownEvent) {
      return false;
    }

    final char = _extractPrintableAscii(event);
    if (char == null) {
      return false;
    }

    _buffer.write(char);
    _timer?.cancel();
    _timer = Timer(flushTimeout, _flush);
    return true;
  }

  String? _extractPrintableAscii(KeyDownEvent event) {
    final char = event.character;
    if (char != null && char.length == 1) {
      final code = char.codeUnitAt(0);
      if (code >= 0x21 && code <= 0x7E) {
        return char;
      }
    }
    final label = event.logicalKey.keyLabel;
    if (label.length == 1) {
      final code = label.codeUnitAt(0);
      final isAlphaNum = (code >= 0x30 && code <= 0x39) ||
          (code >= 0x41 && code <= 0x5A) ||
          (code >= 0x61 && code <= 0x7A);
      if (isAlphaNum || label == '-' || label == '_') {
        return label;
      }
    }
    return null;
  }

  void _flush() {
    _timer?.cancel();
    _timer = null;
    if (_buffer.isEmpty) return;
    final epc = _buffer.toString().trim().toUpperCase();
    _buffer.clear();
    if (epc.length >= minLength) {
      onEpc(epc);
    }
  }

  void _resetBuffer() {
    _timer?.cancel();
    _timer = null;
    _buffer.clear();
  }
}
