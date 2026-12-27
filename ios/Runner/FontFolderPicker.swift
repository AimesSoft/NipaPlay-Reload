import Flutter
import UIKit
import UniformTypeIdentifiers

/// Keep the selected directory accessible only while Dart copies its fonts.
/// A folder opened "as copy" could otherwise duplicate the whole directory.
final class FontFolderPicker: NSObject, UIDocumentPickerDelegate {
  private var pending: FlutterResult?
  private var scopedURL: URL?

  static func register(
    with messenger: FlutterBinaryMessenger,
    presenter: @escaping () -> UIViewController?
  ) {
    let picker = FontFolderPicker()
    let channel = FlutterMethodChannel(name: "nipaplay/font_folder", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "pick":
        picker.open(from: presenter(), result: result)
      case "release":
        picker.releaseFolder()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func open(from presenter: UIViewController?, result: @escaping FlutterResult) {
    guard pending == nil, scopedURL == nil else {
      result(FlutterError(code: "busy", message: "A folder is already open", details: nil))
      return
    }
    guard let presenter, presenter.viewIfLoaded?.window != nil,
          presenter.presentedViewController == nil, !presenter.isBeingDismissed else {
      result(FlutterError(code: "unavailable", message: "No presenter available", details: nil))
      return
    }
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
    picker.delegate = self
    pending = result
    presenter.present(picker, animated: true)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let result = pending else { return }
    pending = nil
    guard let url = urls.first, url.isFileURL else {
      result(nil)
      return
    }
    // URLs inside the app container can be read without a security scope.
    if url.startAccessingSecurityScopedResource() { scopedURL = url }
    result(url.path)
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    let result = pending
    pending = nil
    result?(nil)
  }

  private func releaseFolder() {
    scopedURL?.stopAccessingSecurityScopedResource()
    scopedURL = nil
  }

  deinit { releaseFolder() }
}
