import Cocoa
import UserNotifications
import FlutterMacOS
import ObjectiveC.runtime
import QuartzCore
import WebKit
import media_kit_video
import Network

/// Next 按需监听系统路径变化；Classic 不启动此通道的监视器。
private final class NipaNetworkPathMonitor {
  private var monitor: NWPathMonitor?
  private var generation = 0
  private let channel: FlutterMethodChannel
  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "nipaplay/network_path", binaryMessenger: messenger)
    channel.setMethodCallHandler { [self] call, result in
      switch call.method {
      case "start":
        if monitor == nil {
          generation += 1
          let currentGeneration = generation
          let next = NWPathMonitor()
          monitor = next
          next.pathUpdateHandler = { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
              guard let self, self.monitor != nil,
                    self.generation == currentGeneration else { return }
              self.channel.invokeMethod("changed", arguments: nil)
            }
          }
          next.start(queue: DispatchQueue(label: "nipaplay.next.network-path", qos: .utility))
        }
        result(nil)
      case "stop":
        generation += 1
        monitor?.cancel()
        monitor = nil
        result(nil)
      default: result(FlutterMethodNotImplemented)
      }
    }
  }
}

/// Flutter's macOS text input plugin does not select a Roman input source for
/// password keyboard types. Restrict its active context, never the whole app.
class PasswordInputModePlugin: NSObject, FlutterPlugin {
    private weak var restrictedContext: NSTextInputContext?
    private var previousLocales: [String]?
    private var previousInputSource: NSTextInputSourceIdentifier?

    static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(
            name: "nipaplay/password_input_mode", binaryMessenger: registrar.messenger)
        let instance = PasswordInputModePlugin()
        registrar.addMethodCallDelegate(instance, channel: channel)
        NotificationCenter.default.addObserver(
            instance, selector: #selector(instance.restoreInputContext),
            name: NSApplication.didResignActiveNotification, object: nil)
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard call.method == "setPasswordMode", let enabled = call.arguments as? Bool else {
            result(FlutterMethodNotImplemented)
            return
        }
        if enabled, NSApp.isActive, let context = NSTextInputContext.current {
            if restrictedContext !== context {
                restoreInputContext()
                restrictedContext = context
                previousLocales = context.allowedInputSourceLocales
                previousInputSource = context.selectedKeyboardInputSource
            }
            context.allowedInputSourceLocales = [NSAllRomanInputSourcesLocaleIdentifier]
        } else {
            restoreInputContext()
        }
        result(nil)
    }

    @objc private func restoreInputContext() {
        guard let context = restrictedContext else { return }
        context.allowedInputSourceLocales = previousLocales
        if let previousInputSource {
            context.selectedKeyboardInputSource = previousInputSource
        }
        restrictedContext = nil
        previousLocales = nil
        previousInputSource = nil
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        restoreInputContext()
    }
}

/// webview_flutter's macOS WKWebView has no way to turn its background off
/// (`opaque is not implemented on macOS`), so a plugin's danmaku page would sit
/// on an opaque white box over the video. This stops every WKWebView below the
/// Flutter view drawing a background; only the plugin renderer hosts one.
class WebViewTransparencyPlugin: NSObject, FlutterPlugin {
    static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(
            name: "nipaplay/webview_transparency", binaryMessenger: registrar.messenger)
        let instance = WebViewTransparencyPlugin()
        registrar.addMethodCallDelegate(instance, channel: channel)
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard call.method == "clearBackgrounds" else {
            result(FlutterMethodNotImplemented)
            return
        }
        var found = 0
        func visit(_ view: NSView) {
            if let web = view as? WKWebView {
                web.setValue(false, forKey: "drawsBackground")
                found += 1
            }
            view.subviews.forEach(visit)
        }
        for window in NSApp.windows { if let root = window.contentView { visit(root) } }
        result(found)
    }
}

/// The app's own window as the window server composes it, native video under
/// the transparent hole included: what `ui.capture` returns on macOS. Only
/// this app's main window; an app may capture its own windows without the
/// screen recording grant. CGWindowListCreateImage is closed to Swift by the
/// current SDK but still exported.
enum OwnWindowShot {
    static func write(path: String, maxLongEdge: Int, nominal: Bool = false) -> (result: [String: Any]?, code: String, message: String) {
        guard let window = NSApp.windows.first(where: { $0 is MainFlutterWindow }) else {
            return (nil, "unavailable", "The main window is not there")
        }
        typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else {
            return (nil, "unavailable", "CGWindowListCreateImage is not exported")
        }
        let create = unsafeBitCast(symbol, to: CreateImage.self)
        // optionIncludingWindow (1 << 3); boundsIgnoreFraming | bestResolution (1 << 3) or nominalResolution (1 << 4)
        guard var image = create(CGRect.null, 1 << 3, UInt32(window.windowNumber), 1 | (nominal ? 1 << 4 : 1 << 3))?.takeRetainedValue() else {
            return (nil, "capture_failed", "The window could not be captured")
        }
        let originalWidth = image.width
        let originalHeight = image.height
        let longEdge = max(originalWidth, originalHeight)
        if maxLongEdge > 0, longEdge > maxLongEdge {
            let scale = Double(maxLongEdge) / Double(longEdge)
            let width = max(1, Int((Double(originalWidth) * scale).rounded()))
            let height = max(1, Int((Double(originalHeight) * scale).rounded()))
            if let space = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
               let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                       bytesPerRow: 0, space: space,
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                context.interpolationQuality = .high
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                if let scaled = context.makeImage() { image = scaled }
            }
        }
        let url = URL(fileURLWithPath: path)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            return (nil, "write_failed", "Cannot write \(path)")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            return (nil, "write_failed", "Cannot write \(path)")
        }
        return (["path": path, "width": image.width, "height": image.height,
                 "originalWidth": originalWidth, "originalHeight": originalHeight], "", "")
    }
}

class OwnWindowShotPlugin: NSObject, FlutterPlugin {
    static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "nipaplay/window_shot", binaryMessenger: registrar.messenger)
        registrar.addMethodCallDelegate(OwnWindowShotPlugin(), channel: channel)
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard call.method == "shot",
              let arguments = call.arguments as? [String: Any],
              let path = arguments["path"] as? String else {
            result(FlutterMethodNotImplemented)
            return
        }
        let shot = OwnWindowShot.write(path: path, maxLongEdge: arguments["maxLongEdge"] as? Int ?? 0)
        if let value = shot.result { result(value) }
        else { result(FlutterError(code: shot.code, message: shot.message, details: nil)) }
    }
}

class SecurityBookmarkPlugin: NSObject, FlutterPlugin {
    static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "security_bookmark", binaryMessenger: registrar.messenger)
        let instance = SecurityBookmarkPlugin()
        registrar.addMethodCallDelegate(instance, channel: channel)
    }
    
    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "labProfileInfo":
            result(["name": LabProfile.name as Any, "root": LabProfile.root?.path as Any,
                    "writeSandbox": LabProfile.writeSandbox])
        case "labWindowShot":
            // Lab instances only (the lab driver's path); the product path is
            // OwnWindowShotPlugin, which `ui.capture` uses.
            guard LabProfile.active,
                  let arguments = call.arguments as? [String: Any],
                  let path = arguments["path"] as? String else {
                result(FlutterError(code: "invalid_reference", message: "Lab profile and a window required", details: nil))
                return
            }
            let shot = OwnWindowShot.write(path: path, maxLongEdge: 0, nominal: true)
            if let value = shot.result { result(value) }
            else { result(FlutterError(code: shot.code, message: shot.message, details: nil)) }
        case "labVault":
            guard LabProfile.active, let arguments = call.arguments as? [String: Any] else {
                result(FlutterError(code: "invalid_reference", message: "Lab profile required", details: nil))
                return
            }
            LabFileVault.call(arguments) { value, error in
                if let error { result(FlutterError(code: error, message: error, details: nil)) }
                else { result(value) }
            }
        case "isSandboxed":
            result(MacOSProcessEnvironment.isSandboxed)
        case "createBookmark":
            guard let args = call.arguments as? [String: Any],
                  let path = args["path"] as? String else {
                result(FlutterError(code: "INVALID_ARGUMENTS", message: "Path is required", details: nil))
                return
            }
            createBookmark(path: path, result: result)
            
        case "resolveBookmark":
            guard let args = call.arguments as? [String: Any],
                  let bookmarkData = args["bookmarkData"] as? FlutterStandardTypedData else {
                result(FlutterError(code: "INVALID_ARGUMENTS", message: "Bookmark data is required", details: nil))
                return
            }
            resolveBookmark(bookmarkData: bookmarkData.data, result: result)
            
        case "stopAccessingSecurityScopedResource":
            guard let args = call.arguments as? [String: Any],
                  let path = args["path"] as? String else {
                result(FlutterError(code: "INVALID_ARGUMENTS", message: "Path is required", details: nil))
                return
            }
            stopAccessingSecurityScopedResource(path: path, result: result)
            
        default:
            result(FlutterMethodNotImplemented)
        }
    }
    
    private func createBookmark(path: String, result: @escaping FlutterResult) {
        let url = URL(fileURLWithPath: path)
        
        do {
            let bookmarkData = try url.bookmarkData(
                options: MacOSProcessEnvironment.isSandboxed ? [.withSecurityScope] : [],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            
            result(FlutterStandardTypedData(bytes: bookmarkData))
        } catch {
            result(FlutterError(
                code: "BOOKMARK_CREATION_FAILED",
                message: "Failed to create security bookmark: \(error.localizedDescription)",
                details: error.localizedDescription
            ))
        }
    }
    
    private func resolveBookmark(bookmarkData: Data, result: @escaping FlutterResult) {
        do {
            var isStale = false
            let url = try URL(
                resolvingBookmarkData: bookmarkData,
                options: MacOSProcessEnvironment.isSandboxed ? [.withSecurityScope] : [.withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            
            // 开始访问安全作用域资源
            let sandboxed = MacOSProcessEnvironment.isSandboxed
            let didStartAccessing = sandboxed && url.startAccessingSecurityScopedResource()
            
            if !sandboxed || didStartAccessing {
                result([
                    "path": url.path,
                    "isStale": isStale,
                    "didStartAccessing": didStartAccessing
                ])
            } else {
                result(FlutterError(
                    code: "ACCESS_DENIED",
                    message: "Failed to start accessing security scoped resource",
                    details: nil
                ))
            }
        } catch {
            result(FlutterError(
                code: "BOOKMARK_RESOLUTION_FAILED",
                message: "Failed to resolve security bookmark: \(error.localizedDescription)",
                details: error.localizedDescription
            ))
        }
    }
    
    private func stopAccessingSecurityScopedResource(path: String, result: @escaping FlutterResult) {
        let url = URL(fileURLWithPath: path)
        url.stopAccessingSecurityScopedResource()
        result(true)
    }
}

private let macOSWindowHostedVideoSurfaceId: Int64 = -1
private let macOSHdrExitTraceEnabled =
    ProcessInfo.processInfo.environment["NIPAPLAY_MACOS_HDR_EXIT_TRACE"] == "1"
private let macOSNativeVideoDebugLabelsEnabled =
    ProcessInfo.processInfo.environment["NIPAPLAY_MACOS_NATIVE_VIDEO_DEBUG_LABELS"] == "1"

private func macOSHdrExitTrace(_ message: String) {
    guard macOSHdrExitTraceEnabled else {
        return
    }
    NSLog("[HDRExit][Native] %@", message)
}

private protocol MacOSNativeVideoSurfaceHost: AnyObject {
    var platformViewId: Int64 { get }
    var hostView: NSView { get }

    func attachPlayer(handle: Int64)
    func detachPlayer()
    func updateOverlayFrame(_ frame: CGRect?, visible: Bool, debugLabel: String?)
}

private extension MacOSNativeVideoSurfaceHost {
    func currentHandles() -> [String: Any] {
        hostView.nipaplayNativeVideoHandles(viewId: platformViewId)
    }

    func currentDiagnostics() -> [String: Any] {
        hostView.nipaplayNativeVideoDiagnostics(viewId: platformViewId)
    }

    func updateOverlayFrame(_ frame: CGRect?, visible: Bool, debugLabel: String?) {
        _ = frame
        _ = visible
        _ = debugLabel
    }
}

private final class WeakMacOSNativeVideoSurfaceHostBox {
    weak var host: (NSView & MacOSNativeVideoSurfaceHost)?

    init(host: NSView & MacOSNativeVideoSurfaceHost) {
        self.host = host
    }
}

final class MacOSWindowNativeVideoOverlayView: NSView, MacOSNativeVideoSurfaceHost {
    let platformViewId: Int64 = macOSWindowHostedVideoSurfaceId
    var hostView: NSView { self }

    private var videoRenderer: MediaKitOpenGLVideoRenderer?
    private var attachedPlayerHandle: Int64?
    private var overlayFrameGeneration: Int64?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        installBaseLayer()
        layerContentsRedrawPolicy = .duringViewResize
        isHidden = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        macOSHdrExitTrace("overlayView deinit attachedPlayerHandle=\(attachedPlayerHandle ?? 0)")
        detachPlayer()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func layout() {
        super.layout()
        videoRenderer?.layer.frame = bounds
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        videoRenderer?.hostViewDidChange()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        videoRenderer?.hostViewDidChange()
    }

    func attachPlayer(handle: Int64) {
        macOSHdrExitTrace("overlayView attachPlayer handle=\(handle) existing=\(attachedPlayerHandle ?? 0)")
        if attachedPlayerHandle == handle, let existing = videoRenderer {
            existing.hostViewDidChange()
            return
        }

        detachPlayer()
        guard let renderer = MediaKitOpenGLVideoRenderer(
            playerHandle: handle,
            hostView: self
        ) else {
            NSLog("MacOSWindowNativeVideoOverlayView: failed to create libmpv OpenGL renderer")
            return
        }
        videoRenderer = renderer
        attachedPlayerHandle = handle
        renderer.hostViewDidChange()
    }

    func detachPlayer() {
        macOSHdrExitTrace("overlayView detachPlayer attachedPlayerHandle=\(attachedPlayerHandle ?? 0)")
        videoRenderer?.detach()
        videoRenderer = nil
        attachedPlayerHandle = nil
        installBaseLayer()
    }

    func updateOverlayFrame(_ frame: CGRect?, visible: Bool, debugLabel: String?) {
        updateOverlayFrame(frame, visible: visible, debugLabel: debugLabel, generation: nil)
    }

    func updateOverlayFrame(_ frame: CGRect?, visible: Bool, debugLabel: String?, generation: Int64?) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.updateOverlayFrame(
                    frame,
                    visible: visible,
                    debugLabel: debugLabel,
                    generation: generation
                )
            }
            return
        }

        if visible {
            overlayFrameGeneration = generation
        } else if let generation,
                  let overlayFrameGeneration,
                  generation != overlayFrameGeneration {
            macOSHdrExitTrace(
                "overlayView ignore stale hide generation=\(generation) active=\(overlayFrameGeneration) label=\(debugLabel ?? "")"
            )
            return
        }

        toolTip = macOSNativeVideoDebugLabelsEnabled ? debugLabel : nil
        let shouldShow = visible &&
            (frame?.width ?? 0) > 0 &&
            (frame?.height ?? 0) > 0

        guard shouldShow, let frame else {
            macOSHdrExitTrace("overlayView updateOverlayFrame hide label=\(debugLabel ?? "")")
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            isHidden = true
            CATransaction.commit()
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if self.frame != frame {
            self.frame = frame.integral
        }
        isHidden = false
        videoRenderer?.layer.frame = bounds
        CATransaction.commit()
        videoRenderer?.hostViewDidChange()
    }

    private func installBaseLayer() {
        wantsLayer = true
        if layer == nil || layer is CAOpenGLLayer {
            layer = CALayer()
        }
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.actions = [
            "bounds": NSNull(),
            "frame": NSNull(),
            "position": NSNull(),
        ]
    }
}

extension NSWindow {
    var nipaplayFlutterViewController: FlutterViewController? {
        contentViewController as? FlutterViewController
    }

    var nipaplayNativeVideoOverlayHost: MacOSWindowNativeVideoOverlayView? {
        get {
            objc_getAssociatedObject(
                self,
                &AssociatedObjectKeys.nativeVideoOverlayHost
            ) as? MacOSWindowNativeVideoOverlayView
        }
        set {
            objc_setAssociatedObject(
                self,
                &AssociatedObjectKeys.nativeVideoOverlayHost,
                newValue,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
        }
    }

    var nipaplayIsDetachedPlayerWindow: Bool {
        get {
            (objc_getAssociatedObject(
                self,
                &AssociatedObjectKeys.detachedPlayerWindow
            ) as? NSNumber)?.boolValue ?? false
        }
        set {
            objc_setAssociatedObject(
                self,
                &AssociatedObjectKeys.detachedPlayerWindow,
                NSNumber(value: newValue),
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
        }
    }

    var nipaplayPictureInPictureRestoreFrame: NSRect? {
        get {
            (objc_getAssociatedObject(
                self,
                &AssociatedObjectKeys.pictureInPictureRestoreFrame
            ) as? NSValue)?.rectValue
        }
        set {
            objc_setAssociatedObject(
                self,
                &AssociatedObjectKeys.pictureInPictureRestoreFrame,
                newValue.map { NSValue(rect: $0) },
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
        }
    }
}

private enum AssociatedObjectKeys {
    static var nativeVideoOverlayHost: UInt8 = 0
    static var detachedPlayerWindow: UInt8 = 0
    static var pictureInPictureRestoreFrame: UInt8 = 0
}

private extension NSView {
    func nipaplayNativeVideoHandles(viewId: Int64) -> [String: Any] {
        let viewHandle = Int64(Int(bitPattern: Unmanaged.passUnretained(self).toOpaque()))
        let windowHandle = window.map {
            Int64(Int(bitPattern: Unmanaged.passUnretained($0).toOpaque()))
        } ?? 0
        return [
            "viewHandle": viewHandle,
            "windowHandle": windowHandle,
            "viewId": viewId,
        ]
    }

    func nipaplayNativeVideoDiagnostics(viewId: Int64) -> [String: Any] {
        let hostWindow = window
        let targetScreen = hostWindow?.screen
        let videoLayer = nipaplayFindBestVideoLayer()
        let windowBackingScaleFactor = hostWindow?.backingScaleFactor ?? 0.0
        let windowIsVisible = hostWindow?.isVisible ?? false
        let windowFrame = hostWindow.map { nipaplayDictionary(for: $0.frame) } ?? [:]

        return [
            "viewId": viewId,
            "hostView": [
                "className": NSStringFromClass(type(of: self)),
                "frame": nipaplayDictionary(for: frame),
                "bounds": nipaplayDictionary(for: bounds),
                "isHidden": isHidden,
                "subviewCount": subviews.count,
                "layerClass": layer.map { NSStringFromClass(type(of: $0)) } ?? "nil",
            ],
            "window": [
                "title": hostWindow?.title ?? "",
                "windowNumber": hostWindow?.windowNumber ?? 0,
                "backingScaleFactor": windowBackingScaleFactor,
                "isVisible": windowIsVisible,
                "frame": windowFrame,
            ],
            "screen": nipaplayDictionary(for: targetScreen),
            "videoLayer": nipaplayDictionary(for: videoLayer),
        ]
    }

    private func nipaplayFindBestVideoLayer() -> CALayer? {
        if let layer = nipaplayFindVideoLayer(in: self) {
            return layer
        }
        return nil
    }

    private func nipaplayFindVideoLayer(in view: NSView) -> CALayer? {
        if let layer = nipaplayFindVideoLayer(in: view.layer) {
            return layer
        }
        for subview in view.subviews {
            if let layer = nipaplayFindVideoLayer(in: subview) {
                return layer
            }
        }
        return nil
    }

    private func nipaplayFindVideoLayer(in layer: CALayer?) -> CALayer? {
        guard let layer else {
            return nil
        }
        if let metalLayer = layer as? CAMetalLayer {
            return metalLayer
        }
        if layer is CAOpenGLLayer {
            return layer
        }
        for sublayer in layer.sublayers ?? [] {
            if let videoLayer = nipaplayFindVideoLayer(in: sublayer) {
                return videoLayer
            }
        }
        return nil
    }
}

private func nipaplayDictionary(for screen: NSScreen?) -> [String: Any] {
    guard let screen else {
        return [
            "present": false,
        ]
    }

    var result: [String: Any] = [
        "present": true,
        "localizedName": screen.localizedName,
        "frame": nipaplayDictionary(for: screen.frame),
        "visibleFrame": nipaplayDictionary(for: screen.visibleFrame),
        "backingScaleFactor": screen.backingScaleFactor,
        "colorSpace": nipaplayDescribe(colorSpace: screen.colorSpace),
    ]

    if #available(macOS 10.15, *) {
        result["maximumExtendedDynamicRangeColorComponentValue"] =
            screen.maximumExtendedDynamicRangeColorComponentValue
        result["maximumPotentialExtendedDynamicRangeColorComponentValue"] =
            screen.maximumPotentialExtendedDynamicRangeColorComponentValue
        result["maximumReferenceExtendedDynamicRangeColorComponentValue"] =
            screen.maximumReferenceExtendedDynamicRangeColorComponentValue
    }

    return result
}

private func nipaplayDictionary(for videoLayer: CALayer?) -> [String: Any] {
    guard let videoLayer else {
        return [
            "present": false,
        ]
    }

    var result: [String: Any] = [
        "present": true,
        "className": NSStringFromClass(type(of: videoLayer)),
        "frame": nipaplayDictionary(for: videoLayer.frame),
        "bounds": nipaplayDictionary(for: videoLayer.bounds),
        "contentsScale": videoLayer.contentsScale,
        "contentsFormat": videoLayer.contentsFormat.rawValue,
        "isOpaque": videoLayer.isOpaque,
        "colorspace": nipaplayDescribe(colorSpace: nipaplayColorSpace(for: videoLayer)),
        "wantsExtendedDynamicRangeContent":
            nipaplayBoolValue(nipaplayOptionalValue(forKey: "wantsExtendedDynamicRangeContent", on: videoLayer)) ?? false,
    ]

    if let metalLayer = videoLayer as? CAMetalLayer {
        result["drawableSize"] = nipaplayDictionary(for: metalLayer.drawableSize)
        result["pixelFormat"] = String(describing: metalLayer.pixelFormat)
        result["framebufferOnly"] = metalLayer.framebufferOnly
    }

    if let edrMetadata = nipaplayOptionalValue(forKey: "edrMetadata", on: videoLayer) {
        result["edrMetadata"] = String(describing: edrMetadata)
    }

    return result
}

private func nipaplayColorSpace(for layer: CALayer) -> CGColorSpace? {
    if let metalLayer = layer as? CAMetalLayer {
        return metalLayer.colorspace
    }
    if let openGLLayer = layer as? CAOpenGLLayer {
        return openGLLayer.colorspace
    }
    return nil
}

private func nipaplayDictionary(for rect: CGRect) -> [String: Any] {
    [
        "x": rect.origin.x,
        "y": rect.origin.y,
        "width": rect.size.width,
        "height": rect.size.height,
    ]
}

private func nipaplayDictionary(for size: CGSize) -> [String: Any] {
    [
        "width": size.width,
        "height": size.height,
    ]
}

private func nipaplayDescribe(colorSpace: NSColorSpace?) -> String {
    guard let colorSpace else {
        return "nil"
    }
    return colorSpace.localizedName ?? String(describing: colorSpace)
}

private func nipaplayDescribe(colorSpace: CGColorSpace?) -> String {
    guard let colorSpace else {
        return "nil"
    }
    if let name = colorSpace.name as String? {
        return name
    }
    return String(describing: colorSpace)
}

private func nipaplayBoolValue(_ value: Any?) -> Bool? {
    if let value = value as? Bool {
        return value
    }
    if let number = value as? NSNumber {
        return number.boolValue
    }
    return nil
}

private func nipaplayOptionalValue(forKey key: String, on object: NSObject) -> Any? {
    let selector = NSSelectorFromString(key)
    guard object.responds(to: selector) else {
        return nil
    }
    return object.value(forKey: key)
}

final class MacOSNativeVideoPlugin: NSObject, FlutterPlugin {
    private static let channelName = "nipaplay/macos_native_video"
    private static let viewType = "nipaplay/macos_native_video_view"

    private var views: [Int64: WeakMacOSNativeVideoSurfaceHostBox] = [:]
    private weak var flutterHostView: NSView?
    private weak var flutterHostViewController: NSViewController?
    private weak var windowHostedOverlay: MacOSWindowNativeVideoOverlayView?
    private var requestedFlutterViewIdentifier: Int64?

    init(flutterHostView: NSView?, flutterHostViewController: NSViewController?) {
        self.flutterHostView = flutterHostView
        self.flutterHostViewController = flutterHostViewController
        super.init()
    }

    static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(
            name: channelName,
            binaryMessenger: registrar.messenger
        )
        let instance = MacOSNativeVideoPlugin(
            flutterHostView: registrar.view,
            flutterHostViewController: registrar.viewController
        )
        registrar.addMethodCallDelegate(instance, channel: channel)
        registrar.register(
            MacOSNativeVideoViewFactory(plugin: instance),
            withId: viewType
        )
    }

    fileprivate func registerView(_ view: NSView & MacOSNativeVideoSurfaceHost, viewId: Int64) {
        views[viewId] = WeakMacOSNativeVideoSurfaceHostBox(host: view)
    }

    fileprivate func unregisterView(viewId: Int64) {
        views.removeValue(forKey: viewId)
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "getViewHandles":
            guard let host = resolveHost(from: call.arguments, result: result) else {
                return
            }
            result(host.currentHandles())
        case "attachPlayer":
            guard let host = resolveHost(from: call.arguments, result: result) else {
                return
            }
            guard let args = call.arguments as? [String: Any],
                  let playerHandle = int64Value(args["playerHandle"]),
                  playerHandle > 0 else {
                result(FlutterError(code: "INVALID_PLAYER_HANDLE", message: "playerHandle is required", details: nil))
                return
            }
            macOSHdrExitTrace("plugin attachPlayer viewId=\(host.platformViewId) handle=\(playerHandle)")
            host.attachPlayer(handle: playerHandle)
            result(nil)
        case "detachPlayer":
            guard let host = resolveHost(from: call.arguments, result: result) else {
                return
            }
            macOSHdrExitTrace("plugin detachPlayer viewId=\(host.platformViewId)")
            host.detachPlayer()
            result(nil)
        case "getViewDiagnostics":
            guard let host = resolveHost(from: call.arguments, result: result) else {
                return
            }
            result(host.currentDiagnostics())
        case "setOverlayFrame":
            guard let host = resolveHost(from: call.arguments, result: result) else {
                return
            }
            guard let args = call.arguments as? [String: Any] else {
                result(FlutterError(code: "INVALID_ARGUMENTS", message: "Arguments are required", details: nil))
                return
            }
            let visible = boolValue(args["visible"]) ?? true
            if let flutterViewId = int64Value(args["flutterViewId"]) {
                requestedFlutterViewIdentifier = flutterViewId
            }
            let frame = convertedRectValue(from: args, host: host)
            if !visible {
                macOSHdrExitTrace("plugin setOverlayFrame hide viewId=\(host.platformViewId)")
            }
            let generation = int64Value(args["generation"])
            if let overlayHost = host as? MacOSWindowNativeVideoOverlayView {
                overlayHost.updateOverlayFrame(
                    frame,
                    visible: visible,
                    debugLabel: args["debugLabel"] as? String,
                    generation: generation
                )
            } else {
                host.updateOverlayFrame(
                    frame,
                    visible: visible,
                    debugLabel: args["debugLabel"] as? String
                )
            }
            result(nil)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func resolveHost(from arguments: Any?, result: @escaping FlutterResult) -> (NSView & MacOSNativeVideoSurfaceHost)? {
        guard let args = arguments as? [String: Any] else {
            result(FlutterError(code: "INVALID_ARGUMENTS", message: "Arguments are required", details: nil))
            return nil
        }

        guard let viewId = int64Value(args["viewId"]) else {
            result(FlutterError(code: "INVALID_VIEW_ID", message: "viewId is required", details: nil))
            return nil
        }

        if viewId == macOSWindowHostedVideoSurfaceId {
            if let overlayHost = resolveWindowHostedOverlay() {
                return overlayHost
            }
            result(FlutterError(
                code: "VIEW_NOT_FOUND",
                message: "No window-hosted macOS native video overlay is available",
                details: nil
            ))
            return nil
        }

        guard let host = views[viewId]?.host else {
            result(FlutterError(code: "VIEW_NOT_FOUND", message: "No macOS native video view for id \(viewId)", details: nil))
            return nil
        }

        return host
    }

    private func resolveWindowHostedOverlay() -> MacOSWindowNativeVideoOverlayView? {
        if let installedHost = ensureWindowHostedOverlayInstalled() {
            return installedHost
        }
        if let hostWindow = flutterHostView?.window,
           let overlayHost = hostWindow.nipaplayNativeVideoOverlayHost {
            return overlayHost
        }
        if let hostWindow = flutterHostViewController?.view.window,
           let overlayHost = hostWindow.nipaplayNativeVideoOverlayHost {
            return overlayHost
        }
        if let keyWindowHost = NSApp.keyWindow?.nipaplayNativeVideoOverlayHost {
            return keyWindowHost
        }
        if let mainWindowHost = NSApp.mainWindow?.nipaplayNativeVideoOverlayHost {
            return mainWindowHost
        }
        return NSApp.windows.compactMap(\.nipaplayNativeVideoOverlayHost).first
    }

    private func ensureWindowHostedOverlayInstalled() -> MacOSWindowNativeVideoOverlayView? {
        guard let activeFlutterHostView else {
            return nil
        }
        guard let hostWindow = activeFlutterHostView.window else {
            return nil
        }
        guard let hostSuperview = activeFlutterHostView.superview else {
            return nil
        }

        let overlayHost = windowHostedOverlay ??
            hostWindow.nipaplayNativeVideoOverlayHost ??
            MacOSWindowNativeVideoOverlayView(frame: .zero)
        let previousWindow = overlayHost.window

        if overlayHost.superview !== hostSuperview {
            overlayHost.removeFromSuperview()
            overlayHost.frame = .zero
            overlayHost.translatesAutoresizingMaskIntoConstraints = true
            hostSuperview.addSubview(
                overlayHost,
                positioned: shouldPlaceWindowHostedOverlayAboveFlutter() ? .above : .below,
                relativeTo: activeFlutterHostView
            )
        } else {
            hostSuperview.addSubview(
                overlayHost,
                positioned: shouldPlaceWindowHostedOverlayAboveFlutter() ? .above : .below,
                relativeTo: activeFlutterHostView
            )
        }

        if previousWindow !== hostWindow {
            previousWindow?.nipaplayNativeVideoOverlayHost = nil
        }
        hostWindow.nipaplayNativeVideoOverlayHost = overlayHost
        windowHostedOverlay = overlayHost
        return overlayHost
    }

    /// The player page can move between FlutterViews without rebuilding its
    /// State. Follow the active Flutter window so the existing native renderer
    /// moves with that page instead of remaining under the main window.
    private var activeFlutterHostView: NSView? {
        if let requestedFlutterViewIdentifier,
           let requestedController = NSApp.windows
            .compactMap(\.nipaplayFlutterViewController)
            .first(where: {
                Int64($0.viewIdentifier) == requestedFlutterViewIdentifier
            }) {
            return requestedController.view
        }
        if let keyController = NSApp.keyWindow?.nipaplayFlutterViewController {
            return keyController.view
        }
        if let mainController = NSApp.mainWindow?.nipaplayFlutterViewController {
            return mainController.view
        }
        return flutterHostView ?? flutterHostViewController?.view
    }

    private func shouldPlaceWindowHostedOverlayAboveFlutter() -> Bool {
        let environment = ProcessInfo.processInfo.environment
        if environment["NIPAPLAY_MACOS_HDR_WINDOW_OVERLAY_BELOW"] == "1" {
            return false
        }
        return environment["NIPAPLAY_MACOS_HDR_WINDOW_OVERLAY_ABOVE"] == "1"
    }

    private func convertedRectValue(
        from args: [String: Any],
        host: NSView & MacOSNativeVideoSurfaceHost
    ) -> CGRect? {
        guard let x = doubleValue(args["x"]),
              let y = doubleValue(args["y"]),
              let width = doubleValue(args["width"]),
              let height = doubleValue(args["height"]) else {
            return nil
        }
        guard width > 0, height > 0 else {
            return nil
        }
        guard let activeFlutterHostView else {
            return CGRect(x: x, y: y, width: width, height: height)
        }
        guard let targetSuperview = host.hostView.superview else {
            return CGRect(x: x, y: y, width: width, height: height)
        }
        let sourceY = activeFlutterHostView.isFlipped
            ? y
            : activeFlutterHostView.bounds.height - y - height
        let rect = CGRect(x: x, y: sourceY, width: width, height: height)
        return activeFlutterHostView.convert(rect, to: targetSuperview)
    }

    private func int64Value(_ value: Any?) -> Int64? {
        if let value = value as? Int64 {
            return value
        }
        if let value = value as? NSNumber {
            return value.int64Value
        }
        if let value = value as? String {
            return Int64(value)
        }
        return nil
    }

    private func doubleValue(_ value: Any?) -> Double? {
        if let value = value as? Double {
            return value
        }
        if let value = value as? NSNumber {
            return value.doubleValue
        }
        if let value = value as? String {
            return Double(value)
        }
        return nil
    }

    private func boolValue(_ value: Any?) -> Bool? {
        if let value = value as? Bool {
            return value
        }
        if let number = value as? NSNumber {
            return number.boolValue
        }
        if let value = value as? String {
            switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "1", "true", "yes", "on":
                return true
            case "0", "false", "no", "off":
                return false
            default:
                return nil
            }
        }
        return nil
    }
}

final class MacOSNativeVideoViewFactory: NSObject, FlutterPlatformViewFactory {
    private weak var plugin: MacOSNativeVideoPlugin?

    init(plugin: MacOSNativeVideoPlugin) {
        self.plugin = plugin
        super.init()
    }

    func createArgsCodec() -> (FlutterMessageCodec & NSObjectProtocol)? {
        FlutterStandardMessageCodec.sharedInstance()
    }

    func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
        let platformView = MacOSNativeVideoPlatformView(
            viewIdentifier: viewId,
            arguments: args,
            plugin: plugin
        )
        plugin?.registerView(platformView, viewId: viewId)
        return platformView
    }
}

final class MacOSNativeVideoPlatformView: NSView, MacOSNativeVideoSurfaceHost {
    let platformViewId: Int64
    var hostView: NSView { self }

    private weak var plugin: MacOSNativeVideoPlugin?
    private var videoRenderer: MediaKitOpenGLVideoRenderer?
    private var attachedPlayerHandle: Int64?

    init(viewIdentifier viewId: Int64, arguments args: Any?, plugin: MacOSNativeVideoPlugin?) {
        self.platformViewId = viewId
        self.plugin = plugin
        super.init(frame: .zero)

        installBaseLayer()
        layerContentsRedrawPolicy = .duringViewResize
        autoresizingMask = [.width, .height]

        if macOSNativeVideoDebugLabelsEnabled,
           let params = args as? [String: Any],
           let debugLabel = params["debugLabel"] as? String,
           !debugLabel.isEmpty {
            let label = NSTextField(labelWithString: debugLabel)
            label.textColor = NSColor(white: 1.0, alpha: 0.35)
            label.font = NSFont.systemFont(ofSize: 12, weight: .medium)
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
                label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            ])
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        detachPlayer()
        plugin?.unregisterView(viewId: platformViewId)
    }

    override func layout() {
        super.layout()
        videoRenderer?.layer.frame = bounds
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        videoRenderer?.hostViewDidChange()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        videoRenderer?.hostViewDidChange()
    }

    func attachPlayer(handle: Int64) {
        if attachedPlayerHandle == handle, let existing = videoRenderer {
            existing.hostViewDidChange()
            return
        }

        detachPlayer()
        guard let renderer = MediaKitOpenGLVideoRenderer(
            playerHandle: handle,
            hostView: self
        ) else {
            NSLog("MacOSNativeVideoPlatformView: failed to create libmpv OpenGL renderer")
            return
        }
        videoRenderer = renderer
        attachedPlayerHandle = handle
        renderer.hostViewDidChange()
    }

    func detachPlayer() {
        videoRenderer?.detach()
        videoRenderer = nil
        attachedPlayerHandle = nil
        installBaseLayer()
    }

    private func installBaseLayer() {
        wantsLayer = true
        if layer == nil || layer is CAOpenGLLayer {
            layer = CALayer()
        }
        layer?.backgroundColor = NSColor.black.cgColor
    }
}

/// Flutter's legacy macOS registrar accessors are hard-coded to view id 0.
/// A multiview engine assigns real views ids starting at 1, so unmodified
/// plugins such as window_manager would otherwise see a nil main window.
/// Keep those backwards-compatible accessors useful until Flutter exposes a
/// public view-aware registrar API.
private final class MultiviewPluginRegistrarCompatibility {
  static let shared = MultiviewPluginRegistrarCompatibility()

  private weak var mainViewController: FlutterViewController?
  private var isInstalled = false

  private init() {}

  func install(
    registrar: FlutterPluginRegistrar,
    mainViewController: FlutterViewController
  ) {
    self.mainViewController = mainViewController
    guard !isInstalled else {
      return
    }

    guard let registrarClass = object_getClass(registrar as AnyObject) else {
      preconditionFailure("Unable to inspect Flutter's plugin registrar")
    }

    replaceGetter(
      on: registrarClass,
      named: "view",
      block: { [weak self] (_: AnyObject) -> NSView? in
        self?.activeFlutterViewController?.view
      } as @convention(block) (AnyObject) -> NSView?
    )
    replaceGetter(
      on: registrarClass,
      named: "viewController",
      block: { [weak self] (_: AnyObject) -> NSViewController? in
        self?.activeFlutterViewController
      } as @convention(block) (AnyObject) -> NSViewController?
    )
    isInstalled = true
  }

  private var activeFlutterViewController: FlutterViewController? {
    if let activeController = NSApp.keyWindow?.contentViewController
        as? FlutterViewController {
      return activeController
    }
    return mainViewController
  }

  private func replaceGetter<T>(
    on registrarClass: AnyClass,
    named name: String,
    block: T
  ) {
    let selector = NSSelectorFromString(name)
    guard let method = class_getInstanceMethod(registrarClass, selector),
          let typeEncoding = method_getTypeEncoding(method) else {
      preconditionFailure("Flutter's plugin registrar is missing \(name)")
    }
    class_replaceMethod(
      registrarClass,
      selector,
      imp_implementationWithBlock(block),
      typeEncoding
    )
  }
}

private final class DesktopMultiWindowHostPlugin: NSObject, FlutterPlugin {
  private static let channelName = "nipaplay/desktop_multi_window_host"
  private struct WindowDragState {
    let mouseLocation: NSPoint
    let windowOrigin: NSPoint
  }

  private var dragStates: [Int: WindowDragState] = [:]
  private var detachedPlayerClasses: Set<ObjectIdentifier> = []
  private var interactivePopupClasses: Set<ObjectIdentifier> = []
  private var agentFullscreenStyles: [Int: (NSWindow.StyleMask, NSWindow.CollectionBehavior)] = [:]

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: channelName,
      binaryMessenger: registrar.messenger
    )
    registrar.addMethodCallDelegate(
      DesktopMultiWindowHostPlugin(),
      channel: channel
    )
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard let arguments = call.arguments as? [String: Any] else {
      NSLog(
        "[DesktopMultiWindow][Host] invalid arguments method=%@",
        call.method
      )
      result(FlutterError(
        code: "INVALID_ARGUMENTS",
        message: "Desktop window host arguments are missing",
        details: nil
      ))
      return
    }
    guard let window = resolveWindow(arguments) else {
      NSLog(
        "[DesktopMultiWindow][Host] window not found method=%@ viewId=%@",
        call.method,
        String(describing: arguments["viewId"])
      )
      result(FlutterError(
        code: "WINDOW_NOT_FOUND",
        message: "No macOS window owns the requested FlutterView",
        details: nil
      ))
      return
    }

    switch call.method {
    case "configureWindow":
      if boolValue(arguments["frameless"]) == true {
        makeFrameless(window)
      }
      applyAspectRatio(arguments["aspectRatio"], to: window)
      applyPreferredContentSize(arguments, to: window)
      let alwaysOnTop = boolValue(arguments["alwaysOnTop"]) ?? false
      applyAlwaysOnTop(alwaysOnTop, to: window)
      result(alwaysOnTop)
    case "setAspectRatio":
      applyAspectRatio(arguments["aspectRatio"], to: window)
      result(nil)
    case "setAlwaysOnTop":
      let alwaysOnTop = boolValue(arguments["alwaysOnTop"]) ?? false
      applyAlwaysOnTop(alwaysOnTop, to: window)
      result(alwaysOnTop)
    case "setAgentFullscreen":
      let enabled = boolValue(arguments["enabled"]) ?? false
      if window.styleMask.contains(.fullScreen) != enabled {
        if enabled && window.nipaplayIsDetachedPlayerWindow {
          if agentFullscreenStyles[window.windowNumber] == nil {
            agentFullscreenStyles[window.windowNumber] = (window.styleMask, window.collectionBehavior)
            NotificationCenter.default.addObserver(self, selector: #selector(restoreAgentFullscreen(_:)),
              name: NSWindow.didExitFullScreenNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(discardAgentFullscreen(_:)),
              name: NSWindow.willCloseNotification, object: window)
          }
          // AppKit cannot fullscreen a nonactivating borderless player.
          // Only Agent fullscreen requests change this window configuration.
          window.styleMask.remove(.nonactivatingPanel)
          window.styleMask.insert(.titled)
          window.collectionBehavior.remove(.fullScreenAuxiliary)
          window.collectionBehavior.insert(.fullScreenPrimary)
        }
        window.toggleFullScreen(nil)
      } else if !enabled {
        restoreAgentFullscreen(Notification(name: NSWindow.didExitFullScreenNotification, object: window))
      }
      result(nil)
    case "setPictureInPictureMode":
      applyPictureInPictureMode(arguments, to: window)
      result(nil)
    case "configureTransientWindow":
      // Flutter 3.44 initially creates popup views at 0x0. Supplying tight
      // Dart constraints alone does not produce valid view metrics on macOS,
      // so seed the native content size before the first rendered frame.
      let viewIdentifier = int64Value(arguments["viewId"]) ?? -1
      let requestedWidth = doubleValue(arguments["width"]) ?? -1
      let requestedHeight = doubleValue(arguments["height"]) ?? -1
      let interactive = boolValue(arguments["interactive"]) ?? false
      NSLog(
        "[DesktopMultiWindow][Transient] configure viewId=%lld interactive=%@ requested=%.1fx%.1f beforeContent=%@ beforeFrame=%@ class=%@",
        viewIdentifier,
        interactive.description,
        requestedWidth,
        requestedHeight,
        NSStringFromSize(window.contentView?.bounds.size ?? .zero),
        NSStringFromRect(window.frame),
        NSStringFromClass(type(of: window))
      )
      applyPreferredContentSize(arguments, to: window)
      if interactive {
        makeInteractivePopup(window)
      }
      NSLog(
        "[DesktopMultiWindow][Transient] configured viewId=%lld afterContent=%@ afterFrame=%@ visible=%@ level=%ld",
        viewIdentifier,
        NSStringFromSize(window.contentView?.bounds.size ?? .zero),
        NSStringFromRect(window.frame),
        window.isVisible.description,
        window.level.rawValue
      )
      result(nil)
    case "startDragging":
      dragStates[window.windowNumber] = WindowDragState(
        mouseLocation: NSEvent.mouseLocation,
        windowOrigin: window.frame.origin
      )
      result(nil)
    case "updateDragging":
      guard let dragState = dragStates[window.windowNumber] else {
        result(nil)
        return
      }
      let mouseLocation = NSEvent.mouseLocation
      window.setFrameOrigin(NSPoint(
        x: dragState.windowOrigin.x + mouseLocation.x - dragState.mouseLocation.x,
        y: dragState.windowOrigin.y + mouseLocation.y - dragState.mouseLocation.y
      ))
      result(nil)
    case "endDragging":
      dragStates.removeValue(forKey: window.windowNumber)
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func resolveWindow(_ arguments: [String: Any]) -> NSWindow? {
    guard let viewIdentifier = int64Value(arguments["viewId"]) else {
      return nil
    }
    return NSApp.windows.first(where: { window in
      guard let controller = window.nipaplayFlutterViewController else {
        return false
      }
      return Int64(controller.viewIdentifier) == viewIdentifier
    })
  }

  @objc private func restoreAgentFullscreen(_ notification: Notification) {
    guard let window = notification.object as? NSWindow,
      let saved = agentFullscreenStyles.removeValue(forKey: window.windowNumber) else { return }
    window.styleMask = saved.0
    window.collectionBehavior = saved.1
    NotificationCenter.default.removeObserver(self, name: NSWindow.didExitFullScreenNotification, object: window)
    NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: window)
  }

  @objc private func discardAgentFullscreen(_ notification: Notification) {
    guard let window = notification.object as? NSWindow else { return }
    agentFullscreenStyles.removeValue(forKey: window.windowNumber)
    NotificationCenter.default.removeObserver(self, name: NSWindow.didExitFullScreenNotification, object: window)
    NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: window)
  }

  private func makeFrameless(_ window: NSWindow) {
    if !window.nipaplayIsDetachedPlayerWindow {
      // Never change the runtime class of an AppKit window. NSWindow owns
      // private KVO registrations for its titlebar and layer context; replacing
      // its class makes those observers crash either immediately or at deinit.
      installDetachedPlayerBehavior(on: window)
      window.nipaplayIsDetachedPlayerWindow = true
      var styleMask = window.styleMask
      styleMask.remove([.titled, .fullSizeContentView])
      styleMask.insert([
        .closable,
        .miniaturizable,
        .resizable,
        .nonactivatingPanel,
      ])
      window.styleMask = styleMask
    }
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.isMovableByWindowBackground = true
    window.hasShadow = true
  }

  private func installDetachedPlayerBehavior(on window: NSWindow) {
    guard let targetClass = object_getClass(window) else {
      return
    }
    let classIdentifier = ObjectIdentifier(targetClass)
    guard detachedPlayerClasses.insert(classIdentifier).inserted else {
      return
    }

    // A non-activating frameless NSWindow does not accept Flutter pointer
    // input unless it can become key. Patch the existing Flutter window class
    // conditionally, keeping the original behavior for the main window and all
    // other instances of that class.
    replaceDetachedWindowBoolGetter(
      on: targetClass,
      named: "canBecomeKeyWindow",
      detachedValue: true
    )
    replaceDetachedWindowBoolGetter(
      on: targetClass,
      named: "canBecomeMainWindow",
      detachedValue: false
    )
    replaceDetachedWindowBoolGetter(
      on: targetClass,
      named: "acceptsFirstResponder",
      detachedValue: true
    )
  }

  private func replaceDetachedWindowBoolGetter(
    on targetClass: AnyClass,
    named name: String,
    detachedValue: Bool
  ) {
    let selector = NSSelectorFromString(name)
    guard let method = class_getInstanceMethod(targetClass, selector),
          let typeEncoding = method_getTypeEncoding(method) else {
      return
    }
    typealias OriginalBoolGetter = @convention(c) (
      AnyObject,
      Selector
    ) -> Bool
    let originalGetter = unsafeBitCast(
      method_getImplementation(method),
      to: OriginalBoolGetter.self
    )
    let getter = { (object: AnyObject) -> Bool in
      if let candidate = object as? NSWindow,
         candidate.nipaplayIsDetachedPlayerWindow {
        return detachedValue
      }
      return originalGetter(object, selector)
    } as @convention(block) (AnyObject) -> Bool
    class_replaceMethod(
      targetClass,
      selector,
      imp_implementationWithBlock(getter),
      typeEncoding
    )
  }

  private func makeInteractivePopup(_ window: NSWindow) {
    guard let panel = window as? NSPanel,
          let popupClass = object_getClass(window) else {
      return
    }
    let classIdentifier = ObjectIdentifier(popupClass)
    if interactivePopupClasses.insert(classIdentifier).inserted {
      // FlutterPopupWindow deliberately rejects focus. Override its getters on
      // the existing class instead of replacing an individual panel's class;
      // the latter corrupts AppKit's private KVO bookkeeping at deallocation.
      replaceBoolGetter(on: popupClass, named: "canBecomeKeyWindow", value: true)
      replaceBoolGetter(on: popupClass, named: "canBecomeMainWindow", value: false)
      replaceBoolGetter(on: popupClass, named: "acceptsFirstResponder", value: true)
    }
    window.hidesOnDeactivate = false
    window.isExcludedFromWindowsMenu = true
    panel.becomesKeyOnlyIfNeeded = false
    panel.isFloatingPanel = true
  }

  private func replaceBoolGetter(
    on targetClass: AnyClass,
    named name: String,
    value: Bool
  ) {
    let selector = NSSelectorFromString(name)
    guard let method = class_getInstanceMethod(targetClass, selector),
          let typeEncoding = method_getTypeEncoding(method) else {
      return
    }
    let getter = { (_: AnyObject) -> Bool in value }
      as @convention(block) (AnyObject) -> Bool
    class_replaceMethod(
      targetClass,
      selector,
      imp_implementationWithBlock(getter),
      typeEncoding
    )
  }

  private func applyAspectRatio(_ value: Any?, to window: NSWindow) {
    guard let aspectRatio = doubleValue(value),
          aspectRatio.isFinite,
          aspectRatio > 0 else {
      return
    }
    window.contentAspectRatio = NSSize(width: aspectRatio, height: 1)
  }

  private func applyPreferredContentSize(
    _ arguments: [String: Any],
    to window: NSWindow
  ) {
    guard let width = doubleValue(arguments["width"]),
          let height = doubleValue(arguments["height"]),
          width > 0,
          height > 0 else {
      return
    }
    window.setContentSize(NSSize(width: width, height: height))
  }

  private func applyAlwaysOnTop(_ alwaysOnTop: Bool, to window: NSWindow) {
    window.level = alwaysOnTop ? .floating : .normal
    window.hidesOnDeactivate = false
    window.isExcludedFromWindowsMenu = true
    var collectionBehavior = window.collectionBehavior
    if alwaysOnTop {
      collectionBehavior.insert([
        .canJoinAllSpaces,
        .fullScreenAuxiliary,
      ])
    } else {
      collectionBehavior.remove([
        .canJoinAllSpaces,
        .fullScreenAuxiliary,
      ])
    }
    window.collectionBehavior = collectionBehavior
  }

  private func applyPictureInPictureMode(
    _ arguments: [String: Any],
    to window: NSWindow
  ) {
    let enabled = boolValue(arguments["enabled"]) ?? false
    if !enabled {
      guard let restoreFrame = window.nipaplayPictureInPictureRestoreFrame else {
        return
      }
      window.nipaplayPictureInPictureRestoreFrame = nil
      NSLog(
        "[DesktopMultiWindow][PiP] restore frame=%@",
        NSStringFromRect(restoreFrame)
      )
      window.setFrame(restoreFrame, display: true, animate: true)
      return
    }

    if window.nipaplayPictureInPictureRestoreFrame == nil {
      window.nipaplayPictureInPictureRestoreFrame = window.frame
    }
    guard let screen = window.screen ?? NSScreen.main else {
      return
    }
    let visibleFrame = screen.visibleFrame
    let aspectRatio = max(
      0.5,
      min(3.0, doubleValue(arguments["aspectRatio"]) ?? (16.0 / 9.0))
    )
    let margin = max(0, doubleValue(arguments["margin"]) ?? 16)
    let availableWidth = max(1, visibleFrame.width - margin * 2)
    let availableHeight = max(1, visibleFrame.height - margin * 2)
    var contentHeight = min(visibleFrame.height / 3, availableHeight)
    var contentWidth = contentHeight * aspectRatio
    if contentWidth > availableWidth {
      contentWidth = availableWidth
      contentHeight = contentWidth / aspectRatio
    }
    window.setContentSize(NSSize(width: contentWidth, height: contentHeight))

    let frameSize = window.frame.size
    let placement = stringValue(arguments["placement"]) ?? "topRight"
    let left = visibleFrame.minX + margin
    let right = visibleFrame.maxX - frameSize.width - margin
    let bottom = visibleFrame.minY + margin
    let top = visibleFrame.maxY - frameSize.height - margin
    let origin: NSPoint
    switch placement {
    case "topLeft":
      origin = NSPoint(x: left, y: top)
    case "bottomLeft":
      origin = NSPoint(x: left, y: bottom)
    case "bottomRight":
      origin = NSPoint(x: right, y: bottom)
    case "topRight":
      fallthrough
    default:
      origin = NSPoint(x: right, y: top)
    }
    NSLog(
      "[DesktopMultiWindow][PiP] dock placement=%@ screen=%@ content=%.1fx%.1f origin=%@",
      placement,
      NSStringFromRect(visibleFrame),
      contentWidth,
      contentHeight,
      NSStringFromPoint(origin)
    )
    window.setFrameOrigin(origin)
  }

  private func int64Value(_ value: Any?) -> Int64? {
    if let value = value as? Int64 {
      return value
    }
    if let value = value as? NSNumber {
      return value.int64Value
    }
    return nil
  }

  private func doubleValue(_ value: Any?) -> Double? {
    if let value = value as? Double {
      return value
    }
    if let value = value as? NSNumber {
      return value.doubleValue
    }
    return nil
  }

  private func boolValue(_ value: Any?) -> Bool? {
    if let value = value as? Bool {
      return value
    }
    if let value = value as? NSNumber {
      return value.boolValue
    }
    return nil
  }

  private func stringValue(_ value: Any?) -> String? {
    value as? String
  }
}

class MainFlutterWindow: NSWindow {
  private var nipaplayFlutterEngine: FlutterEngine?
  private var nextChrome: NextWindowChrome?
  /// Held while Next may be working for the user in the background, so
  /// macOS does not nap NipaPlay; system sleep stays allowed.
  private var nextActivity: NSObjectProtocol?

  override func awakeFromNib() {
    // main.dart normally restores opacity after first rasterization or its timeout.
    alphaValue = 0

    do {
      try LabProfile.install()
      if let profile = LabProfile.name { title = "NipaPlay · LAB [\(profile)]" }
      if LabProfile.active {
        // A lab instance shares the bundle id with the user's NipaPlay. It
        // neither saves nor restores window state, so a killed or crashed
        // experiment never leaves macOS asking the user to reopen windows.
        UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true])
        isRestorable = false
      }
      if LabProfile.quiet {
        // Experiments run beside the user: an accessory app is never
        // activated at launch and takes neither the Dock nor the menu bar.
        NSApp.setActivationPolicy(.accessory)
      }
      try SandboxMigration.runBeforeEngine()
    } catch {
      let alert = NSAlert()
      alert.messageText = "NipaPlay 数据迁移未完成"
      alert.informativeText = "\(error.localizedDescription)\n原容器数据保持原样。应用不会启动，下次打开会继续迁移。"
      alert.addButton(withTitle: "退出")
      alert.runModal()
      exit(EXIT_FAILURE)
    }
    // macOS must enter multiview mode before its first FlutterViewController
    // is attached. The Dart-side window fork then reuses this same engine.
    let flutterEngine = FlutterEngine(
      name: "io.flutter",
      project: nil,
      allowHeadlessExecution: true
    )
    let enableMultiView = NSSelectorFromString("enableMultiView")
    precondition(
      flutterEngine.responds(to: enableMultiView),
      "This Flutter engine does not expose same-engine desktop multiview"
    )
    flutterEngine.perform(enableMultiView)
    precondition(
      flutterEngine.run(withEntrypoint: nil),
      "Failed to start the multiview Flutter engine"
    )
    nipaplayFlutterEngine = flutterEngine

    let flutterViewController = FlutterViewController(
      engine: flutterEngine,
      nibName: nil,
      bundle: nil
    )
    // window_manager's title-bar setter also makes the window non-opaque.
    titleVisibility = .hidden
    titlebarAppearsTransparent = true
    styleMask.insert(.fullSizeContentView)

    let transparentFlutterSurface = Self.shouldUseTransparentFlutterSurface()
    let environment = ProcessInfo.processInfo.environment
    let transparentWindow = transparentFlutterSurface &&
      (environment["NIPAPLAY_MACOS_HDR_TRANSPARENT_FLUTTER"] == "1" ||
       environment["NIPAPLAY_MACOS_HDR_VIDEO_ONLY"] == "1")
    isOpaque = !transparentWindow
    if transparentWindow {
      backgroundColor = .clear
    }
    if transparentFlutterSurface {
      // The native video underlay is inside this window.
      flutterViewController.backgroundColor = .clear
    }
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)
    self.contentView?.layoutSubtreeIfNeeded()

    // The engine was started before this non-implicit view existed, so its
    // automatic startup metrics pass could not include the main window.
    // Seed the real dimensions now instead of leaving the first Dart view at
    // the zero-sized placeholder used by FlutterAddView.
    let updateMetrics = NSSelectorFromString(
      "updateWindowMetricsForViewController:"
    )
    precondition(
      flutterEngine.responds(to: updateMetrics),
      "This Flutter engine cannot seed multiview window metrics"
    )
    flutterEngine.perform(updateMetrics, with: flutterViewController)

    let compatibilityRegistrar = flutterViewController.registrar(
      forPlugin: "NipaPlayMultiviewRegistrarCompatibility"
    )
    MultiviewPluginRegistrarCompatibility.shared.install(
      registrar: compatibilityRegistrar,
      mainViewController: flutterViewController
    )

    DesktopMultiWindowHostPlugin.register(
      with: flutterViewController.registrar(
        forPlugin: "DesktopMultiWindowHostPlugin"
      )
    )

    RegisterGeneratedPlugins(registry: flutterViewController)
    _ = NipaNetworkPathMonitor(messenger: flutterEngine.binaryMessenger)

    let instanceChannel = FlutterMethodChannel(
      name: "nipaplay/instance", binaryMessenger: flutterEngine.binaryMessenger)
    instanceChannel.setMethodCallHandler { [weak self] call, result in
      guard let window = self else {
        result(FlutterError(code: "window_closed", message: "The main window has closed", details: nil))
        return
      }
      if call.method == "showBehind" {
        // Lab instances run beside the user: visible, behind everything,
        // never key and never activating the app.
        window.setIsVisible(true)
        window.orderBack(nil)
        result(true)
        return
      }
      if call.method == "backgroundActivity" {
        let active = (call.arguments as? [String: Any])?["active"] as? Bool ?? false
        if active, window.nextActivity == nil {
          window.nextActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "NipaPlay Next is working for the user")
        } else if !active, let activity = window.nextActivity {
          ProcessInfo.processInfo.endActivity(activity)
          window.nextActivity = nil
        }
        result(window.nextActivity != nil)
        return
      }
      if call.method.hasPrefix("notification.") {
        NextSystemNotifications.handle(call, result: result)
        return
      }
      if call.method == "storageSpace" {
        guard let arguments = call.arguments as? [String: Any],
              let path = arguments["path"] as? String else {
          result(FlutterError(code: "invalid_path", message: "Storage path required", details: nil))
          return
        }
        do {
          let facts = try FileManager.default.attributesOfFileSystem(forPath: path)
          result(["path": path, "availableBytes": facts[.systemFreeSize] as Any,
                  "totalBytes": facts[.systemSize] as Any])
        } catch {
          result(FlutterError(code: "storage_stat_failed", message: "Cannot read volume capacity", details: nil))
        }
        return
      }
      guard call.method == "facts" else {
        result(FlutterMethodNotImplemented)
        return
      }
      result([
        "executablePath": Bundle.main.executableURL!.resolvingSymlinksInPath().path,
        "appBundlePath": Bundle.main.bundleURL.resolvingSymlinksInPath().path,
        "windowTitle": window.title,
        "windowId": window.windowNumber,
        "viewId": flutterViewController.viewIdentifier,
      ])
    }

    // desktop_drop installs a window-sized DropTarget into `vc.view`, which in
    // this multiview engine is FlutterViewWrapper - the parent of FlutterView.
    // Any AppKit view above a SwiftUI platform view swallows its clicks (even
    // when hitTest returns nil), so the drop target is parked below FlutterView
    // where it still receives file drags: AppKit resolves drop destinations
    // from the registered dragged types rather than from hit testing.
    parkDesktopDropTargetBelowFlutterView(flutterViewController)

    // 注册自定义安全书签插件
    SecurityBookmarkPlugin.register(with: flutterViewController.registrar(forPlugin: "SecurityBookmarkPlugin"))
    PasswordInputModePlugin.register(with: flutterViewController.registrar(forPlugin: "PasswordInputModePlugin"))
    WebViewTransparencyPlugin.register(with: flutterViewController.registrar(forPlugin: "WebViewTransparencyPlugin"))
    OwnWindowShotPlugin.register(with: flutterViewController.registrar(forPlugin: "OwnWindowShotPlugin"))
    SystemSharePlugin.register(with: flutterViewController.registrar(forPlugin: "SystemSharePlugin"))
    ClipboardImagePlugin.register(with: flutterViewController.registrar(forPlugin: "ClipboardImagePlugin"))
    MacOSNativeVideoPlugin.register(with: flutterViewController.registrar(forPlugin: "MacOSNativeVideoPlugin"))
    nextChrome = NextWindowChrome(window: self, messenger: flutterEngine.binaryMessenger)

    super.awakeFromNib()

    // Dart may fail before it reaches windowManager.show().
    DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(5)) { [weak self] in
      guard let self, self.alphaValue == 0 else { return }
      self.alphaValue = 1
      if !self.isVisible {
        // A quiet lab instance stays behind the user's windows even then.
        if LabProfile.quiet {
          self.orderBack(nil)
        } else {
          self.makeKeyAndOrderFront(nil)
        }
      }
    }
  }

  /// Keeps desktop_drop's full-window overlay from blocking platform views.
  /// Remove once desktop_drop is upgraded past 0.6.1: 0.9.0 ships a different
  /// macOS drop target, and the multiview wrapper layout must be rechecked.
  private func parkDesktopDropTargetBelowFlutterView(
    _ controller: FlutterViewController
  ) {
    guard let dropTargetClass = NSClassFromString("desktop_drop.DropTarget") else {
      return
    }
    let root = controller.view
    guard let flutterView = root.subviews.first(where: {
      NSStringFromClass(type(of: $0)) == "FlutterView"
    }) else {
      return
    }
    for target in root.subviews where target.isKind(of: dropTargetClass) {
      target.removeFromSuperview()
      root.addSubview(target, positioned: .below, relativeTo: flutterView)
    }
  }

  private static func shouldUseTransparentFlutterSurface() -> Bool {
    let environment = ProcessInfo.processInfo.environment
    if environment["NIPAPLAY_MACOS_HDR_USE_APPKIT_VIEW"] == "1" ||
       environment["NIPAPLAY_DISABLE_MACOS_WINDOW_OVERLAY"] == "1" {
      return false
    }
    return environment["NIPAPLAY_MACOS_HDR_TRANSPARENT_FLUTTER"] != "0"
  }
}

private enum NextSystemNotifications {
  private static var prefix: String { "nipaplay:profile:\(LabProfile.name ?? "default"):" }
  static func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let center = UNUserNotificationCenter.current()
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "notification.status":
      center.getNotificationSettings { settings in
        DispatchQueue.main.async { result(status(settings)) }
      }
    case "notification.list":
      center.getDeliveredNotifications { delivered in
        center.getPendingNotificationRequests { pending in
          let rows = delivered.filter { $0.request.identifier.hasPrefix(prefix) }
                       .map { ["id": String($0.request.identifier.dropFirst(prefix.count)), "state": "delivered"] } +
                     pending.filter { $0.identifier.hasPrefix(prefix) }
                       .map { ["id": String($0.identifier.dropFirst(prefix.count)), "state": "pending"] }
          DispatchQueue.main.async { result(["notifications": rows]) }
        }
      }
    case "notification.cancel":
      guard let id = args["id"] as? String else {
        result(FlutterError(code: "invalid_id", message: "Notification id required", details: nil))
        return
      }
      center.removePendingNotificationRequests(withIdentifiers: [prefix + id])
      center.removeDeliveredNotifications(withIdentifiers: [prefix + id])
      result(["id": id, "cancellationRequested": true])
    case "notification.send":
      center.getNotificationSettings { settings in
        if settings.authorizationStatus == .notDetermined,
           args["requestPermission"] as? Bool == true {
          center.requestAuthorization(options: [.alert, .sound]) { _, error in
            if error != nil {
              DispatchQueue.main.async { result(["deliveryState": "failed", "reason": "authorization_failed"]) }
              return
            }
            center.getNotificationSettings { current in send(args, settings: current, center: center, result: result) }
          }
        } else {
          send(args, settings: settings, center: center, result: result)
        }
      }
    default: result(FlutterMethodNotImplemented)
    }
  }

  private static func status(_ settings: UNNotificationSettings) -> [String: Any] {
    let authorization: String
    switch settings.authorizationStatus {
    case .notDetermined: authorization = "notDetermined"
    case .denied: authorization = "denied"
    case .authorized: authorization = "authorized"
    case .provisional: authorization = "provisional"
    @unknown default: authorization = "unknown"
    }
    return ["supported": true, "permission": authorization,
            "alertsEnabled": settings.alertSetting == .enabled,
            "soundsEnabled": settings.soundSetting == .enabled,
            "deliveryObservation": "OS acceptance is not proof the user saw a banner"]
  }

  private static func send(_ args: [String: Any], settings: UNNotificationSettings,
                           center: UNUserNotificationCenter, result: @escaping FlutterResult) {
    guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
      DispatchQueue.main.async { result(["deliveryState": "blocked", "reason": "system_authorization", "settings": status(settings)]) }
      return
    }
    guard let title = args["title"] as? String, let body = args["body"] as? String,
          let id = args["id"] as? String else {
      DispatchQueue.main.async { result(FlutterError(code: "invalid_notification", message: "id/title/body required", details: nil)) }
      return
    }
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    if args["sound"] as? Bool == true && settings.soundSetting == .enabled { content.sound = .default }
    center.add(UNNotificationRequest(identifier: prefix + id, content: content, trigger: nil)) { error in
      DispatchQueue.main.async {
        result(["id": id, "deliveryState": error == nil ? "accepted" : "failed",
                "reason": error == nil ? "system_manages_presentation" : "system_delivery_failed", "settings": status(settings)])
      }
    }
  }
}

/// Next's window chrome. While the Next shell is on screen the main window
/// has a unified toolbar, so AppKit itself gives the title bar band the
/// 52 pt height of Safari's and centres the traffic lights in it, through
/// resizing, screen and backing changes. The toolbar has no items: Flutter
/// still receives every click in the band and draws the bar. Full screen
/// runs without it, as Classic does, so no toolbar band stays pinned over
/// the content; AppKit keeps a hidden toolbar hidden after leaving full
/// screen, so it is taken off and put back instead. Without Next the window
/// is exactly as Classic configured it. Dart is told where the lights end
/// (0 in full screen, where they are not in the window).
final class NextWindowChrome: NSObject {
  private weak var window: NSWindow?
  private let channel: FlutterMethodChannel
  private let toolbar = NSToolbar(identifier: "nipaplay.next.chrome")
  private var observers: [NSObjectProtocol] = []
  private var classic: (NSWindow.ToolbarStyle, NSTitlebarSeparatorStyle)?

  init(window: NSWindow, messenger: FlutterBinaryMessenger) {
    self.window = window
    channel = FlutterMethodChannel(name: "nipaplay/next_chrome", binaryMessenger: messenger)
    super.init()
    toolbar.allowsUserCustomization = false
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self, call.method == "set", let active = call.arguments as? Bool else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.set(active: active)
      result(self.layout())
    }
  }

  private var fullScreen: Bool { window?.styleMask.contains(.fullScreen) ?? false }

  private func set(active: Bool) {
    guard let window, active != (classic != nil) else { return }
    if active {
      classic = (window.toolbarStyle, window.titlebarSeparatorStyle)
      window.titlebarSeparatorStyle = .none
      window.toolbarStyle = .unified
      if !fullScreen { window.toolbar = toolbar }
      let center = NotificationCenter.default
      observers = [
        NSWindow.willEnterFullScreenNotification, NSWindow.didEnterFullScreenNotification,
        NSWindow.willExitFullScreenNotification, NSWindow.didExitFullScreenNotification,
      ].map { name in
        center.addObserver(forName: name, object: window, queue: .main) { [weak self] note in
          self?.fullScreenChanged(note.name)
        }
      }
    } else if let classic {
      observers.forEach(NotificationCenter.default.removeObserver)
      observers = []
      window.toolbar = nil
      window.toolbarStyle = classic.0
      window.titlebarSeparatorStyle = classic.1
      self.classic = nil
    }
  }

  private func fullScreenChanged(_ name: Notification.Name) {
    if name == NSWindow.willEnterFullScreenNotification { window?.toolbar = nil }
    if name == NSWindow.didExitFullScreenNotification { window?.toolbar = toolbar }
    channel.invokeMethod("layout", arguments: layout())
  }

  private func layout() -> [String: Any] {
    guard !fullScreen, let zoom = window?.standardWindowButton(.zoomButton), !zoom.isHidden,
      let superview = zoom.superview else {
      return ["leading": 0.0, "fullScreen": fullScreen]
    }
    return ["leading": Double(superview.convert(zoom.frame, to: nil).maxX), "fullScreen": false]
  }
}
