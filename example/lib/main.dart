import 'package:flutter/material.dart';
import 'dart:io';

import './MainPage.dart';
import './zebra_ble_page.dart';

void main() => runApp(new ExampleApplication());

class ExampleApplication extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return MaterialApp(home: Platform.isIOS ? ZebraBlePage() : MainPage());
  }
}
