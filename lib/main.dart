// 定向越野地图导航（ISSprOM / 磁北定向）
//
// 配准模型（极简三参数，不是仿射拟合）：
//   1) 像素比例 s [m/px]：两根相邻磁北蓝线的图上像素间距 d 对应实地 100 m（可配置）。
//        s = realMeters / d
//   2) 平移锚点：图上一点 (ax, ay) <-> 该点真实 GPS (lat0, lon0)。
//   3) 旋转：图上的蓝线 = 磁北；用磁力计得到设备顶部指向的磁方位角 heading，
//      屏幕旋转 -heading，使图上磁北始终对准现实磁北。scan/传感器偏差用 rotationOffset 修正。
//
// GPS 是真北 (WGS84)，蓝线是磁北，因此投影前要做磁偏角旋转 D（东正西负）：
//   E  = (lon-lon0) * cos(lat0) * R * pi/180
//   N  = (lat-lat0) * R * pi/180
//   Em =  E*cosD - N*sinD      // 磁东
//   Nm =  N*cosD + E*sinD      // 磁北
//   x  = ax + Em / s
//   y  = ay - Nm / s

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sensors_plus/sensors_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 宁波（约 29.87°N, 121.54°E）2026 年 WMM 磁偏角，东正西负。
/// 用户可在「设置」里按实际位置修正。
const double kDefaultDeclinationDeg = -6.2;

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // 指南针公式以「设备顶部 = 屏幕顶部」为前提，锁定竖屏避免 90° 偏差。
  SystemChrome.setPreferredOrientations(const [DeviceOrientation.portraitUp]);
  runApp(const OrienteeringMapApp());
}

class OrienteeringMapApp extends StatelessWidget {
  const OrienteeringMapApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '定向地图导航',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF2E7D32),
          brightness: Brightness.dark,
        ),
      ),
      home: const MapPage(),
    );
  }
}

// ---------------------------------------------------------------------------
// 1. 纯数学：比例、经纬度 -> 磁北平面 -> 像素
// ---------------------------------------------------------------------------

@immutable
class GeoPoint {
  const GeoPoint(this.latitude, this.longitude);

  final double latitude;
  final double longitude;

  Map<String, dynamic> toJson() => {'lat': latitude, 'lon': longitude};

  static GeoPoint? fromJson(Object? json) {
    if (json is! Map) return null;
    final lat = (json['lat'] as num?)?.toDouble();
    final lon = (json['lon'] as num?)?.toDouble();
    if (lat == null || lon == null) return null;
    return GeoPoint(lat, lon);
  }

  @override
  String toString() =>
      '${latitude.toStringAsFixed(6)}, ${longitude.toStringAsFixed(6)}';
}

/// 用户可复用的已知地标点。
@immutable
class KnownPoint {
  const KnownPoint({
    required this.name,
    required this.latitude,
    required this.longitude,
  });

  final String name;
  final double latitude;
  final double longitude;

  GeoPoint get geo => GeoPoint(latitude, longitude);

  Map<String, dynamic> toJson() => {
    'name': name,
    'lat': latitude,
    'lon': longitude,
  };

  static KnownPoint? fromJson(Object? json) {
    if (json is! Map) return null;
    final name = json['name'] as String?;
    final lat = (json['lat'] as num?)?.toDouble();
    final lon = (json['lon'] as num?)?.toDouble();
    if (name == null || lat == null || lon == null) return null;
    return KnownPoint(name: name, latitude: lat, longitude: lon);
  }
}

class KnownPointStore {
  static const String prefsKey = 'known_points_v1';

  static const List<KnownPoint> defaults = <KnownPoint>[
    KnownPoint(name: '操场东南角', latitude: 29.911944, longitude: 121.636667),
  ];

  final List<KnownPoint> points = <KnownPoint>[];
  bool _loaded = false;

  Future<void> ensureLoaded() async {
    if (_loaded) return;
    await load();
    _loaded = true;
  }

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(prefsKey);
    if (raw == null) {
      // 首次运行写入内置地点；用户清空后不会再自动恢复。
      points
        ..clear()
        ..addAll(defaults);
      await save();
      return;
    }
    try {
      final list = jsonDecode(raw) as List<dynamic>;
      points
        ..clear()
        ..addAll(list.map(KnownPoint.fromJson).whereType<KnownPoint>());
    } catch (_) {
      points.clear();
    }
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      prefsKey,
      jsonEncode(points.map((p) => p.toJson()).toList()),
    );
  }

  Future<void> add(KnownPoint point) async {
    points.add(point);
    await save();
  }

  Future<void> removeAt(int index) async {
    if (index < 0 || index >= points.length) return;
    points.removeAt(index);
    await save();
  }
}

class GeoMath {
  GeoMath._();

  /// WGS84 长半轴，米。
  static const double earthRadius = 6378137.0;
  static const double deg2rad = math.pi / 180.0;
  static const double rad2deg = 180.0 / math.pi;

  static double normalize360(double degrees) {
    var d = degrees % 360.0;
    if (d < 0) d += 360.0;
    return d;
  }

  /// 归一化到 (-180, 180]，用于角度差。
  static double normalize180(double degrees) {
    var d = normalize360(degrees);
    if (d > 180.0) d -= 360.0;
    return d;
  }

  /// 阶段 A：两根相邻蓝线的像素间距 -> 每像素米数。
  ///
  /// d = 图上量到的相邻蓝线垂直距离（像素）
  /// realMeters = 两根蓝线的实地间距（ISSprOM 标准为 100 m）
  static double metersPerPixel({
    required double pixelSpacing,
    required double realMeters,
  }) {
    if (!pixelSpacing.isFinite || pixelSpacing <= 0) {
      throw ArgumentError.value(pixelSpacing, 'pixelSpacing', '必须 > 0');
    }
    if (!realMeters.isFinite || realMeters <= 0) {
      throw ArgumentError.value(realMeters, 'realMeters', '必须 > 0');
    }
    return realMeters / pixelSpacing;
  }

  /// 按 1:nominalScale 印刷时，反推扫描/图像的分辨率，用于校验蓝线量取是否合理。
  static double impliedDpi({
    required double metersPerPixel,
    required double nominalScale,
  }) {
    if (metersPerPixel <= 0) return 0;
    return 25.4 * nominalScale / (1000.0 * metersPerPixel);
  }

  /// 真北经纬度 -> 磁北平面的局部坐标（米），以 anchor 为原点。
  static ({double eastMagnetic, double northMagnetic}) toMagneticPlane({
    required GeoPoint point,
    required GeoPoint anchor,
    required double declinationDeg,
  }) {
    final lat0 = anchor.latitude * deg2rad;
    final north = (point.latitude - anchor.latitude) * deg2rad * earthRadius;
    final east =
        (point.longitude - anchor.longitude) *
        deg2rad *
        earthRadius *
        math.cos(lat0);

    final d = declinationDeg * deg2rad;
    final cosD = math.cos(d);
    final sinD = math.sin(d);

    // 坐标绕原点旋转 -D：把「真北」分量换成「磁北」分量。
    final eastMagnetic = east * cosD - north * sinD;
    final northMagnetic = north * cosD + east * sinD;
    return (eastMagnetic: eastMagnetic, northMagnetic: northMagnetic);
  }

  /// 阶段 A+B+C 的最终像素映射。
  static Offset projectToPixel({
    required GeoPoint point,
    required GeoPoint anchor,
    required Offset anchorPixel,
    required double metersPerPixel,
    required double declinationDeg,
  }) {
    final plane = toMagneticPlane(
      point: point,
      anchor: anchor,
      declinationDeg: declinationDeg,
    );
    return Offset(
      anchorPixel.dx + plane.eastMagnetic / metersPerPixel,
      anchorPixel.dy - plane.northMagnetic / metersPerPixel,
    );
  }

  /// Haversine，米。
  static double distanceMeters(GeoPoint a, GeoPoint b) {
    final lat1 = a.latitude * deg2rad;
    final lat2 = b.latitude * deg2rad;
    final dLat = (b.latitude - a.latitude) * deg2rad;
    final dLon = (b.longitude - a.longitude) * deg2rad;
    final h =
        math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(lat1) *
            math.cos(lat2) *
            math.sin(dLon / 2) *
            math.sin(dLon / 2);
    return 2 * earthRadius * math.asin(math.min(1.0, math.sqrt(h)));
  }
}

// ---------------------------------------------------------------------------
// 2. 蓝色磁北线自动识别
// ---------------------------------------------------------------------------

class BlueLineDetection {
  const BlueLineDetection({
    required this.spacingPx,
    required this.centers,
    required this.confidence,
  });

  final double spacingPx;
  final List<double> centers;
  final double confidence;
}

/// 自动识别 ISSprOM 的蓝色磁北线。
///
/// 只找“几乎贯穿整幅图的竖直蓝线”：先按颜色阈值取蓝色像素，再按列统计
/// 蓝色像素的纵向跨度与填充率，最后对候选线中心求等距间距。
Future<BlueLineDetection?> detectBlueLines(ui.Image image) async {
  final width = image.width;
  final height = image.height;
  if (width < 40 || height < 40) return null;

  final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  if (data == null) return null;
  final pixels = data.buffer.asUint8List();

  const stepY = 2;
  final columns = <int>[];
  final weights = <int>[];

  for (var x = 0; x < width; x++) {
    var count = 0;
    var first = -1;
    var last = -1;
    for (var y = 0; y < height; y += stepY) {
      final i = (y * width + x) * 4;
      final r = pixels[i];
      final g = pixels[i + 1];
      final b = pixels[i + 2];
      final isBlue = b > 105 && b - r > 30 && b - g > 10 && g > 60;
      if (!isBlue) continue;
      count++;
      if (first < 0) first = y;
      last = y;
    }
    if (count < 10) continue;

    final span = last - first + stepY;
    final samples = (last - first) ~/ stepY + 1;
    final fill = count / samples;
    if (span > height * 0.35 && fill > 0.55) {
      columns.add(x);
      weights.add(count);
    }
  }

  if (columns.length < 3) return null;

  final weightByColumn = <int, int>{
    for (var i = 0; i < columns.length; i++) columns[i]: weights[i],
  };

  // 相邻列合并成一根线，用像素数加权求中心。
  final groups = <List<int>>[];
  for (final x in columns) {
    if (groups.isNotEmpty && x - groups.last.last <= 2) {
      groups.last.add(x);
    } else {
      groups.add(<int>[x]);
    }
  }

  final centers = <double>[];
  for (final group in groups) {
    var sumW = 0.0;
    var sumX = 0.0;
    for (final x in group) {
      final w = weightByColumn[x]!.toDouble();
      sumW += w;
      sumX += x * w;
    }
    if (sumW > 0) centers.add(sumX / sumW);
  }
  centers.sort();
  if (centers.length < 3) return null;

  final diffs = <double>[];
  for (var i = 0; i + 1 < centers.length; i++) {
    final d = centers[i + 1] - centers[i];
    if (d > 20) diffs.add(d);
  }
  if (diffs.length < 2) return null;

  diffs.sort();
  final median = diffs[diffs.length ~/ 2];
  if (median < 30 || median > width * 0.5) return null;

  // 只保留接近中位数的间距，剔除水体边缘造成的伪线。
  final inliers = diffs
      .where((d) => (d - median).abs() <= median * 0.03)
      .toList();
  if (inliers.length < 2) return null;

  final spacing = inliers.reduce((a, b) => a + b) / inliers.length;

  // 只保留能落在同一条等距网格上的线，剔除水体边缘等伪线。
  var gridAnchor = centers.first;
  var bestCount = 0;
  var bestError = double.infinity;
  final tolerance = math.max(2.0, spacing * 0.02);
  for (final anchor in centers) {
    var count = 0;
    var error = 0.0;
    for (final c in centers) {
      final k = ((c - anchor) / spacing).round();
      final d = (c - (anchor + k * spacing)).abs();
      if (d <= tolerance) {
        count++;
        error += d;
      }
    }
    if (count > bestCount || (count == bestCount && error < bestError)) {
      bestCount = count;
      bestError = error;
      gridAnchor = anchor;
    }
  }

  final gridCenters = centers.where((c) {
    final k = ((c - gridAnchor) / spacing).round();
    return (c - (gridAnchor + k * spacing)).abs() <= tolerance;
  }).toList();

  return BlueLineDetection(
    spacingPx: spacing,
    centers: gridCenters,
    confidence: gridCenters.length / centers.length,
  );
}

// ---------------------------------------------------------------------------
// 3. 指南针（磁力计 + 加速度计倾斜补偿）
// ---------------------------------------------------------------------------

class CompassService {
  final StreamController<double> _headings =
      StreamController<double>.broadcast();

  StreamSubscription<MagnetometerEvent>? _magSub;
  StreamSubscription<AccelerometerEvent>? _accSub;
  StreamSubscription<dynamic>? _nativeSub;
  Timer? _nativeFallbackTimer;

  double? _ax, _ay, _az;
  final List<double> _rawHistory = <double>[];
  double _heading = 0;
  bool _hasHeading = false;
  bool _available = true;

  Stream<double> get headings => _headings.stream;
  double get heading => _heading;
  bool get hasHeading => _hasHeading;
  bool get available => _available;

  void start({bool preferNativeHeading = false}) {
    if (preferNativeHeading) {
      _startNativeHeading();
    } else {
      _startSensors();
    }
  }

  /// iOS 用原生 CLHeading（系统校准过的磁航向），比原始磁力计稳。
  void _startNativeHeading() {
    _nativeSub = const EventChannel('my_nav_app/heading')
        .receiveBroadcastStream()
        .listen(
          (event) {
            if (event is Map) {
              final value = event['magnetic'];
              if (value is num && value >= 0) {
                _applyHeading(value.toDouble());
              }
            }
          },
          onError: (_) {
            _available = false;
            _startSensors();
          },
          cancelOnError: false,
        );
    // 原生通道没有任何数据时，退回 sensors_plus。
    _nativeFallbackTimer = Timer(const Duration(seconds: 3), () {
      if (!_hasHeading) _startSensors();
    });
  }

  void _startSensors() {
    if (_magSub != null) return;
    _available = true;
    _magSub =
        magnetometerEventStream(
          samplingPeriod: const Duration(milliseconds: 50),
        ).listen(
          _onMagnetometer,
          onError: (_) => _available = false,
          cancelOnError: false,
        );
    _accSub = accelerometerEventStream(
      samplingPeriod: const Duration(milliseconds: 50),
    ).listen(_onAccelerometer, onError: (_) {}, cancelOnError: false);
  }

  void _onAccelerometer(AccelerometerEvent e) {
    _ax = e.x;
    _ay = e.y;
    _az = e.z;
  }

  void _onMagnetometer(MagnetometerEvent e) {
    final ax = _ax, ay = _ay, az = _az;
    if (ax == null || ay == null || az == null) return;

    final norm = math.sqrt(ax * ax + ay * ay + az * az);
    if (norm < 1e-3) return;

    // 把磁力计读数旋转到水平面（tilt compensation）。
    final roll = math.atan2(ay, az);
    final pitch = math.atan2(-ax, math.sqrt(ay * ay + az * az));
    final cp = math.cos(pitch), sp = math.sin(pitch);
    final cr = math.cos(roll), sr = math.sin(roll);

    final xh = e.x * cp + e.y * sr * sp + e.z * cr * sp;
    final yh = e.y * cr - e.z * sr;

    final degrees = GeoMath.normalize360(math.atan2(-xh, yh) * GeoMath.rad2deg);
    _applyHeading(degrees);
  }

  void _applyHeading(double degrees) {
    // 先用 3 点圆周中值剔除单次磁干扰尖峰。
    _rawHistory.add(degrees);
    if (_rawHistory.length > 3) _rawHistory.removeAt(0);
    var median = degrees;
    if (_rawHistory.length == 3) {
      var bestScore = double.infinity;
      for (final candidate in _rawHistory) {
        var score = 0.0;
        for (final other in _rawHistory) {
          score += GeoMath.normalize180(other - candidate).abs();
        }
        if (score < bestScore) {
          bestScore = score;
          median = candidate;
        }
      }
    }

    if (!_hasHeading) {
      _heading = median;
      _hasHeading = true;
    } else {
      final delta = GeoMath.normalize180(median - _heading);
      final absDelta = delta.abs();

      // 静止时的小噪声直接锁住，避免屏幕持续微抖。
      if (absDelta < 0.35) {
        // keep heading unchanged
      } else {
        // 自适应：小误差重滤波，大角度转向快速跟随。
        final alpha = absDelta < 1.5
            ? 0.06
            : absDelta < 4.0
            ? 0.12
            : absDelta < 10.0
            ? 0.30
            : 0.55;
        _heading = GeoMath.normalize360(_heading + delta * alpha);
      }
    }
    if (!_headings.isClosed) _headings.add(_heading);
  }

  Future<void> dispose() async {
    _nativeFallbackTimer?.cancel();
    await _nativeSub?.cancel();
    await _magSub?.cancel();
    await _accSub?.cancel();
    await _headings.close();
  }
}

// ---------------------------------------------------------------------------
// 3. GPS 滑动平均 + 移动阈值
// ---------------------------------------------------------------------------

class PositionFilter {
  PositionFilter({
    this.moveThresholdMeters = 1.5,
    this.windowSize = 5,
    this.maxAccuracyMeters = 60.0,
  });

  final double moveThresholdMeters;
  final int windowSize;
  final double maxAccuracyMeters;

  final List<Position> _window = <Position>[];
  GeoPoint? _lastAccepted;
  GeoPoint? _filtered;
  double _accuracy = 0;

  GeoPoint? get filtered => _filtered;
  double get accuracy => _accuracy;

  GeoPoint? add(Position p) {
    if (!p.accuracy.isFinite || p.accuracy <= 0) return _filtered;
    if (p.accuracy > maxAccuracyMeters) return _filtered;

    final raw = GeoPoint(p.latitude, p.longitude);
    final last = _lastAccepted;
    if (last != null) {
      // 小于阈值视为站立抖动，直接丢弃。
      if (GeoMath.distanceMeters(raw, last) < moveThresholdMeters) {
        return _filtered;
      }
    }

    _lastAccepted = raw;
    _window.add(p);
    if (_window.length > windowSize) _window.removeAt(0);

    var sumW = 0.0;
    var lat = 0.0;
    var lon = 0.0;
    var acc = 0.0;
    for (final item in _window) {
      final w = 1.0 / (item.accuracy * item.accuracy);
      sumW += w;
      lat += item.latitude * w;
      lon += item.longitude * w;
      acc += item.accuracy * w;
    }
    if (sumW <= 0) return _filtered;

    _filtered = GeoPoint(lat / sumW, lon / sumW);
    _accuracy = acc / sumW;
    return _filtered;
  }

  void reset() {
    _window.clear();
    _lastAccepted = null;
    _filtered = null;
    _accuracy = 0;
  }
}

/// 用「GPS 真北航向 - 磁力计磁北航向」自动估计磁偏角。
class DeclinationEstimator {
  final List<double> _samples = <double>[];

  int get count => _samples.length;

  void add(double declinationDeg) {
    if (!declinationDeg.isFinite) return;
    _samples.add(GeoMath.normalize180(declinationDeg));
    if (_samples.length > 60) _samples.removeAt(0);
  }

  void clear() => _samples.clear();

  double? get mean {
    if (_samples.length < 8) return null;
    var sx = 0.0, sy = 0.0;
    for (final d in _samples) {
      final r = d * GeoMath.deg2rad;
      sx += math.cos(r);
      sy += math.sin(r);
    }
    return GeoMath.normalize180(math.atan2(sy, sx) * GeoMath.rad2deg);
  }

  double get spreadDeg {
    final m = mean;
    if (m == null) return 999;
    var sum = 0.0;
    for (final d in _samples) {
      final delta = GeoMath.normalize180(d - m);
      sum += delta * delta;
    }
    return math.sqrt(sum / _samples.length);
  }
}

// ---------------------------------------------------------------------------
// 4. 主页面
// ---------------------------------------------------------------------------

enum _CalibMode { none, blueLines, anchor }

class MapPage extends StatefulWidget {
  const MapPage({super.key});

  @override
  State<MapPage> createState() => _MapPageState();
}

class _MapPageState extends State<MapPage> with SingleTickerProviderStateMixin {
  static const String _prefsKey = 'orienteering_calibration_v1';

  // 地图
  ui.Image? _image;
  String? _imagePath;
  int _imgW = 0;
  int _imgH = 0;
  final TransformationController _view = TransformationController();
  Size _viewport = Size.zero;

  // 来源信息：PDF 页面点数用于按 1:4000 反推蓝线真实间距。
  double? _pdfPageWidthPt;
  List<double> _autoLineXs = <double>[];

  // 配准
  double? _metersPerPixel;
  Offset? _anchorPixel;
  GeoPoint? _anchorGeo;
  double _declination = kDefaultDeclinationDeg; // 东正西负，默认宁波
  double _rotationOffset = 0; // 人为旋转校正
  double _blueLineRealMeters = 100;
  double _nominalScale = 4000;

  // 指南针
  final CompassService _compass = CompassService();
  StreamSubscription<double>? _headingSub;
  double _heading = 0;
  bool _hasHeading = false;
  bool _headingFromGps = false;
  bool _rotateWithCompass = true;

  // 屏幕上的地图角度独立插值，避免跟随 20Hz 传感器跳变。
  late final ValueNotifier<double> _displayAngle;
  late final Ticker _angleTicker;
  double _lastTickSeconds = 0;
  int _lastHudHeading = -1;

  // GPS
  final PositionFilter _filter = PositionFilter();
  StreamSubscription<Position>? _positionSub;
  GeoPoint? _fix;
  double _accuracy = 0;
  bool _follow = true;
  int _activePointers = 0;
  bool get _userInteracting => _activePointers > 0;
  String? _locationError;

  // 标定交互
  _CalibMode _mode = _CalibMode.none;
  final List<Offset> _pendingPoints = <Offset>[];
  Offset? _pendingAnchor;
  bool _busyLoading = false;

  final DeclinationEstimator _declinationEstimator = DeclinationEstimator();
  final KnownPointStore _knownPoints = KnownPointStore();

  @override
  void initState() {
    super.initState();
    _displayAngle = ValueNotifier<double>(0);
    _angleTicker = createTicker(_onAngleTick)..start();
    _headingSub = _compass.headings.listen(_onHeading);
    _compass.start(preferNativeHeading: Platform.isIOS);
    unawaited(_knownPoints.ensureLoaded());
    unawaited(_restore());
    unawaited(_initLocation());
  }

  @override
  void dispose() {
    _headingSub?.cancel();
    _positionSub?.cancel();
    _angleTicker.dispose();
    _displayAngle.dispose();
    unawaited(_compass.dispose());
    _view.dispose();
    _image?.dispose();
    super.dispose();
  }

  // ----------------------------- 坐标换算 -----------------------------

  /// 图片坐标 -> InteractiveViewer 子级（对角线画布）坐标。
  Offset _sceneFromImage(Offset imagePoint) {
    final center = Offset(_diag / 2, _diag / 2);
    final a = _rotationRad;
    final cosA = math.cos(a), sinA = math.sin(a);
    final v = imagePoint - Offset(_imgW / 2, _imgH / 2);
    return center +
        Offset(v.dx * cosA - v.dy * sinA, v.dx * sinA + v.dy * cosA);
  }

  Offset _imageFromScene(Offset scenePoint) {
    final a = -_rotationRad;
    final cosA = math.cos(a), sinA = math.sin(a);
    final v = scenePoint - Offset(_diag / 2, _diag / 2);
    return Offset(_imgW / 2, _imgH / 2) +
        Offset(v.dx * cosA - v.dy * sinA, v.dx * sinA + v.dy * cosA);
  }

  double get _diag => math.sqrt(_imgW * _imgW + _imgH * _imgH);

  double get _targetAngleRad {
    if (!_rotateWithCompass || !_hasHeading) return 0;
    final magnetic = GeoMath.normalize180(_heading + _rotationOffset);
    return -magnetic * GeoMath.deg2rad;
  }

  /// 当前实际显示角度（弧度）；点击换算必须用它，不能用目标角度。
  double get _rotationRad => _displayAngle.value;

  void _onAngleTick(Duration elapsed) {
    final seconds = elapsed.inMicroseconds / 1000000.0;
    if (_lastTickSeconds == 0) {
      _lastTickSeconds = seconds;
      return;
    }
    final dt = (seconds - _lastTickSeconds).clamp(0.001, 0.1).toDouble();
    _lastTickSeconds = seconds;

    // 手指按在地图上时，把矩阵完全交给 InteractiveViewer，
    // 否则自动回中会和缩放手势互相覆盖，导致缩放失效。
    // 标定模式下也冻结旋转，避免点蓝线/地标时地图还在转。
    if (_userInteracting || _mode != _CalibMode.none) return;

    final target = _targetAngleRad;
    final delta = _normalizeRad(target - _displayAngle.value);
    if (delta.abs() < 0.0012) {
      if (_displayAngle.value != target) {
        _displayAngle.value = target;
        _recenterIfFollowing();
      }
      return;
    }

    // 指数趋近：每帧只走剩余角度的一部分，60fps 下视觉连续。
    final alpha = 1 - math.exp(-dt / 0.14);
    _displayAngle.value = _normalizeRad(_displayAngle.value + delta * alpha);

    // 跟随模式下，旋转后立刻重算平移，让蓝点始终钉在屏幕中心。
    _recenterIfFollowing();
  }

  void _recenterIfFollowing() {
    // 磁北旋转开启时也强制回中：即使“跟随”被关掉，
    // 转动地图也不会把蓝点从屏幕中心甩出去。
    if (!(_follow || _rotateWithCompass) ||
        _userInteracting ||
        _mode != _CalibMode.none) {
      return;
    }
    final fix = _fix;
    if (fix == null) return;
    final pixel = _project(fix);
    if (pixel != null) _centerOnImagePoint(pixel);
  }

  void _pointerReleased() {
    if (_activePointers > 0) _activePointers--;
    if (_activePointers > 0) return;
    // 让 InteractiveViewer 先落完最后一帧手势矩阵，再回中。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _recenterIfFollowing();
    });
  }

  double _normalizeRad(double radians) {
    var r = radians;
    while (r > math.pi) {
      r -= 2 * math.pi;
    }
    while (r <= -math.pi) {
      r += 2 * math.pi;
    }
    return r;
  }

  Offset? _project(GeoPoint p) {
    final mpp = _metersPerPixel;
    final anchorPixel = _anchorPixel;
    final anchorGeo = _anchorGeo;
    if (mpp == null || anchorPixel == null || anchorGeo == null) {
      return null;
    }
    return GeoMath.projectToPixel(
      point: p,
      anchor: anchorGeo,
      anchorPixel: anchorPixel,
      metersPerPixel: mpp,
      declinationDeg: _declination,
    );
  }

  // ----------------------------- 地图 / 视图 -----------------------------

  Future<void> _pickImage() async {
    if (_busyLoading) return;
    setState(() => _busyLoading = true);
    try {
      final picked = await ImagePicker().pickImage(source: ImageSource.gallery);
      if (picked == null) return;
      final bytes = await picked.readAsBytes();
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      codec.dispose();

      final dir = await getApplicationDocumentsDirectory();
      final dot = picked.name.lastIndexOf('.');
      final ext = dot >= 0 ? picked.name.substring(dot + 1) : 'jpg';
      final file = File(
        '${dir.path}/map_${DateTime.now().millisecondsSinceEpoch}.$ext',
      );
      await file.writeAsBytes(bytes, flush: true);

      final old = _image;
      if (!mounted) return;
      setState(() {
        _image = frame.image;
        _imgW = frame.image.width;
        _imgH = frame.image.height;
        _imagePath = file.path;
        _pdfPageWidthPt = null;
        _autoLineXs.clear();
        _metersPerPixel = null;
        _anchorPixel = null;
        _anchorGeo = null;
        _pendingPoints.clear();
        _pendingAnchor = null;
        _mode = _CalibMode.none;
      });
      old?.dispose();
      WidgetsBinding.instance.addPostFrameCallback((_) => _fitToScreen());
      await _save();
    } catch (e) {
      _snack('导入图片失败：$e');
    } finally {
      if (mounted) setState(() => _busyLoading = false);
    }
  }

  Future<void> _showImportMenu() async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      useSafeArea: true,
      backgroundColor: const Color(0xFF141A16),
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('从相册导入图片'),
              subtitle: const Text('JPG / PNG 扫描图或地图截图'),
              onTap: () => Navigator.of(context).pop('image'),
            ),
            ListTile(
              leading: const Icon(Icons.picture_as_pdf_outlined),
              title: const Text('导入 PDF 文件'),
              subtitle: const Text('自动渲染第 1 页，蓝线可自动识别'),
              onTap: () => Navigator.of(context).pop('pdf'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (!mounted) return;
    if (choice == 'image') unawaited(_pickImage());
    if (choice == 'pdf') unawaited(_pickPdf());
  }

  Future<void> _pickPdf() async {
    if (_busyLoading) return;
    try {
      final picked = await FilePicker.pickFile(
        type: FileType.custom,
        allowedExtensions: const ['pdf'],
      );
      final path = picked?.path;
      if (path == null) return;

      setState(() => _busyLoading = true);
      const channel = MethodChannel('my_nav_app/pdf');
      final result = await channel.invokeMapMethod<String, dynamic>(
        'renderFirstPage',
        {'path': path, 'targetWidth': 3200},
      );
      if (result == null) throw StateError('PDF 渲染返回为空');
      final bytes = result['bytes'] as Uint8List;
      final pageWidthPt = (result['pageWidthPt'] as num).toDouble();

      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      codec.dispose();

      final dir = await getApplicationDocumentsDirectory();
      final file = File(
        '${dir.path}/map_${DateTime.now().millisecondsSinceEpoch}.png',
      );
      await file.writeAsBytes(bytes, flush: true);

      final old = _image;
      if (!mounted) return;
      setState(() {
        _image = frame.image;
        _imgW = frame.image.width;
        _imgH = frame.image.height;
        _imagePath = file.path;
        _pdfPageWidthPt = pageWidthPt;
        _autoLineXs.clear();
        _metersPerPixel = null;
        _anchorPixel = null;
        _anchorGeo = null;
        _pendingPoints.clear();
        _pendingAnchor = null;
        _mode = _CalibMode.none;
      });
      old?.dispose();
      WidgetsBinding.instance.addPostFrameCallback((_) => _fitToScreen());
      await _save();
      _snack('PDF 第 1 页已导入，可点「定比例 → 自动识别蓝线」');
    } catch (e) {
      _snack('PDF 导入失败：$e');
    } finally {
      if (mounted) setState(() => _busyLoading = false);
    }
  }

  void _fitToScreen() {
    if (_image == null || _viewport.isEmpty || _diag <= 0) return;
    final scale =
        math.min(_viewport.width / _diag, _viewport.height / _diag) * 0.95;
    final dx = _viewport.width / 2 - (_diag / 2) * scale;
    final dy = _viewport.height / 2 - (_diag / 2) * scale;
    _view.value = Matrix4.identity()
      ..translateByDouble(dx, dy, 0, 1)
      ..scaleByDouble(scale, scale, 1, 1);
  }

  void _centerOnImagePoint(Offset imagePoint) {
    if (_viewport.isEmpty) return;
    final scale = _view.value.getMaxScaleOnAxis();
    final scene = _sceneFromImage(imagePoint);
    final dx = _viewport.width / 2 - scene.dx * scale;
    final dy = _viewport.height / 2 - scene.dy * scale;
    _view.value = Matrix4.identity()
      ..translateByDouble(dx, dy, 0, 1)
      ..scaleByDouble(scale, scale, 1, 1);
  }

  /// 以视口中心为锚点缩放；跟随开启时缩放后仍把蓝点拉回中心。
  void _zoomBy(double factor) {
    if (_viewport.isEmpty) return;
    final current = _view.value.getMaxScaleOnAxis();
    final target = (current * factor).clamp(0.0001, 24.0).toDouble();
    if ((target - current).abs() < 1e-7) return;

    final center = Offset(_viewport.width / 2, _viewport.height / 2);
    final scene = _view.toScene(center);
    final dx = center.dx - scene.dx * target;
    final dy = center.dy - scene.dy * target;
    _view.value = Matrix4.identity()
      ..translateByDouble(dx, dy, 0, 1)
      ..scaleByDouble(target, target, 1, 1);

    if (_follow) _recenterIfFollowing();
  }

  // ----------------------------- 指南针 / GPS -----------------------------

  void _onHeading(double h) {
    final first = !_hasHeading;
    final wasGps = _headingFromGps;
    _heading = h;
    _hasHeading = true;
    _headingFromGps = false;
    final rounded = h.round() % 360;
    if (first || rounded != _lastHudHeading || wasGps) {
      _lastHudHeading = rounded;
      if (mounted) setState(() {});
    }
    // 双保险：即使 Ticker 因某种原因停住，指南针一更新也把蓝点拉回中心。
    _recenterIfFollowing();
  }

  void _toggleRotation() {
    setState(() => _rotateWithCompass = !_rotateWithCompass);
    unawaited(_save());
  }

  void _toggleFollow() {
    if (_fix == null) return;
    setState(() => _follow = !_follow);
    if (_follow) _recenterIfFollowing();
    unawaited(_save());
  }

  Future<void> _initLocation() async {
    try {
      if (!await Geolocator.isLocationServiceEnabled()) {
        if (!mounted) return;
        setState(() => _locationError = '系统定位服务未开启');
        return;
      }
      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        if (!mounted) return;
        setState(() => _locationError = '定位权限被拒绝');
        return;
      }
      if (!mounted) return;
      setState(() => _locationError = null);

      await _positionSub?.cancel();
      _positionSub =
          Geolocator.getPositionStream(
            locationSettings: AndroidSettings(
              accuracy: LocationAccuracy.bestForNavigation,
              distanceFilter: 0,
              intervalDuration: const Duration(seconds: 1),
              forceLocationManager: false,
            ),
          ).listen(
            _onPosition,
            onError: (Object e) {
              if (mounted) setState(() => _locationError = 'GPS：$e');
            },
          );
    } catch (e) {
      if (!mounted) return;
      setState(() => _locationError = 'GPS 初始化失败：$e');
    }
  }

  void _onPosition(Position p) {
    final filtered = _filter.add(p);
    if (filtered == null) return;

    // iOS 上如果磁力计插件没有数据，用 GPS 真北航向减磁偏角兜底，
    // 至少行进时地图仍能朝对方向（静止时无法得到航向）。
    if (!_hasHeading && p.headingAccuracy > 0 && p.speed >= 0.8) {
      _heading = GeoMath.normalize360(p.heading - _declination);
      _hasHeading = true;
      _headingFromGps = true;
    }

    // 用「真北航向 - 磁北航向」累计磁偏角样本，仅在明显移动时采样。
    if (_hasHeading &&
        p.speed >= 1.2 &&
        p.headingAccuracy > 0 &&
        p.headingAccuracy < 30) {
      _declinationEstimator.add(GeoMath.normalize180(p.heading - _heading));
    }

    if (!mounted) return;
    setState(() {
      _fix = filtered;
      _accuracy = _filter.accuracy;
    });

    if (_follow) {
      _recenterIfFollowing();
    }
  }

  // ----------------------------- 配准流程 -----------------------------

  Future<void> _openScaleSheet({double? pickedPixelDistance}) async {
    final result = await showModalBottomSheet<ScaleResult>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: const Color(0xFF141A16),
      builder: (_) => ScaleSheet(
        pickedPixelDistance: pickedPixelDistance,
        initialRealMeters: _blueLineRealMeters,
        nominalScale: _nominalScale,
      ),
    );
    if (!mounted) return;
    if (result == null) {
      setState(() => _pendingPoints.clear());
      return;
    }

    if (result.pickOnMap) {
      setState(() {
        _mode = _CalibMode.blueLines;
        _pendingPoints.clear();
      });
      return;
    }
    if (result.autoDetect) {
      unawaited(_runAutoDetect());
      return;
    }
    if (result.pixelDistance <= 0 || result.realMeters <= 0) return;

    setState(() {
      _blueLineRealMeters = result.realMeters;
      _autoLineXs.clear();
      _metersPerPixel = GeoMath.metersPerPixel(
        pixelSpacing: result.pixelDistance,
        realMeters: result.realMeters,
      );
      _mode = _CalibMode.none;
      _pendingPoints.clear();
    });
    await _save();
    _snack('比例已完成：1 px = ${_metersPerPixel!.toStringAsFixed(4)} m');
  }

  Future<void> _runAutoDetect() async {
    final image = _image;
    if (image == null) return;

    setState(() => _busyLoading = true);
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const Center(child: CircularProgressIndicator()),
    );
    await Future<void>.delayed(const Duration(milliseconds: 80));

    BlueLineDetection? detection;
    try {
      detection = await detectBlueLines(image);
    } catch (_) {
      detection = null;
    }

    if (!mounted) return;
    Navigator.of(context, rootNavigator: true).pop();
    setState(() => _busyLoading = false);

    final det = detection;
    if (det == null) {
      _snack('没有识别到规则的蓝色磁北线，请手动点选两根蓝线');
      return;
    }

    final configured = _blueLineRealMeters;
    final pageWidthPt = _pdfPageWidthPt;
    double? impliedReal;
    if (pageWidthPt != null && image.width > 0) {
      // PDF 的 1:4000 + 页面点数 = 物理尺寸，可反推蓝线真实间距。
      final metersPerPoint = (25.4 / 72.0) * (_nominalScale / 1000.0);
      final metersPerPixelFromScale =
          metersPerPoint * pageWidthPt / image.width;
      impliedReal = det.spacingPx * metersPerPixelFromScale;
    }

    final chosen = await showDialog<double>(
      context: context,
      builder: (_) => AutoDetectDialog(
        lineCount: det.centers.length,
        spacingPx: det.spacingPx,
        confidence: det.confidence,
        configuredRealMeters: configured,
        impliedRealMeters: impliedReal,
        nominalScale: _nominalScale,
      ),
    );
    if (!mounted || chosen == null) return;

    setState(() {
      _blueLineRealMeters = chosen;
      _metersPerPixel = chosen / det.spacingPx;
      _autoLineXs = List<double>.of(det.centers);
      _mode = _CalibMode.none;
      _pendingPoints.clear();
    });
    await _save();
    _snack(
      '已识别 ${det.centers.length} 根蓝线：'
      '1 px = ${_metersPerPixel!.toStringAsFixed(4)} m',
    );
  }

  Future<void> _openAnchorDialog(Offset imagePoint) async {
    await _knownPoints.ensureLoaded();
    if (!mounted) return;
    final result = await showDialog<GeoPoint>(
      context: context,
      builder: (_) => AnchorDialog(
        initial: _anchorGeo ?? _fix,
        currentFix: _fix,
        knownPoints: _knownPoints,
      ),
    );
    if (!mounted) return;
    if (result == null) {
      setState(() {
        _mode = _CalibMode.none;
        _pendingAnchor = null;
      });
      return;
    }
    setState(() {
      _anchorPixel = imagePoint;
      _anchorGeo = result;
      _mode = _CalibMode.none;
      _pendingAnchor = null;
    });
    await _save();
    _snack('平移锚点已保存');
  }

  void _onMapTap(Offset localPosition) {
    if (_mode == _CalibMode.none) return;
    final scene = _view.toScene(localPosition);
    final imagePoint = _imageFromScene(scene);
    if (imagePoint.dx < 0 ||
        imagePoint.dy < 0 ||
        imagePoint.dx > _imgW ||
        imagePoint.dy > _imgH) {
      return;
    }

    switch (_mode) {
      case _CalibMode.blueLines:
        setState(() {
          _pendingPoints.add(imagePoint);
          if (_pendingPoints.length >= 2) _mode = _CalibMode.none;
        });
        if (_pendingPoints.length >= 2) {
          final d = (_pendingPoints[0] - _pendingPoints[1]).distance;
          unawaited(_openScaleSheet(pickedPixelDistance: d));
        }
        break;
      case _CalibMode.anchor:
        setState(() => _pendingAnchor = imagePoint);
        unawaited(_openAnchorDialog(imagePoint));
        break;
      case _CalibMode.none:
        break;
    }
  }

  Future<void> _openSettings() async {
    final result = await showModalBottomSheet<SettingsResult>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: const Color(0xFF141A16),
      builder: (_) => SettingsSheet(
        declination: _declination,
        rotationOffset: _rotationOffset,
        blueLineRealMeters: _blueLineRealMeters,
        nominalScale: _nominalScale,
        autoDeclination: _declinationEstimator.mean,
        autoSamples: _declinationEstimator.count,
        autoSpread: _declinationEstimator.spreadDeg,
        metersPerPixel: _metersPerPixel,
      ),
    );
    if (!mounted || result == null) return;
    setState(() {
      _declination = result.declination;
      _rotationOffset = result.rotationOffset;
      _blueLineRealMeters = result.blueLineRealMeters;
      _nominalScale = result.nominalScale;
    });
    if (result.resetCalibration) {
      _resetCalibration();
      return;
    }
    await _save();
  }

  void _resetCalibration() {
    setState(() {
      _autoLineXs.clear();
      _metersPerPixel = null;
      _anchorPixel = null;
      _anchorGeo = null;
      _pendingPoints.clear();
      _pendingAnchor = null;
      _mode = _CalibMode.none;
    });
    unawaited(_save());
    _snack('配准已清除，可重新按 A→B 标定');
  }

  // ----------------------------- 持久化 -----------------------------

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    final data = <String, dynamic>{
      'imagePath': _imagePath,
      'pdfPageWidthPt': _pdfPageWidthPt,
      'metersPerPixel': _metersPerPixel,
      'anchorPixel': _anchorPixel == null
          ? null
          : {'x': _anchorPixel!.dx, 'y': _anchorPixel!.dy},
      'anchorGeo': _anchorGeo?.toJson(),
      'declination': _declination,
      'rotationOffset': _rotationOffset,
      'blueLineRealMeters': _blueLineRealMeters,
      'nominalScale': _nominalScale,
      'follow': _follow,
      'rotateWithCompass': _rotateWithCompass,
    };
    await prefs.setString(_prefsKey, jsonEncode(data));
  }

  Future<void> _restore() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (raw == null) return;
      final data = jsonDecode(raw) as Map<String, dynamic>;

      final path = data['imagePath'] as String?;
      ui.Image? restored;
      if (path != null && File(path).existsSync()) {
        final bytes = await File(path).readAsBytes();
        final codec = await ui.instantiateImageCodec(bytes);
        final frame = await codec.getNextFrame();
        codec.dispose();
        restored = frame.image;
      }

      final anchor = data['anchorPixel'];
      Offset? anchorPixel;
      if (anchor is Map) {
        anchorPixel = Offset(
          (anchor['x'] as num).toDouble(),
          (anchor['y'] as num).toDouble(),
        );
      }

      if (!mounted) {
        restored?.dispose();
        return;
      }
      setState(() {
        _image = restored;
        _imgW = restored?.width ?? 0;
        _imgH = restored?.height ?? 0;
        _imagePath = restored == null ? null : path;
        _pdfPageWidthPt = (data['pdfPageWidthPt'] as num?)?.toDouble();
        _metersPerPixel = (data['metersPerPixel'] as num?)?.toDouble();
        _anchorPixel = anchorPixel;
        _anchorGeo = GeoPoint.fromJson(data['anchorGeo']);
        _declination =
            (data['declination'] as num?)?.toDouble() ?? kDefaultDeclinationDeg;
        _rotationOffset = (data['rotationOffset'] as num?)?.toDouble() ?? 0;
        _blueLineRealMeters =
            (data['blueLineRealMeters'] as num?)?.toDouble() ?? 100;
        _nominalScale = (data['nominalScale'] as num?)?.toDouble() ?? 4000;
        _follow = (data['follow'] as bool?) ?? true;
        _rotateWithCompass = (data['rotateWithCompass'] as bool?) ?? true;
      });
      if (restored != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _fitToScreen());
      }
    } catch (_) {
      // 存档损坏时静默忽略，回到未配准状态。
    }
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  // ----------------------------- UI -----------------------------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF0B0F0C),
      appBar: AppBar(
        title: const Text(
          '定向地图导航',
          style: TextStyle(fontWeight: FontWeight.w600),
        ),
        backgroundColor: const Color(0xFF0E1511),
        actions: [
          IconButton(
            onPressed: _busyLoading ? null : _showImportMenu,
            icon: const Icon(Icons.add_photo_alternate_outlined),
            tooltip: '导入地图（图片 / PDF）',
          ),
          IconButton(
            onPressed: _openSettings,
            icon: const Icon(Icons.tune),
            tooltip: '磁偏角 / 旋转 / 比例设置',
          ),
          IconButton(
            onPressed: _resetCalibration,
            icon: const Icon(Icons.restart_alt),
            tooltip: '清除配准',
          ),
        ],
      ),
      body: _image == null
          ? _buildEmpty()
          : Column(
              children: [
                Expanded(child: _buildMapBody()),
                _buildControlBar(),
              ],
            ),
    );
  }

  Widget _buildEmpty() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.map_outlined, size: 72, color: Colors.white54),
            const SizedBox(height: 16),
            const Text(
              '导入一张标准定向地图',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            const Text(
              'ISSprOM 地图 · 磁北蓝线 · 1:4000\n'
              '导入后依次完成：定比例 → 定锚点 → 指南针旋转',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white60, height: 1.5),
            ),
            const SizedBox(height: 24),
            FilledButton.icon(
              onPressed: _busyLoading ? null : _showImportMenu,
              icon: const Icon(Icons.add_photo_alternate_outlined),
              label: Text(_busyLoading ? '正在读取…' : '导入图片 / PDF'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMapBody() {
    return LayoutBuilder(
      builder: (context, constraints) {
        final viewport = Size(constraints.maxWidth, constraints.maxHeight);
        _viewport = viewport;

        final dot = _fix == null ? null : _project(_fix!);

        return Stack(
          children: [
            Positioned.fill(child: _buildInteractiveMap(dot)),
            if (_mode != _CalibMode.none)
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTapUp: (d) => _onMapTap(d.localPosition),
                ),
              ),
            _buildHud(),
            _buildCompassBadge(),
            _buildZoomControls(),
            if (_mode != _CalibMode.none) _buildModeBanner(),
          ],
        );
      },
    );
  }

  Widget _buildInteractiveMap(Offset? dot) {
    return ClipRect(
      child: ColoredBox(
        color: const Color(0xFF0B0F0C),
        child: Listener(
          onPointerDown: (_) => _activePointers++,
          onPointerUp: (_) => _pointerReleased(),
          onPointerCancel: (_) => _pointerReleased(),
          child: InteractiveViewer(
            transformationController: _view,
            constrained: false,
            minScale: 0.0001,
            maxScale: 24,
            boundaryMargin: EdgeInsets.all(_diag),
            panEnabled: _mode == _CalibMode.none,
            scaleEnabled: _mode == _CalibMode.none,
            child: SizedBox(
              width: _diag,
              height: _diag,
              child: Center(
                child: ValueListenableBuilder<double>(
                  valueListenable: _displayAngle,
                  child: SizedBox(
                    width: _imgW.toDouble(),
                    height: _imgH.toDouble(),
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        RawImage(image: _image, fit: BoxFit.fill),
                        AnimatedBuilder(
                          animation: _view,
                          builder: (context, _) {
                            final zoom = _view.value.getMaxScaleOnAxis();
                            return CustomPaint(
                              painter: MapOverlayPainter(
                                metersPerPixel: _metersPerPixel,
                                anchorPixel: _anchorPixel,
                                dotPixel: dot,
                                accuracyMeters: _accuracy,
                                zoom: zoom,
                                headingDeg: _heading,
                                hasHeading: _hasHeading,
                                pendingPoints: List<Offset>.of(_pendingPoints),
                                pendingAnchor: _pendingAnchor,
                                autoLineXs: _autoLineXs,
                              ),
                            );
                          },
                        ),
                      ],
                    ),
                  ),
                  builder: (context, angle, child) =>
                      Transform.rotate(angle: angle, child: child),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHud() {
    final mpp = _metersPerPixel;
    final dpi = mpp == null
        ? null
        : GeoMath.impliedDpi(metersPerPixel: mpp, nominalScale: _nominalScale);

    return Positioned(
      top: 12,
      left: 12,
      child: Container(
        width: 220,
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: const Color(0xCC0E1511),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: Colors.white24),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            _hudLine(
              '比例',
              mpp == null ? '未标定' : '1 px = ${mpp.toStringAsFixed(3)} m',
            ),
            if (dpi != null)
              _hudLine(
                '校验',
                '≈ ${dpi.toStringAsFixed(0)} DPI @ 1:${_nominalScale.toStringAsFixed(0)}',
              ),
            _hudLine('锚点', _anchorGeo == null ? '未标定' : '已标定'),
            _hudLine(
              '磁北',
              _hasHeading
                  ? '${_heading.toStringAsFixed(0)}°${_headingFromGps ? ' GPS' : ''}'
                  : (_compass.available ? '等待…' : '无磁力计'),
            ),
            _hudLine(
              '罗盘',
              _hasHeading
                  ? (_headingFromGps ? 'GPS 航向' : '工作中')
                  : (_compass.available ? '等待数据' : '不可用'),
            ),
            _hudLine(
              '磁偏角',
              '${_declination >= 0 ? '+' : ''}${_declination.toStringAsFixed(1)}°',
            ),
            _hudLine(
              '精度',
              _fix == null ? '无 GPS' : '±${_accuracy.toStringAsFixed(1)} m',
            ),
            if (_locationError != null)
              Text(
                _locationError!,
                style: const TextStyle(color: Color(0xFFFF8A80), fontSize: 11),
              ),
          ],
        ),
      ),
    );
  }

  Widget _hudLine(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1.5),
      child: Row(
        children: [
          SizedBox(
            width: 44,
            child: Text(
              label,
              style: const TextStyle(color: Colors.white54, fontSize: 11),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 12,
                fontFeatures: [ui.FontFeature.tabularFigures()],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCompassBadge() {
    return Positioned(
      top: 12,
      right: 12,
      child: GestureDetector(
        onTap: _toggleRotation,
        child: Container(
          width: 66,
          height: 66,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: const Color(0xCC0E1511),
            border: Border.all(
              color: _rotateWithCompass
                  ? const Color(0xFF66BB6A)
                  : Colors.white24,
              width: 1.5,
            ),
          ),
          child: Stack(
            alignment: Alignment.center,
            children: [
              if (_hasHeading)
                Transform.rotate(
                  angle: -_heading * GeoMath.deg2rad,
                  child: const Icon(
                    Icons.navigation,
                    size: 36,
                    color: Color(0xFF66BB6A),
                  ),
                )
              else
                const Icon(Icons.explore_off, size: 28, color: Colors.white38),
              Positioned(
                top: 5,
                child: Text(
                  'N',
                  style: TextStyle(
                    fontSize: 10,
                    color: _hasHeading ? Colors.white70 : Colors.white38,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildZoomControls() {
    return Positioned(
      right: 12,
      bottom: 16,
      child: Column(
        children: [
          _MapRoundButton(
            icon: Icons.add,
            tooltip: '放大',
            onPressed: () => _zoomBy(1.3),
          ),
          const SizedBox(height: 8),
          _MapRoundButton(
            icon: Icons.remove,
            tooltip: '缩小',
            onPressed: () => _zoomBy(1 / 1.3),
          ),
        ],
      ),
    );
  }

  Widget _buildModeBanner() {
    final text = _mode == _CalibMode.blueLines
        ? (_pendingPoints.isEmpty ? '点选第一条磁北蓝线' : '点选相邻的第二条蓝线')
        : '点选你所在位置对应的地标';

    return Positioned(
      top: 88,
      left: 12,
      right: 90,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: const Color(0xE62E7D32),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          children: [
            const Icon(Icons.touch_app, size: 18),
            const SizedBox(width: 8),
            Expanded(child: Text(text, style: const TextStyle(fontSize: 13))),
            TextButton(
              onPressed: () => setState(() {
                _mode = _CalibMode.none;
                _pendingPoints.clear();
                _pendingAnchor = null;
              }),
              child: const Text('取消'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildControlBar() {
    return Material(
      color: const Color(0xE60E1511),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_fix == null && _locationError == null)
              const Padding(
                padding: EdgeInsets.only(top: 6),
                child: Text(
                  '正在获取 GPS…',
                  style: TextStyle(color: Colors.white54, fontSize: 11),
                ),
              ),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              child: Row(
                children: [
                  _ControlButton(
                    icon: Icons.straighten,
                    label: '定比例',
                    onPressed: () => _openScaleSheet(),
                  ),
                  _ControlButton(
                    icon: Icons.place_outlined,
                    label: '定锚点',
                    active: _mode == _CalibMode.anchor,
                    onPressed: () {
                      setState(() {
                        _mode = _CalibMode.anchor;
                        _pendingAnchor = null;
                      });
                    },
                  ),
                  _ControlButton(
                    icon: Icons.explore_outlined,
                    label: _rotateWithCompass ? '随磁北' : '北向上',
                    active: _rotateWithCompass,
                    onPressed: _hasHeading ? _toggleRotation : null,
                  ),
                  _ControlButton(
                    icon: Icons.gps_fixed,
                    label: _follow ? '跟随中' : '跟随',
                    active: _follow,
                    onPressed: _fix == null ? null : _toggleFollow,
                  ),
                  _ControlButton(
                    icon: Icons.center_focus_strong,
                    label: '复位视图',
                    onPressed: _fitToScreen,
                  ),
                  _ControlButton(
                    icon: Icons.tune,
                    label: '设置',
                    onPressed: _openSettings,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 5. 覆盖层绘制：蓝点 / 精度圈 / 锚点 / 标定辅助
// ---------------------------------------------------------------------------

class MapOverlayPainter extends CustomPainter {
  MapOverlayPainter({
    required this.metersPerPixel,
    required this.anchorPixel,
    required this.dotPixel,
    required this.accuracyMeters,
    required this.zoom,
    required this.headingDeg,
    required this.hasHeading,
    required this.pendingPoints,
    required this.pendingAnchor,
    required this.autoLineXs,
  });

  final double? metersPerPixel;
  final Offset? anchorPixel;
  final Offset? dotPixel;
  final double accuracyMeters;
  final double zoom;
  final double headingDeg;
  final bool hasHeading;
  final List<Offset> pendingPoints;
  final Offset? pendingAnchor;
  final List<double> autoLineXs;

  static const Color _blue = Color(0xFF42A5F5);
  static const Color _accent = Color(0xFFFFC107);

  @override
  void paint(Canvas canvas, Size size) {
    final safeZoom = zoom <= 0 ? 1.0 : zoom;

    // 自动识别到的蓝线：画出来供用户核对。
    if (autoLineXs.isNotEmpty) {
      final linePaint = Paint()
        ..color = const Color(0x8842A5F5)
        ..strokeWidth = 1.2 / safeZoom;
      for (final x in autoLineXs) {
        canvas.drawLine(Offset(x, 0), Offset(x, size.height), linePaint);
      }
    }

    if (anchorPixel != null) {
      final p = anchorPixel!;
      final r = 9 / safeZoom;
      canvas.drawCircle(
        p,
        r,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2 / safeZoom
          ..color = _accent,
      );
      final cross = 14 / safeZoom;
      final paint = Paint()
        ..strokeWidth = 1.5 / safeZoom
        ..color = _accent;
      canvas.drawLine(p - Offset(cross, 0), p + Offset(cross, 0), paint);
      canvas.drawLine(p - Offset(0, cross), p + Offset(0, cross), paint);
    }

    if (dotPixel != null && metersPerPixel != null) {
      final p = dotPixel!;

      // 半透明精度圈。
      final accuracyPx = accuracyMeters / metersPerPixel!;
      if (accuracyPx.isFinite && accuracyPx > 0.5) {
        canvas.drawCircle(
          p,
          accuracyPx,
          Paint()..color = _blue.withValues(alpha: 0.12),
        );
        canvas.drawCircle(
          p,
          accuracyPx,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.5 / safeZoom
            ..color = _blue.withValues(alpha: 0.45),
        );
      }

      // 行进/朝向扇形（相对磁北）。
      if (hasHeading) {
        canvas.save();
        canvas.translate(p.dx, p.dy);
        canvas.rotate(headingDeg * GeoMath.deg2rad);
        final cone = Path()
          ..moveTo(0, 0)
          ..lineTo(-22 / safeZoom, -60 / safeZoom)
          ..lineTo(22 / safeZoom, -60 / safeZoom)
          ..close();
        canvas.drawPath(cone, Paint()..color = _blue.withValues(alpha: 0.18));
        canvas.restore();
      }

      final dotR = 7 / safeZoom;
      canvas.drawCircle(p, dotR, Paint()..color = _blue);
      canvas.drawCircle(
        p,
        dotR,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.5 / safeZoom
          ..color = Colors.white,
      );
    }

    // 标定辅助线 / 点。
    final guidePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2 / safeZoom
      ..color = _accent;
    if (pendingPoints.isNotEmpty) {
      for (final p in pendingPoints) {
        canvas.drawCircle(p, 7 / safeZoom, Paint()..color = _accent);
      }
      if (pendingPoints.length >= 2) {
        canvas.drawLine(pendingPoints[0], pendingPoints[1], guidePaint);
      }
    }
    if (pendingAnchor != null) {
      canvas.drawCircle(pendingAnchor!, 10 / safeZoom, guidePaint);
    }
  }

  @override
  bool shouldRepaint(covariant MapOverlayPainter old) {
    return old.dotPixel != dotPixel ||
        old.anchorPixel != anchorPixel ||
        old.metersPerPixel != metersPerPixel ||
        old.accuracyMeters != accuracyMeters ||
        old.zoom != zoom ||
        old.headingDeg != headingDeg ||
        old.hasHeading != hasHeading ||
        old.pendingPoints.length != pendingPoints.length ||
        old.pendingAnchor != pendingAnchor ||
        old.autoLineXs.length != autoLineXs.length;
  }
}

// ---------------------------------------------------------------------------
// 6. 标定 / 设置 UI
// ---------------------------------------------------------------------------

class AutoDetectDialog extends StatelessWidget {
  const AutoDetectDialog({
    super.key,
    required this.lineCount,
    required this.spacingPx,
    required this.confidence,
    required this.configuredRealMeters,
    required this.impliedRealMeters,
    required this.nominalScale,
  });

  final int lineCount;
  final double spacingPx;
  final double confidence;
  final double configuredRealMeters;
  final double? impliedRealMeters;
  final double nominalScale;

  @override
  Widget build(BuildContext context) {
    final implied = impliedRealMeters;
    final difference = implied == null
        ? 0.0
        : (implied - configuredRealMeters).abs() / configuredRealMeters;
    final mismatch = implied != null && difference > 0.02;
    final recommended = implied ?? configuredRealMeters;

    return AlertDialog(
      title: const Text('自动识别蓝线'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _row('蓝色竖线', '$lineCount 根'),
            _row('相邻间距', '${spacingPx.toStringAsFixed(1)} px'),
            _row('置信度', '${(confidence * 100).toStringAsFixed(0)}%'),
            const Divider(height: 22),
            if (implied != null) ...[
              _row(
                '按 1:${nominalScale.toStringAsFixed(0)} 推算',
                '约 ${implied.toStringAsFixed(1)} m',
              ),
              const SizedBox(height: 8),
              Text(
                mismatch
                    ? '与当前设置 ${configuredRealMeters.toStringAsFixed(0)} m 不一致。'
                          '若仍按 ${configuredRealMeters.toStringAsFixed(0)} m 计算，'
                          '整体比例会偏差约 ${(difference * 100).toStringAsFixed(0)}%。'
                    : '与当前设置 ${configuredRealMeters.toStringAsFixed(0)} m 一致。',
                style: TextStyle(
                  fontSize: 12,
                  height: 1.4,
                  color: mismatch ? const Color(0xFFFFB74D) : Colors.white60,
                ),
              ),
            ] else
              const Text(
                '图片没有页面尺寸/比例尺信息，将按当前设置的实地间距计算。'
                '请确认你输入的是相邻蓝线的真实间距。',
                style: TextStyle(
                  fontSize: 12,
                  height: 1.4,
                  color: Colors.white60,
                ),
              ),
            const SizedBox(height: 10),
            const Text(
              '自动识别只完成“定比例”，锚点仍需手动点选。',
              style: TextStyle(fontSize: 11, color: Colors.white38),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        if (mismatch)
          TextButton(
            onPressed: () => Navigator.of(context).pop(configuredRealMeters),
            child: Text('仍用 ${configuredRealMeters.toStringAsFixed(0)} m'),
          ),
        FilledButton(
          onPressed: () =>
              Navigator.of(context)
                  .pop(double.parse(recommended.toStringAsFixed(2))),
          child: Text(
            implied == null || !mismatch
                ? '应用'
                : '用 ${implied.toStringAsFixed(1)} m',
          ),
        ),
      ],
    );
  }

  Widget _row(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: const TextStyle(color: Colors.white54, fontSize: 13),
            ),
          ),
          Text(
            value,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }
}

class ScaleResult {
  const ScaleResult({
    required this.pixelDistance,
    required this.realMeters,
    this.pickOnMap = false,
    this.autoDetect = false,
  });

  final double pixelDistance;
  final double realMeters;
  final bool pickOnMap;
  final bool autoDetect;
}

class ScaleSheet extends StatefulWidget {
  const ScaleSheet({
    super.key,
    required this.pickedPixelDistance,
    required this.initialRealMeters,
    required this.nominalScale,
  });

  final double? pickedPixelDistance;
  final double initialRealMeters;
  final double nominalScale;

  @override
  State<ScaleSheet> createState() => _ScaleSheetState();
}

class _ScaleSheetState extends State<ScaleSheet> {
  late final TextEditingController _pixelCtrl;
  late final TextEditingController _realCtrl;

  @override
  void initState() {
    super.initState();
    _pixelCtrl = TextEditingController(
      text: widget.pickedPixelDistance?.toStringAsFixed(1) ?? '',
    );
    _realCtrl = TextEditingController(
      text: widget.initialRealMeters.toStringAsFixed(0),
    );
  }

  @override
  void dispose() {
    _pixelCtrl.dispose();
    _realCtrl.dispose();
    super.dispose();
  }

  double? get _pixel =>
      double.tryParse(_pixelCtrl.text.trim().replaceAll(',', '.'));

  double? get _real =>
      double.tryParse(_realCtrl.text.trim().replaceAll(',', '.'));

  @override
  Widget build(BuildContext context) {
    final pixel = _pixel;
    final real = _real;
    final valid = pixel != null && pixel > 0 && real != null && real > 0;
    final double? mpp = valid ? real / pixel : null;
    final dpi = mpp == null
        ? null
        : GeoMath.impliedDpi(
            metersPerPixel: mpp,
            nominalScale: widget.nominalScale,
          );

    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              '阶段 A · 蓝线定比例',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            const Text(
              '相邻磁北蓝线常见为 100 m，但不同地图可能不同（本示例图为 120 m）。',
              style: TextStyle(color: Colors.white60, height: 1.4),
            ),
            const SizedBox(height: 16),
            if (widget.pickedPixelDistance == null) ...[
              FilledButton.icon(
                onPressed: () => Navigator.of(context).pop(
                  ScaleResult(
                    pixelDistance: 0,
                    realMeters: widget.initialRealMeters,
                    autoDetect: true,
                  ),
                ),
                icon: const Icon(Icons.auto_awesome),
                label: const Text('自动识别蓝线（推荐）'),
              ),
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: () => Navigator.of(context).pop(
                  ScaleResult(
                    pixelDistance: 0,
                    realMeters: widget.initialRealMeters,
                    pickOnMap: true,
                  ),
                ),
                icon: const Icon(Icons.touch_app),
                label: const Text('在图上点选两根蓝线'),
              ),
              const SizedBox(height: 14),
              const Text(
                '或直接输入两根蓝线的像素间距：',
                style: TextStyle(color: Colors.white54, fontSize: 12),
              ),
              const SizedBox(height: 8),
            ],
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _pixelCtrl,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(
                      labelText: '像素间距',
                      suffixText: 'px',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    controller: _realCtrl,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(
                      labelText: '实地间距',
                      suffixText: 'm',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (mpp != null) ...[
              Text(
                '1 px = ${mpp.toStringAsFixed(4)} m',
                style: const TextStyle(color: Color(0xFF81C784), fontSize: 13),
              ),
              if (dpi != null && dpi.isFinite && dpi > 0)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    '按 1:${widget.nominalScale.toStringAsFixed(0)} 换算，'
                    '相当于约 ${dpi.toStringAsFixed(0)} DPI 的扫描图',
                    style: const TextStyle(color: Colors.white54, fontSize: 12),
                  ),
                ),
              if (dpi != null && (dpi < 120 || dpi > 1200))
                const Padding(
                  padding: EdgeInsets.only(top: 6),
                  child: Text(
                    '⚠ 该 DPI 明显异常，请检查是否点到了相邻蓝线 / 单位是否用错',
                    style: TextStyle(color: Color(0xFFFFB74D), fontSize: 12),
                  ),
                ),
            ],
            const SizedBox(height: 18),
            FilledButton(
              onPressed: !valid
                  ? null
                  : () => Navigator.of(
                      context,
                    ).pop(ScaleResult(pixelDistance: pixel, realMeters: real)),
              child: const Text('保存比例'),
            ),
          ],
        ),
      ),
    );
  }
}

class AnchorDialog extends StatefulWidget {
  const AnchorDialog({
    super.key,
    this.initial,
    this.currentFix,
    required this.knownPoints,
  });

  final GeoPoint? initial;
  final GeoPoint? currentFix;
  final KnownPointStore knownPoints;

  @override
  State<AnchorDialog> createState() => _AnchorDialogState();
}

class _AnchorDialogState extends State<AnchorDialog> {
  late final TextEditingController _latCtrl;
  late final TextEditingController _lonCtrl;
  KnownPoint? _selected;

  @override
  void initState() {
    super.initState();
    _latCtrl = TextEditingController(
      text: widget.initial?.latitude.toStringAsFixed(7) ?? '',
    );
    _lonCtrl = TextEditingController(
      text: widget.initial?.longitude.toStringAsFixed(7) ?? '',
    );

    final initial = widget.initial;
    if (initial != null) {
      for (final point in widget.knownPoints.points) {
        if ((point.latitude - initial.latitude).abs() < 1e-9 &&
            (point.longitude - initial.longitude).abs() < 1e-9) {
          _selected = point;
          break;
        }
      }
    }
  }

  @override
  void dispose() {
    _latCtrl.dispose();
    _lonCtrl.dispose();
    super.dispose();
  }

  void _applyKnown(KnownPoint point) {
    setState(() {
      _selected = point;
      _latCtrl.text = point.latitude.toStringAsFixed(7);
      _lonCtrl.text = point.longitude.toStringAsFixed(7);
    });
  }

  void _useCurrentFix() {
    final fix = widget.currentFix;
    if (fix == null) return;
    setState(() {
      _selected = null;
      _latCtrl.text = fix.latitude.toStringAsFixed(7);
      _lonCtrl.text = fix.longitude.toStringAsFixed(7);
    });
  }

  Future<void> _deleteKnown(KnownPoint point) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除已知点'),
        content: Text('确定删除「${point.name}」？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    await widget.knownPoints.removeAt(widget.knownPoints.points.indexOf(point));
    if (!mounted) return;
    setState(() {
      if (_selected == point) _selected = null;
    });
  }

  Future<void> _saveAsKnown() async {
    final lat = double.tryParse(_latCtrl.text.trim());
    final lon = double.tryParse(_lonCtrl.text.trim());
    if (lat == null || lon == null) return;
    if (lat.abs() > 90 || lon.abs() > 180) return;

    final nameCtrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('保存为已知点'),
        content: TextField(
          controller: nameCtrl,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: '地点名称',
            hintText: '例如：操场东南角',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(nameCtrl.text.trim()),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    nameCtrl.dispose();
    if (!mounted || name == null || name.isEmpty) return;

    final point = KnownPoint(name: name, latitude: lat, longitude: lon);
    await widget.knownPoints.add(point);
    if (!mounted) return;
    setState(() => _selected = point);
  }

  @override
  Widget build(BuildContext context) {
    final lat = double.tryParse(_latCtrl.text.trim());
    final lon = double.tryParse(_lonCtrl.text.trim());
    final valid =
        lat != null && lon != null && lat.abs() <= 90 && lon.abs() <= 180;

    return AlertDialog(
      title: const Text('阶段 B · 定平移锚点'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              '点选你所在位置对应的地标。若你站在已知点上，直接选下方地点，无需再记经纬度。',
              style: TextStyle(color: Colors.white60, fontSize: 13),
            ),
            if (widget.knownPoints.points.isNotEmpty) ...[
              const SizedBox(height: 14),
              const Text(
                '已知点（点选自动填入，点 × 删除）',
                style: TextStyle(color: Colors.white54, fontSize: 12),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final point in widget.knownPoints.points)
                    InputChip(
                      label: Text(point.name),
                      selected: _selected == point,
                      onSelected: (_) => _applyKnown(point),
                      onDeleted: () => _deleteKnown(point),
                      deleteIcon: const Icon(Icons.close, size: 16),
                    ),
                ],
              ),
            ],
            const SizedBox(height: 14),
            TextField(
              controller: _latCtrl,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
                signed: true,
              ),
              onChanged: (_) => setState(() => _selected = null),
              decoration: const InputDecoration(
                labelText: '纬度 latitude',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _lonCtrl,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
                signed: true,
              ),
              onChanged: (_) => setState(() => _selected = null),
              decoration: const InputDecoration(
                labelText: '经度 longitude',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 10),
            OutlinedButton.icon(
              onPressed: widget.currentFix == null ? null : _useCurrentFix,
              icon: const Icon(Icons.my_location, size: 18),
              label: Text(
                widget.currentFix == null
                    ? '暂无 GPS 定位'
                    : '使用当前 GPS（${widget.currentFix!.latitude.toStringAsFixed(5)}, '
                          '${widget.currentFix!.longitude.toStringAsFixed(5)}）',
              ),
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: valid ? _saveAsKnown : null,
                icon: const Icon(Icons.bookmark_add_outlined, size: 18),
                label: const Text('把当前经纬度存为已知点'),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: !valid
              ? null
              : () => Navigator.of(context).pop(GeoPoint(lat, lon)),
          child: const Text('保存锚点'),
        ),
      ],
    );
  }
}

class SettingsResult {
  const SettingsResult({
    required this.declination,
    required this.rotationOffset,
    required this.blueLineRealMeters,
    required this.nominalScale,
    this.resetCalibration = false,
  });

  final double declination;
  final double rotationOffset;
  final double blueLineRealMeters;
  final double nominalScale;
  final bool resetCalibration;
}

class SettingsSheet extends StatefulWidget {
  const SettingsSheet({
    super.key,
    required this.declination,
    required this.rotationOffset,
    required this.blueLineRealMeters,
    required this.nominalScale,
    required this.autoDeclination,
    required this.autoSamples,
    required this.autoSpread,
    required this.metersPerPixel,
  });

  final double declination;
  final double rotationOffset;
  final double blueLineRealMeters;
  final double nominalScale;
  final double? autoDeclination;
  final int autoSamples;
  final double autoSpread;
  final double? metersPerPixel;

  @override
  State<SettingsSheet> createState() => _SettingsSheetState();
}

class _SettingsSheetState extends State<SettingsSheet> {
  late final TextEditingController _declCtrl;
  late final TextEditingController _realCtrl;
  late final TextEditingController _scaleCtrl;
  late double _rotationOffset;

  @override
  void initState() {
    super.initState();
    _declCtrl = TextEditingController(
      text: widget.declination.toStringAsFixed(2),
    );
    _realCtrl = TextEditingController(
      text: widget.blueLineRealMeters.toStringAsFixed(0),
    );
    _scaleCtrl = TextEditingController(
      text: widget.nominalScale.toStringAsFixed(0),
    );
    _rotationOffset = widget.rotationOffset;
  }

  @override
  void dispose() {
    _declCtrl.dispose();
    _realCtrl.dispose();
    _scaleCtrl.dispose();
    super.dispose();
  }

  double get _declination =>
      double.tryParse(_declCtrl.text.trim().replaceAll(',', '.')) ?? 0;

  @override
  Widget build(BuildContext context) {
    final autoD = widget.autoDeclination;
    final autoOk = autoD != null && widget.autoSpread < 12;
    final mpp = widget.metersPerPixel;

    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              '阶段 C · 磁偏角与旋转',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            const Text(
              '磁偏角 D：磁北相对真北的角度，东正西负。宁波默认 -6.2°（2026 年 WMM）。',
              style: TextStyle(
                color: Colors.white60,
                height: 1.4,
                fontSize: 13,
              ),
            ),
            const SizedBox(height: 14),
            TextField(
              controller: _declCtrl,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
                signed: true,
              ),
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                labelText: '磁偏角 D',
                suffixText: '°（东正西负）',
                border: OutlineInputBorder(),
                helperText: '宁波 -6.2°；上海约 -6.6°，北京约 -7.6°',
              ),
            ),
            const SizedBox(height: 10),
            if (autoD != null)
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0xFF1B2A20),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '行进方向自动估计：${autoD.toStringAsFixed(1)}°'
                        '（${widget.autoSamples} 样本，离散 ${widget.autoSpread.toStringAsFixed(1)}°）',
                        style: TextStyle(
                          fontSize: 12,
                          color: autoOk
                              ? const Color(0xFF81C784)
                              : Colors.white54,
                        ),
                      ),
                    ),
                    TextButton(
                      onPressed: autoOk
                          ? () => setState(() {
                              _declCtrl.text = autoD.toStringAsFixed(1);
                            })
                          : null,
                      child: const Text('采用'),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 14),
            Text(
              '旋转校正：${_rotationOffset.toStringAsFixed(1)}°',
              style: const TextStyle(fontSize: 13),
            ),
            Slider(
              value: _rotationOffset.clamp(-30, 30),
              min: -30,
              max: 30,
              divisions: 120,
              label: '${_rotationOffset.toStringAsFixed(1)}°',
              onChanged: (v) => setState(() => _rotationOffset = v),
            ),
            const Text(
              '若地图扫描时略有倾斜、或手机指南针有系统偏差，用它微调。',
              style: TextStyle(color: Colors.white38, fontSize: 11),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _realCtrl,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    decoration: const InputDecoration(
                      labelText: '相邻蓝线实地间距',
                      suffixText: 'm',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    controller: _scaleCtrl,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    decoration: const InputDecoration(
                      labelText: '名义比例尺 1:',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (mpp != null)
              Text(
                '当前：1 px = ${mpp.toStringAsFixed(4)} m'
                '   ≈ ${GeoMath.impliedDpi(metersPerPixel: mpp, nominalScale: widget.nominalScale).toStringAsFixed(0)} DPI',
                style: const TextStyle(color: Colors.white54, fontSize: 12),
              ),
            const SizedBox(height: 18),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(
                SettingsResult(
                  declination: _declination,
                  rotationOffset: _rotationOffset,
                  blueLineRealMeters:
                      double.tryParse(_realCtrl.text.trim()) ??
                      widget.blueLineRealMeters,
                  nominalScale:
                      double.tryParse(_scaleCtrl.text.trim()) ??
                      widget.nominalScale,
                ),
              ),
              child: const Text('保存设置'),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(
                SettingsResult(
                  declination: _declination,
                  rotationOffset: _rotationOffset,
                  blueLineRealMeters: widget.blueLineRealMeters,
                  nominalScale: widget.nominalScale,
                  resetCalibration: true,
                ),
              ),
              child: const Text(
                '清除比例与锚点',
                style: TextStyle(color: Color(0xFFEF9A9A)),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 7. 小部件
// ---------------------------------------------------------------------------

class _MapRoundButton extends StatelessWidget {
  const _MapRoundButton({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: const Color(0xCC0E1511),
      shape: const CircleBorder(side: BorderSide(color: Colors.white24)),
      child: IconButton(
        onPressed: onPressed,
        tooltip: tooltip,
        icon: Icon(icon),
        color: Colors.white,
        iconSize: 26,
      ),
    );
  }
}

class _ControlButton extends StatelessWidget {
  const _ControlButton({
    required this.icon,
    required this.label,
    required this.onPressed,
    this.active = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onPressed;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null;
    final color = !enabled
        ? Colors.white24
        : active
        ? const Color(0xFF81C784)
        : Colors.white70;
    return InkWell(
      onTap: onPressed,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        width: 74,
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 22, color: color),
            const SizedBox(height: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                color: color,
                fontWeight: active ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
