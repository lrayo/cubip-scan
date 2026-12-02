import 'dart:async';
import 'dart:io';

import 'package:cubip_rfid/cubip_rfid.dart';
import 'package:flutter/services.dart';

import '../models/reader_device.dart';
import '../models/tag_read.dart';
import 'rfid_client.dart';
import 'usb_keyboard_wedge.dart';

class PlatformRfidClient implements RfidClient {
  PlatformRfidClient({CubipRfid? plugin, DateTime Function()? clock})
      : _plugin = plugin ?? CubipRfid(),
        _clock = clock ?? DateTime.now {
    _wedge = UsbKeyboardWedge(onEpc: _onUsbKeyboardEpc);
    _eventSub = _plugin.events().listen(_onEvent, onError: (Object e) {
      _errors.add(e.toString());
    });
  }

  final CubipRfid _plugin;
  final DateTime Function() _clock;
  late final UsbKeyboardWedge _wedge;
  StreamSubscription<Map<String, dynamic>>? _eventSub;
  bool _usbKeyboardConnected = false;
  bool _wedgeAttached = false;

  final _devices = StreamController<ReaderDevice>.broadcast();
  final _reads = StreamController<TagRead>.broadcast();
  final _connection = StreamController<ReaderConnectionState>.broadcast();
  final _errors = StreamController<String>.broadcast();

  @override
  bool get isDemo => false;

  @override
  Stream<ReaderDevice> get devices => _devices.stream;

  @override
  Stream<TagRead> get reads => _reads.stream;

  @override
  Stream<ReaderConnectionState> get connection => _connection.stream;

  @override
  Stream<String> get errors => _errors.stream;

  void _onEvent(Map<String, dynamic> event) {
    final type = event['type'] as String? ?? '';
    switch (type) {
      case 'device':
        _devices.add(ReaderDevice.fromMap(event));
      case 'connection':
        final state = event['state'] as String? ?? 'disconnected';
        if (state != 'connected' && state != 'connecting') {
          _usbKeyboardConnected = false;
          _stopWedge();
        }
        _connection.add(switch (state) {
          'connected' => ReaderConnectionState.connected,
          'connecting' => ReaderConnectionState.connecting,
          _ => ReaderConnectionState.disconnected,
        });
        final message = event['message'] as String?;
        if (message != null && message.isNotEmpty && state != 'connected') {
          _errors.add(message);
        }
      case 'read':
        try {
          _reads.add(TagRead.fromMap(event, now: _clock()));
        } on FormatException catch (e) {
          _errors.add(e.message);
        }
      case 'error':
        final message = event['message'] as String? ?? 'Error del lector';
        _errors.add(message);
    }
  }

  @override
  Future<void> requestPermissions() => _invoke('requestPermissions');

  @override
  Future<void> startScan() => _invoke('startScan');

  @override
  Future<void> stopScan() => _invoke('stopScan');

  @override
  Future<void> connect(String deviceId) async {
    _stopWedge();
    _usbKeyboardConnected = false;
    _connection.add(ReaderConnectionState.connecting);
    await _invoke('connect', {'deviceId': deviceId});
    if (deviceId.startsWith('usb-kbd:')) {
      _usbKeyboardConnected = true;
    }
  }

  @override
  Future<void> disconnect() async {
    _usbKeyboardConnected = false;
    _stopWedge();
    await _invoke('disconnect');
  }

  @override
  Future<void> startInventory() async {
    await _invoke('startInventory');
    if (_usbKeyboardConnected && !Platform.isAndroid) {
      _startWedge();
    }
  }

  @override
  Future<void> stopInventory() async {
    _stopWedge();
    await _invoke('stopInventory');
  }

  @override
  Future<void> setPower(int dBm) => _invoke('setPower', {'power': dBm});

  @override
  Future<int?> getPower() async {
    try {
      final value = await _plugin.invoke('getPower');
      if (value is int) return value;
      if (value is num) return value.toInt();
      return null;
    } on PlatformException catch (e) {
      _errors.add(e.message ?? e.code);
      return null;
    }
  }

  @override
  Future<void> applyColombiaBand() => _invoke('applyColombiaBand');

  Future<void> _invoke(String method, [Map<String, dynamic>? args]) async {
    try {
      await _plugin.invoke(method, args);
    } on PlatformException catch (e) {
      _errors.add(e.message ?? e.code);
      rethrow;
    }
  }

  void _startWedge() {
    _wedge.start();
    if (!_wedgeAttached) {
      HardwareKeyboard.instance.addHandler(_wedge.handleKeyEvent);
      _wedgeAttached = true;
    }
  }

  void _stopWedge() {
    _wedge.stop();
    if (_wedgeAttached) {
      HardwareKeyboard.instance.removeHandler(_wedge.handleKeyEvent);
      _wedgeAttached = false;
    }
  }

  void _onUsbKeyboardEpc(String epc) {
    _reads.add(TagRead(
      epc: epc,
      rssi: -50,
      antenna: 1,
      timestamp: _clock(),
    ));
  }

  @override
  void dispose() {
    _usbKeyboardConnected = false;
    _stopWedge();
    _wedge.dispose();
    _eventSub?.cancel();
    _devices.close();
    _reads.close();
    _connection.close();
    _errors.close();
  }
}
