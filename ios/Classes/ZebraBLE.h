#import <Flutter/Flutter.h>

@interface ZebraBLE : NSObject <FlutterStreamHandler>
- (void)handleMethodCall:(FlutterMethodCall *)call result:(FlutterResult)result;
- (void)shutdown;
@end
