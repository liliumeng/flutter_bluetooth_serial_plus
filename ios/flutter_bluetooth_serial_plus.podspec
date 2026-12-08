#
# To learn more about a Podspec see http://guides.cocoapods.org/syntax/podspec.html
#
Pod::Spec.new do |s|
  s.name             = 'flutter_bluetooth_serial_plus'
  s.version          = '0.5.7'
  s.summary          = 'Bluetooth Classic serial and Zebra BLE printing for Flutter.'
  s.description      = <<-DESC
Bluetooth Classic serial on Android and Zebra BLE printing on Android and iOS.
                       DESC
  s.homepage         = 'https://github.com/angelicadelacruzgonzalez/flutter_bluetooth_serial_plus'
  s.license          = { :file => '../LICENSE' }
  s.author           = { 'Angelica de la Cruz Gonzalez' => 'angelicadelacruzgonzalez@gmail.com' }
  s.source           = { :path => '.' }
  s.source_files = 'Classes/**/*'
  s.public_header_files = 'Classes/**/*.h'
  s.dependency 'Flutter'
  s.requires_arc = true
  s.frameworks = 'CoreBluetooth'
  s.ios.deployment_target = '12.0'
end
