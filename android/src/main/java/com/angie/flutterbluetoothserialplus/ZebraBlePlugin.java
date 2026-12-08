package com.angie.flutterbluetoothserialplus;

import android.Manifest;
import android.annotation.SuppressLint;
import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.bluetooth.BluetoothGatt;
import android.bluetooth.BluetoothGattCallback;
import android.bluetooth.BluetoothGattCharacteristic;
import android.bluetooth.BluetoothGattDescriptor;
import android.bluetooth.BluetoothGattService;
import android.bluetooth.BluetoothManager;
import android.bluetooth.BluetoothProfile;
import android.bluetooth.le.BluetoothLeScanner;
import android.bluetooth.le.ScanCallback;
import android.bluetooth.le.ScanResult;
import android.content.Context;
import android.content.pm.PackageManager;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import androidx.core.content.ContextCompat;
import java.util.Arrays;
import java.util.HashMap;
import java.util.Map;
import java.util.UUID;
import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.EventChannel;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;

/** Single Zebra parser connection; mutable state is confined to the main thread. */
@SuppressLint("MissingPermission")
final class ZebraBlePlugin implements MethodChannel.MethodCallHandler, EventChannel.StreamHandler {
    private static final UUID SERVICE = UUID.fromString("38eb4a80-c570-11e3-9507-0002a5d5c51b");
    private static final UUID WRITE = UUID.fromString("38eb4a82-c570-11e3-9507-0002a5d5c51b");
    private static final UUID READ = UUID.fromString("38eb4a81-c570-11e3-9507-0002a5d5c51b");
    private static final UUID CCC = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb");
    private final Context context;
    private final BluetoothAdapter adapter;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final MethodChannel methods;
    private final EventChannel events;
    private EventChannel.EventSink sink;
    private BluetoothLeScanner scanner;
    private ScanCallback scanCallback;
    private BluetoothGatt gatt;
    private BluetoothGattCharacteristic writeCharacteristic;
    private boolean ready;
    private int chunkSize = 20;
    private MethodChannel.Result connectResult;
    private MethodChannel.Result writeResult;
    private byte[] payload;
    private int offset;
    private int pendingLength;
    private Runnable scanTimeout;
    private Runnable connectTimeout;
    private Runnable writeTimeout;

    ZebraBlePlugin(Context context, BinaryMessenger messenger) {
        this.context = context;
        BluetoothManager manager = (BluetoothManager) context.getSystemService(Context.BLUETOOTH_SERVICE);
        adapter = manager == null ? null : manager.getAdapter();
        methods = new MethodChannel(messenger, "flutter_bluetooth_serial_plus/zebra_ble/methods");
        events = new EventChannel(messenger, "flutter_bluetooth_serial_plus/zebra_ble/events");
        methods.setMethodCallHandler(this);
        events.setStreamHandler(this);
    }

    @Override public void onListen(Object arguments, EventChannel.EventSink sink) {
        this.sink = sink;
    }

    @Override public void onCancel(Object arguments) {
        stopScan();
        disconnect("disconnected", "BLE event listener closed");
        sink = null;
    }

    void dispose() {
        stopScan();
        disconnect("disconnected", "Flutter engine detached");
        methods.setMethodCallHandler(null);
        events.setStreamHandler(null);
        sink = null;
    }

    private void emit(String type) {
        Map<String, Object> event = new HashMap<>();
        event.put("type", type);
        emit(event);
    }

    private void emit(Map<String, Object> event) {
        if (sink != null) sink.success(event);
    }

    private boolean permitted(String permission) {
        return ContextCompat.checkSelfPermission(context, permission) == PackageManager.PERMISSION_GRANTED;
    }

    private boolean checkAccess(boolean scanning, MethodChannel.Result result) {
        if (adapter == null) {
            result.error("bluetooth_unavailable", "This device has no Bluetooth adapter", null);
            return false;
        }
        if (Build.VERSION.SDK_INT >= 31) {
            if (!permitted(Manifest.permission.BLUETOOTH_CONNECT)
                    || (scanning && !permitted(Manifest.permission.BLUETOOTH_SCAN))) {
                result.error("permission_denied", "Grant Nearby devices permission before using BLE", null);
                return false;
            }
        } else if (Build.VERSION.SDK_INT >= 23 && scanning
                && !permitted(Manifest.permission.ACCESS_FINE_LOCATION)) {
            result.error("permission_denied", "Grant precise location permission for BLE scanning on Android 6–11", null);
            return false;
        }
        if (!adapter.isEnabled()) {
            result.error("bluetooth_unavailable", "Enable Bluetooth before using BLE", null);
            return false;
        }
        return true;
    }

    private long timeout(MethodCall call, long fallback) {
        Number value = call.argument("timeoutMs");
        long milliseconds = value == null ? fallback : value.longValue();
        if (milliseconds <= 0 || milliseconds > Integer.MAX_VALUE) {
            throw new IllegalArgumentException("timeoutMs must be between 1 and 2147483647");
        }
        return milliseconds;
    }

    @Override public void onMethodCall(MethodCall call, MethodChannel.Result result) {
        try {
            switch (call.method) {
                case "startScan":
                    if (checkAccess(true, result)) startScan(timeout(call, 10000), result);
                    break;
                case "stopScan":
                    stopScan();
                    result.success(null);
                    break;
                case "connect":
                    if (checkAccess(false, result)) {
                        String address = call.argument("address");
                        if (address == null || !BluetoothAdapter.checkBluetoothAddress(address)) {
                            result.error("invalid_argument", "address must be a Bluetooth MAC address", null);
                        } else {
                            connect(address, timeout(call, 20000), result);
                        }
                    }
                    break;
                case "write":
                    if (checkAccess(false, result)) {
                        byte[] bytes = call.argument("bytes");
                        if (bytes == null) {
                            result.error("invalid_argument", "bytes is required", null);
                        } else {
                            write(bytes, timeout(call, 60000), result);
                        }
                    }
                    break;
                case "disconnect":
                    disconnect("disconnected", "Connection closed");
                    result.success(null);
                    break;
                default:
                    result.notImplemented();
            }
        } catch (SecurityException ex) {
            result.error("permission_denied", ex.getMessage(), null);
        } catch (IllegalArgumentException | ClassCastException ex) {
            result.error("invalid_argument", ex.getMessage(), null);
        }
    }

    private void startScan(long milliseconds, MethodChannel.Result result) {
        if (scanCallback != null) {
            result.error("busy", "A BLE scan is already active", null);
            return;
        }
        scanner = adapter.getBluetoothLeScanner();
        if (scanner == null) {
            result.error("bluetooth_unavailable", "BLE scanner unavailable", null);
            return;
        }
        ScanCallback callback = new ScanCallback() {
            @Override public void onScanResult(int callbackType, ScanResult found) {
                main.post(() -> {
                    if (scanCallback != this) return;
                    try {
                        Map<String, Object> event = new HashMap<>();
                        event.put("type", "device");
                        event.put("address", found.getDevice().getAddress());
                        event.put("name", found.getScanRecord() == null ? null : found.getScanRecord().getDeviceName());
                        event.put("rssi", found.getRssi());
                        emit(event);
                    } catch (SecurityException ex) {
                        Map<String, Object> error = new HashMap<>();
                        error.put("type", "error");
                        error.put("code", "permission_denied");
                        error.put("message", "Bluetooth permission was revoked during scanning");
                        emit(error);
                        stopScan();
                    }
                });
            }
            @Override public void onScanFailed(int errorCode) {
                main.post(() -> {
                    if (scanCallback != this) return;
                    Map<String, Object> event = new HashMap<>();
                    event.put("type", "error");
                    event.put("code", "scan_failed");
                    event.put("message", "Android BLE scan failed: " + errorCode);
                    emit(event);
                    stopScan();
                });
            }
        };
        scanCallback = callback;
        try {
            scanner.startScan(callback);
        } catch (RuntimeException ex) {
            stopScan();
            result.error("scan_failed", ex.getMessage(), null);
            return;
        }
        scanTimeout = this::stopScan;
        main.postDelayed(scanTimeout, milliseconds);
        result.success(null);
    }

    private void stopScan() {
        if (scanTimeout != null) main.removeCallbacks(scanTimeout);
        scanTimeout = null;
        ScanCallback old = scanCallback;
        scanCallback = null;
        if (old != null) {
            try {
                if (scanner != null) scanner.stopScan(old);
            } catch (RuntimeException ignored) {
                // Permissions / adapter can change while scanning.
            }
            emit("scanStopped");
        }
        scanner = null;
    }

    private void connect(String address, long milliseconds, MethodChannel.Result result) {
        if (gatt != null || connectResult != null) {
            result.error("busy", "A Zebra BLE connection is already active", null);
            return;
        }
        stopScan();
        connectResult = result;
        connectTimeout = () -> disconnect("connection_timeout", "Timed out discovering the Zebra parser");
        main.postDelayed(connectTimeout, milliseconds);
        BluetoothDevice device = adapter.getRemoteDevice(address);
        try {
            if (Build.VERSION.SDK_INT >= 23) {
                gatt = device.connectGatt(context, false, callback, BluetoothDevice.TRANSPORT_LE);
            } else {
                gatt = device.connectGatt(context, false, callback);
            }
            if (gatt == null) disconnect("connection_failed", "Could not create GATT connection");
        } catch (RuntimeException ex) {
            disconnect(ex instanceof SecurityException ? "permission_denied" : "connection_failed", ex.getMessage());
        }
    }

    private final BluetoothGattCallback callback = new BluetoothGattCallback() {
        @Override public void onConnectionStateChange(BluetoothGatt connection, int status, int state) {
            main.post(() -> {
                if (gatt != connection) return;
                if (status != BluetoothGatt.GATT_SUCCESS || state == BluetoothProfile.STATE_DISCONNECTED) {
                    disconnect("disconnected", "BLE disconnected (GATT status " + status + ")");
                } else if (state == BluetoothProfile.STATE_CONNECTED) {
                    try {
                        if (!connection.discoverServices()) {
                            disconnect("connection_failed", "Service discovery could not start");
                        }
                    } catch (RuntimeException ex) {
                        disconnect("connection_failed", ex.getMessage());
                    }
                }
            });
        }

        @Override public void onServicesDiscovered(BluetoothGatt connection, int status) {
            main.post(() -> {
                if (gatt != connection) return;
                if (status != BluetoothGatt.GATT_SUCCESS) {
                    disconnect("connection_failed", "Service discovery failed: " + status);
                    return;
                }
                BluetoothGattService service = connection.getService(SERVICE);
                if (service == null) {
                    disconnect("service_not_found", "Printer does not expose the Zebra BLE parser service");
                    return;
                }
                writeCharacteristic = service.getCharacteristic(WRITE);
                if (writeCharacteristic == null
                        || (writeCharacteristic.getProperties() & BluetoothGattCharacteristic.PROPERTY_WRITE) == 0) {
                    disconnect("characteristic_not_found", "Zebra parser has no write-with-response characteristic");
                    return;
                }
                setupIndications(connection, service.getCharacteristic(READ));
            });
        }

        @Override public void onDescriptorWrite(BluetoothGatt connection, BluetoothGattDescriptor descriptor, int status) {
            main.post(() -> {
                if (gatt == connection && connectResult != null) {
                    // Receiving indications is optional; writing remains usable.
                    connected();
                }
            });
        }

        @Override public void onMtuChanged(BluetoothGatt connection, int mtu, int status) {
            main.post(() -> {
                if (gatt == connection && status == BluetoothGatt.GATT_SUCCESS) {
                    chunkSize = Math.max(1, Math.min(512, mtu - 3));
                }
            });
        }

        @Override public void onCharacteristicWrite(BluetoothGatt connection,
                BluetoothGattCharacteristic characteristic, int status) {
            main.post(() -> {
                if (gatt != connection || writeResult == null || !WRITE.equals(characteristic.getUuid())) return;
                if (status != BluetoothGatt.GATT_SUCCESS) {
                    disconnect("write_failed", "Printer rejected BLE fragment: " + status);
                    return;
                }
                offset += pendingLength;
                sendNextChunk();
            });
        }

        @SuppressWarnings("deprecation")
        @Override public void onCharacteristicChanged(BluetoothGatt connection, BluetoothGattCharacteristic characteristic) {
            byte[] value = characteristic.getValue();
            if (value != null) receive(connection, characteristic, value.clone());
        }

        @Override public void onCharacteristicChanged(BluetoothGatt connection,
                BluetoothGattCharacteristic characteristic, byte[] value) {
            receive(connection, characteristic, value.clone());
        }
    };

    private void receive(BluetoothGatt connection, BluetoothGattCharacteristic characteristic, byte[] value) {
        main.post(() -> {
            if (gatt != connection || !READ.equals(characteristic.getUuid())) return;
            Map<String, Object> event = new HashMap<>();
            event.put("type", "data");
            event.put("bytes", value);
            emit(event);
        });
    }

    @SuppressWarnings("deprecation")
    private void setupIndications(BluetoothGatt connection, BluetoothGattCharacteristic read) {
        BluetoothGattDescriptor ccc = read == null ? null : read.getDescriptor(CCC);
        if (ccc == null || (read.getProperties() & BluetoothGattCharacteristic.PROPERTY_INDICATE) == 0) {
            connected();
            return;
        }
        try {
            if (!connection.setCharacteristicNotification(read, true)) {
                connected();
                return;
            }
            ccc.setValue(BluetoothGattDescriptor.ENABLE_INDICATION_VALUE);
            if (!connection.writeDescriptor(ccc)) {
                connected();
            }
        } catch (RuntimeException ex) {
            disconnect("connection_failed", ex.getMessage());
        }
    }

    private void connected() {
        if (connectTimeout != null) main.removeCallbacks(connectTimeout);
        connectTimeout = null;
        ready = true;
        MethodChannel.Result result = connectResult;
        connectResult = null;
        if (result != null) result.success(null);
    }

    private void write(byte[] bytes, long milliseconds, MethodChannel.Result result) {
        if (!ready || gatt == null) {
            result.error("disconnected", "No ready Zebra BLE connection", null);
            return;
        }
        if (writeResult != null) {
            result.error("busy", "A BLE write is already active", null);
            return;
        }
        payload = bytes;
        offset = 0;
        writeResult = result;
        writeTimeout = () -> disconnect("write_timeout",
                "BLE write timed out; job may be partially printed. Do not automatically retry.");
        main.postDelayed(writeTimeout, milliseconds);
        sendNextChunk();
    }

    @SuppressWarnings("deprecation")
    private void sendNextChunk() {
        if (offset == payload.length) {
            main.removeCallbacks(writeTimeout);
            writeTimeout = null;
            payload = null;
            MethodChannel.Result result = writeResult;
            writeResult = null;
            result.success(null);
            return;
        }
        pendingLength = Math.min(chunkSize, payload.length - offset);
        byte[] chunk = Arrays.copyOfRange(payload, offset, offset + pendingLength);
        try {
            writeCharacteristic.setWriteType(BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT);
            writeCharacteristic.setValue(chunk);
            if (!gatt.writeCharacteristic(writeCharacteristic)) {
                disconnect("write_failed", "Android could not enqueue BLE fragment");
            }
        } catch (RuntimeException ex) {
            disconnect("write_failed", ex.getMessage());
        }
    }

    private void disconnect(String code, String message) {
        if (connectTimeout != null) main.removeCallbacks(connectTimeout);
        if (writeTimeout != null) main.removeCallbacks(writeTimeout);
        connectTimeout = null;
        writeTimeout = null;
        boolean wasActive = gatt != null || connectResult != null || ready;
        BluetoothGatt old = gatt;
        gatt = null;
        ready = false;
        writeCharacteristic = null;
        payload = null;
        chunkSize = 20;
        if (old != null) {
            try { old.disconnect(); } catch (RuntimeException ignored) {}
            try { old.close(); } catch (RuntimeException ignored) {}
        }
        MethodChannel.Result connecting = connectResult;
        MethodChannel.Result writing = writeResult;
        connectResult = null;
        writeResult = null;
        if (connecting != null) connecting.error(code, message, null);
        if (writing != null) writing.error(code, message, null);
        if (wasActive) emit("disconnected");
    }
}
