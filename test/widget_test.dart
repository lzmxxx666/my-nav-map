import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:my_nav_app/main.dart';

void main() {
  const anchor = GeoPoint(31.0, 121.0);
  const anchorPixel = Offset(100, 100);

  test('蓝线定比例：100 m / 400 px = 0.25 m/px', () {
    expect(GeoMath.metersPerPixel(pixelSpacing: 400, realMeters: 100), 0.25);
    expect(GeoMath.metersPerPixel(pixelSpacing: 800, realMeters: 100), 0.125);
  });

  test('1:4000 校验：0.25 m/px 约等于 406 DPI', () {
    expect(
      GeoMath.impliedDpi(metersPerPixel: 0.25, nominalScale: 4000),
      closeTo(406.4, 0.1),
    );
  });

  test('无磁偏角时，正北 100 m 映射到锚点正上方 400 px', () {
    final p = GeoMath.projectToPixel(
      point: GeoPoint(31.0 + 100 / 6378137.0 * GeoMath.rad2deg, 121.0),
      anchor: anchor,
      anchorPixel: anchorPixel,
      metersPerPixel: 0.25,
      declinationDeg: 0,
    );
    expect(p.dx, closeTo(100, 1e-6));
    expect(p.dy, closeTo(100 - 400, 1e-6));
  });

  test('磁偏角 -6°：沿磁北走 100 m 应落在磁北轴正上方', () {
    const declination = -6.0;
    const distance = 100.0;
    final rad = declination * GeoMath.deg2rad;

    // 真北坐标系里，磁北方向为 (east, north) = (sin D, cos D)。
    final east = distance * math.sin(rad);
    final north = distance * math.cos(rad);
    final dLat = north / GeoMath.earthRadius * GeoMath.rad2deg;
    final dLon =
        east /
        (GeoMath.earthRadius * math.cos(31.0 * GeoMath.deg2rad)) *
        GeoMath.rad2deg;

    final p = GeoMath.projectToPixel(
      point: GeoPoint(31.0 + dLat, 121.0 + dLon),
      anchor: anchor,
      anchorPixel: anchorPixel,
      metersPerPixel: 0.2,
      declinationDeg: declination,
    );
    expect(p.dx, closeTo(100, 0.5));
    expect(p.dy, closeTo(100 - distance / 0.2, 0.5));
  });

  test('经度方向的磁东映射：正东点位于锚点正右方', () {
    final p = GeoMath.projectToPixel(
      point: const GeoPoint(31.0, 121.0 + 0.001),
      anchor: anchor,
      anchorPixel: anchorPixel,
      metersPerPixel: 0.5,
      declinationDeg: 0,
    );
    expect(p.dy, closeTo(100, 1e-3));
    expect(p.dx, greaterThan(100));
  });

  testWidgets('自动识别等距竖直蓝线，并过滤水塘', (tester) async {
    final detection = await tester.runAsync<BlueLineDetection?>(() async {
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      canvas.drawRect(
        const ui.Rect.fromLTWH(0, 0, 600, 800),
        ui.Paint()..color = const ui.Color(0xFFFFFFFF),
      );
      final blue = ui.Paint()..color = const ui.Color(0xFF00ADEF);
      for (var x = 100.0; x < 600; x += 150) {
        canvas.drawRect(ui.Rect.fromLTWH(x, 60, 2.5, 680), blue);
      }
      // 一块“水塘”，不应被误判成磁北线。
      canvas.drawOval(const ui.Rect.fromLTWH(320, 250, 120, 200), blue);

      final image = await recorder.endRecording().toImage(600, 800);
      final result = await detectBlueLines(image);
      image.dispose();
      return result;
    });

    expect(detection, isNotNull);
    expect(detection!.spacingPx, closeTo(150, 1.0));
    expect(detection.centers.length, greaterThanOrEqualTo(3));
  });

  test('内置已知点坐标正确（纬度 29.911944 / 经度 121.636667）', () {
    final point = KnownPointStore.defaults.single;
    expect(point.name, '操场东南角');
    expect(point.latitude, closeTo(29.911944, 1e-9));
    expect(point.longitude, closeTo(121.636667, 1e-9));
  });

  test('已知点 JSON 往返', () {
    const point = KnownPoint(name: '测试点', latitude: 29.9, longitude: 121.6);
    final back = KnownPoint.fromJson(point.toJson());
    expect(back, isNotNull);
    expect(back!.name, point.name);
    expect(back.latitude, point.latitude);
    expect(back.longitude, point.longitude);
  });
}
