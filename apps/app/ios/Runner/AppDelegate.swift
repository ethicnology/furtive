import Flutter
import UIKit

// Dart calls this at startup to exclude Documents and Library/Application
// Support from iCloud/iTunes backups. Marking the directories excludes their
// current and future contents, matching Android's app-wide backup opt-out.
private let backupExclusionChannel = "app.furtive/backup_exclusion"

@main
@objc class AppDelegate: FlutterAppDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)

    if let controller = window?.rootViewController as? FlutterViewController {
      let channel = FlutterMethodChannel(
        name: backupExclusionChannel,
        binaryMessenger: controller.binaryMessenger
      )
      channel.setMethodCallHandler { call, result in
        switch call.method {
        case "excludeFromBackup":
          guard let paths = call.arguments as? [String] else {
            result(FlutterError(code: "bad_args", message: "expected a list of paths", details: nil))
            return
          }
          result(AppDelegate.excludeFromBackup(paths))
        default:
          result(FlutterMethodNotImplemented)
        }
      }
    }

    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  // Sets NSURLIsExcludedFromBackupKey on existing files or directories.
  // Returns the paths it actually flagged for diagnostics on the Dart side.
  private static func excludeFromBackup(_ paths: [String]) -> [String] {
    var flagged: [String] = []
    for path in paths {
      guard FileManager.default.fileExists(atPath: path) else {
        NSLog("Backup exclusion skipped; path does not exist: %@", path)
        continue
      }
      var url = URL(fileURLWithPath: path)
      var resourceValues = URLResourceValues()
      resourceValues.isExcludedFromBackup = true
      do {
        try url.setResourceValues(resourceValues)
        flagged.append(path)
      } catch {
        NSLog("Backup exclusion failed for %@: %@", path, error.localizedDescription)
      }
    }
    return flagged
  }
}
