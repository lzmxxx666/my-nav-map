# 定向地图导航

一个基于 Flutter 的 ISSprOM 定向地图导航应用：导入地图、完成三步配准后，用 GPS 和指南针在图上实时显示位置与朝向。

## 功能

- 导入 JPG / PNG 地图图片，或 PDF 第 1 页
- 三步配准：蓝线定比例、单点定锚点、磁偏角与旋转校正
- GPS 滑动平均、定位蓝点与精度圈
- 地图随手机磁北旋转，蓝点居中跟随
- 已知点保存与管理
- 配准后可离线使用

## 环境

- Flutter 3.50.1 / Dart 3.14
- Android：JDK 21、Android SDK 36
- iOS：macOS、Xcode；最低 iOS 15.0

## 构建

```bash
flutter pub get

# Android（arm64）
flutter build apk --release --target-platform android-arm64

# iOS（未签名）
flutter build ios --release --no-codesign
```

## 目录

- `lib/main.dart`：应用主体、地图配准、导航与标定界面
- `android/`：Android 工程与 PDF 渲染通道
- `ios/`：iOS 工程与 PDFKit / CoreLocation 通道
- `test/`：核心算法与已知点测试

## 说明

地图、定位和已知点数据只保存在本机，应用不依赖在线地图瓦片。PDF 仅导入第 1 页。
