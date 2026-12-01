import Cocoa
import Darwin
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  private static var sqlitePreloaded = false

  /// Pins `sqlite3.framework` into `dyld`'s global image table with
  /// `RTLD_GLOBAL | RTLD_NODELETE` and invokes `sqlite3_initialize()` before
  /// Dart isolates resolve `@Native` sqlite3 symbols, preventing duplicate
  /// image loads where `sqlite3GlobalConfig.mutex.xMutexEnter` is NULL (`0x0`).
  static func preloadSqliteFramework() {
    guard !sqlitePreloaded else { return }
    sqlitePreloaded = true

    let flags = RTLD_NOW | RTLD_GLOBAL | RTLD_NODELETE
    var handle = dlopen("@rpath/sqlite3.framework/sqlite3", flags)
    if handle == nil, let fwPath = Bundle.main.privateFrameworksPath {
      let fullPath = (fwPath as NSString).appendingPathComponent("sqlite3.framework/sqlite3")
      handle = dlopen(fullPath, flags)
    }
    guard let lib = handle, let sym = dlsym(lib, "sqlite3_initialize") else {
      return
    }
    typealias SqliteInitFn = @convention(c) () -> Int32
    let initFn = unsafeBitCast(sym, to: SqliteInitFn.self)
    _ = initFn()
  }

  override func applicationWillFinishLaunching(_ notification: Notification) {
    Self.preloadSqliteFramework()
    super.applicationWillFinishLaunching(notification)
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
