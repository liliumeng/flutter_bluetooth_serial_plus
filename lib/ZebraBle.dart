part of flutter_bluetooth_serial_plus;

/// A peripheral found by BLE scanning (not necessarily a Zebra printer).
class ZebraBleDevice {
  final String address;
  final String? name;
  final int rssi;

  ZebraBleDevice({
    required this.address,
    required this.name,
    required this.rssi,
  });
}

/// Zebra's GATT parser transport. Independent of the Android-only SPP API.
///
/// Supports one connection. Use the identifier returned by [scan]: Android
/// returns a MAC address while iOS returns a CoreBluetooth peripheral UUID.
class ZebraBle {
  static final ZebraBle instance = ZebraBle._();
  static const MethodChannel _methods =
      MethodChannel('flutter_bluetooth_serial_plus/zebra_ble/methods');
  static const EventChannel _events =
      EventChannel('flutter_bluetooth_serial_plus/zebra_ble/events');

  late final Stream<Map<dynamic, dynamic>> _stream = _events
      .receiveBroadcastStream()
      .map((event) => Map<dynamic, dynamic>.from(event as Map));
  ZebraBleConnection? _connection;
  bool _scanning = false;
  bool _connecting = false;

  ZebraBle._();

  /// Scan all BLE advertisements; parser compatibility is checked on connect.
  Stream<ZebraBleDevice> scan({
    Duration timeout = const Duration(seconds: 10),
  }) async* {
    _checkTimeout(timeout);
    if (_scanning) throw StateError('A BLE scan is already active.');
    _scanning = true;
    final controller = StreamController<ZebraBleDevice>();
    final subscription = _stream.listen((event) {
      if (controller.isClosed) return;
      switch (event['type']) {
        case 'device':
          controller.add(ZebraBleDevice(
            address: event['address'] as String,
            name: event['name'] as String?,
            rssi: event['rssi'] as int,
          ));
          break;
        case 'scanStopped':
          controller.close();
          break;
        case 'error':
          controller.addError(PlatformException(
            code: event['code'] as String? ?? 'scan_error',
            message: event['message'] as String?,
          ));
          controller.close();
          break;
      }
    }, onError: controller.addError);
    try {
      await _methods.invokeMethod<void>('startScan', {
        'timeoutMs': timeout.inMilliseconds,
      });
      yield* controller.stream;
    } finally {
      try {
        await stopScan();
      } finally {
        await subscription.cancel();
        if (!controller.isClosed) controller.close();
        _scanning = false;
      }
    }
  }

  Future<void> stopScan() => _methods.invokeMethod<void>('stopScan');

  /// Completes only after the Zebra parser and writable characteristic exist.
  Future<ZebraBleConnection> connect(
    String address, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    _checkTimeout(timeout);
    if (address.isEmpty) throw ArgumentError.value(address, 'address');
    if (_connecting ||
        (_connection?.isConnected ?? false) ||
        (_connection?._closing ?? false)) {
      throw StateError('A Zebra BLE connection is already active.');
    }
    _connecting = true;
    final connection = ZebraBleConnection._(_stream);
    try {
      await _methods.invokeMethod<void>('connect', {
        'address': address,
        'timeoutMs': timeout.inMilliseconds,
      });
      if (connection._disconnected) {
        throw StateError('Printer disconnected during connection setup.');
      }
      connection._connected = true;
      _connection = connection;
      return connection;
    } catch (_) {
      await connection._subscription.cancel();
      await connection._input.close();
      rethrow;
    } finally {
      _connecting = false;
    }
  }

  static void _checkTimeout(Duration timeout) {
    if (timeout.inMilliseconds <= 0 || timeout.inMilliseconds > 2147483647) {
      throw ArgumentError.value(timeout, 'timeout', 'Must be 1ms–24 days.');
    }
  }
}

/// A ready Zebra BLE parser connection, not a confirmation of physical printing.
class ZebraBleConnection {
  final StreamController<Uint8List> _input =
      StreamController<Uint8List>.broadcast();
  late final StreamSubscription<Map<dynamic, dynamic>> _subscription;
  bool _connected = false;
  bool _disconnected = false;
  bool _closing = false;
  Future<void>? _closeFuture;
  Future<void> _pending = Future<void>.value();

  ZebraBleConnection._(Stream<Map<dynamic, dynamic>> events) {
    _subscription = events.listen((event) {
      if (event['type'] == 'data' && !_input.isClosed) {
        _input.add(Uint8List.fromList((event['bytes'] as List).cast<int>()));
      } else if (event['type'] == 'disconnected') {
        _connected = false;
        _disconnected = true;
        _input.close();
        _subscription.cancel();
      }
    }, onError: (Object error, StackTrace stack) {
      if (!_input.isClosed) _input.addError(error, stack);
    });
  }

  bool get isConnected => _connected;
  Stream<Uint8List> get input => _input.stream;

  /// Writes bytes unchanged, in order. Native code chunks and acknowledges them.
  ///
  /// A timeout fails the connection; never automatically retry a print job,
  /// because the printer may have received part or all of it.
  Future<void> write(
    Uint8List bytes, {
    Duration timeout = const Duration(seconds: 60),
  }) {
    ZebraBle._checkTimeout(timeout);
    if (!isConnected) return Future.error(StateError('Not connected.'));
    final copy = Uint8List.fromList(bytes);
    final operation = _pending.then((_) async {
      if (!isConnected) throw StateError('Not connected.');
      if (copy.isEmpty) return;
      await ZebraBle._methods.invokeMethod<void>('write', {
        'bytes': copy,
        'timeoutMs': timeout.inMilliseconds,
      });
    });
    _pending = operation.then<void>((_) {}, onError: (Object _) {});
    return operation;
  }

  /// Sends ZPL as UTF-8. Font/code-page selection remains the caller's concern.
  Future<void> printZpl(
    String zpl, {
    Duration timeout = const Duration(seconds: 60),
  }) =>
      write(Uint8List.fromList(utf8.encode(zpl)), timeout: timeout);

  Future<void> close() => _closeFuture ??= _close();

  Future<void> _close() async {
    if (!_disconnected) {
      _closing = true;
      _connected = false;
      try {
        await ZebraBle._methods.invokeMethod<void>('disconnect');
      } finally {
        _disconnected = true;
        await _subscription.cancel();
        // A paused input consumer must not delay releasing the transport.
        _input.close();
        _closing = false;
      }
    }
  }
}
