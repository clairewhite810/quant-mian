import 'package:flutter/services.dart';

class InstalledVersion {
  const InstalledVersion(this.name, this.code);

  final String name;
  final int code;

  String get label => '$name（$code） ';

  static Future<InstalledVersion?> read() async {
    const channel = MethodChannel('com.quant.terminal/keep_alive');
    try {
      final version = await channel.invokeMapMethod<String, Object>(
        'getInstalledVersion',
      );
      final name = version?['name'];
      final code = version?['code'];
      if (name is String && code is int) return InstalledVersion(name, code);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
    return null;
  }
}
