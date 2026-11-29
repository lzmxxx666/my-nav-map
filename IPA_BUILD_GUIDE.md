# Flutter 项目云端打包 iOS IPA 指南

> 本文对应项目：`C:\Users\12753\my_nav_app`
> iOS Bundle ID（当前）：`com.example.myNavApp`
> iOS 最低版本：15.0
> Flutter 版本：3.50.1

Windows 无法编译 iOS，`flutter build ipa` 在 Windows 上甚至不会出现在命令列表里。
下面两条云端路线都已经把配置文件写进项目：

| 方案 | 费用 | 是否需要 Apple 开发者账号 | 产物 |
|---|---|---|---|
| GitHub Actions（`ios-unsigned.yml`） | 免费额度 | 不需要 | 未签名 IPA |
| Codemagic（`codemagic.yaml`） | 每月 500 分钟免费 | 不需要（unsigned） | 未签名 IPA |
| Codemagic + App Store Connect | 需 Apple Developer（$99/年） | 需要 | 已签名 IPA / TestFlight |

> 未签名 IPA 不能直接双击安装，需要用 Sideloadly / AltStore 用自己的 Apple ID 签名后安装；
> 免费 Apple ID 签名的 App 7 天过期，付费开发者账号为 1 年。

---

## 一、把项目上传到 GitHub

### 1. 在 GitHub 建一个空仓库

打开 https://github.com/new ：

- Repository name：`my-nav-app`（可自定义）
- 选择 **Private** 或 Public 均可
- **不要**勾选 “Add a README file / .gitignore / license”
- 创建后记下地址，例如：
  `https://github.com/<你的用户名>/my-nav-app.git`

### 2. 本地初始化并推送

在 PowerShell 中执行：

```powershell
cd C:\Users\12753\my_nav_app

git init
git add .
git commit -m "Initial Flutter orienteering navigation app"
git branch -M main

git remote add origin https://github.com/<你的用户名>/my-nav-app.git
git push -u origin main
```

如果第一次 push 要求登录：

- 推荐使用 **Git Credential Manager**（Windows 上安装 Git 时自带），会弹浏览器登录；
- 或者用 GitHub **Personal Access Token** 作为密码（Settings → Developer settings → Personal access tokens，勾选 `repo`）。

### 3. 确认哪些文件不会被上传

项目已有 `.gitignore`，以下内容不会进仓库（正确）：

- `build/`、`.dart_tool/`
- `android/local.properties`、`android/key.properties`
- `ios/Flutter/Generated.xcconfig`、`ios/Pods/`
- `Runner/GeneratedPluginRegistrant.*`

`codemagic.yaml`、`.github/workflows/ios-unsigned.yml`、`ios/Runner/Info.plist` 都会被提交。

> 注意：`android/.gitignore` 把 `gradlew`、`gradlew.bat`、`gradle-wrapper.jar` 忽略了。
> 这只影响 Android CI；iOS 打包不需要它们。如果以后要加 Android CI，需要把这三个文件强制 `git add -f` 进去。

---

## 二、方案 A：GitHub Actions 构建 unsigned IPA（推荐先跑通）

配置文件已写好：

```
.github/workflows/ios-unsigned.yml
```

### 1. 触发构建

推送完成后：

1. 打开 GitHub 仓库 → **Actions** 标签；
2. 左侧选择 **Build iOS IPA (unsigned)**；
3. 点 **Run workflow** → 选 `main` → **Run workflow**；
4. 等待约 8–15 分钟（首次要下载 Flutter、CocoaPods、编译插件）。

也可以在 `main` 分支修改 `lib/` 或 `ios/` 后自动触发。

### 2. 下载 IPA

构建成功后，进入该次运行页面最下方 **Artifacts**：

- `MyNavApp-unsigned-ipa` → 下载 zip → 解压得到 `MyNavApp-unsigned.ipa`

### 3. 安装到 iPhone

未签名 IPA 安装方法（三选一）：

1. **Sideloadly**（Windows 可用，最方便）
   - 下载安装 Sideloadly，iPhone 用数据线连接电脑；
   - 把 IPA 拖进 Sideloadly，输入你的 Apple ID；
   - Start，完成后在 iPhone：设置 → 通用 → VPN 与设备管理 → 信任你的开发者证书；
   - 免费 Apple ID 7 天过期，重新签名即可。
2. **AltStore / SideStore**（需要 AltServer，Windows 可用）
3. **付费开发者账号 + 已签名 IPA**（见方案 C）

> 直接通过 AirDrop/文件 App 安装 unsigned IPA 会失败，这是 iOS 的签名机制，不是打包错误。

---

## 三、方案 B：Codemagic 构建 unsigned IPA

配置文件已写好：

```
codemagic.yaml
```

### 1. 注册并连接仓库

1. 打开 https://codemagic.io/ ，用 GitHub 账号登录；
2. **Add application** → 选择 GitHub → 选中 `my-nav-app` 仓库；
3. Project type 选 **Flutter App**；
4. 构建配置选择 **codemagic.yaml**（不要选 Workflow Editor）。

### 2. 运行

1. 进入项目 → **Start new build**；
2. 选择 `ios-unsigned` workflow；
3. Start build，等待完成；
4. 构建页 **Artifacts** 下载 `MyNavApp-unsigned.ipa`。

Codemagic 的 Mac 机器已预装 Flutter/CocoaPods，`codemagic.yaml` 里指定了
`flutter: 3.50.1`，如果该版本在 Codemagic 上不可用，把这一行改成 `flutter: stable`。

---

## 四、方案 C：已签名 IPA / TestFlight（需要 Apple 开发者账号）

### 0. 先改 Bundle ID

`com.example.myNavApp` 不能用于上架/签名，改成你自己的唯一 ID，例如
`com.你的名字.mynav`。两种改法：

- 用 Mac 打开 `ios/Runner.xcworkspace` → Runner target → Signing & Capabilities → 修改 Bundle Identifier；
- 或直接改 `ios/Runner.xcodeproj/project.pbxproj` 里所有
  `PRODUCT_BUNDLE_IDENTIFIER = com.example.myNavApp;`
  （`RunnerTests` 的 `com.example.myNavApp.RunnerTests` 一并改）。

然后在 Apple Developer → Certificates, Identifiers & Profiles 注册这个 App ID。

### 1. Codemagic + App Store Connect

1. Apple Developer 后台创建 **App Store Connect API Key**（Users and Access → Integrations → App Store Connect API），下载 `.p8`，记下 Issuer ID、Key ID；
2. Codemagic → Teams → Integrations → **App Store Connect** → 添加 Key（命名例如 `myappstore`）；
3. 在 `codemagic.yaml` 追加一个 workflow（示例）：

```yaml
  ios-signed:
    name: MyNavApp iOS signed / TestFlight
    instance_type: mac_mini_m2
    max_build_duration: 90
    environment:
      flutter: 3.50.1
      cocoapods: default
      ios_signing:
        distribution_type: app_store
        bundle_identifier: com.你的名字.mynav
    integrations:
      app_store_connect: myappstore
    scripts:
      - flutter pub get
      - flutter build ipa --release --export-method app-store
    artifacts:
      - build/ios/ipa/*.ipa
    publishing:
      app_store_connect:
        auth: integration
        submit_to_testflight: true
```

4. Codemagic 会自动创建证书/描述文件并签名；
5. 构建产物在 `build/ios/ipa/`，并可直接提交 TestFlight。

> `bundle_identifier` 必须与 Apple 后台注册的 App ID 完全一致；
> `myappstore` 必须与 Codemagic Integrations 里的名字一致。

### 2. 或者在 Mac 上用 Xcode 签名

```bash
cd ~/my_nav_app
flutter pub get
open ios/Runner.xcworkspace
# Xcode: Runner -> Signing & Capabilities -> 选 Team，自动管理签名
flutter build ipa --release
# 产物：build/ios/ipa/*.ipa
```

---

## 五、iOS 端已经做好的配置 / 仍存在的限制

### 已配置

- `ios/Runner/Info.plist` 已加入：
  - `NSLocationWhenInUseUsageDescription`（GPS 定位）
  - `NSPhotoLibraryUsageDescription`（相册导入地图）
  - `NSMotionUsageDescription`（sensors_plus 磁力计/加速度计，缺了会崩溃）
- 显示名改为「定向地图导航」；
- Bundle ID：`com.example.myNavApp`（签名前必须改）；
- iOS Deployment Target：15.0；
- 依赖（geolocator / sensors_plus / image_picker / file_picker / shared_preferences / path_provider）均支持 iOS。

### 限制：iOS 暂不支持导入 PDF

PDF 导入调用的是 MethodChannel `my_nav_app/pdf`，目前只在
`android/app/src/main/kotlin/.../MainActivity.kt` 里用 Android `PdfRenderer` 实现。
iOS 上点“导入 PDF”会提示失败（`MissingPluginException`）。

- **图片导入在 iOS 上正常**（image_picker）；
- 如需 iOS 也支持 PDF，需要用 Swift + PDFKit 实现同一个 channel
  （`PDFDocument` + `UIGraphicsImageRenderer` 渲染首页），再在 `AppDelegate`/`SceneDelegate` 注册。
  这部分没有在 Windows 上验证过，建议先在 Mac 上补。

### 其他注意

- 版本号在 `pubspec.yaml` 的 `version: 1.0.0+1`，上架前改；
- 免费签名 7 天过期；TestFlight 需要付费开发者账号；
- 不要把 `.p12`、`.mobileprovision`、Apple ID 密码提交到 GitHub；
- 第一次 macOS 构建时间较长（10–20 分钟）属正常。

---

## 六、常见失败排查

| 现象 | 处理 |
|---|---|
| `flutter-version: 3.50.1` 找不到 | 改成 `channel: stable` / `flutter: stable` |
| `CocoaPods not installed` | macOS runner 一般自带；工作流已加 `pod --version` 检查 |
| `Podfile missing` | Flutter 会自动生成；确认仓库包含完整 `ios/` 目录 |
| `No profiles for 'com.example.myNavApp'` | 只出现在签名构建；先改唯一 Bundle ID 并配置 Team/API Key |
| 构建成功但 IPA 装不上 | 未签名 IPA 必须用 Sideloadly/AltStore 签名安装 |
| `NSLocationWhenInUseUsageDescription` 崩溃 | 确认 `ios/Runner/Info.plist` 已提交（本项目已加） |

---

## 七、最短路径总结

1. GitHub 建空仓库 → 本地 `git init/add/commit/push`；
2. 打开 Actions → Run workflow；
3. 下载 `MyNavApp-unsigned-ipa`；
4. 用 Sideloadly 装到 iPhone（免费 Apple ID，7 天）；
5. 要长期使用/TestFlight：买 Apple Developer，改 Bundle ID，按方案 C 配 Codemagic 签名。
