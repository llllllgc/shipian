import 'package:flutter/material.dart';
import 'ui/palette.dart';
import 'ui/culling_home.dart';
import 'dart:async';
import 'app_controller.dart';
import 'culling_controller.dart';
import 'core/task_store.dart';
import 'core/integrity.dart';
import 'platform/folder_access.dart';
import 'platform/desktop_lifecycle.dart';
import 'user_settings.dart';
import 'ui/user_settings.dart';
import 'package:flutter/services.dart';
import 'dart:io' show FileSystemException, Platform;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final controller = PickerController(
    store: await TaskStore.open(),
    folderAccess: FolderAccess(),
  );
  final culling = await CullingController.open();
  final settings = await UserSettingsController.open();
  if (Platform.isMacOS) {
    nativePhotoDigest = (path) async {
      try {
        return await const MethodChannel(
              'shipian/digest',
            ).invokeMethod<String>('sha256', path) ??
            '';
      } on PlatformException catch (e) {
        throw FileSystemException(e.message ?? '无法读取原片', path);
      }
    };
    void updateWindow() {
      unawaited(
        _RawPickerAppState.settingsChannel.invokeMethod<void>(
          'setAppearance',
          settings.value.themeMode.name,
        ),
      );
    }

    settings.addListener(updateWindow);
    updateWindow();
  }
  attachDesktopLifecycle(controller, culling: culling, settings: settings);
  runApp(
    RawPickerApp(
      controller: controller,
      cullingController: culling,
      settingsController: settings,
    ),
  );
  unawaited(culling.initialize());
}

class RawPickerApp extends StatefulWidget {
  const RawPickerApp({
    super.key,
    this.controller,
    this.cullingController,
    this.settingsController,
  });
  final PickerController? controller;
  final CullingController? cullingController;
  final UserSettingsController? settingsController;
  @override
  State<RawPickerApp> createState() => _RawPickerAppState();
}

class _RawPickerAppState extends State<RawPickerApp> {
  static const settingsChannel = MethodChannel('shipian/settings');
  final navigator = GlobalKey<NavigatorState>();
  bool settingsOpen = false;

  @override
  void initState() {
    super.initState();
    settingsChannel.setMethodCallHandler((call) async {
      if (call.method == 'openSettings') {
        unawaited(openSettings());
        return null;
      }
      throw MissingPluginException();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.settingsController?.completedSetup == false) {
        openSettings(firstRun: true);
      }
    });
  }

  @override
  void dispose() {
    settingsChannel.setMethodCallHandler(null);
    super.dispose();
  }

  Future<void> openSettings({bool firstRun = false}) async {
    final controller = widget.settingsController;
    if (settingsOpen ||
        controller == null ||
        navigator.currentContext == null) {
      return;
    }
    settingsOpen = true;
    try {
      await showUserSettings(
        navigator.currentContext!,
        controller,
        firstRun: firstRun,
      );
    } finally {
      settingsOpen = false;
    }
  }

  @override
  Widget build(BuildContext context) => UserSettingsScope(
    controller: widget.settingsController,
    child: Shortcuts(
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.comma, meta: true):
            OpenSettingsIntent(),
        SingleActivator(LogicalKeyboardKey.comma, control: true):
            OpenSettingsIntent(),
      },
      child: Actions(
        actions: {
          OpenSettingsIntent: CallbackAction<OpenSettingsIntent>(
            onInvoke: (_) {
              openSettings();
              return null;
            },
          ),
        },
        child: Builder(
          builder: (context) => MaterialApp(
            themeAnimationDuration: Duration.zero,
            themeMode: UserSettingsScope.valuesOf(context).themeMode,
            darkTheme: Palette.darkTheme,
            navigatorKey: navigator,
            title: '拾片',
            debugShowCheckedModeBanner: false,
            theme: Palette.theme,
            home: CullingHome(
              controller: widget.cullingController,
              legacyController: widget.controller,
            ),
          ),
        ),
      ),
    ),
  );
}
