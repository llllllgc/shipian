import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'core/task_snapshot.dart';
import 'core/smart_culling.dart';

class UserPreferences {
  const UserPreferences({
    this.screening = const ScreeningOptions(),
    this.themeMode = ThemeMode.system,
    this.autoAdvance = true,
    this.preloadAdjacent = true,
    this.keepDetailCache = true,
    this.syncComparison = true,
    this.showHints = true,
    this.openSelectedFolder = false,
  });

  final ScreeningOptions screening;
  final ThemeMode themeMode;
  final bool autoAdvance, preloadAdjacent, keepDetailCache;
  final bool syncComparison, showHints, openSelectedFolder;

  Map<String, Object> toJson() => {
    ...screening.toJson(),
    'themeMode': themeMode.name,
    'autoAdvance': autoAdvance,
    'preloadAdjacent': preloadAdjacent,
    'keepDetailCache': keepDetailCache,
    'syncComparison': syncComparison,
    'showHints': showHints,
    'openSelectedFolder': openSelectedFolder,
  };

  factory UserPreferences.fromJson(Map<String, dynamic> json) =>
      UserPreferences(
        screening: ScreeningOptions.fromJson(json),
        themeMode: switch (json['themeMode']) {
          'dark' => ThemeMode.dark,
          'light' => ThemeMode.light,
          _ => ThemeMode.system,
        },
        autoAdvance: json['autoAdvance'] as bool? ?? true,
        preloadAdjacent: json['preloadAdjacent'] as bool? ?? true,
        keepDetailCache: json['keepDetailCache'] as bool? ?? true,
        syncComparison: json['syncComparison'] as bool? ?? true,
        showHints: json['showHints'] as bool? ?? true,
        openSelectedFolder: json['openSelectedFolder'] as bool? ?? false,
      );
}

class UserSettingsController extends ChangeNotifier {
  UserSettingsController({this.file});
  final File? file;
  UserPreferences value = const UserPreferences();
  bool completedSetup = false;
  String? loadError;
  Future<void> _writes = Future.value();

  static Future<UserSettingsController> open() async {
    final settings = UserSettingsController(
      file: File(
        p.join(
          (await getApplicationSupportDirectory()).path,
          'preferences-v1.json',
        ),
      ),
    );
    await settings.load();
    return settings;
  }

  Future<void> load() async {
    if (file == null) return;
    for (final candidate in [file!, File('${file!.path}.bak')]) {
      if (!await candidate.exists()) continue;
      try {
        final json = jsonMap(jsonDecode(await candidate.readAsString()));
        if (json['version'] != 1) throw const FormatException('设置版本不支持');
        final loaded = UserPreferences.fromJson(jsonMap(json['preferences']));
        final completed = json['completedSetup'] as bool;
        value = loaded;
        completedSetup = completed;
        return;
      } catch (_) {
        loadError = '设置文件无法读取，已载入可用的备份或默认值。';
      }
    }
  }

  Future<void> save(UserPreferences preferences) {
    _writes = _writes.catchError((Object _) {}).then((_) => _save(preferences));
    return _writes;
  }

  Future<void> flush() => _writes.catchError((Object _) {});

  Future<void> _save(UserPreferences preferences) async {
    if (file != null) {
      await file!.parent.create(recursive: true);
      final temporary = File('${file!.path}.${taskId()}.tmp');
      final backup = File('${file!.path}.bak');
      final encoded = jsonEncode({
        'version': 1,
        'completedSetup': true,
        'preferences': preferences.toJson(),
      });
      try {
        await temporary.writeAsString(encoded, flush: true);
        // A last known valid copy remains available after an interrupted save.
        if (await file!.exists() && loadError == null) {
          final backupTemporary = File('${backup.path}.${taskId()}.tmp');
          try {
            await file!.copy(backupTemporary.path);
            await backupTemporary.rename(backup.path);
          } finally {
            if (await backupTemporary.exists()) await backupTemporary.delete();
          }
        }
        await temporary.rename(file!.path);
      } finally {
        if (await temporary.exists()) await temporary.delete();
      }
    }
    value = preferences;
    completedSetup = true;
    loadError = null;
    notifyListeners();
  }
}
