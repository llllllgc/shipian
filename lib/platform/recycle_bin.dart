import 'dart:io';
import 'package:flutter/services.dart';

const _channel = MethodChannel('shipian/recycle');

Future<void> recycleSourceFile(String path) async {
  try {
    await _channel.invokeMethod<void>('recycleFile', path);
  } on PlatformException catch (error) {
    final bin = Platform.isMacOS ? '废纸篓' : '回收站';
    final reason = error.message;
    throw FileSystemException(
      reason == null ? '无法将文件移到$bin' : '无法将文件移到$bin（$reason）',
      path,
    );
  } on MissingPluginException {
    throw FileSystemException('当前系统无法将文件移到回收站', path);
  }
}
