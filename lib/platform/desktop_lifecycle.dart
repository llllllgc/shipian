import 'package:flutter/services.dart';
import '../app_controller.dart';
import '../culling_controller.dart';
import '../user_settings.dart';

void attachDesktopLifecycle(
  PickerController controller, {
  CullingController? culling,
  UserSettingsController? settings,
}) {
  const MethodChannel('shipian/lifecycle').setMethodCallHandler((call) async {
    if (call.method == 'prepareToClose') {
      await settings?.flush();
      if (!await controller.prepareToClose()) return false;
      return await culling?.prepareToClose() ?? true;
    }
    throw MissingPluginException();
  });
}
