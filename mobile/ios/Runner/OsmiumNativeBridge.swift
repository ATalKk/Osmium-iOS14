import AVFoundation
import CoreMedia
import CoreVideo
import Flutter
import QuartzCore
import UIKit
import UniformTypeIdentifiers
import UserNotifications


final class OsmiumNativeBridge: NSObject, FlutterStreamHandler, FlutterSceneLifeCycleDelegate {
  private let inputEvents = OsmiumInputEvents()
  private var video: OsmiumDirectVideoRenderer?
  private var linkSink: FlutterEventSink?
  private var pendingLink: String?
  private var lastWrite: (stamp: Data, revision: Int)?
  private var deferredClear: Data?
  private let remoteClipboardMarker = "org.osmium.clipboard.remote"

  init(registrar: FlutterPluginRegistrar) {
    super.init()
    NotificationCenter.default.addObserver(self, selector: #selector(clearIfDisconnected),
        name: UIApplication.didBecomeActiveNotification, object: nil)

    let messenger = registrar.messenger()
    FlutterMethodChannel(name: "com.osmium.mobile/native", binaryMessenger: messenger)
      .setMethodCallHandler { [weak self] call, result in
        guard let self else { result(FlutterMethodNotImplemented); return }
        self.handle(call, result: result)
      }
    FlutterEventChannel(name: "com.osmium.mobile/deep_links", binaryMessenger: messenger)
      .setStreamHandler(self)
    FlutterEventChannel(name: "com.osmium.mobile/input_events", binaryMessenger: messenger)
      .setStreamHandler(inputEvents)
    registrar.addSceneDelegate(self)
  }

  func scene(
    _ scene: UIScene, willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions?
  ) -> Bool {
    inputEvents.bridge.scene = scene as? UIWindowScene
    return self.scene(scene, openURLContexts: connectionOptions?.urlContexts ?? [])
  }

  func sceneDidBecomeActive(_ scene: UIScene) {
    inputEvents.bridge.scene = scene as? UIWindowScene
    inputEvents.bridge.setForeground(true)
    video?.setForeground(true)
  }

  func sceneWillResignActive(_ scene: UIScene) {
    inputEvents.bridge.setForeground(false)
    video?.setForeground(false)
  }

  func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) -> Bool {
    let links = contexts.map(\.url).filter { $0.scheme?.lowercased() == "osmium" }
    for url in links { receiveLink(url) }
    return !links.isEmpty
  }

  private func receiveLink(_ url: URL) {
    if let linkSink {
      linkSink(url.absoluteString)
    } else {
      pendingLink = url.absoluteString
    }
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    linkSink = events
    if let pendingLink {
      self.pendingLink = nil
      events(pendingLink)
    }
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    linkSink = nil
    return nil
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "clipboardSourceConnected":
      if deferredClear == (args?["sourceUuid"] as? FlutterStandardTypedData)?.data { deferredClear = nil }
      result(nil)
    case "clearSessionClipboard":
      if let id = (args?["sourceUuid"] as? FlutterStandardTypedData)?.data, id.count == 16,
         lastWrite?.stamp.subdata(in: 8..<24) == id {
        deferredClear = id
        clearIfDisconnected()
      }
      result(nil)
    case "clipboardRevision":
      result(canAccessClipboard ? UIPasteboard.general.changeCount : nil)
    case "readLocalClipboardContent":
      readClipboardContent(args, result: result)
    case "writeRemoteClipboardContent":
      result(writeClipboardContent(args))
    case "cancelPendingClipboardWrite":
      // Clipboard writes finish synchronously in the platform channel handler.
      result(nil)
    case "createSurface":
      video?.close()
      video = nil
      let renderer = OsmiumDirectVideoRenderer { [weak self] in
        self?.hostWindowAndRootView()
      }
      guard renderer.surfaceId > 0 else {
        renderer.close()
        result(FlutterError(code: "texture", message: "无法创建视频渲染层", details: nil))
        return
      }
      video = renderer
      try? configureAudio(microphone: false)
      result([
        "textureId": renderer.syntheticTextureId,
        "surfaceHandleId": renderer.surfaceId,
        "directLayer": true,
      ])
    case "setDirectVideoLayout":
      if let renderer = video {
        let clipX = (args?["clipX"] as? NSNumber)?.doubleValue ?? 0
        let clipY = (args?["clipY"] as? NSNumber)?.doubleValue ?? 0
        let clipW = (args?["clipW"] as? NSNumber)?.doubleValue ?? 0
        let clipH = (args?["clipH"] as? NSNumber)?.doubleValue ?? 0
        let vidX = (args?["videoX"] as? NSNumber)?.doubleValue ?? 0
        let vidY = (args?["videoY"] as? NSNumber)?.doubleValue ?? 0
        let vidW = (args?["videoW"] as? NSNumber)?.doubleValue ?? 0
        let vidH = (args?["videoH"] as? NSNumber)?.doubleValue ?? 0
        let visible = (args?["visible"] as? Bool) == true
        renderer.setLayout(
          clipRect: CGRect(x: clipX, y: clipY, width: clipW, height: clipH),
          videoRect: CGRect(x: vidX, y: vidY, width: vidW, height: vidH),
          visible: visible
        )
      }
      result(nil)
    case "rebindSurface":
      result(video?.rebindSurface() ?? 0)
    case "destroySurface":
      guard let id = args?["textureId"] as? Int64, video?.syntheticTextureId == id else {
        result(nil)
        return
      }
      _ = inputEvents.bridge.setPointerCapture(false)
      inputEvents.bridge.setKeyboardCapture(false)
      video?.close()
      video = nil
      try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
      result(nil)
    case "setPointerCapture":
      result(inputEvents.bridge.setPointerCapture(args?["enabled"] as? Bool == true))
    case "setPhysicalKeyboardCapture":
      inputEvents.bridge.setKeyboardCapture(args?["enabled"] as? Bool == true)
      result(nil)
    case "setGamepadRumble":
      inputEvents.bridge.setRumble(left: args?["left"] as? Int ?? 0, right: args?["right"] as? Int ?? 0)
      result(nil)
    case "setMicrophoneAudioSession":
      let enabled = args?["enabled"] as? Bool == true
      guard video != nil else { result(false); return }
      do {
        try configureAudio(microphone: enabled)
        result(true)
      } catch {
        result(false)
      }
    case "getDeviceBrandModel":
      result(UIDevice.current.model)
    case "shareSessionDebugLog":
      result((args?["name"] as? String).map(shareSessionDebugLog) ?? false)
    case "dismissMessageNotification":
      if let args = call.arguments as? [String: Any], let id = args["id"] as? NSNumber {
        let center = UNUserNotificationCenter.current()
        let identifiers = ["osmium.message.\(id)"]
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
      }
      result(nil)
    case "postMessageNotification":
      if let arguments = call.arguments as? [String: Any],
          let id = arguments["id"] as? NSNumber,
          let title = arguments["title"] as? String,
          let preview = arguments["preview"] as? String {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert]) { granted, _ in
          guard granted else { return }
          let content = UNMutableNotificationContent()
          content.title = title
          content.body = preview
          center.add(UNNotificationRequest(identifier: "osmium.message.\(id)", content: content, trigger: nil))
        }
      }
      result(nil)
    case "getAppVersionCode":
      let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
      result(build.flatMap { Int($0) })
    case "getAppBuildInfo":
      let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
      let commit = String(cString: OsmiumMobile_GetBuildCommit())
      result(version.map { ["version": $0, "gitCommitHash": commit] })
    case "getDisplayPixelSize":
      let display = displaySize()
      result(display.map { ["width": $0.width, "height": $0.height] })
    case "getDisplayMetrics":
      guard let display = displaySize() else { result(nil); return }
      result([
        "widthPx": display.width, "heightPx": display.height,
        "density": Double(display.screen.nativeScale),
        "refreshRate": display.screen.maximumFramesPerSecond,
        "isPortrait": display.isPortrait
      ])
    case "compressAvatar":
      let bytes = args?["bytes"] as? FlutterStandardTypedData
      result(bytes.flatMap { compressAvatar($0.data) })
    case "getInitialDeepLink":
      let link = pendingLink
      pendingLink = nil
      result(link)
    case "openExternalUrl":
      guard let raw = args?["url"] as? String, let url = URL(string: raw),
            let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme) else {
        result(false)
        return
      }
      UIApplication.shared.open(url, options: [:]) { opened in result(opened) }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func hostWindowAndRootView() -> (UIWindow, FlutterViewController?, UIView)? {
    let scene = inputEvents.bridge.scene ?? UIApplication.shared.connectedScenes
      .compactMap({ $0 as? UIWindowScene }).first
    let window = scene?.windows.first(where: \.isKeyWindow)
      ?? scene?.windows.first
      ?? UIApplication.shared.windows.first(where: \.isKeyWindow)
    guard let window, let vc = window.rootViewController, let rootView = vc.view else { return nil }
    return (window, vc as? FlutterViewController, rootView)
  }

  private func displaySize() -> (screen: UIScreen, width: Int, height: Int, isPortrait: Bool)? {
    guard let scene = inputEvents.bridge.scene ?? UIApplication.shared.connectedScenes
      .compactMap({ $0 as? UIWindowScene }).first else { return nil }
    let screen = scene.screen
    let nativeSize = screen.nativeBounds.size
    let isPortrait = !scene.interfaceOrientation.isLandscape
    let shortEdge = Int(min(nativeSize.width, nativeSize.height))
    let longEdge = Int(max(nativeSize.width, nativeSize.height))
    return (screen, isPortrait ? shortEdge : longEdge, isPortrait ? longEdge : shortEdge, isPortrait)
  }

  private var canAccessClipboard: Bool {
    if let scene = inputEvents.bridge.scene {
      return scene.activationState == .foregroundActive
    }
    return UIApplication.shared.applicationState == .active
  }

  private func clipboardLimit(_ args: [String: Any]?) -> Int {
    min(NativeClipboardFormat.maxBytes, max(1, args?["maxBytes"] as? Int ?? NativeClipboardFormat.maxBytes))
  }

  @objc private func clearIfDisconnected() {
    guard let source = deferredClear, canAccessClipboard else { return }
    deferredClear = nil
    guard let lastWrite, lastWrite.stamp.subdata(in: 8..<24) == source else { return }
    let board = UIPasteboard.general
    if board.changeCount == lastWrite.revision,
       board.data(forPasteboardType: remoteClipboardMarker) == lastWrite.stamp,
       board.changeCount == lastWrite.revision { board.items = [] }
    self.lastWrite = nil
  }

  private func readClipboardContent(_ args: [String: Any]?, result: @escaping FlutterResult) {
    guard canAccessClipboard else { result(nil); return }
    let board = UIPasteboard.general
    let revision = board.changeCount
    if let expected = args?["expectedRevision"] as? Int, expected != revision {
      result(nil)
      return
    }
    guard board.numberOfItems == 1 else { result(nil); return }
    let types = board.types
    guard !types.contains(remoteClipboardMarker), !types.contains(where: NativeClipboardFormat.isFile),
          board.changeCount == revision, let provider = board.itemProviders.first else {
      result(nil)
      return
    }
    let limit = clipboardLimit(args)
    let declared = Set(types)
    let copy = NativeClipboardFormat.Snapshot(provider.registeredTypeIdentifiers.filter(declared.contains), limit: limit)
    guard copy.types.count <= NativeClipboardFormat.maxCount else {
      result(["revision": revision, "tooLarge": true]); return
    }
    readRepresentations(copy, at: 0, from: provider, revision: revision, result: result)
  }

  private func readRepresentations(_ copy: NativeClipboardFormat.Snapshot, at index: Int,
      from provider: NSItemProvider, revision: Int, result: @escaping FlutterResult) {
    guard canAccessClipboard, UIPasteboard.general.changeCount == revision else { result(nil); return }
    guard index < copy.types.count else { result(copy.result(revision: revision)); return }
    let format = copy.types[index]
    guard copy.shouldRead(format) else {
      readRepresentations(copy, at: index + 1, from: provider, revision: revision, result: result)
      return
    }
    let limit = format.isTIFF ? NativeClipboardFormat.maxBytes : copy.remaining
    // The provider's temporary URL is valid only during its completion handler.
    provider.loadFileRepresentation(forTypeIdentifier: format.identifier) { [weak self] url, _ in
      var bytes: Data?
      var accepted: Bool?
      if let url, let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
         info.isRegularFile == true, let size = info.fileSize, size >= 0 {
        if format.isTIFF && copy.canSkipTIFF(at: url) {
          accepted = true
        } else if size > limit {
          accepted = copy.append(format, nil)
        } else if size == 0 {
          bytes = Data()
        } else if let file = try? FileHandle(forReadingFrom: url) {
          defer { try? file.close() }
          if let data = try? file.read(upToCount: size + 1), data.count == size { bytes = data }
        }
      }
      if let bytes { accepted = copy.append(format, bytes) }
      DispatchQueue.main.async { [accepted] in
        guard let self, self.canAccessClipboard, UIPasteboard.general.changeCount == revision else { result(nil); return }
        guard let accepted else { result(nil); return }
        guard accepted else { result(["revision": revision, "tooLarge": true]); return }
        self.readRepresentations(copy, at: index + 1, from: provider, revision: revision, result: result)
      }
    }
  }

  private func writeClipboardContent(_ args: [String: Any]?) -> Bool {
    guard canAccessClipboard, let expected = args?["expectedRevision"] as? Int,
          let stamp = (args?["stamp"] as? FlutterStandardTypedData)?.data, stamp.count == 32,
          let formats = NativeClipboardFormat.writableRepresentations(args?["formats"], limit: clipboardLimit(args))
    else { return false }
    var item: [String: Any] = [remoteClipboardMarker: stamp]
    for (id, data) in formats { item[id] = data }
    let board = UIPasteboard.general
    guard board.changeCount == expected else { return false }
    board.setItems([item], options: [.localOnly: true])
    lastWrite = (stamp, board.changeCount)
    deferredClear = nil
    return true
  }

  private func shareSessionDebugLog(_ name: String) -> Bool {
    guard name.range(of: #"^osmium-session-[0-9]{1,18}\.log$"#, options: .regularExpression) != nil,
          let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
          let root = inputEvents.bridge.scene?.windows.first(where: \.isKeyWindow)?.rootViewController
    else { return false }

    let directory = documents.appendingPathComponent("session-logs", isDirectory: true)
      .resolvingSymlinksInPath()
    let file = directory.appendingPathComponent(name).resolvingSymlinksInPath()
    var isDirectory: ObjCBool = false
    guard file.deletingLastPathComponent().path == directory.path,
          FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory),
          !isDirectory.boolValue
    else { return false }

    var presenter = root
    while let presented = presenter.presentedViewController {
      presenter = presented
    }
    let activity = UIActivityViewController(activityItems: [file], applicationActivities: nil)
    if let popover = activity.popoverPresentationController {
      let bounds = presenter.view.bounds
      popover.sourceView = presenter.view
      popover.sourceRect = CGRect(x: bounds.midX, y: bounds.midY, width: 1, height: 1)
      popover.permittedArrowDirections = []
    }
    presenter.present(activity, animated: true)
    return true
  }

  private func compressAvatar(_ data: Data) -> String? {
    let side: CGFloat = 128
    guard let source = UIImage(data: data), source.size.width > 0, source.size.height > 0 else {
      return nil
    }
    let scale = side / min(source.size.width, source.size.height)
    let width = source.size.width * scale
    let height = source.size.height * scale
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
      .image { _ in
        source.draw(in: CGRect(x: (side - width) / 2, y: (side - height) / 2, width: width, height: height))
      }
    let qualities: [CGFloat] = [0.85, 0.65, 0.45]
    for quality in qualities {
      if let jpeg = image.jpegData(compressionQuality: quality), jpeg.count <= 48 * 1024 {
        return "data:image/jpeg;base64," + jpeg.base64EncodedString()
      }
    }
    return nil
  }

  private func configureAudio(microphone: Bool) throws {
    let audio = AVAudioSession.sharedInstance()
    let category: AVAudioSession.Category = microphone ? .playAndRecord : .playback
    if audio.category != category {
      try audio.setCategory(category, options: microphone ? [.defaultToSpeaker, .allowBluetooth] : [])
    }
    try audio.setActive(true)
  }
}

private final class OsmiumInputEvents: NSObject, FlutterStreamHandler {
  let bridge = OsmiumInputBridge()

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    bridge.eventSink = { event in events(event) }
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    bridge.eventSink = nil
    return nil
  }
}

/// Direct hardware-overlay video renderer backed by AVSampleBufferDisplayLayer + CADisplayLink
/// mounted underneath the transparent FlutterView. Bypasses FlutterTexture / Impeller Metal
/// fragment shaders completely so A12 DisplayPipe scans out decoded frames at rock-solid 60Hz.
private final class OsmiumDirectVideoRenderer: NSObject {
  private static var nextSyntheticId: Int64 = 1

  let syntheticTextureId: Int64
  private let windowProvider: () -> (UIWindow, FlutterViewController?, UIView)?
  private let lock = NSLock()
  private(set) var surfaceId: Int64 = 0
  private var closed = false
  private var foreground = true
  private var linkPaused = true
  private var wakeScheduled = false
  private var idleTicks = 0

  private let containerView: UIView
  private let displayLayer: AVSampleBufferDisplayLayer
  private var displayLink: CADisplayLink?
  private var cachedFormat: CMVideoFormatDescription?
  private var cachedWidth: Int = 0
  private var cachedHeight: Int = 0
  private var cachedPixelFormat: OSType = 0
  private var failedObserver: NSObjectProtocol?

  init(windowProvider: @escaping () -> (UIWindow, FlutterViewController?, UIView)?) {
    Self.nextSyntheticId += 1
    self.syntheticTextureId = Self.nextSyntheticId
    self.windowProvider = windowProvider

    let container = UIView(frame: .zero)
    container.backgroundColor = .black
    container.clipsToBounds = true
    container.isUserInteractionEnabled = false
    container.isHidden = true

    let layer = AVSampleBufferDisplayLayer()
    layer.videoGravity = .resize
    layer.backgroundColor = UIColor.black.cgColor
    container.layer.addSublayer(layer)

    self.containerView = container
    self.displayLayer = layer
    super.init()

    _ = rebindSurface()

    failedObserver = NotificationCenter.default.addObserver(
      forName: .AVSampleBufferDisplayLayerFailedToDecode,
      object: layer,
      queue: .main
    ) { [weak self] _ in
      self?.displayLayer.flush()
    }

    let link = CADisplayLink(target: self, selector: #selector(onDisplayLink(_:)))
    if let (window, _, _) = windowProvider() {
      link.preferredFramesPerSecond = window.screen.maximumFramesPerSecond
    } else {
      link.preferredFramesPerSecond = 60
    }
    link.isPaused = true
    link.add(to: .main, forMode: .common)
    displayLink = link
    attachIfNeeded()
  }

  private func attachIfNeeded() {
    guard !closed, let (window, flutterVC, rootView) = windowProvider() else { return }
    // Ensure FlutterView and its underlying Metal layer stay non-opaque so overlays draw
    // cleanly on top of the native video layer while the video cutout stays transparent.
    if let flutterVC, flutterVC.isViewOpaque {
      flutterVC.isViewOpaque = false
    }
    if rootView.isOpaque || rootView.layer.isOpaque {
      rootView.isOpaque = false
      rootView.layer.isOpaque = false
      rootView.backgroundColor = .clear
    }
    // Insert into rootView's ACTUAL superview (e.g. UITransitionView on iOS 14 UIWindowScene,
    // or UIWindow directly). Calling window.insertSubview(_:belowSubview: rootView) when
    // rootView.superview != window silently falls back to addSubview() ON TOP of FlutterView!
    guard let hostSuperview = rootView.superview else { return }
    if hostSuperview !== window {
      hostSuperview.isOpaque = false
      hostSuperview.backgroundColor = .clear
    }
    window.backgroundColor = .black

    let needsOrderFix: Bool
    if containerView.superview !== hostSuperview {
      containerView.removeFromSuperview()
      needsOrderFix = true
    } else if let cIdx = hostSuperview.subviews.firstIndex(of: containerView),
              let rIdx = hostSuperview.subviews.firstIndex(of: rootView) {
      needsOrderFix = cIdx > rIdx
    } else {
      needsOrderFix = true
    }
    if needsOrderFix {
      hostSuperview.insertSubview(containerView, belowSubview: rootView)
    }
    containerView.layer.zPosition = -1000
    displayLayer.zPosition = -1000
    rootView.layer.zPosition = 0
  }

  func setLayout(clipRect: CGRect, videoRect: CGRect, visible: Bool) {
    guard !closed else { return }
    attachIfNeeded()
    guard let (_, _, rootView) = windowProvider(),
          let hostSuperview = rootView.superview else { return }
    let valid = visible && clipRect.width > 1 && clipRect.height > 1 &&
                videoRect.width > 1 && videoRect.height > 1
    let convertedClip = rootView.convert(clipRect, to: hostSuperview)
    let localVideo = CGRect(
      x: videoRect.minX - clipRect.minX,
      y: videoRect.minY - clipRect.minY,
      width: videoRect.width,
      height: videoRect.height
    )
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    containerView.frame = convertedClip
    displayLayer.frame = localVideo
    containerView.isHidden = !valid
    CATransaction.commit()
  }

  func setForeground(_ active: Bool) {
    lock.lock()
    foreground = active
    let isClosed = closed
    lock.unlock()
    guard !isClosed else { return }
    if !active {
      lock.lock()
      linkPaused = true
      lock.unlock()
      displayLink?.isPaused = true
    } else {
      displayLayer.flush()
      idleTicks = 0
      lock.lock()
      linkPaused = false
      lock.unlock()
      displayLink?.isPaused = false
    }
  }

  func rebindSurface() -> Int64 {
    let replacement = OsmiumMac_CreateFrameSink(Unmanaged.passUnretained(self).toOpaque()) { context in
      guard let context else { return }
      Unmanaged<OsmiumDirectVideoRenderer>.fromOpaque(context).takeUnretainedValue().frameReady()
    }
    guard replacement > 0 else { return 0 }
    replaceSurface(with: replacement)
    return replacement
  }

  private func replaceSurface(with id: Int64) {
    lock.lock()
    let old = surfaceId
    surfaceId = id
    lock.unlock()
    if old > 0 { OsmiumMac_DestroyFrameSink(old) }
  }

  /// Called from VideoToolbox's callback thread when a decoded frame enters AppleFrameSink.
  /// During steady 60fps video, displayLink is already running so this does ZERO main-thread dispatches!
  private func frameReady() {
    lock.lock()
    if closed || !foreground {
      lock.unlock()
      return
    }
    let needsWake = linkPaused && !wakeScheduled
    if needsWake { wakeScheduled = true }
    lock.unlock()
    if needsWake {
      DispatchQueue.main.async(qos: .userInteractive) { [weak self] in
        guard let self else { return }
        self.lock.lock()
        self.wakeScheduled = false
        let active = !self.closed && self.foreground
        if active { self.linkPaused = false }
        self.lock.unlock()
        if active {
          self.idleTicks = 0
          self.displayLink?.isPaused = false
        }
      }
    }
  }

  @objc private func onDisplayLink(_ link: CADisplayLink) {
    lock.lock()
    let active = !closed && foreground
    let id = surfaceId
    lock.unlock()
    guard active, id > 0 else {
      lock.lock()
      linkPaused = true
      lock.unlock()
      link.isPaused = true
      return
    }

    guard let pixelBuffer = OsmiumMac_PopPendingPixelBuffer(id) else {
      idleTicks += 1
      if idleTicks >= 15 {
        lock.lock()
        linkPaused = true
        lock.unlock()
        link.isPaused = true
      }
      return
    }
    idleTicks = 0

    if displayLayer.status == .failed || displayLayer.requiresFlushToResumeDecoding {
      displayLayer.flush()
    }

    guard let sampleBuffer = makeSampleBuffer(from: pixelBuffer) else { return }
    if displayLayer.isReadyForMoreMediaData {
      displayLayer.enqueue(sampleBuffer)
      if displayLayer.status == .failed {
        displayLayer.flush()
        if displayLayer.isReadyForMoreMediaData {
          displayLayer.enqueue(sampleBuffer)
        }
      }
    }
  }

  private func makeSampleBuffer(from pixelBuffer: CVPixelBuffer) -> CMSampleBuffer? {
    let w = CVPixelBufferGetWidth(pixelBuffer)
    let h = CVPixelBufferGetHeight(pixelBuffer)
    let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
    if cachedFormat == nil || cachedWidth != w || cachedHeight != h || cachedPixelFormat != fmt {
      var desc: CMVideoFormatDescription?
      let status = CMVideoFormatDescriptionCreateForImageBuffer(
        allocator: kCFAllocatorDefault,
        imageBuffer: pixelBuffer,
        formatDescriptionOut: &desc
      )
      guard status == noErr, let desc else { return nil }
      cachedFormat = desc
      cachedWidth = w
      cachedHeight = h
      cachedPixelFormat = fmt
    }
    guard let formatDesc = cachedFormat else { return nil }

    var timing = CMSampleTimingInfo(
      duration: .invalid,
      presentationTimeStamp: .invalid,
      decodeTimeStamp: .invalid
    )
    var sampleBuffer: CMSampleBuffer?
    let st = CMSampleBufferCreateReadyWithImageBuffer(
      allocator: kCFAllocatorDefault,
      imageBuffer: pixelBuffer,
      formatDescription: formatDesc,
      sampleTiming: &timing,
      sampleBufferOut: &sampleBuffer
    )
    guard st == noErr, let sb = sampleBuffer else { return nil }
    if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true),
       CFArrayGetCount(attachments) > 0 {
      let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
      CFDictionarySetValue(
        dict,
        Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
        Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
      )
    }
    return sb
  }

  func close() {
    lock.lock()
    closed = true
    lock.unlock()
    displayLink?.invalidate()
    displayLink = nil
    replaceSurface(with: 0)
    if let obs = failedObserver {
      NotificationCenter.default.removeObserver(obs)
      failedObserver = nil
    }
    displayLayer.flushAndRemoveImage()
    containerView.isHidden = true
    containerView.removeFromSuperview()
    cachedFormat = nil
  }
}
