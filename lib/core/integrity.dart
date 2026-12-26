import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'models.dart';

Future<void> checkSnapshot(PhotoFile source, String root) async {
  final type = await FileSystemEntity.type(source.path, followLinks: false);
  final real = type == FileSystemEntityType.file
      ? await File(source.path).resolveSymbolicLinks()
      : '';
  if (type != FileSystemEntityType.file ||
      !p.equals(real, source.path) ||
      !p.isWithin(root, real)) {
    throw FileSystemException('源文件消失、被替换或变为符号链接，请重新匹配', source.path);
  }
  final stat = await File(source.path).stat();
  if (stat.size != source.size ||
      stat.modified.microsecondsSinceEpoch != source.modifiedMicros) {
    throw FileSystemException('源文件在扫描后发生变化，请重新匹配', source.path);
  }
}

Future<String> hashFile(File file, CancellationToken token) async {
  final chunks = file.openRead().map((chunk) {
    token.check();
    return chunk;
  });
  return (await sha256.bind(chunks).first).toString();
}

// The desktop app installs the streaming CryptoKit worker on macOS.
// CLI tools and other platforms use the identical Dart SHA-256 format.
Future<String> Function(String path)? nativePhotoDigest;

Future<String> photoHash(File file, CancellationToken token) async {
  final worker = nativePhotoDigest;
  if (worker == null) return hashFile(file, token);
  token.check();
  final digest = await worker(file.path);
  token.check();
  if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(digest)) {
    throw FileSystemException('文件校验失败', file.path);
  }
  return digest;
}
