import Flutter
import UIKit
import PDFKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "PdfRenderPlugin") {
      PdfRenderPlugin.register(with: registrar)
    }
  }
}

/// 与 Android MainActivity.kt 中的 `my_nav_app/pdf` 通道对应：
/// 把 PDF 第 1 页渲染成 PNG，并返回页面点数（1/72 inch）用于比例尺校验。
private final class PdfRenderPlugin {
  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "my_nav_app/pdf",
      binaryMessenger: registrar.messenger()
    )
    channel.setMethodCallHandler { call, result in
      guard call.method == "renderFirstPage" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard
        let args = call.arguments as? [String: Any],
        let path = args["path"] as? String,
        !path.isEmpty
      else {
        result(FlutterError(code: "bad_args", message: "path is empty", details: nil))
        return
      }
      let targetWidth = (args["targetWidth"] as? Int) ?? 3200
      DispatchQueue.global(qos: .userInitiated).async {
        render(path: path, targetWidth: targetWidth, result: result)
      }
    }
  }

  private static func render(
    path: String,
    targetWidth: Int,
    result: @escaping FlutterResult
  ) {
    guard
      let document = PDFDocument(url: URL(fileURLWithPath: path)),
      let page = document.page(at: 0)
    else {
      DispatchQueue.main.async {
        result(FlutterError(
          code: "pdf_render_failed",
          message: "无法打开 PDF 或没有页面",
          details: nil
        ))
      }
      return
    }

    let bounds = page.bounds(for: .mediaBox)
    guard bounds.width > 0, bounds.height > 0 else {
      DispatchQueue.main.async {
        result(FlutterError(
          code: "pdf_render_failed",
          message: "PDF 页面尺寸无效",
          details: nil
        ))
      }
      return
    }

    let width = max(targetWidth, 512)
    let scale = CGFloat(width) / bounds.width
    let size = CGSize(width: CGFloat(width), height: ceil(bounds.height * scale))

    let renderer = UIGraphicsImageRenderer(size: size)
    let image = renderer.image { context in
      let cg = context.cgContext
      cg.setFillColor(UIColor.white.cgColor)
      cg.fill(CGRect(origin: .zero, size: size))
      cg.saveGState()
      cg.translateBy(x: 0, y: size.height)
      cg.scaleBy(x: scale, y: -scale)
      page.draw(with: .mediaBox, to: cg)
      cg.restoreGState()
    }

    guard let data = image.pngData() else {
      DispatchQueue.main.async {
        result(FlutterError(
          code: "pdf_render_failed",
          message: "PNG 编码失败",
          details: nil
        ))
      }
      return
    }

    DispatchQueue.main.async {
      result([
        "bytes": FlutterStandardTypedData(bytes: data),
        "width": Int(size.width),
        "height": Int(size.height),
        "pageWidthPt": Double(bounds.width),
        "pageHeightPt": Double(bounds.height),
      ])
    }
  }
}
