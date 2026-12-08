#import "ZebraBLE.h"
#import <CoreBluetooth/CoreBluetooth.h>
#import <math.h>

static NSString *const ZebraService = @"38eb4a80-c570-11e3-9507-0002a5d5c51b";
static NSString *const ZebraWrite = @"38eb4a82-c570-11e3-9507-0002a5d5c51b";
static NSString *const ZebraRead = @"38eb4a81-c570-11e3-9507-0002a5d5c51b";

@interface ZebraBLEWrite : NSObject
@property(nonatomic, copy) NSData *data;
@property(nonatomic) NSUInteger offset;
@property(nonatomic, copy) FlutterResult result;
@property(nonatomic, strong) NSTimer *timer;
@end
@implementation ZebraBLEWrite
@end

@interface ZebraBLE () <CBCentralManagerDelegate, CBPeripheralDelegate>
@property(nonatomic, strong) CBCentralManager *central;
@property(nonatomic, copy) FlutterEventSink events;
@property(nonatomic, strong) NSMutableDictionary<NSUUID *, CBPeripheral *> *peripherals;
@property(nonatomic, strong) NSMutableSet<NSUUID *> *retiring;
@property(nonatomic, strong) CBPeripheral *peripheral;
@property(nonatomic, strong) NSUUID *requestedIdentifier;
@property(nonatomic, strong) CBCharacteristic *writeCharacteristic;
@property(nonatomic, strong) CBCharacteristic *readCharacteristic;
@property(nonatomic, strong) NSMutableArray<ZebraBLEWrite *> *writes;
@property(nonatomic, copy) FlutterResult scanResult;
@property(nonatomic, copy) FlutterResult connectResult;
@property(nonatomic, strong) NSTimer *scanTimer;
@property(nonatomic, strong) NSTimer *connectTimer;
@property(nonatomic) BOOL scanRequested;
@property(nonatomic) BOOL connected;
@property(nonatomic) BOOL writeInFlight;
@property(nonatomic) NSUInteger chunkLength;
@property(nonatomic) NSUInteger generation;
@end

@implementation ZebraBLE

- (instancetype)init {
  self = [super init];
  if (self) {
    _peripherals = [NSMutableDictionary dictionary];
    _retiring = [NSMutableSet set];
    _writes = [NSMutableArray array];
  }
  return self;
}
- (FlutterError *)ensureCentral {
  if (self.central) return nil;
  NSString *key;
  if (@available(iOS 13.0, *)) {
    key = @"NSBluetoothAlwaysUsageDescription";
  } else {
    key = @"NSBluetoothPeripheralUsageDescription";
  }
  id description = [[NSBundle mainBundle] objectForInfoDictionaryKey:key];
  if (![description isKindOfClass:[NSString class]] || ![(NSString *)description length]) {
    return [self error:@"permission_denied"
              message:[NSString stringWithFormat:@"The host application's Info.plist must contain %@.", key]];
  }
  // Lazily create the manager so registering this plugin never prompts for access.
  // Method calls, timers, and delegate callbacks all run on the main queue.
  self.central = [[CBCentralManager alloc] initWithDelegate:self queue:dispatch_get_main_queue()];
  return nil;
}
- (void)beginConnectIfReady {
  if (!self.connectResult || self.peripheral || self.central.state != CBManagerStatePoweredOn) return;
  CBPeripheral *peripheral = self.peripherals[self.requestedIdentifier];
  if (!peripheral) {
    peripheral = [self.central retrievePeripheralsWithIdentifiers:@[self.requestedIdentifier]].firstObject;
  }
  if (!peripheral) {
    [self closeWithCode:@"connection_failed" message:@"Peripheral is not cached. Scan before connecting."];
    return;
  }
  self.peripheral = peripheral;
  peripheral.delegate = self;
  [self.central connectPeripheral:peripheral options:nil];
}

- (FlutterError *)error:(NSString *)code message:(NSString *)message {
  return [FlutterError errorWithCode:code message:message details:nil];
}

- (void)emit:(NSDictionary *)event {
  if (self.events) self.events(event);
}

- (FlutterError *)onListenWithArguments:(id)arguments eventSink:(FlutterEventSink)events {
  self.events = events;
  return nil;
}

- (FlutterError *)onCancelWithArguments:(id)arguments {
  self.events = nil;
  [self stopScan];
  [self closeWithCode:@"disconnected" message:@"BLE event subscription cancelled."];
  return nil;
}

- (void)shutdown {
  [self stopScan];
  [self closeWithCode:@"disconnected" message:@"Flutter engine detached."];
  self.events = nil;
  self.central.delegate = nil;
  self.central = nil;
  [self.peripherals removeAllObjects];
  [self.retiring removeAllObjects];
}

- (BOOL)timeoutFrom:(NSDictionary *)arguments fallback:(double)fallback value:(double *)value {
  id number = arguments[@"timeoutMs"];
  if (!number) {
    *value = fallback;
    return YES;
  }
  if (![number isKindOfClass:[NSNumber class]] ||
      CFGetTypeID((__bridge CFTypeRef)number) == CFBooleanGetTypeID()) return NO;
  double milliseconds = [number doubleValue];
  if (!isfinite(milliseconds) || milliseconds <= 0) return NO;
  *value = milliseconds / 1000.0;
  return YES;
}

- (FlutterError *)stateError {
  if (self.central.state == CBManagerStateUnauthorized) {
    return [self error:@"permission_denied" message:@"Bluetooth access is not authorized."];
  }
  if (self.central.state == CBManagerStateUnsupported) {
    return [self error:@"unsupported" message:@"Bluetooth LE is not supported."];
  }
  return [self error:@"bluetooth_unavailable" message:@"Bluetooth is not powered on."];
}

- (BOOL)stateIsPending {
  return self.central.state == CBManagerStateUnknown || self.central.state == CBManagerStateResetting;
}

- (void)handleMethodCall:(FlutterMethodCall *)call result:(FlutterResult)result {
  NSDictionary *arguments = [call.arguments isKindOfClass:[NSDictionary class]] ? call.arguments : @{};
  double timeout = 0;
  if ([call.method isEqualToString:@"stopScan"]) {
    [self stopScan];
    result(nil);
  } else if ([call.method isEqualToString:@"disconnect"]) {
    [self closeWithCode:@"disconnected" message:@"BLE connection closed."];
    result(nil);
  } else if ([call.method isEqualToString:@"startScan"]) {
    if (![self timeoutFrom:arguments fallback:10 value:&timeout]) {
      result([self error:@"invalid_argument" message:@"timeoutMs must be a positive finite number."]);
      return;
    }
    [self stopScan];
    self.scanRequested = YES;
    self.scanResult = result;
    FlutterError *configurationError = [self ensureCentral];
    if (configurationError) {
      [self failScan:configurationError];
      return;
    }
    __weak ZebraBLE *weakSelf = self;
    self.scanTimer = [NSTimer scheduledTimerWithTimeInterval:timeout repeats:NO block:^(NSTimer *timer) {
      ZebraBLE *strongSelf = weakSelf;
      if (strongSelf.scanTimer != timer) return;
      if (strongSelf.scanResult) {
        [strongSelf failScan:[strongSelf error:@"scan_failed" message:@"Bluetooth did not become ready before the scan deadline."]];
      } else {
        [strongSelf stopScan];
      }
    }];
    [self beginScanIfReady];
  } else if ([call.method isEqualToString:@"connect"]) {
    NSString *address = arguments[@"address"];
    NSUUID *identifier = [address isKindOfClass:[NSString class]] ? [[NSUUID alloc] initWithUUIDString:address] : nil;
    if (!identifier || ![self timeoutFrom:arguments fallback:15 value:&timeout]) {
      result([self error:@"invalid_argument" message:@"A peripheral UUID address and positive timeoutMs are required."]);
      return;
    }
    if (self.peripheral || self.connectResult || self.retiring.count) {
      result([self error:@"busy" message:@"A BLE connection is active or still closing."]);
      return;
    }
    FlutterError *configurationError = [self ensureCentral];
    if (configurationError) {
      result(configurationError);
      return;
    }
    if (self.central.state != CBManagerStatePoweredOn && ![self stateIsPending]) {
      result([self stateError]);
      return;
    }
    [self stopScan];
    self.generation++;
    self.requestedIdentifier = identifier;
    self.connectResult = result;
    NSUInteger generation = self.generation;
    __weak ZebraBLE *weakSelf = self;
    self.connectTimer = [NSTimer scheduledTimerWithTimeInterval:timeout repeats:NO block:^(NSTimer *timer) {
      ZebraBLE *strongSelf = weakSelf;
      if (strongSelf.generation != generation || strongSelf.connectTimer != timer) return;
      [strongSelf closeWithCode:@"connection_timeout" message:@"BLE connection or GATT discovery timed out."];
    }];
    [self beginConnectIfReady];
  } else if ([call.method isEqualToString:@"write"]) {
    id bytes = arguments[@"bytes"];
    if (![bytes isKindOfClass:[FlutterStandardTypedData class]] ||
        [(FlutterStandardTypedData *)bytes type] != FlutterStandardDataTypeUInt8 ||
        ![self timeoutFrom:arguments fallback:15 value:&timeout]) {
      result([self error:@"invalid_argument" message:@"bytes must be Uint8List and timeoutMs must be positive."]);
      return;
    }
    if (!self.connected || !self.writeCharacteristic) {
      result([self error:@"disconnected" message:@"No ready Zebra BLE connection."]);
      return;
    }
    ZebraBLEWrite *write = [[ZebraBLEWrite alloc] init];
    write.data = [(FlutterStandardTypedData *)bytes data];
    write.result = result;
    [self.writes addObject:write];
    NSUInteger generation = self.generation;
    __weak ZebraBLE *weakSelf = self;
    __weak ZebraBLEWrite *weakWrite = write;
    write.timer = [NSTimer scheduledTimerWithTimeInterval:timeout repeats:NO block:^(NSTimer *timer) {
      ZebraBLE *strongSelf = weakSelf;
      ZebraBLEWrite *pending = weakWrite;
      if (strongSelf.generation != generation || !pending || ![strongSelf.writes containsObject:pending]) return;
      // A timed-out write may already have reached the printer. Never retry it.
      [strongSelf closeWithCode:@"write_timeout" message:@"BLE write timed out; connection closed without retry."];
    }];
    [self pumpWrites];
  } else {
    result(FlutterMethodNotImplemented);
  }
}

- (void)beginScanIfReady {
  if (!self.scanRequested || !self.scanResult) return;
  if ([self stateIsPending]) return;
  if (self.central.state != CBManagerStatePoweredOn) {
    [self failScan:[self stateError]];
    return;
  }
  // Connected BLE peripherals can stop advertising. This is not a list of
  // all paired devices: only connected peripherals with a known service.
  NSArray<CBPeripheral *> *connected = [self.central retrieveConnectedPeripheralsWithServices:
      @[[CBUUID UUIDWithString:ZebraService], [CBUUID UUIDWithString:@"180A"]]];
  for (CBPeripheral *peripheral in connected) {
    self.peripherals[peripheral.identifier] = peripheral;
    [self emit:@{@"type": @"device",
                 @"address": peripheral.identifier.UUIDString,
                 @"name": peripheral.name ?: @"",
                 @"rssi": @0}];
  }
  // Some Zebra firmware does not include the serial service in advertisements.
  [self.central scanForPeripheralsWithServices:nil options:@{CBCentralManagerScanOptionAllowDuplicatesKey: @YES}];
  FlutterResult result = self.scanResult;
  self.scanResult = nil;
  result(nil);
}

- (void)failScan:(FlutterError *)error {
  [self emit:@{@"type": @"error", @"code": error.code, @"message": error.message ?: @""}];
  FlutterResult result = self.scanResult;
  self.scanResult = nil;
  [self stopScan];
  if (result) result(error);
}

- (void)stopScan {
  BOOL wasRequested = self.scanRequested;
  self.scanRequested = NO;
  [self.scanTimer invalidate];
  self.scanTimer = nil;
  if (self.central.isScanning) [self.central stopScan];
  FlutterResult result = self.scanResult;
  self.scanResult = nil;
  if (result) result([self error:@"scan_failed" message:@"Scan stopped before Bluetooth became ready."]);
  if (wasRequested) [self emit:@{@"type": @"scanStopped"}];
}

- (void)closeWithCode:(NSString *)code message:(NSString *)message {
  self.generation++;
  [self.connectTimer invalidate];
  self.connectTimer = nil;
  FlutterResult connect = self.connectResult;
  self.connectResult = nil;
  NSArray<ZebraBLEWrite *> *writes = [self.writes copy];
  [self.writes removeAllObjects];
  CBPeripheral *peripheral = self.peripheral;
  BOOL hadConnection = peripheral != nil || connect != nil;
  self.peripheral = nil;
  self.requestedIdentifier = nil;
  self.connected = NO;
  self.writeCharacteristic = nil;
  self.readCharacteristic = nil;
  self.writeInFlight = NO;
  self.chunkLength = 0;
  if (peripheral && peripheral.state != CBPeripheralStateDisconnected) {
    // Do not reuse this identifier until CoreBluetooth acknowledges cancellation.
    [self.retiring addObject:peripheral.identifier];
    [self.central cancelPeripheralConnection:peripheral];
  } else {
    peripheral.delegate = nil;
  }
  FlutterError *error = [self error:code message:message];
  if (connect) connect(error);
  for (ZebraBLEWrite *write in writes) {
    [write.timer invalidate];
    write.result(error);
  }
  if (hadConnection) [self emit:@{@"type": @"disconnected"}];
}

- (void)pumpWrites {
  if (self.writeInFlight || !self.connected) return;
  while (self.writes.count) {
    ZebraBLEWrite *write = self.writes.firstObject;
    if (write.offset == write.data.length) {
      [write.timer invalidate];
      [self.writes removeObjectAtIndex:0];
      write.result(nil);
      continue;
    }
    NSUInteger maximum = MIN((NSUInteger)512, [self.peripheral maximumWriteValueLengthForType:CBCharacteristicWriteWithResponse]);
    if (!maximum) {
      [self closeWithCode:@"write_failed" message:@"Peripheral has no supported write-with-response payload size."];
      return;
    }
    self.chunkLength = MIN(maximum, write.data.length - write.offset);
    self.writeInFlight = YES;
    NSData *chunk = [write.data subdataWithRange:NSMakeRange(write.offset, self.chunkLength)];
    [self.peripheral writeValue:chunk forCharacteristic:self.writeCharacteristic type:CBCharacteristicWriteWithResponse];
    return;
  }
}

- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
  if (central.state == CBManagerStatePoweredOn) {
    [self beginScanIfReady];
    [self beginConnectIfReady];
    return;
  }
  if (central.state == CBManagerStateUnknown) return;
  FlutterError *error = [self stateError];
  if (self.scanRequested) [self failScan:error];
  if (self.peripheral || self.connectResult) [self closeWithCode:error.code message:error.message];
}

- (void)centralManager:(CBCentralManager *)central didDiscoverPeripheral:(CBPeripheral *)peripheral
    advertisementData:(NSDictionary<NSString *, id> *)advertisementData RSSI:(NSNumber *)RSSI {
  if (!self.scanRequested) return;
  self.peripherals[peripheral.identifier] = peripheral;
  NSString *name = advertisementData[CBAdvertisementDataLocalNameKey] ?: peripheral.name ?: @"";
  [self emit:@{@"type": @"device", @"address": peripheral.identifier.UUIDString, @"name": name, @"rssi": RSSI}];
}

- (void)centralManager:(CBCentralManager *)central didConnectPeripheral:(CBPeripheral *)peripheral {
  if (peripheral != self.peripheral || !self.connectResult) return;
  [peripheral discoverServices:@[[CBUUID UUIDWithString:ZebraService]]];
}

- (void)centralManager:(CBCentralManager *)central didFailToConnectPeripheral:(CBPeripheral *)peripheral error:(NSError *)error {
  [self.retiring removeObject:peripheral.identifier];
  if (peripheral != self.peripheral) {
    peripheral.delegate = nil;
    return;
  }
  [self closeWithCode:@"connection_failed" message:error.localizedDescription ?: @"BLE connection failed."];
}

- (void)centralManager:(CBCentralManager *)central didDisconnectPeripheral:(CBPeripheral *)peripheral error:(NSError *)error {
  [self.retiring removeObject:peripheral.identifier];
  if (peripheral != self.peripheral) {
    peripheral.delegate = nil;
    return;
  }
  [self closeWithCode:@"disconnected" message:error.localizedDescription ?: @"BLE peripheral disconnected."];
}

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverServices:(NSError *)error {
  if (peripheral != self.peripheral || !self.connectResult) return;
  if (error) {
    [self closeWithCode:@"connection_failed" message:error.localizedDescription];
    return;
  }
  for (CBService *service in peripheral.services) {
    if ([service.UUID isEqual:[CBUUID UUIDWithString:ZebraService]]) {
      [peripheral discoverCharacteristics:@[[CBUUID UUIDWithString:ZebraWrite], [CBUUID UUIDWithString:ZebraRead]] forService:service];
      return;
    }
  }
  [self closeWithCode:@"service_not_found" message:@"Zebra serial GATT service was not found."];
}

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverCharacteristicsForService:(CBService *)service error:(NSError *)error {
  if (peripheral != self.peripheral || !self.connectResult) return;
  if (error) {
    [self closeWithCode:@"connection_failed" message:error.localizedDescription];
    return;
  }
  for (CBCharacteristic *characteristic in service.characteristics) {
    if ([characteristic.UUID isEqual:[CBUUID UUIDWithString:ZebraWrite]]) self.writeCharacteristic = characteristic;
    if ([characteristic.UUID isEqual:[CBUUID UUIDWithString:ZebraRead]]) self.readCharacteristic = characteristic;
  }
  if (!self.writeCharacteristic || !(self.writeCharacteristic.properties & CBCharacteristicPropertyWrite)) {
    [self closeWithCode:@"characteristic_not_found" message:@"Zebra write-with-response characteristic was not found."];
    return;
  }
  if (self.readCharacteristic.properties & (CBCharacteristicPropertyNotify | CBCharacteristicPropertyIndicate)) {
    [peripheral setNotifyValue:YES forCharacteristic:self.readCharacteristic];
  }
  // Notifications/indications are optional: printers may only expose the write endpoint.
  self.connected = YES;
  [self.connectTimer invalidate];
  self.connectTimer = nil;
  FlutterResult result = self.connectResult;
  self.connectResult = nil;
  result(nil);
}

- (void)peripheral:(CBPeripheral *)peripheral didWriteValueForCharacteristic:(CBCharacteristic *)characteristic error:(NSError *)error {
  if (peripheral != self.peripheral || characteristic != self.writeCharacteristic || !self.writeInFlight) return;
  self.writeInFlight = NO;
  if (error) {
    [self closeWithCode:@"write_failed" message:error.localizedDescription];
    return;
  }
  self.writes.firstObject.offset += self.chunkLength;
  self.chunkLength = 0;
  [self pumpWrites];
}

- (void)peripheral:(CBPeripheral *)peripheral didUpdateValueForCharacteristic:(CBCharacteristic *)characteristic error:(NSError *)error {
  if (peripheral != self.peripheral || characteristic != self.readCharacteristic || !self.connected || error || !characteristic.value) return;
  [self emit:@{@"type": @"data", @"bytes": [FlutterStandardTypedData typedDataWithBytes:characteristic.value]}];
}

- (void)peripheral:(CBPeripheral *)peripheral didModifyServices:(NSArray<CBService *> *)invalidatedServices {
  if (peripheral != self.peripheral) return;
  for (CBService *service in invalidatedServices) {
    if ([service.UUID isEqual:[CBUUID UUIDWithString:ZebraService]]) {
      [self closeWithCode:@"disconnected" message:@"Zebra GATT service was invalidated."];
      return;
    }
  }
}

@end
