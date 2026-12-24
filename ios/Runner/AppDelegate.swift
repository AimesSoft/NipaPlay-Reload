import Flutter
import UIKit
import AVKit
import CryptoKit
import Photos
import Network

/// Next 按需监听系统路径变化；停止监听后不保留后台监视器。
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

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var voiceAudioSession: (AVAudioSession.Category, AVAudioSession.Mode,
                                  AVAudioSession.CategoryOptions, Double)?
  private var fileAssociationChannel: FlutterMethodChannel?
  private var pendingOpenFiles: [String] = []
  private var pendingOpenErrors: [String] = []
  private var lastOpenedFileURL: URL?
  private var lastOpenedFileDate: Date?
  private let fileImportQueue = DispatchQueue(
    label: "com.aimessoft.nipaplay.file-import",
    qos: .userInitiated
  )

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Queued ahead of any file a cold launch delivers, so imports see the
    // migrated copies.
    fileImportQueue.async {
      let (documents, appSupport) = Self.containerDirectories()
      let result = OpenedFiles.migrateLegacyCopies(
        documents: documents,
        applicationSupport: appSupport
      )
      if result.migrated > 0 || result.failed > 0 {
        NSLog(
          "[FileAssociation] Moved %ld opened file(s) to Documents, %ld failed",
          result.migrated,
          result.failed
        )
      }
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  /// The window scene the app runs in. The engine and its channels are created
  /// before the scene has a window, so channels look the scene up per call.
  private static var windowScene: UIWindowScene? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
  }

  /// The Flutter view controller in that scene, for presenting system sheets.
  private static var flutterViewController: FlutterViewController? {
    windowScene?.windows.lazy.compactMap { $0.rootViewController as? FlutterViewController }.first
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    let registrar = engineBridge.applicationRegistrar
    let messenger = registrar.messenger()
    _ = NipaNetworkPathMonitor(messenger: messenger)
    NipaKeychain.register(with: messenger)
    NipaMeshBonjour.register(with: messenger)
    FontFolderPicker.register(with: messenger) { Self.flutterViewController }

    #if DEBUG || NIPAPLAY_NEXT_PROFILE
    let nextDevChannel = FlutterMethodChannel(
      name: "nipaplay/next_dev", binaryMessenger: messenger)
    nextDevChannel.setMethodCallHandler { call, result in
      guard call.method == "thermal" else {
        result(FlutterMethodNotImplemented)
        return
      }
      let state = ProcessInfo.processInfo.thermalState
      let name: String
      switch state {
      case .nominal: name = "nominal"
      case .fair: name = "fair"
      case .serious: name = "serious"
      case .critical: name = "critical"
      @unknown default: name = "unknown"
      }
      result(["available": true, "state": name, "rawValue": state.rawValue])
    }
    #endif

    // Dictation temporarily uses playAndRecord; restore the player's audio
    // category after recording so it does not retain the microphone route.
    let voiceSessionChannel = FlutterMethodChannel(
      name: "nipaplay/voice_audio_session", binaryMessenger: messenger)
    voiceSessionChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(nil); return }
      let session = AVAudioSession.sharedInstance()
      do {
        switch call.method {
        case "begin":
          if self.voiceAudioSession == nil {
            self.voiceAudioSession = (session.category, session.mode,
                                     session.categoryOptions, session.preferredSampleRate)
          }
        case "end":
          if let saved = self.voiceAudioSession {
            self.voiceAudioSession = nil
            // Another audio owner may already have changed the category.
            if session.category == .playAndRecord {
              try session.setCategory(saved.0, mode: saved.1, options: saved.2)
              if saved.3 > 0 { try session.setPreferredSampleRate(saved.3) }
            }
          }
        default:
          result(FlutterMethodNotImplemented)
          return
        }
        result(nil)
      } catch {
        result(FlutterError(code: "voice_audio_session", message: error.localizedDescription, details: nil))
      }
    }

    registrar.register(
      AirPlayRoutePickerFactory(messenger: messenger),
      withId: "nipaplay/airplay_route_picker"
    )

    let deviceProfileChannel = FlutterMethodChannel(
      name: "nipaplay/device_profile",
      binaryMessenger: messenger
    )

    deviceProfileChannel.setMethodCallHandler { call, result in
      guard call.method == "getStartupDeviceProfile" else {
        result(FlutterMethodNotImplemented)
        return
      }

      let bounds = (Self.windowScene?.screen ?? UIScreen.main).bounds
      result([
        "isIPad": UIDevice.current.userInterfaceIdiom == .pad,
        "screenWidthDp": Double(bounds.width),
        "screenHeightDp": Double(bounds.height),
        "smallestScreenWidthDp": Double(min(bounds.width, bounds.height)),
      ])
    }

    let windowTraitsChannel = FlutterMethodChannel(
      name: "nipaplay/window_traits",
      binaryMessenger: messenger
    )

    windowTraitsChannel.setMethodCallHandler { call, result in
      guard call.method == "getWindowTraits" else {
        result(FlutterMethodNotImplemented)
        return
      }
      result(Self.flutterViewController.map { Self.windowTraits(for: $0.view) })
    }

    let fileChannel = FlutterMethodChannel(
      name: "file_association_channel",
      binaryMessenger: messenger
    )
    fileAssociationChannel = fileChannel
    fileChannel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(nil)
        return
      }
      switch call.method {
      case "getOpenFileUri":
        result(self.pendingOpenFiles.isEmpty ? nil : self.pendingOpenFiles.removeFirst())
      case "getOpenFileError":
        result(self.pendingOpenErrors.isEmpty ? nil : self.pendingOpenErrors.removeFirst())
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    let shareChannel = FlutterMethodChannel(
      name: "nipaplay/system_share",
      binaryMessenger: messenger
    )

    shareChannel.setMethodCallHandler { call, result in
      if call.method == "exportFile" {
        guard
          let args = call.arguments as? [String: Any],
          let filePath = args["filePath"] as? String,
          !filePath.isEmpty
        else {
          result(
            FlutterError(
              code: "INVALID_ARGUMENTS",
              message: "A file path is required",
              details: nil
            )
          )
          return
        }

        guard FileManager.default.fileExists(atPath: filePath) else {
          result(
            FlutterError(
              code: "FILE_NOT_FOUND",
              message: "The file to export does not exist",
              details: filePath
            )
          )
          return
        }

        DispatchQueue.main.async {
          guard let controller = Self.flutterViewController else {
            result(
              FlutterError(
                code: "NO_CONTROLLER",
                message: "No view controller is available",
                details: nil
              )
            )
            return
          }

          let picker = UIDocumentPickerViewController(
            forExporting: [URL(fileURLWithPath: filePath)],
            asCopy: true
          )
          controller.present(picker, animated: true) {
            result(true)
          }
        }
        return
      }

      guard call.method == "share" else {
        result(FlutterMethodNotImplemented)
        return
      }

      guard let args = call.arguments as? [String: Any] else {
        result(
          FlutterError(
            code: "INVALID_ARGUMENTS",
            message: "Arguments are required",
            details: nil
          )
        )
        return
      }

      let text = args["text"] as? String
      let urlString = args["url"] as? String
      let filePath = args["filePath"] as? String

      var items: [Any] = []
      if let filePath = filePath, !filePath.isEmpty {
        guard FileManager.default.fileExists(atPath: filePath) else {
          result(
            FlutterError(
              code: "FILE_NOT_FOUND",
              message: "The file to share does not exist",
              details: filePath
            )
          )
          return
        }
        items.append(URL(fileURLWithPath: filePath))
      }
      if let urlString = urlString, let url = URL(string: urlString) {
        items.append(url)
      }
      if let text = text, !text.isEmpty {
        items.append(text)
      }

      if items.isEmpty {
        result(
          FlutterError(
            code: "NO_ITEMS",
            message: "Nothing to share",
            details: nil
          )
        )
        return
      }

      DispatchQueue.main.async {
        guard let controller = Self.flutterViewController else {
          result(
            FlutterError(
              code: "NO_CONTROLLER",
              message: "No view controller is available",
              details: nil
            )
          )
          return
        }
        let activity = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let popover = activity.popoverPresentationController, let view = controller.view {
          popover.sourceView = view
          popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0)
          popover.permittedArrowDirections = []
        }
        controller.present(activity, animated: true)
        result(true)
      }
    }

    let photoChannel = FlutterMethodChannel(
      name: "nipaplay/photo_library",
      binaryMessenger: messenger
    )

    photoChannel.setMethodCallHandler { call, result in
      guard call.method == "saveImage" else {
        result(FlutterMethodNotImplemented)
        return
      }

      guard
        let args = call.arguments as? [String: Any],
        let typedData = args["bytes"] as? FlutterStandardTypedData
      else {
        result(
          FlutterError(
            code: "INVALID_ARGUMENTS",
            message: "Image bytes are required",
            details: nil
          )
        )
        return
      }

      let data = typedData.data
      guard let image = UIImage(data: data) else {
        result(
          FlutterError(
            code: "INVALID_IMAGE",
            message: "Unable to decode image bytes",
            details: nil
          )
        )
        return
      }

      let saveBlock = {
        PHPhotoLibrary.shared().performChanges({
          PHAssetChangeRequest.creationRequestForAsset(from: image)
        }) { success, error in
          DispatchQueue.main.async {
            if success {
              result(true)
            } else {
              result(
                FlutterError(
                  code: "SAVE_FAILED",
                  message: error?.localizedDescription ?? "Failed to save image",
                  details: nil
                )
              )
            }
          }
        }
      }

      let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
      if status == .authorized {
        saveBlock()
        return
      }

      PHPhotoLibrary.requestAuthorization(for: .addOnly) { newStatus in
        DispatchQueue.main.async {
          if newStatus == .authorized {
            saveBlock()
          } else {
            result(
              FlutterError(
                code: "PERMISSION_DENIED",
                message: "Photo library permission denied",
                details: nil
              )
            )
          }
        }
      }
    }
  }

  /// Reports where iPhone Duo places toolbars and tab bars
  /// (`UITraitCollection.verticalBarEdge`), the occluded areas custom bars must
  /// avoid (`UIView.reservedRegions`), both iOS 27.1, and the horizontal size
  /// class. The iOS 27.1 APIs are read dynamically so the project still builds
  /// with SDKs that predate them.
  static func windowTraits(for view: UIView) -> [String: Any] {
    let traits = view.traitCollection
    var edge = 0
    if traits.responds(to: NSSelectorFromString("verticalBarEdge")) {
      edge = (traits.value(forKey: "verticalBarEdge") as? NSNumber)?.intValue ?? 0
    }
    return [
      "verticalBarEdge": edge,
      "isRightToLeft": traits.layoutDirection == .rightToLeft,
      "occlusions": occlusionRegionFrames(in: view).map {
        [Double($0.minX), Double($0.minY), Double($0.width), Double($0.height)]
      },
      "horizontalSizeClass": traits.horizontalSizeClass.rawValue,
    ]
  }

  /// Active occlusion regions, such as the outer camera and the status bar
  /// column, in the view's coordinate space.
  private static func occlusionRegionFrames(in view: UIView) -> [CGRect] {
    let kindSelector = NSSelectorFromString("occlusionRegionKind")
    let regionsSelector = NSSelectorFromString("reservedRegionsOfKind:")
    guard
      let kindClass = NSClassFromString("UIViewReservedRegionKind") as AnyObject?,
      kindClass.responds(to: kindSelector),
      view.responds(to: regionsSelector),
      let kind = kindClass.perform(kindSelector)?.takeUnretainedValue(),
      let regions = view.perform(regionsSelector, with: kind)?
        .takeUnretainedValue() as? [NSObject]
    else {
      return []
    }
    return regions.compactMap { region in
      guard (region.value(forKey: "active") as? Bool) == true else { return nil }
      return (region.value(forKey: "frame") as? NSValue)?.cgRectValue
    }
  }

  func receiveFileURL(_ url: URL) {
    let videoExtensions: Set<String> = [
      "mp4", "mkv", "avi", "mov", "webm", "wmv", "m4v", "3gp", "flv", "ts", "m2ts"
    ]
    guard videoExtensions.contains(url.pathExtension.lowercased()) else { return }

    // Ignore the same URL delivered twice in quick succession.
    let now = Date()
    if lastOpenedFileURL == url,
       let previous = lastOpenedFileDate,
       now.timeIntervalSince(previous) < 2 {
      return
    }
    lastOpenedFileURL = url
    lastOpenedFileDate = now

    fileImportQueue.async { [weak self] in
      do {
        let filePath = try Self.prepareOpenedFile(url)
        DispatchQueue.main.async {
          self?.pendingOpenFiles.append(filePath)
          self?.fileAssociationChannel?.invokeMethod("onOpenFileUri", arguments: nil)
        }
      } catch {
        NSLog("[FileAssociation] Failed to open %@: %@", url.lastPathComponent, String(describing: error))
        DispatchQueue.main.async {
          self?.pendingOpenErrors.append("无法打开文件：\(url.lastPathComponent)（\(error.localizedDescription)）")
          self?.fileAssociationChannel?.invokeMethod("onOpenFileError", arguments: nil)
        }
      }
    }
  }

  private static func containerDirectories() -> (documents: URL, applicationSupport: URL) {
    func resolved(_ directory: FileManager.SearchPathDirectory) -> URL {
      FileManager.default.urls(for: directory, in: .userDomainMask)[0]
        .resolvingSymlinksInPath().standardizedFileURL
    }
    return (resolved(.documentDirectory), resolved(.applicationSupportDirectory))
  }

  private static func prepareOpenedFile(_ url: URL) throws -> String {
    let fileManager = FileManager.default
    let source = url.resolvingSymlinksInPath().standardizedFileURL
    let (documents, appSupport) = containerDirectories()

    // Files may hand back a document already inside NipaPlay's container,
    // including a copy in Documents/Opened Files.
    if source.path.hasPrefix(documents.path + "/") ||
       source.path.hasPrefix(appSupport.path + "/") {
      guard fileManager.fileExists(atPath: source.path) else {
        throw CocoaError(.fileNoSuchFile)
      }
      return source.path
    }

    // External providers need security-scoped access while the file is read.
    // Keep a local copy because playback and watch history outlive this callback.
    let hasScope = url.startAccessingSecurityScopedResource()
    defer { if hasScope { url.stopAccessingSecurityScopedResource() } }

    var coordinationError: NSError?
    var importError: Error?
    var importedPath: String?
    let coordinator = NSFileCoordinator(filePresenter: nil)
    coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
      do {
        importedPath = try OpenedFiles.importCopy(
          of: readURL,
          source: source,
          documents: documents,
          applicationSupport: appSupport
        )
      } catch {
        importError = error
      }
    }

    if let error = importError ?? coordinationError { throw error }
    guard let importedPath = importedPath else {
      throw CocoaError(.fileReadUnknown)
    }
    return importedPath
  }
}

/// Local copies of videos opened from other apps ("Open in NipaPlay").
///
/// A copy lives in `Documents/Opened Files/<hash>/<name>`, which the Files app
/// lists under NipaPlay, so users can delete it there. Builds before #1168 kept
/// copies in `Library/Application Support/Opened Files`, which nothing shows
/// or cleans up; `migrateLegacyCopies` moves them over.
enum OpenedFiles {
  static let folderName = "Opened Files"

  /// Suffix of the temporary link the migration renames over an old copy.
  private static let pendingLinkSuffix = ".opened-file-link"

  /// Copies `readURL`, the coordinated read of `source`, into Documents and
  /// returns the path to hand to Dart. A copy whose size and modification date
  /// still match the source is reused.
  static func importCopy(
    of readURL: URL,
    source: URL,
    documents: URL,
    applicationSupport: URL
  ) throws -> String {
    let fileManager = FileManager.default
    let key = SHA256.hash(data: Data(source.absoluteString.utf8))
      .map { String(format: "%02x", $0) }.joined()
    let directory = try copyDirectory(in: documents, key: key)
    let destination = directory.appendingPathComponent(source.lastPathComponent)
    let legacy = applicationSupport
      .appendingPathComponent(folderName, isDirectory: true)
      .appendingPathComponent(key, isDirectory: true)
      .appendingPathComponent(source.lastPathComponent)

    let sourceAttributes = try fileManager.attributesOfItem(atPath: readURL.path)
    let existingAttributes = try? fileManager.attributesOfItem(atPath: destination.path)
    let sourceSize = sourceAttributes[.size] as? NSNumber
    let sourceDate = sourceAttributes[.modificationDate] as? Date
    let existingSize = existingAttributes?[.size] as? NSNumber
    let existingDate = existingAttributes?[.modificationDate] as? Date
    if sourceSize != nil && sourceSize == existingSize &&
       sourceDate != nil && sourceDate == existingDate {
      return handedOutPath(for: destination, legacy: legacy)
    }

    let temporary = directory.appendingPathComponent(UUID().uuidString + ".tmp")
    defer { try? fileManager.removeItem(at: temporary) }
    try fileManager.copyItem(at: readURL, to: temporary)
    if fileManager.fileExists(atPath: destination.path) {
      _ = try fileManager.replaceItemAt(destination, withItemAt: temporary)
    } else {
      try fileManager.moveItem(at: temporary, to: destination)
    }
    if let sourceDate = sourceDate {
      try fileManager.setAttributes([.modificationDate: sourceDate], ofItemAtPath: destination.path)
    }
    return handedOutPath(for: destination, legacy: legacy)
  }

  /// Moves copies made before #1168 from `Application Support/Opened Files`
  /// to `Documents/Opened Files` and leaves a relative symbolic link at each
  /// old file path, so watch history, resume positions and danmaku matches
  /// keyed by those paths still open the same file. The links are relative so
  /// they survive iOS moving the app container on updates.
  ///
  /// Each file is hard-linked into Documents, then its old path is atomically
  /// replaced by the symbolic link: the old path never stops resolving and no
  /// video data is copied. A rerun finishes an interrupted one: links are
  /// skipped, a hard link already in place is reused and a leftover temporary
  /// link is removed. A file that fails stays where it is and is retried on the
  /// next launch. If Documents already holds a different copy under that name,
  /// the one with the later modification date (then the larger) is kept.
  @discardableResult
  static func migrateLegacyCopies(
    documents: URL,
    applicationSupport: URL
  ) -> (migrated: Int, failed: Int) {
    let fileManager = FileManager.default
    let legacyRoot = applicationSupport.appendingPathComponent(folderName, isDirectory: true)
    guard let keys = try? fileManager.contentsOfDirectory(atPath: legacyRoot.path) else {
      return (0, 0)
    }

    var migrated = 0
    var failed = 0
    for key in keys {
      let legacyDirectory = legacyRoot.appendingPathComponent(key, isDirectory: true)
      guard
        fileType(of: legacyDirectory) == .typeDirectory,
        let names = try? fileManager.contentsOfDirectory(atPath: legacyDirectory.path)
      else { continue }

      for name in names {
        let legacy = legacyDirectory.appendingPathComponent(name)
        switch fileType(of: legacy) {
        case .typeRegular? where isAbandonedCopy(name):
          // A copy an older build was making when it was stopped: never a
          // whole video, and nothing hands its path out.
          try? fileManager.removeItem(at: legacy)
        case .typeRegular?:
          do {
            let directory = try copyDirectory(in: documents, key: key)
            try migrate(legacy, to: directory.appendingPathComponent(name))
            migrated += 1
          } catch {
            failed += 1
            NSLog(
              "[FileAssociation] Failed to move %@ to Documents: %@",
              name,
              String(describing: error)
            )
          }
        case .typeSymbolicLink? where name.hasSuffix(pendingLinkSuffix):
          try? fileManager.removeItem(at: legacy)
        default:
          // Already migrated, or nothing this code wrote.
          continue
        }
      }
    }
    return (migrated, failed)
  }

  /// Replaces the regular file at `legacy` with a link to `destination`,
  /// keeping the newer copy if both exist.
  private static func migrate(_ legacy: URL, to destination: URL) throws {
    let fileManager = FileManager.default
    if let existing = try? fileManager.attributesOfItem(atPath: destination.path) {
      guard existing[.type] as? FileAttributeType == .typeRegular else {
        throw CocoaError(.fileWriteFileExists)
      }
      let old = try fileManager.attributesOfItem(atPath: legacy.path)
      if !isSameFile(old, existing) && rank(of: old) > rank(of: existing) {
        // Swap the two names atomically so the newer copy ends up in
        // Documents and the old path still holds a complete file.
        guard renamex_np(legacy.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
          throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
      }
    } else {
      try fileManager.linkItem(at: legacy, to: destination)
    }

    let directory = legacy.deletingLastPathComponent()
    let link = directory.appendingPathComponent(".\(UUID().uuidString)\(pendingLinkSuffix)")
    try fileManager.createSymbolicLink(
      atPath: link.path,
      withDestinationPath: relativePath(from: directory, to: destination)
    )
    guard link.resolvingSymlinksInPath().path == destination.resolvingSymlinksInPath().path else {
      try? fileManager.removeItem(at: link)
      throw CocoaError(.fileReadUnknown)
    }
    guard rename(link.path, legacy.path) == 0 else {
      let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      try? fileManager.removeItem(at: link)
      throw error
    }
  }

  /// Watch history, resume positions and danmaku matches made before #1168
  /// are keyed by the legacy path. While the migration's link there still
  /// leads to `destination`, keep handing that path out.
  private static func handedOutPath(for destination: URL, legacy: URL) -> String {
    guard
      fileType(of: legacy) == .typeSymbolicLink,
      legacy.resolvingSymlinksInPath().path == destination.resolvingSymlinksInPath().path
    else {
      return destination.path
    }
    return legacy.path
  }

  private static func copyDirectory(in documents: URL, key: String) throws -> URL {
    var directory = documents
      .appendingPathComponent(folderName, isDirectory: true)
      .appendingPathComponent(key, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var resourceValues = URLResourceValues()
    resourceValues.isExcludedFromBackup = true
    try directory.setResourceValues(resourceValues)
    return directory
  }

  /// `<UUID>.tmp`, the name `importCopy` copies under before renaming.
  private static func isAbandonedCopy(_ name: String) -> Bool {
    name.hasSuffix(".tmp") && UUID(uuidString: String(name.dropLast(4))) != nil
  }

  /// The type of the item itself, without following a symbolic link.
  private static func fileType(of url: URL) -> FileAttributeType? {
    (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
  }

  private static func isSameFile(_ a: [FileAttributeKey: Any], _ b: [FileAttributeKey: Any]) -> Bool {
    guard
      let fileA = a[.systemFileNumber] as? NSNumber, let fileB = b[.systemFileNumber] as? NSNumber,
      let deviceA = a[.systemNumber] as? NSNumber, let deviceB = b[.systemNumber] as? NSNumber
    else {
      return false
    }
    return fileA == fileB && deviceA == deviceB
  }

  private static func rank(of attributes: [FileAttributeKey: Any]) -> (Date, Int64) {
    (
      attributes[.modificationDate] as? Date ?? .distantPast,
      (attributes[.size] as? NSNumber)?.int64Value ?? 0
    )
  }

  private static func relativePath(from directory: URL, to target: URL) -> String {
    let from = directory.resolvingSymlinksInPath().standardizedFileURL.pathComponents
    let to = target.resolvingSymlinksInPath().standardizedFileURL.pathComponents
    var common = 0
    while common < from.count, common < to.count, from[common] == to[common] {
      common += 1
    }
    let up = Array(repeating: "..", count: from.count - common)
    return (up + to[common...]).joined(separator: "/")
  }
}
