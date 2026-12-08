#import "FlutterBluetoothSerialPlugin.h"
#import "ZebraBLE.h"

@interface FlutterBluetoothSerialPlugin ()
@property(nonatomic, strong) ZebraBLE *zebraBLE;
@end

@implementation FlutterBluetoothSerialPlugin
+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar>*)registrar {
  FlutterMethodChannel* channel = [FlutterMethodChannel
      methodChannelWithName:@"flutter_bluetooth_serial_plus/methods"
            binaryMessenger:[registrar messenger]];
  FlutterBluetoothSerialPlugin* instance = [[FlutterBluetoothSerialPlugin alloc] init];
  [registrar addMethodCallDelegate:instance channel:channel];
  instance.zebraBLE = [[ZebraBLE alloc] init];
  FlutterMethodChannel *bleMethods = [FlutterMethodChannel
      methodChannelWithName:@"flutter_bluetooth_serial_plus/zebra_ble/methods"
            binaryMessenger:[registrar messenger]];
  [bleMethods setMethodCallHandler:^(FlutterMethodCall *call, FlutterResult result) {
    [instance.zebraBLE handleMethodCall:call result:result];
  }];
  FlutterEventChannel *bleEvents = [FlutterEventChannel
      eventChannelWithName:@"flutter_bluetooth_serial_plus/zebra_ble/events"
           binaryMessenger:[registrar messenger]];
  [bleEvents setStreamHandler:instance.zebraBLE];
}

- (void)detachFromEngineForRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
  [self.zebraBLE shutdown];
}

- (void)handleMethodCall:(FlutterMethodCall*)call result:(FlutterResult)result {
  if ([@"getPlatformVersion" isEqualToString:call.method]) {
    result([@"iOS " stringByAppendingString:[[UIDevice currentDevice] systemVersion]]);
  } else {
    result([FlutterError errorWithCode:@"unsupported"
                              message:@"Classic Bluetooth serial is not supported on iOS. Use the Zebra BLE API."
                              details:nil]);
  }
}

@end
