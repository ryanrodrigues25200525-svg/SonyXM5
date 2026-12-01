import CoreAudio
import SonyMDR
import SwiftUI

@MainActor let sharedStore = HeadphoneStore()

@main
struct SonyXM5App: App {
 @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

 var body: some Scene {
  MenuBarExtra {
   ContentView(store: sharedStore)
  } label: {
   Image(systemName: menuBarSymbol)
  }
  .menuBarExtraStyle(.window)
 }

 private var menuBarSymbol: String {
  switch sharedStore.status {
  case .ready:
   sharedStore.state.noise.enabled
    ? (sharedStore.state.noise.mode == .ambient ? "ear" : "headphones")
    : "headphones"
  case .connecting:
   "hourglass"
  case .poweredOff:
   "power"
  default:
   "headphones"
  }
 }
}

/// The app is a menu-bar extra. `-showWindow` opens the same panel as a normal window, which is
/// what the UI tests and screenshots drive.
final class AppDelegate: NSObject, NSApplicationDelegate {
 private var window: NSWindow?

 func applicationDidFinishLaunching(_ notification: Notification) {
  #if DEBUG
   if let path = Self.value(of: "-snapshot", in: ProcessInfo.processInfo.arguments) {
    let size = Self.requestedWindowSize() ?? NSSize(width: Studio.panelWidth, height: Studio.panelHeight)
    let appearance = Self.value(of: "-appearance", in: ProcessInfo.processInfo.arguments)
    let tab = Self.snapshotTab(Self.value(of: "-tab", in: ProcessInfo.processInfo.arguments))
    let scenario = Self.value(of: "-scenario", in: ProcessInfo.processInfo.arguments) ?? "ambient"
    Task { @MainActor in
     await SnapshotMode.run(
      path: path, size: size, appearance: appearance, tab: tab, scenario: scenario)
    }
    return
   }
  #endif

  if ProcessInfo.processInfo.arguments.contains("-spatialTest") {
   runSpatialTest()
   return
  }

  if let mode = Self.requestedNoiseMode() {
   Task { @MainActor in
    await sharedStore.connect()
    sharedStore.setNoise(mode)
    try? await Task.sleep(for: .milliseconds(1500))
    let noise = sharedStore.state.noise
    print("noise enabled=\(noise.enabled) mode=\(noise.mode) level=\(noise.ambientLevel)")
    exit(0)
   }
   return
  }

  // `-appearance light|dark` pins the panel's appearance so screenshots cover both schemes
  // without touching the system setting.
  if let style = Self.value(of: "-appearance", in: ProcessInfo.processInfo.arguments) {
   NSApp.appearance = NSAppearance(named: style == "light" ? .aqua : .darkAqua)
  }

  let wantsWindow = ProcessInfo.processInfo.arguments.contains("-showWindow")

  Task { await sharedStore.connect() }

  guard wantsWindow else { return }
  NSApp.setActivationPolicy(.regular)
  let host = NSHostingController(rootView: ContentView(store: sharedStore, resizable: true))
  let window = NSWindow(contentViewController: host)
  window.title = "Sony XM5"
  window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
  window.contentMinSize = NSSize(width: Studio.panelWidth, height: 520)
  window.setContentSize(Self.requestedWindowSize() ?? NSSize(width: Studio.panelWidth, height: Studio.panelHeight))
  window.center()
  window.makeKeyAndOrderFront(nil)
  window.isReleasedWhenClosed = false
  self.window = window
  NSApp.activate(ignoringOtherApps: true)
 }

 func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
  false
 }

 func applicationWillTerminate(_ notification: Notification) {
  sharedStore.spatial.stop()
 }

 /// Headless check of the spatial pipeline: capture a running mix for ten seconds and log the
 /// measured input level, so capture can be verified without ears on the hardware.
 private func runSpatialTest() {
  let log = "/tmp/spatial.log"
  try? "start\n".write(toFile: log, atomically: true, encoding: .utf8)
  Task { @MainActor in
   let spatial = SpatialAudio()
   let args = ProcessInfo.processInfo.arguments
   if args.contains("-plainRender") { spatial.plainRender = true }
   if let raw = Self.value(of: "-width", in: args), let value = Double(raw) {
    spatial.width = value
   }
   if let dump = Self.value(of: "-dumpOut", in: args) {
    spatial.dumpURL = URL(fileURLWithPath: dump)
   }
   if let dump = Self.value(of: "-dumpCapture", in: args) {
    spatial.captureDumpURL = URL(fileURLWithPath: dump)
   }
   if let index = args.firstIndex(of: "-tapMute"),
    index + 1 < args.count,
    let raw = Int32(args[index + 1]),
    let behavior = CATapMuteBehavior(rawValue: Int(raw))
   {
    spatial.muteBehavior = behavior
   }
   spatial.start()
   if let failure = spatial.failure { Self.append("\(failure)\n", to: log) }
   var peak = 0.0
   for _ in 0..<80 {
    try? await Task.sleep(for: .milliseconds(125))
    peak = max(peak, spatial.level)
   }
   let diag = spatial.diagnostics
   Self.append(
    "peak=\(String(format: "%.4f", peak)) width=\(spatial.width) on=\(spatial.isOn) \(diag)\n",
    to: log)
   spatial.stop()
   Self.append("done\n", to: log)
   exit(0)
  }
 }

 /// `-noiseMode off|nc|ambient` drives the noise control's action headlessly.
 static func requestedNoiseMode() -> NoiseMode?? {
  let args = ProcessInfo.processInfo.arguments
  guard let index = args.firstIndex(of: "-noiseMode"), index + 1 < args.count else { return nil }
  switch args[index + 1] {
  case "off": return .some(nil)
  case "nc": return .some(.noiseCancelling)
  case "ambient": return .some(.ambient)
  default: return nil
  }
 }

 /// `-windowSize 760x900` drives the resize checks without needing UI automation.
 static func requestedWindowSize() -> NSSize? {
  let args = ProcessInfo.processInfo.arguments
  guard let index = args.firstIndex(of: "-windowSize"), index + 1 < args.count else { return nil }
  let parts = args[index + 1].lowercased().split(separator: "x")
  guard parts.count == 2, let width = Double(parts[0]), let height = Double(parts[1]) else {
   return nil
  }
  return NSSize(width: width, height: height)
 }

 /// `-tab listen|headset` selects the snapshot tab; legacy `sound`/`controls`/`spatial` map forward.
 static func snapshotTab(_ raw: String?) -> ConsoleTab {
  switch (raw ?? "listen").lowercased() {
  case "headset", "controls":
   return .headset
  case "spatial", "sound":
   return .listen
  default:
   return ConsoleTab(rawValue: (raw ?? "listen").lowercased()) ?? .listen
  }
 }

 private static func value(of flag: String, in args: [String]) -> String? {
  guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return nil }
  return args[index + 1]
 }

 private static func append(_ text: String, to path: String) {
  guard let handle = FileHandle(forWritingAtPath: path) else { return }
  handle.seekToEndOfFile()
  handle.write(Data(text.utf8))
  try? handle.close()
 }
}
