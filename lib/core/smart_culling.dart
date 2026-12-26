import 'dart:math' as math;
import 'dart:typed_data';
import 'package:path/path.dart' as p;

class GroupFace {
  GroupFace(Map<Object?, Object?> data)
    : x = data['x'] as double,
      y = data['y'] as double,
      width = data['w'] as double,
      height = data['h'] as double,
      left = data['left'] as double?,
      right = data['right'] as double?;
  final double x, y, width, height;
  final double? left, right;
  double? get opening =>
      left == null || right == null ? null : math.max(left!, right!);

  // Only accept a single nearby face of similar size. No identity data is stored.
  GroupFace? match(List<GroupFace> others) {
    GroupFace? candidate;
    for (final other in others) {
      if ((other.width - width).abs() > .3 * math.min(width, other.width) ||
          (other.height - height).abs() > .3 * math.min(height, other.height) ||
          (x - other.x).abs() > .55 * math.min(width, other.width) ||
          (y - other.y).abs() > .55 * math.min(height, other.height)) {
        continue;
      }
      if (candidate != null) return null;
      candidate = other;
    }
    return candidate;
  }
}

typedef Blink = ({
  GroupFace face,
  GroupFace? reference,
  int? index,
  double? ratio,
});

class PhotoMetrics {
  PhotoMetrics(this.index, this.file, Map<String, dynamic> data)
    : grid = data['grid'] as Uint8List,
      ratio = data['ratio'] as double,
      sharp = data['sharp'] as double,
      low = data['low'] as double,
      high = data['high'] as double,
      faces = data['faces'] as int,
      people = [
        for (final row in data['people'] as List? ?? const [])
          GroupFace(row as Map<Object?, Object?>),
      ],
      cx = data['cx'] as double?,
      cy = data['cy'] as double?,
      width = data['width'] as double?,
      opening = data['opening'] as double?,
      faceHigh = data['faceHigh'] as double?,
      faceLow = data['faceLow'] as double?,
      taken = _time(data['date'] as String, data['sub'] as String);
  final int index, faces;
  final List<GroupFace> people;
  final String file;
  final DateTime? taken;
  final Uint8List grid;
  final double sharp, ratio, low, high;
  final double? cx, cy, width, opening, faceHigh, faceLow;
  late final int hash = _hash(grid);
  static DateTime? _time(String date, String sub) {
    if (date.length < 19) return null;
    final normalized =
        date.substring(0, 10).replaceAll(':', '-') + date.substring(10, 19);
    return DateTime.tryParse('$normalized.${sub.trim()}Z');
  }

  // Low-frequency DCT coefficients, skipping the average brightness.
  static final _basis = List.generate(
    8,
    (k) => List.generate(16, (x) => math.cos(math.pi * (x + .5) * k / 16)),
  );
  static int _hash(Uint8List pixels) {
    final rows = Float64List(128);
    for (var y = 0; y < 16; y++) {
      for (var x = 0; x < 16; x++) {
        final i = (y * 16 + x) * 3;
        final luma =
            pixels[i] * .21 + pixels[i + 1] * .72 + pixels[i + 2] * .07;
        for (var k = 0; k < 8; k++) {
          rows[y * 8 + k] += luma * _basis[k][x];
        }
      }
    }
    final values = List.generate(63, (n) {
      var sum = 0.0;
      for (var y = 0; y < 16; y++) {
        sum += rows[y * 8 + (n + 1) % 8] * _basis[(n + 1) ~/ 8][y];
      }
      return sum;
    });
    final median = (values.toList()..sort())[31];
    var bits = 0;
    for (final value in values) {
      bits = (bits << 1) | (value > median ? 1 : 0);
    }
    return bits;
  }

  bool matches(PhotoMetrics other) {
    if (p.dirname(file) != p.dirname(other.file) ||
        (ratio / other.ratio - 1).abs() > .04 ||
        faces != other.faces) {
      return false;
    }
    if (faces > 1 &&
        people.isNotEmpty &&
        people.where((f) => f.match(other.people) != null).length * 2 < faces) {
      return false;
    }
    if (faces == 1 &&
        ((cx! - other.cx!).abs() > .14 ||
            (cy! - other.cy!).abs() > .14 ||
            (width! / other.width! - 1).abs() > .32)) {
      return false;
    }
    final timed = taken != null && other.taken != null;
    if (timed && taken!.difference(other.taken!).inMilliseconds.abs() > 6000) {
      return false;
    }
    var error = 0;
    for (var i = 0; i < grid.length; i++) {
      error += (grid[i] - other.grid[i]).abs();
    }
    final difference = error / grid.length;
    if (difference > (timed ? 24 : 14)) return false;
    var xor = hash ^ other.hash, distance = 0;
    while (xor != 0) {
      xor &= xor - 1;
      distance++;
    }
    return distance <= (timed ? 16 : 10) || difference < 4;
  }
}

enum ScreeningIssue {
  blur('疑似虚焦', '比较同组清晰度。喜欢柔焦、慢门或运动模糊时可以关闭。'),
  eyes('单人闭眼', '仅在单人连拍中提示疑似眨眼。'),
  groupEyes('合照闭眼', '逐人检查双眼，支持定位和同组对照。单张合照采用更保守的判断。'),
  highlights('严重过曝', '检查大片接近纯白的区域。拍摄高调或逆光作品时可以关闭。'),
  shadows('严重欠曝', '检查大片接近纯黑的区域。拍摄剪影或低调作品时可以关闭。');

  const ScreeningIssue(this.label, this.description);
  final String label, description;
  String get key => 'check_$name';
}

enum Sensitivity {
  conservative('保守', .30, .11, .65, .80),
  standard('标准', .40, .13, .50, .65),
  strict('严格', .50, .15, .35, .50);

  const Sensitivity(
    this.label,
    this.focusRatio,
    this.eyeLimit,
    this.highLimit,
    this.lowLimit,
  );
  final String label;
  final double focusRatio, eyeLimit, highLimit, lowLimit;
}

class ScreeningOptions {
  const ScreeningOptions({
    this.enabled = const {...ScreeningIssue.values},
    this.level = Sensitivity.conservative,
  });
  final Set<ScreeningIssue> enabled;
  final Sensitivity level;
  Map<String, Object> toJson() => {
    'screeningLevel': level.name,
    for (final issue in ScreeningIssue.values)
      issue.key: enabled.contains(issue),
  };
  factory ScreeningOptions.fromJson(Map<String, dynamic> json) =>
      ScreeningOptions(
        enabled: Set.unmodifiable(
          ScreeningIssue.values.where(
            (issue) =>
                (json[issue.key] ??
                    (issue == ScreeningIssue.groupEyes
                        ? json[ScreeningIssue.eyes.key]
                        : null)) !=
                false,
          ),
        ),
        level:
            Sensitivity.values
                .where((s) => s.name == json['screeningLevel'])
                .firstOrNull ??
            Sensitivity.conservative,
      );
}

class SmartResult {
  SmartResult(this.photo, this.group, this.best, this.widest);
  final PhotoMetrics photo;
  final List<int> group;
  final double best, widest;
  final blinks = <Blink>[];
  final references = <GroupFace, ({GroupFace face, int index, double ratio})>{};
  int unknownFaces = 0;
  bool groupEyesEnabled = false;
  String get eyeSummary =>
      '检测到 ${photo.faces} 张人脸 · ${blinks.length} 人疑似闭眼 · $unknownFaces 人无法判断';

  void findReferences(List<PhotoMetrics> burst, int at) {
    if (photo.faces < 2) return;
    for (final person in photo.people) {
      if (person.opening == null || person.opening! >= .15) continue;
      for (
        var i = math.max(0, at - 4);
        i <= math.min(at + 4, burst.length - 1);
        i++
      ) {
        if (i == at) continue;
        final other = burst[i];
        final candidate = person.match(other.people);
        if (candidate == null ||
            candidate.opening == null ||
            candidate.match(photo.people) != person) {
          continue;
        }
        if (candidate.opening! > (references[person]?.face.opening ?? -1)) {
          references[person] = (
            face: candidate,
            index: other.index,
            ratio: other.ratio,
          );
        }
      }
    }
  }

  void assessGroup(Sensitivity level) {
    unknownFaces = photo.faces - photo.people.length;
    for (final face in photo.people) {
      final opening = face.opening;
      if (opening == null) {
        unknownFaces++;
        continue;
      }
      if (opening >= level.eyeLimit) continue;
      final ref = references[face];
      if (group.length == 1) {
        if (opening < level.eyeLimit * .75) {
          blinks.add((face: face, reference: null, index: null, ratio: null));
        } else {
          unknownFaces++;
        }
      } else if (ref == null) {
        unknownFaces++;
      } else if (ref.face.opening! >= .20 &&
          opening < ref.face.opening! * .55) {
        blinks.add((
          face: face,
          reference: ref.face,
          index: ref.index,
          ratio: ref.ratio,
        ));
      } else {
        unknownFaces++;
      }
    }
    blinks.sort((a, b) => a.face.x.compareTo(b.face.x));
    if (blinks.isNotEmpty) {
      warnings[ScreeningIssue.groupEyes] = group.length == 1
          ? '疑似闭眼 · 单张合照，双眼开合度很低'
          : '疑似闭眼 · 双眼较同组对应位置明显闭合';
    }
  }

  final warnings = <ScreeningIssue, String>{};
  String get reason => warnings.values.join('\n');

  void assess(ScreeningOptions options) {
    warnings.clear();
    final m = photo, level = options.level;
    final enabled = options.enabled;
    blinks.clear();
    unknownFaces = 0;
    groupEyesEnabled =
        m.faces > 1 && enabled.contains(ScreeningIssue.groupEyes);
    if (groupEyesEnabled) assessGroup(level);
    if (m.faces == 1 &&
        m.opening == null &&
        enabled.contains(ScreeningIssue.eyes)) {
      unknownFaces = 1;
    }
    if (enabled.contains(ScreeningIssue.blur) &&
        best >= 6 &&
        m.sharp < best * level.focusRatio) {
      warnings[ScreeningIssue.blur] =
          '疑似虚焦 · 清晰度比同组最高值低 ${((1 - m.sharp / best) * 100).round()}%';
    }
    if (enabled.contains(ScreeningIssue.eyes) &&
        m.faces == 1 &&
        m.opening != null &&
        widest >= .20 &&
        m.opening! < level.eyeLimit &&
        m.opening! < widest * .55) {
      warnings[ScreeningIssue.eyes] = '疑似闭眼 · 双眼比同组其他照片明显闭合';
    }
    final high = m.faceHigh ?? m.high, low = m.faceLow ?? m.low;
    final region = m.faceHigh == null ? '全图' : '面部';
    if (enabled.contains(ScreeningIssue.highlights) &&
        high >= level.highLimit) {
      warnings[ScreeningIssue.highlights] =
          '疑似严重过曝 · $region近白区域 ${(high * 100).round()}%';
    }
    if (enabled.contains(ScreeningIssue.shadows) && low >= level.lowLimit) {
      warnings[ScreeningIssue.shadows] =
          '疑似严重欠曝 · $region近黑区域 ${(low * 100).round()}%';
    }
  }
}

Map<int, SmartResult> groupPhotos(List<PhotoMetrics> photos) {
  final output = <int, SmartResult>{};
  void finish(List<PhotoMetrics> group) {
    if (group.isEmpty) return;
    final members = group.map((e) => e.index).toList();
    final widest = group.map((e) => e.opening ?? 0.0).reduce(math.max);
    // Only compare sharpness measured on the same kind of region.
    final best = <int, double>{};
    int region(PhotoMetrics m) => m.opening != null
        ? 2
        : m.faceHigh != null
        ? 1
        : 0;
    for (final m in group) {
      best[region(m)] = math.max(m.sharp, best[region(m)] ?? 0);
    }
    for (var i = 0; i < group.length; i++) {
      final m = group[i];
      output[m.index] = SmartResult(m, members, best[region(m)]!, widest)
        ..findReferences(group, i);
    }
  }

  final sorted = photos.toList();
  // Use capture order within folders when all time stamps are available.
  final missing = {
    for (final m in photos)
      if (m.taken == null) p.dirname(m.file),
  };
  sorted.sort((a, b) {
    final dir = p.dirname(a.file);
    final cmp = dir.compareTo(p.dirname(b.file));
    if (cmp != 0) return cmp;
    if (!missing.contains(dir)) {
      final time = a.taken!.compareTo(b.taken!);
      if (time != 0) return time;
    }
    return a.index.compareTo(b.index);
  });
  var group = <PhotoMetrics>[];
  for (final m in sorted) {
    if (group.isNotEmpty &&
        (!m.matches(group.first) || !m.matches(group.last))) {
      finish(group);
      group = [];
    }
    group.add(m);
  }
  finish(group);
  return output;
}
