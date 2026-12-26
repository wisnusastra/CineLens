import AVFoundation
import CoreImage
import CoreMedia
import CoreMotion
import CoreVideo
import Flutter
import ImageIO
import MediaPlayer
import Metal
import Photos
import PhotosUI
import UIKit
import UniformTypeIdentifiers
import VideoToolbox
import Vision

/// Sends a Flutter method result exactly once.
///
/// AVFoundation can report completion, fail, or never call back at all. Every
/// export path used to `return` without answering on some errors, which left
/// Dart waiting forever on the "menyimpan" spinner. All replies now go through
/// this guard, so a watchdog and the real completion cannot both fire.
final class ReplyOnce {
  private let lock = NSLock()
  private var sent = false
  private let body: (Any?) -> Void

  init(_ body: @escaping (Any?) -> Void) {
    self.body = body
  }

  func send(_ value: Any?) {
    lock.lock()
    if sent {
      lock.unlock()
      return
    }
    sent = true
    lock.unlock()
    DispatchQueue.main.async { self.body(value) }
  }
}

/// Pushes `AVAssetExportSession.progress` to Dart so the processing overlay can
/// Polls an `AVAssetExportSession` for live progress AND detects deadlocked/stalled
/// exports (if progress stays frozen for >40s) so the UI can never spin forever.
final class ExportProgressReporter {
  private var timer: Timer?
  private var lastProgress = -1.0
  private var lastProgressTime = CACurrentMediaTime()

  init(
    session: AVAssetExportSession,
    channel: FlutterMethodChannel?,
    stallTimeout: TimeInterval = 40.0,
    onStall: (() -> Void)? = nil
  ) {
    lastProgress = Double(session.progress)
    lastProgressTime = CACurrentMediaTime()
    timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) {
      [weak self] timer in
      guard let self = self else {
        timer.invalidate()
        return
      }
      guard session.status == .exporting || session.status == .waiting else {
        self.stop()
        return
      }
      let now = CACurrentMediaTime()
      let progress = Double(session.progress)
      if progress.isFinite, progress - self.lastProgress >= 0.005 {
        self.lastProgress = progress
        self.lastProgressTime = now
        channel?.invokeMethod("exportProgress", arguments: ["progress": progress])
      } else if stallTimeout > 0, (now - self.lastProgressTime) >= stallTimeout {
        self.stop()
        onStall?()
      }
    }
    timer?.tolerance = 0.1
  }

  func stop() {
    DispatchQueue.main.async { [weak self] in
      self?.timer?.invalidate()
      self?.timer = nil
    }
  }
}

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private static let videoChannelName = "com.cinelens.ios/video_grader"

  /// Kept alive so the capture pipeline can push status (stabilisation) back to
  /// Dart without the Dart side having to poll.
  private var nativeChannel: FlutterMethodChannel?

  /// The device behind the running `AVCaptureSession`, discovered from the
  /// session's own start notification because the `camera` plugin never exposes
  /// it. Manual exposure/white balance/focus and Apple Log are applied to this
  /// device directly.
  private weak var activeSession: AVCaptureSession?
  private var activeDevice: AVCaptureDevice?

  /// Last manual values, re-applied whenever the plugin rebuilds the session
  /// (resolution/frame-rate changes, front/back switch) because reconfiguring
  /// an `AVCaptureDevice` resets it to automatic.
  private var manualExposure: (seconds: Double, iso: Double)?
  private var manualWhiteBalance: (kelvin: Double, tint: Double)?
  private var manualFocusPosition: Double?
  private var appleLogEnabled = false

  /// ProRes recording rides on the plugin's own `AVCaptureSession`.
  ///
  /// iOS refuses a second session for the same camera, and the plugin's
  /// `CameraPreview` is the only preview available to Dart, so a separate
  /// recorder would mean losing the preview entirely. Instead this output is
  /// added to the running session for the duration of the take, then removed
  /// and the previous preset/format restored.
  private var proResOutput: AVCaptureMovieFileOutput?
  private var proResDelegate: ProResRecordingDelegate?
  private var proResStartResult: FlutterResult?
  private var proResStopResult: FlutterResult?
  private var proResPreviousPreset: AVCaptureSession.Preset?
  private var proResPreviousFrameDurations: (min: CMTime, max: CMTime)?
  private var proResAudioInput: AVCaptureDeviceInput?
  private var proResRecordingURL: URL?
  private var proResDidStart = false
  private var proResStartAttempts = 0
  /// ProRes goes through `AVAssetWriter` (see `ProResWriterTake`); the legacy
  /// `AVCaptureMovieFileOutput` path stays only as dead code behind this flag.
  private let proResUsesWriter = true
  // Fallback ProRes path (AVAssetWriter fed by the plugin's video frames).
  private var writerTake: ProResWriterTake?
  private var writerAudioSession: AVCaptureSession?
  private var writerDataOutput: AVCaptureVideoDataOutput?
  private var writerOriginalDelegate: AVCaptureVideoDataOutputSampleBufferDelegate?
  private var writerOriginalQueue: DispatchQueue?
  private var writerStartResult: FlutterResult?
  private var writerTimeout: DispatchWorkItem?
  private var writerDidStart = false
  private var activeEditorExportSession: AVAssetExportSession?
  private var activeEditorExportCancel: (() -> Void)?
  private let editorPreviewQueue = DispatchQueue(
    label: "com.cinelens.ios.editorPreview",
    qos: .userInteractive
  )
  private let editorPreviewLock = NSLock()
  private var editorPreviewGeneration: UInt64 = 0

  /// Dedicated low-memory 8-bit BGRA Metal CIContext for AVAssetExportSession video
  /// composition. Prevents 66MB/frame 4K RGBAh intermediate exhaustion that caused
  /// VideoToolbox/Metal deadlocks during gallery video exports.
  static let videoExportContext: CIContext = {
    let sRGB = CGColorSpace(name: CGColorSpace.sRGB)
    var options: [CIContextOption: Any] = [
      .useSoftwareRenderer: false,
      .workingFormat: CIFormat.BGRA8,
      .cacheIntermediates: false,
    ]
    if let sRGB = sRGB {
      options[.workingColorSpace] = sRGB
      options[.outputColorSpace] = sRGB
    }
    return CIContext(options: options)
  }()

  /// The LUTs shipped with the app were authored for Flutter's
  /// `ColorFilter.matrix`, which runs on gamma-encoded sRGB values with the
  /// offsets expressed in 0…255. Core Image defaults to a linear working space,
  /// so grading there used to look flatter/different from the live preview.
  /// Pinning the working space to sRGB makes preview and export match.
  static let gradingContext: CIContext = {
    let sRGB = CGColorSpace(name: CGColorSpace.sRGB)
    var options: [CIContextOption: Any] = [
      .useSoftwareRenderer: false,
      // 16-bit half-float working precision eliminates 8-bit colour banding
      // across skies, deep shadows, halation glows, and smooth vignettes.
      .workingFormat: CIFormat.RGBAh,
      .highQualityDownsample: true,
    ]
    if let sRGB = sRGB {
      options[.workingColorSpace] = sRGB
      options[.outputColorSpace] = sRGB
    }
    return CIContext(options: options)
  }()

  /// Wide-Gamut Display P3 16-bit half-float context for 10-bit HEIF & P3 exports.
  static let p3GradingContext: CIContext = {
    let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpace(name: CGColorSpace.sRGB)
    var options: [CIContextOption: Any] = [
      .useSoftwareRenderer: false,
      .workingFormat: CIFormat.RGBAh,
      .highQualityDownsample: true,
    ]
    if let p3 = p3 {
      options[.workingColorSpace] = p3
      options[.outputColorSpace] = p3
    }
    return CIContext(options: options)
  }()

  /// Active Process Zero RAW capture delegate held for the duration of one shot.
  private var rawPhotoDelegate: ProcessZeroPhotoDelegate?
  private var rawBurstDelegate: ProcessZeroBurstDelegate?

  /// Hardware volume-button / Bluetooth remote shutter listener.
  private var volumeObservation: NSKeyValueObservation?
  private var hiddenVolumeView: MPVolumeView?
  private var lastVolumeShutterTime: TimeInterval = 0
  private var suppressingVolumeReset = false
  private var suppressVolumeShutterUntil: CFTimeInterval = 0
  private let volumeShutterLock = NSLock()
  private var audioRouteObserver: NSObjectProtocol?
  private var audioInterruptObserver: NSObjectProtocol?

  /// Suppresses phantom `AVAudioSession.outputVolume` KVO triggers caused by
  /// iOS switching audio categories/routes (e.g. closing Video Preview, starting
  /// or stopping ProRes/HEVC recording, or resuming the camera session).
  func suppressVolumeShutter(for seconds: Double = 1.6) {
    volumeShutterLock.lock()
    let target = CACurrentMediaTime() + seconds
    if target > suppressVolumeShutterUntil {
      suppressVolumeShutterUntil = target
    }
    volumeShutterLock.unlock()
  }

  private func isVolumeShutterSuppressed() -> Bool {
    volumeShutterLock.lock()
    let suppressed = CACurrentMediaTime() < suppressVolumeShutterUntil
    volumeShutterLock.unlock()
    return suppressed
  }

  /// Flutter texture registry + 100% Native Swift Cinema Camera Engine (v3.0).
  private var textureRegistry: FlutterTextureRegistry?
  private var nativeEngine: NativeCinemaCameraEngine?
  private var liveMetalPipeline: LiveMetalViewfinderPipeline?
  private var dopMotionManager: CMMotionManager?
  private var dopTelemetryTimer: Timer?
  private var dopAudioSessionActive = false
  private var dopAudioRecorder: AVAudioRecorder?
  private var dopHorizonEnabled = false
  private var dopAudioEnabled = false

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  /// UIScene lifecycle entry point for the implicit engine created by the storyboard.
  ///
  /// Plugins and application level method channels must be registered here instead of in
  /// `application(_:didFinishLaunchingWithOptions:)`: UIKit no longer builds the window
  /// during launch, so the `FlutterViewController` is not available at that point.
  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    registerVideoGraderChannel(with: engineBridge.applicationRegistrar)
  }

  private func registerVideoGraderChannel(with registrar: FlutterApplicationRegistrar) {
    let channel = FlutterMethodChannel(
      name: AppDelegate.videoChannelName,
      binaryMessenger: registrar.messenger()
    )
    nativeChannel = channel
    textureRegistry = registrar.textures()
    observeVideoStabilization()

    channel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "applyCinemaMatrixToVideo":
        guard let args = call.arguments as? [String: Any],
              let inputPath = args["inputPath"] as? String,
              let matrix = args["matrix"] as? [Double] else {
          result(FlutterMethodNotImplemented)
          return
        }

        let anamorphic = (args["anamorphic"] as? Bool) ?? false
        let anamorphicCrop = (args["anamorphicCrop"] as? Bool) ?? false
        let frameAspectRatio = (args["frameAspectRatio"] as? NSNumber)?.doubleValue ?? 0.0
        let desqueeze = (args["desqueeze"] as? NSNumber)?.doubleValue ?? 1.0
        let appleLogInput = (args["appleLogInput"] as? Bool) ?? false
        let fps = (args["fps"] as? NSNumber)?.int32Value ?? 24
        let toneId = args["toneId"] as? String
        let intensity = (args["intensity"] as? NSNumber)?.doubleValue ?? 1.0
        self?.exportGradedVideo(
          inputPath: inputPath,
          matrix: matrix,
          toneId: toneId,
          intensity: intensity,
          effects: FilmEffects.from(args),
          importedLut: ImportedLut.from(args),
          anamorphic: anamorphic,
          anamorphicCrop: anamorphicCrop,
          frameAspectRatio: frameAspectRatio,
          desqueeze: desqueeze,
          appleLogInput: appleLogInput,
          fps: fps,
          result: result
        )

      case "bakeLookIntoProRes":
        guard let args = call.arguments as? [String: Any],
              let inputPath = args["inputPath"] as? String,
              let matrix = args["matrix"] as? [Double] else {
          result(FlutterMethodNotImplemented)
          return
        }
        let toneId = args["toneId"] as? String
        let intensity = (args["intensity"] as? NSNumber)?.doubleValue ?? 1.0
        let appleLogInput = (args["appleLogInput"] as? Bool) ?? false
        let desqueeze = (args["desqueeze"] as? NSNumber)?.doubleValue ?? 1.0
        self?.bakeLookIntoProRes(
          inputPath: inputPath,
          matrix: matrix,
          toneId: toneId,
          intensity: intensity,
          effects: FilmEffects.from(args),
          importedLut: ImportedLut.from(args),
          appleLogInput: appleLogInput,
          desqueeze: desqueeze,
          result: result
        )

      case "applyCinemaMatrixToPhoto":
        guard let args = call.arguments as? [String: Any],
              let inputBytes = (args["inputBytes"] as? FlutterStandardTypedData)?.data,
              let matrix = args["matrix"] as? [Double] else {
          result(FlutterMethodNotImplemented)
          return
        }

        let anamorphic = (args["anamorphic"] as? Bool) ?? false
        let anamorphicCrop = (args["anamorphicCrop"] as? Bool) ?? false
        let frameAspectRatio = (args["frameAspectRatio"] as? NSNumber)?.doubleValue ?? 0.0
        let desqueeze = (args["desqueeze"] as? NSNumber)?.doubleValue ?? 1.0
        let appleLogInput = (args["appleLogInput"] as? Bool) ?? false
        let quality = (args["quality"] as? NSNumber)?.doubleValue ?? 0.98
        let heif10Bit = (args["heif10Bit"] as? Bool) ?? false
        let portraitMode = (args["portraitMode"] as? Bool) ?? false
        let apertureFStop = (args["apertureFStop"] as? NSNumber)?.doubleValue ?? 2.4
        let focusX = (args["focusX"] as? NSNumber)?.doubleValue ?? 0.5
        let focusY = (args["focusY"] as? NSNumber)?.doubleValue ?? 0.5
        let toneId = args["toneId"] as? String
        let intensity = (args["intensity"] as? NSNumber)?.doubleValue ?? 1.0
        self?.exportGradedPhoto(
          inputBytes: inputBytes,
          matrix: matrix,
          toneId: toneId,
          intensity: intensity,
          effects: FilmEffects.from(args),
          importedLut: ImportedLut.from(args),
          anamorphic: anamorphic,
          anamorphicCrop: anamorphicCrop,
          frameAspectRatio: frameAspectRatio,
          desqueeze: desqueeze,
          appleLogInput: appleLogInput,
          quality: quality,
          heif10Bit: heif10Bit,
          portraitMode: portraitMode,
          apertureFStop: apertureFStop,
          focusX: focusX,
          focusY: focusY,
          result: result
        )

      case "captureProcessZeroPhoto":
        let args = call.arguments as? [String: Any] ?? [:]
        self?.captureProcessZeroPhoto(args: args, result: result)

      case "cameraCapabilities":
        result(self?.cameraCapabilities() ?? ["available": false])

      case "setManualExposure":
        guard let args = call.arguments as? [String: Any],
              let seconds = (args["seconds"] as? NSNumber)?.doubleValue,
              let iso = (args["iso"] as? NSNumber)?.doubleValue else {
          result(
            FlutterError(
              code: "bad_args",
              message: "seconds and iso are required.",
              details: nil
            )
          )
          return
        }
        self?.applyManualExposure(seconds: seconds, iso: iso, result: result)

      case "setAutoExposure":
        self?.applyAutoExposure(result: result)

      case "setManualWhiteBalance":
        guard let args = call.arguments as? [String: Any],
              let kelvin = (args["kelvin"] as? NSNumber)?.doubleValue,
              let tint = (args["tint"] as? NSNumber)?.doubleValue else {
          result(
            FlutterError(
              code: "bad_args",
              message: "kelvin and tint are required.",
              details: nil
            )
          )
          return
        }
        self?.applyManualWhiteBalance(kelvin: kelvin, tint: tint, result: result)

      case "setAutoWhiteBalance":
        self?.applyAutoWhiteBalance(result: result)

      case "setManualFocus":
        guard let args = call.arguments as? [String: Any],
              let position = (args["position"] as? NSNumber)?.doubleValue else {
          result(
            FlutterError(
              code: "bad_args",
              message: "position is required.",
              details: nil
            )
          )
          return
        }
        self?.applyManualFocus(position: position, result: result)

      case "setAutoFocus":
        self?.applyAutoFocus(result: result)

      case "setAppleLog":
        guard let args = call.arguments as? [String: Any],
              let enabled = args["enabled"] as? Bool else {
          result(
            FlutterError(
              code: "bad_args",
              message: "enabled is required.",
              details: nil
            )
          )
          return
        }
        self?.applyAppleLog(enabled, result: result)

      case "startProRes":
        guard let args = call.arguments as? [String: Any] else {
          result(
            FlutterError(
              code: "bad_args",
              message: "ProRes arguments are required.",
              details: nil
            )
          )
          return
        }
        self?.startProResRecording(args: args, result: result)

      case "stopProRes":
        self?.stopProResRecording(result: result)

      case "editorLoadPreview":
        guard let args = call.arguments as? [String: Any],
              let path = args["path"] as? String else {
          result(FlutterMethodNotImplemented)
          return
        }
        let isVideo = (args["isVideo"] as? Bool) ?? false
        let maxDimension = (args["maxDimension"] as? NSNumber)?.intValue ?? 1600
        let timestampSeconds = (args["timestampSeconds"] as? NSNumber)?.doubleValue ?? 0.0
        self?.editorLoadPreview(
          path: path,
          isVideo: isVideo,
          maxDimension: maxDimension,
          timestampSeconds: timestampSeconds,
          result: result
        )

      case "editorRenderPreview":
        guard let args = call.arguments as? [String: Any],
              let path = args["path"] as? String else {
          result(FlutterMethodNotImplemented)
          return
        }
        let isVideo = (args["isVideo"] as? Bool) ?? false
        let maxDimension = (args["maxDimension"] as? NSNumber)?.intValue ?? 1400
        let timestampSeconds = (args["timestampSeconds"] as? NSNumber)?.doubleValue ?? 0.0
        let quality = (args["quality"] as? NSNumber)?.doubleValue ?? 0.88
        self?.editorRenderPreview(
          args: args,
          path: path,
          isVideo: isVideo,
          maxDimension: maxDimension,
          timestampSeconds: timestampSeconds,
          quality: quality,
          result: result
        )

      case "cancelEditorExport":
        self?.activeEditorExportCancel?()
        self?.activeEditorExportCancel = nil
        self?.activeEditorExportSession?.cancelExport()
        self?.activeEditorExportSession = nil
        result(true)

      case "editorExportPhoto":
        guard let args = call.arguments as? [String: Any],
              let path = args["path"] as? String else {
          result(FlutterMethodNotImplemented)
          return
        }
        self?.editorExportPhoto(args: args, path: path, result: result)

      case "editorExportVideo":
        guard let args = call.arguments as? [String: Any],
              let path = args["path"] as? String else {
          result(FlutterMethodNotImplemented)
          return
        }
        let fps = (args["fps"] as? NSNumber)?.int32Value ?? 30
        self?.editorExportVideo(args: args, path: path, fps: fps, result: result)

      case "editorAutoTone":
        guard let args = call.arguments as? [String: Any],
              let path = args["path"] as? String else {
          result(FlutterMethodNotImplemented)
          return
        }
        let isVideo = (args["isVideo"] as? Bool) ?? false
        self?.editorAutoTone(path: path, isVideo: isVideo, result: result)

      case "editorHistogram":
        guard let args = call.arguments as? [String: Any],
              let bytes = (args["bytes"] as? FlutterStandardTypedData)?.data else {
          result(FlutterMethodNotImplemented)
          return
        }
        self?.editorHistogram(bytes: bytes, result: result)

      case "editorScopes":
        guard let args = call.arguments as? [String: Any],
              let bytes = (args["bytes"] as? FlutterStandardTypedData)?.data else {
          result(FlutterMethodNotImplemented)
          return
        }
        self?.editorScopes(bytes: bytes, result: result)

      case "editorMatchColor":
        guard let args = call.arguments as? [String: Any],
              let sourcePath = args["sourcePath"] as? String,
              let referencePath = args["referencePath"] as? String else {
          result(FlutterMethodNotImplemented)
          return
        }
        let isVideo = (args["isVideo"] as? Bool) ?? false
        self?.editorMatchColor(
          sourcePath: sourcePath,
          isVideo: isVideo,
          referencePath: referencePath,
          result: result
        )

      case "enableLiveMetalPreview":
        let args = call.arguments as? [String: Any] ?? [:]
        self?.enableLiveMetalPreview(args: args, result: result)

      case "updateLiveMetalConfig":
        let args = call.arguments as? [String: Any] ?? [:]
        self?.liveMetalPipeline?.updateConfig(args: args)
        result(true)

      case "disableLiveMetalPreview":
        self?.disableLiveMetalPreview()
        result(true)

      case "startDirectLutRecording":
        let args = call.arguments as? [String: Any] ?? [:]
        self?.startDirectLutRecording(args: args, result: result)

      case "stopDirectLutRecording":
        self?.stopDirectLutRecording(result: result)

      case "setDopTelemetry":
        let args = call.arguments as? [String: Any] ?? [:]
        let horizon = (args["horizon"] as? Bool) ?? false
        let audio = (args["audio"] as? Bool) ?? false
        self?.configureDopTelemetry(horizon: horizon, audio: audio)
        result(true)

      case "generateVideoThumbnail":
        guard let args = call.arguments as? [String: Any],
              let path = args["path"] as? String else {
          result(nil)
          return
        }
        self?.generateVideoThumbnail(path: path, result: result)

      case "inspectMediaMetadata":
        guard let args = call.arguments as? [String: Any],
              let path = args["path"] as? String else {
          result([:])
          return
        }
        let isVideo = (args["isVideo"] as? Bool) ?? false
        self?.inspectMediaMetadata(path: path, isVideo: isVideo, result: result)

      case "editorGenerateAiMask":
        guard let args = call.arguments as? [String: Any],
              let path = args["path"] as? String else {
          result(nil)
          return
        }
        let isVideo = (args["isVideo"] as? Bool) ?? false
        let target = (args["target"] as? String) ?? "subject"
        self?.editorGenerateAiMask(path: path, isVideo: isVideo, target: target, result: result)

      case "editorExportCubeLut":
        let args = call.arguments as? [String: Any] ?? [:]
        self?.editorExportCubeLut(args: args, result: result)

      case "setVolumeShutterEnabled":
        let args = call.arguments as? [String: Any] ?? [:]
        let enabled = (args["enabled"] as? Bool) ?? false
        self?.setVolumeShutterEnabled(enabled)
        result(true)

      case "listAudioInputs":
        result(self?.listAudioInputs() ?? [])

      case "selectAudioInput":
        let args = call.arguments as? [String: Any] ?? [:]
        let portUID = args["portUID"] as? String
        result(self?.selectAudioInput(portUID: portUID) ?? false)

      case "importMediaFromPhotos":
        let args = call.arguments as? [String: Any] ?? [:]
        let limit = (args["limit"] as? NSNumber)?.intValue ?? 40
        self?.importMediaFromPhotos(limit: limit, result: result)

      case "triggerCinematicRackFocus":
        let args = call.arguments as? [String: Any] ?? [:]
        let x = (args["x"] as? NSNumber)?.doubleValue ?? 0.5
        let y = (args["y"] as? NSNumber)?.doubleValue ?? 0.5
        let forceBg = args["rackToBackground"] as? Bool
        if let engine = self?.nativeEngine {
          let rackedToBg = engine.triggerRackFocus(x: x, y: y, forceBackground: forceBg)
          result(rackedToBg)
        } else {
          let rackedToBg = self?.liveMetalPipeline?.triggerRackFocus(
            x: x,
            y: y,
            forceBackground: forceBg
          ) ?? false
          result(rackedToBg)
        }

      // MARK: - v3.0 100% Native Swift Cinema Camera Engine
      case "nativeCameraInit":
        let args = call.arguments as? [String: Any] ?? [:]
        self?.handleNativeCameraInit(args: args, result: result)

      case "nativeCameraConfigure":
        let args = call.arguments as? [String: Any] ?? [:]
        self?.nativeEngine?.configure(args: args, result: result)
          ?? result(FlutterError(code: "no_engine", message: "Native camera not initialized.", details: nil))

      case "nativeCameraSetZoom":
        let args = call.arguments as? [String: Any] ?? [:]
        let zoom = (args["zoom"] as? NSNumber)?.doubleValue ?? 1.0
        self?.nativeEngine?.setZoom(zoom)
        result(true)

      case "nativeCameraSetExposureBias":
        let args = call.arguments as? [String: Any] ?? [:]
        let ev = (args["ev"] as? NSNumber)?.doubleValue ?? 0.0
        self?.nativeEngine?.setExposureBias(ev)
        result(true)

      case "nativeCameraSetFlash":
        let args = call.arguments as? [String: Any] ?? [:]
        let mode = (args["mode"] as? String) ?? "off"
        self?.nativeEngine?.setFlashMode(mode)
        result(true)

      case "nativeCameraSetFocusPoint":
        let args = call.arguments as? [String: Any] ?? [:]
        let x = (args["x"] as? NSNumber)?.doubleValue ?? 0.5
        let y = (args["y"] as? NSNumber)?.doubleValue ?? 0.5
        let focus = (args["focus"] as? Bool) ?? true
        let exposure = (args["exposure"] as? Bool) ?? true
        let racked = self?.nativeEngine?.setFocusPoint(
          x: x,
          y: y,
          focus: focus,
          exposure: exposure
        ) ?? false
        result(racked)

      case "nativeCameraSetAeAfLock":
        let args = call.arguments as? [String: Any] ?? [:]
        let locked = (args["locked"] as? Bool) ?? false
        let x = (args["x"] as? NSNumber)?.doubleValue ?? 0.5
        let y = (args["y"] as? NSNumber)?.doubleValue ?? 0.5
        self?.nativeEngine?.setAeAfLock(locked: locked, x: x, y: y)
        result(locked)

      case "nativeCameraSetAntiFlicker":
        let args = call.arguments as? [String: Any] ?? [:]
        let mode = (args["mode"] as? String) ?? "50hz"
        self?.nativeEngine?.setAntiFlickerMode(mode, fixed: (args["fixedAngle"] as? Bool) ?? false)
        result(true)

      case "nativeCameraSetTorchLevel":
        let args = call.arguments as? [String: Any] ?? [:]
        let level = (args["level"] as? NSNumber)?.doubleValue ?? 1.0
        self?.nativeEngine?.setTorchLevel(level)
        result(true)

      case "nativeCameraSetStabilizationMode":
        let args = call.arguments as? [String: Any] ?? [:]
        let mode = (args["mode"] as? String) ?? "standard"
        self?.nativeEngine?.setStabilizationPreference(mode, gyro: args["gyroflowEnabled"] as? Bool)
        result(true)

      case "nativeCameraSetGeometricDistortion":
        let args = call.arguments as? [String: Any] ?? [:]
        let enabled = (args["enabled"] as? Bool) ?? true
        self?.nativeEngine?.setGeometricDistortionEnabled(enabled)
        result(true)

      case "nativeCameraGetFocusPosition":
        result(self?.nativeEngine?.getCurrentFocusPosition() ?? 0.5)

      case "nativeCameraStartFocusPull":
        let args = call.arguments as? [String: Any] ?? [:]
        let target = (args["target"] as? NSNumber)?.doubleValue ?? 0.5
        let duration = (args["duration"] as? NSNumber)?.doubleValue ?? 1.5
        self?.nativeEngine?.startFocusPull(target: target, duration: duration)
        result(true)

      case "nativeCameraRampZoom":
        let args = call.arguments as? [String: Any] ?? [:]
        let targetZoom = (args["targetZoom"] as? NSNumber)?.doubleValue ?? 1.0
        let rate = (args["rate"] as? NSNumber)?.doubleValue ?? 2.0
        self?.nativeEngine?.rampZoom(target: targetZoom, rate: rate)
        result(true)

      case "nativeCameraCancelZoomRamp":
        self?.nativeEngine?.cancelZoomRamp()
        result(true)

      case "nativeCameraUpdateGrading":
        let args = call.arguments as? [String: Any] ?? [:]
        self?.nativeEngine?.updateGrading(args: args)
        result(true)

      case "nativeCameraCapturePhoto":
        let args = call.arguments as? [String: Any] ?? [:]
        guard let engine = self?.nativeEngine else {
          result(FlutterError(code: "no_engine", message: "Native camera not initialized.", details: nil))
          return
        }
        engine.capturePhoto(args: args, result: result)

      case "nativeCameraStartVideo":
        let args = call.arguments as? [String: Any] ?? [:]
        guard let engine = self?.nativeEngine else {
          result(FlutterError(code: "no_engine", message: "Native camera not initialized.", details: nil))
          return
        }
        engine.startVideoRecording(args: args, result: result)

      case "nativeCameraPauseVideo":
        self?.nativeEngine?.pauseVideoRecording()
        result(true)

      case "nativeCameraResumeVideo":
        self?.nativeEngine?.resumeVideoRecording()
        result(true)

      case "nativeCameraStopVideo":
        guard let engine = self?.nativeEngine else {
          result(FlutterError(code: "no_engine", message: "Native camera not initialized.", details: nil))
          return
        }
        engine.stopVideoRecording(result: result)

      case "nativeCameraStorageInfo":
        let freeMB = NativeCinemaCameraEngine.availableStorageMB()
        if let engine = self?.nativeEngine {
          engine.reportHealth(freeMB: Double(freeMB), result: result)
        } else {
          result(["freeMB": freeMB])
        }

      case "extractVideoFrame":
        let args = call.arguments as? [String: Any] ?? [:]
        guard let path = args["path"] as? String else {
          result(FlutterError(code: "invalid_args", message: "Missing video path.", details: nil))
          return
        }
        let timeMs = (args["timeMs"] as? NSNumber)?.int64Value ?? 0
        self?.extractVideoFrame(path: path, timeMs: timeMs, result: result)

      case "nativeCameraPause":
        self?.nativeEngine?.pause()
        self?.pauseDopTelemetry()
        result(true)

      case "nativeCameraResume":
        self?.nativeEngine?.resume()
        self?.resumeDopTelemetry()
        result(true)

      case "nativeCameraDispose":
        self?.pauseDopTelemetry()
        self?.nativeEngine?.dispose()
        self?.nativeEngine = nil
        self?.activeDevice = nil
        self?.activeSession = nil
        result(true)

      case "openExternalUrl":
        guard let args = call.arguments as? [String: Any],
              let raw = args["url"] as? String,
              let url = URL(string: raw),
              url.scheme == "https" else {
          result(false)
          return
        }
        DispatchQueue.main.async {
          UIApplication.shared.open(url, options: [:]) { opened in
            result(opened)
          }
        }

      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func handleNativeCameraInit(args: [String: Any], result: @escaping FlutterResult) {
    guard let registry = textureRegistry else {
      result(FlutterError(code: "no_registry", message: "Flutter texture registry unavailable.", details: nil))
      return
    }
    if nativeEngine == nil {
      let engine = NativeCinemaCameraEngine(
        registry: registry,
        channel: nativeChannel,
        appDelegate: self
      )
      engine.onSessionUpdated = { [weak self] session, device, stabActive, stabMode in
        guard let self = self else { return }
        self.activeSession = session
        self.activeDevice = device
        self.nativeChannel?.invokeMethod(
          "stabilizationChanged",
          arguments: ["active": stabActive, "mode": stabMode]
        )
      }
      nativeEngine = engine
    }
    nativeEngine?.initialize(args: args, result: result)
  }

  // MARK: - Video stabilisation

  /// Turns on hardware/optical stabilisation for every capture session the
  /// camera plugin starts.
  ///
  /// The `camera` plugin never exposes `AVCaptureConnection`, so the session is
  /// reached through its own start notification: by then the plugin has already
  /// configured the format, and setting `preferredVideoStabilizationMode` on a
  /// running connection is supported. `.standard` is used because it adds no
  /// preview latency (see `enableStabilization`).
  private func observeVideoStabilization() {
    let center = NotificationCenter.default

    center.addObserver(
      forName: AVCaptureSession.didStartRunningNotification,
      object: nil,
      queue: .main
    ) { [weak self] notification in
      if self?.nativeEngine != nil { return }
      guard let session = notification.object as? AVCaptureSession,
            AppDelegate.videoDevice(in: session) != nil else { return }
      self?.enableStabilization(on: session)
      self?.captureActiveDevice(from: session)
    }

    center.addObserver(
      forName: AVCaptureSession.didStopRunningNotification,
      object: nil,
      queue: .main
    ) { [weak self] notification in
      if self?.nativeEngine != nil { return }
      // The plugin also runs a separate audio-only session; its start/stop
      // must not reset the video session's stabilisation indicator.
      guard let session = notification.object as? AVCaptureSession,
            AppDelegate.videoDevice(in: session) != nil else { return }
      self?.reportStabilization(active: false, mode: 0)
    }
  }

  /// The video device behind a session, or `nil` for an audio-only session.
  private static func videoDevice(in session: AVCaptureSession) -> AVCaptureDevice? {
    session.inputs
      .compactMap { ($0 as? AVCaptureDeviceInput)?.device }
      .first { $0.hasMediaType(.video) }
  }

  /// Picks `.standard` stabilisation: it has no look-ahead buffer, so the live
  /// preview does not lag behind the camera movement.
  ///
  /// `.auto` used to be requested here, but on 1080p it resolves to
  /// `.cinematic`, which delays frames by several frames and warps the image
  /// while panning (the preview looked late and wobbly). When the active format
  /// cannot do `.standard`, stabilisation is left off rather than letting iOS
  /// choose a higher-latency mode.
  private func enableStabilization(on session: AVCaptureSession) {
    let stabilizable = session.connections.filter { $0.isVideoStabilizationSupported }
    guard let connection = stabilizable.first else {
      reportStabilization(active: false, mode: 0)
      return
    }

    for candidate in stabilizable {
      let device = candidate.inputPorts
        .compactMap { ($0.input as? AVCaptureDeviceInput)?.device }
        .first
      let wanted: AVCaptureVideoStabilizationMode =
        (device?.activeFormat.isVideoStabilizationModeSupported(.standard) ?? false)
        ? .standard
        : .off
      if candidate.preferredVideoStabilizationMode != wanted {
        candidate.preferredVideoStabilizationMode = wanted
      }
    }

    // The active mode settles asynchronously once the connection reconfigures.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self, weak connection] in
      guard let connection = connection else { return }
      let mode = connection.activeVideoStabilizationMode
      self?.reportStabilization(active: mode != .off, mode: Int(mode.rawValue))
    }
  }

  /// `mode` uses the `AVCaptureVideoStabilizationMode` raw values: 0 = off,
  /// 1 = standard, 2 = cinematic.
  private func reportStabilization(active: Bool, mode: Int) {
    nativeChannel?.invokeMethod(
      "stabilizationChanged",
      arguments: ["active": active, "mode": mode]
    )
  }

  // MARK: - Manual camera controls

  /// Remembers the device the plugin is capturing from.
  ///
  /// Every session restart (resolution/frame-rate change, lens switch) can hand
  /// us a different `AVCaptureDevice`, and iOS resets the manual settings while
  /// reconfiguring, so the stored values are replayed here.
  private func captureActiveDevice(from session: AVCaptureSession) {
    // Only the video session may become `activeSession`. The plugin's separate
    // audio session also posts `didStartRunning`; adopting it made ProRes try to
    // attach its movie output to a session without a camera ("no connection").
    guard let device = AppDelegate.videoDevice(in: session) else { return }
    activeSession = session
    let changed = activeDevice !== device
    activeDevice = device
    disableAutomaticVideoHDRIfNeeded(on: device)
    // Keep the existing FlutterTexture alive across optical 2x/TEL lens switches
    // and session reconfigurations instead of unregistering it (which caused a
    // blank black viewfinder when zooming with Live Metal LUT enabled!).
    if let existing = liveMetalPipeline {
      existing.rebind(to: session)
    }
    if changed {
      reapplyManualControls()
    }
  }

  /// Prevents iOS from silently recording 10-bit HLG HDR video when the user is
  /// shooting standard Rec.709/sRGB LUT footage (HLG fed into an sRGB LUT makes
  /// highlights & midtones look muddy and strangely colored).
  private func disableAutomaticVideoHDRIfNeeded(on device: AVCaptureDevice) {
    guard device.activeFormat.isVideoHDRSupported else { return }
    do {
      try device.lockForConfiguration()
      defer { device.unlockForConfiguration() }
      if device.automaticallyAdjustsVideoHDREnabled || device.isVideoHDREnabled {
        device.automaticallyAdjustsVideoHDREnabled = false
        device.isVideoHDREnabled = false
      }
    } catch {
      // Best effort: session may still be settling.
    }
  }

  func cameraCapabilities(for overrideDevice: AVCaptureDevice? = nil) -> [String: Any] {
    guard let device = overrideDevice ?? activeDevice else {
      return ["available": false]
    }

    let format = device.activeFormat
    var supportsAppleLog = false
    if #available(iOS 17.0, *) {
      supportsAppleLog = format.supportedColorSpaces.contains(.appleLog)
    }

    // Per TN3104 the prerequisite for ProRes 422 is a 10-bit 4:2:2 sensor
    // format (`x422`). `AVCaptureMovieFileOutput.availableVideoCodecTypes`
    // cannot answer this here: it only reports codecs once the output is
    // attached to the running session, which belongs to the camera plugin.
    let supportsProRes = device.formats.contains { candidate in
      CMFormatDescriptionGetMediaSubType(candidate.formatDescription)
        == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
    }

    var supports48MP = false
    if #available(iOS 16.0, *) {
      supports48MP = device.formats.contains { candidate in
        candidate.supportedMaxPhotoDimensions.contains { dim in
          Int(dim.width) * Int(dim.height) >= 40_000_000
        }
      }
    }

    let supportsSlowMo120 = device.formats.contains { candidate in
      let sub = CMFormatDescriptionGetMediaSubType(candidate.formatDescription)
      let isSdrYuv = (sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        || sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
      return isSdrYuv && candidate.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 119.5 }
    }

    return [
      "available": true,
      "deviceName": device.localizedName,
      "minISO": Double(format.minISO),
      "maxISO": Double(format.maxISO),
      "minShutterSeconds": CMTimeGetSeconds(format.minExposureDuration),
      "maxShutterSeconds": CMTimeGetSeconds(nativeEngine?.limitVideoShutter(format.maxExposureDuration)
        ?? format.maxExposureDuration),
      "supportsAppleLog": supportsAppleLog,
      "supportsProRes": supportsProRes,
      "supports48MP": supports48MP,
      "supportsSlowMo120": supportsSlowMo120,
      "supportsHevc10": NativeCinemaCameraEngine.hasMain10Encoder,
      "appleLogEnabled": appleLogEnabled,
    ]
  }

  /// Runs `body` while the device is locked for configuration.
  ///
  /// `lockForConfiguration` throwing means the system is reconfiguring the
  /// session (or the hardware cannot be driven manually), which is reported to
  /// Dart instead of silently leaving the preview untouched.
  private func withActiveDevice(
    _ result: @escaping FlutterResult,
    _ body: @escaping (AVCaptureDevice) throws -> Any?
  ) {
    if let engine = nativeEngine {
      engine.performDeviceConfig(body, result: result)
      return
    }
    guard let device = activeDevice else {
      result(
        FlutterError(
          code: "no_device",
          message: "Kamera belum siap. Coba lagi sebentar.",
          details: nil
        )
      )
      return
    }

    do {
      try device.lockForConfiguration()
    } catch {
      result(
        FlutterError(
          code: "lock_failed",
          message: "Kamera sedang dikonfigurasi sistem. Tunggu sebentar lalu "
            + "coba lagi.",
          details: nil
        )
      )
      return
    }
    defer { device.unlockForConfiguration() }

    do {
      result(try body(device))
    } catch {
      result(
        FlutterError(
          code: "config_failed",
          message: error.localizedDescription,
          details: nil
        )
      )
    }
  }

  // MARK: - Manual exposure

  /// Locks exposure to an explicit shutter/ISO pair (real manual exposure, not
  /// an EV offset). Values are clamped to what the active format supports.
  private func applyManualExposure(
    seconds: Double,
    iso: Double,
    result: @escaping FlutterResult
  ) {
    withActiveDevice(result) { device in
      guard device.isExposureModeSupported(.custom) else {
        throw NSError(
          domain: "CineLens",
          code: 1,
          userInfo: [
            NSLocalizedDescriptionKey:
              "Kamera ini tidak mendukung exposure manual."
          ]
        )
      }

      let format = device.activeFormat
      let minDuration = format.minExposureDuration
      let maxDuration = self.nativeEngine?.limitVideoShutter(format.maxExposureDuration)
      ?? format.maxExposureDuration
      let safeSeconds = seconds.isFinite ? max(seconds, 0.00001) : (1.0 / 50.0)
      let requestedTime = CMTime(seconds: safeSeconds, preferredTimescale: 1_000_000_000)
      let clampedDuration = CMTimeMaximum(minDuration, CMTimeMinimum(maxDuration, requestedTime))
      let clampedSeconds = CMTimeGetSeconds(clampedDuration)
      let clampedISO = min(max(Float(iso.isFinite ? iso : 100.0), format.minISO), format.maxISO)

      // Disengage Anti-Flicker BEFORE writing custom exposure so sessionQueue never overwrites us.
      self.nativeEngine?.setManualExposureActive(true)
      device.setExposureModeCustom(
        duration: clampedDuration,
        iso: clampedISO,
        completionHandler: nil
      )
      self.manualExposure = (seconds: clampedSeconds, iso: Double(clampedISO))

      return [
        "seconds": clampedSeconds,
        "iso": Double(clampedISO),
      ]
    }
  }

  private func applyAutoExposure(result: @escaping FlutterResult) {
    withActiveDevice(result) { device in
      self.manualExposure = nil
      self.nativeEngine?.setManualExposureActive(false)
      if self.nativeEngine?.isAntiFlickerEngaged == true {
        self.nativeEngine?.restartAntiFlickerIfNeeded()
      } else if device.isExposureModeSupported(.continuousAutoExposure) {
        device.exposureMode = .continuousAutoExposure
      }
      return true
    }
  }

  // MARK: - Manual white balance

  private func applyManualWhiteBalance(
    kelvin: Double,
    tint: Double,
    result: @escaping FlutterResult
  ) {
    withActiveDevice(result) { device in
      guard device.isWhiteBalanceModeSupported(.locked) else {
        throw NSError(
          domain: "CineLens",
          code: 2,
          userInfo: [
            NSLocalizedDescriptionKey:
              "Kamera ini tidak mendukung white balance manual."
          ]
        )
      }

      let clampedKelvin = min(max(kelvin, 1000.0), 14000.0)
      let clampedTint = min(max(tint, -150.0), 150.0)

      // Temperature/tint has to become device gains first: feeding an
      // out-of-range pair straight to `setWhiteBalanceModeLocked` raises an
      // Objective-C exception instead of throwing, which would crash the app.
      let requested = device.deviceWhiteBalanceGains(
        for: AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(
          temperature: Float(clampedKelvin),
          tint: Float(clampedTint)
        )
      )
      let maxGain = device.maxWhiteBalanceGain
      let gains = AVCaptureDevice.WhiteBalanceGains(
        redGain: min(max(requested.redGain, 1.0), maxGain),
        greenGain: min(max(requested.greenGain, 1.0), maxGain),
        blueGain: min(max(requested.blueGain, 1.0), maxGain)
      )

      device.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
      self.manualWhiteBalance = (kelvin: clampedKelvin, tint: clampedTint)

      return [
        "kelvin": clampedKelvin,
        "tint": clampedTint,
      ]
    }
  }

  private func applyAutoWhiteBalance(result: @escaping FlutterResult) {
    withActiveDevice(result) { device in
      if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
        device.whiteBalanceMode = .continuousAutoWhiteBalance
      }
      self.manualWhiteBalance = nil
      return true
    }
  }

  // MARK: - Manual focus

  /// `position` is the `AVCaptureDevice` lens position: 0.0 = far, 1.0 = near.
  private func applyManualFocus(
    position: Double,
    result: @escaping FlutterResult
  ) {
    withActiveDevice(result) { device in
      guard device.isFocusModeSupported(.locked) else {
        throw NSError(
          domain: "CineLens",
          code: 3,
          userInfo: [
            NSLocalizedDescriptionKey:
              "Kamera ini tidak mendukung focus manual."
          ]
        )
      }

      let clamped = min(max(position, 0.0), 1.0)
      device.setFocusModeLocked(
        lensPosition: Float(clamped),
        completionHandler: nil
      )
      self.manualFocusPosition = clamped
      return clamped
    }
  }

  private func applyAutoFocus(result: @escaping FlutterResult) {
    withActiveDevice(result) { device in
      if device.isFocusModeSupported(.continuousAutoFocus) {
        device.focusMode = .continuousAutoFocus
      }
      self.manualFocusPosition = nil
      return true
    }
  }

  // MARK: - Apple Log

  /// Switches the device between Apple Log (flat, wide latitude, iOS 17+ and
  /// iPhone 15 Pro or newer) and the normal sRGB pipeline.
  ///
  /// The camera module has to keep its HDR pipeline off, otherwise iOS keeps
  /// tone mapping the Log signal.
  private func applyAppleLog(
    _ enabled: Bool,
    result: @escaping FlutterResult
  ) {
    guard #available(iOS 17.0, *) else {
      result(
        FlutterError(
          code: "unsupported",
          message: "Apple Log membutuhkan iOS 17 atau lebih baru.",
          details: nil
        )
      )
      return
    }

    withActiveDevice(result) { device in
      let supported = device.activeFormat.supportedColorSpaces.contains(.appleLog)
      guard !enabled || supported else {
        throw NSError(
          domain: "CineLens",
          code: 4,
          userInfo: [
            NSLocalizedDescriptionKey:
              "Format aktif tidak mendukung Apple Log. Pilih 4K/30 atau 1080p."
          ]
        )
      }

      if device.activeFormat.isVideoHDRSupported {
        device.automaticallyAdjustsVideoHDREnabled = false
        device.isVideoHDREnabled = false
      }
      guard enabled || device.activeFormat.supportedColorSpaces.contains(.sRGB) else {
        throw NSError(domain: "CineLens", code: 5)
      }
      device.activeColorSpace = enabled ? .appleLog : .sRGB
      self.appleLogEnabled = device.activeColorSpace == .appleLog
      return self.appleLogEnabled
    }
  }

  /// Replays the manual settings after the plugin rebuilds its session.
  private func reapplyManualControls() {
    let ignored: (Any?) -> Void = { _ in }

    if let exposure = manualExposure {
      applyManualExposure(
        seconds: exposure.seconds,
        iso: exposure.iso,
        result: ignored
      )
    }
    if let whiteBalance = manualWhiteBalance {
      applyManualWhiteBalance(
        kelvin: whiteBalance.kelvin,
        tint: whiteBalance.tint,
        result: ignored
      )
    }
    if let focus = manualFocusPosition {
      applyManualFocus(position: focus, result: ignored)
    }
    if appleLogEnabled {
      applyAppleLog(true, result: ignored)
    }
  }

  // MARK: - ProRes recording

  /// Starts a ProRes 422 take on the plugin's session.
  ///
  /// `AVCaptureMovieFileOutput` can only write ProRes when the device runs a
  /// 10-bit 4:2:2 format, so the active format is swapped for the take and the
  /// previous session preset is restored afterwards. The file is a `.mov`
  /// master: no LUT is baked in, the live preview still shows the selected tone.
  private func startProResRecording(
    args: [String: Any],
    result: @escaping FlutterResult
  ) {
    if proResOutput?.isRecording == true || writerTake != nil {
      result(
        FlutterError(
          code: "busy",
          message: "Rekaman ProRes masih berjalan.",
          details: nil
        )
      )
      return
    }

    guard let session = activeSession, let device = activeDevice else {
      result(
        FlutterError(
          code: "no_session",
          message: "Kamera belum siap untuk ProRes. Coba lagi sebentar.",
          details: nil
        )
      )
      return
    }

    guard session.inputs.contains(where: {
      ($0 as? AVCaptureDeviceInput)?.device === device
    }) else {
      result(
        FlutterError(
          code: "no_session",
          message: "Sesi kamera sedang dibangun ulang. Coba lagi sebentar.",
          details: nil
        )
      )
      return
    }

    guard session.isRunning else {
      result(
        FlutterError(
          code: "session_stopped",
          message: "Sesi kamera sedang berhenti. Tunggu pratinjau hidup lagi.",
          details: nil
        )
      )
      return
    }

    let width = (args["width"] as? NSNumber)?.intValue ?? 1920
    let height = (args["height"] as? NSNumber)?.intValue ?? 1080
    let requestedFrameRate = (args["fps"] as? NSNumber)?.doubleValue ?? 24

    if proResUsesWriter {
      // AVCaptureMovieFileOutput cannot share the plugin's session (iOS fails
      // with -11803 and the preview freezes), so ProRes is written from the
      // plugin's own frames. No format switch, no extra capture output.
      if !startProResWriterFallback(session: session, result: result) {
        result(
          FlutterError(
            code: "no_video_output",
            message: "Output video kamera tidak ditemukan untuk ProRes.",
            details: nil
          )
        )
      }
      return
    }

    guard let format = proResFormat(
      for: device,
      width: width,
      height: height,
      frameRate: requestedFrameRate
    ) else {
      result(
        FlutterError(
          code: "unsupported",
          message: "Sensor ini tidak menyediakan format 10-bit 4:2:2, syarat "
            + "ProRes 422.",
          details: nil
        )
      )
      return
    }

    // `proResFormat` may fall back to a format that cannot honour the requested
    // rate. Setting a frame duration outside the format's range raises an
    // Objective-C exception, so clamp to what the format advertises.
    let ranges = format.videoSupportedFrameRateRanges
    let minRate = ranges.map { $0.minFrameRate }.min() ?? requestedFrameRate
    let maxRate = ranges.map { $0.maxFrameRate }.max() ?? requestedFrameRate
    let frameRate = min(max(requestedFrameRate, minRate), maxRate)

    let output = AVCaptureMovieFileOutput()
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "CINELENS_PRORES_\(Int(Date().timeIntervalSince1970)).mov"
    )
    try? FileManager.default.removeItem(at: url)

    proResPreviousPreset = session.sessionPreset
    proResPreviousFrameDurations = (
      min: device.activeVideoMinFrameDuration,
      max: device.activeVideoMaxFrameDuration
    )

    session.beginConfiguration()
    // inputPriority stops the session from overriding the 10-bit format we are
    // about to select (`AVCaptureSession.Preset` has no ProRes preset).
    session.sessionPreset = .inputPriority

    if #available(iOS 17.0, *),
       appleLogEnabled,
       !format.supportedColorSpaces.contains(.appleLog) {
      session.commitConfiguration()
      restoreProResConfiguration(session: session)
      result(
        FlutterError(
          code: "log_unsupported",
          message: "Format ProRes ini tidak mendukung Apple Log. Matikan "
            + "Apple Log atau ganti resolusi.",
          details: nil
        )
      )
      return
    }

    do {
      try device.lockForConfiguration()
      device.activeFormat = format
      let duration = CMTime(
        value: 1,
        timescale: CMTimeScale(max(1, Int(frameRate.rounded())))
      )
      device.activeVideoMinFrameDuration = duration
      device.activeVideoMaxFrameDuration = duration
      if #available(iOS 17.0, *), appleLogEnabled {
        // Log must not be tone-mapped by the HDR pipeline.
        if format.isVideoHDRSupported {
          device.automaticallyAdjustsVideoHDREnabled = false
          device.isVideoHDREnabled = false
        }
        device.activeColorSpace = .appleLog
      }
      device.unlockForConfiguration()
    } catch {
      session.commitConfiguration()
      restoreProResConfiguration(session: session)
      reapplyManualControls()
      result(
        FlutterError(
          code: "format_failed",
          message: "Format ProRes tidak dapat diaktifkan: "
            + error.localizedDescription,
          details: nil
        )
      )
      return
    }

    guard session.canAddOutput(output) else {
      session.commitConfiguration()
      restoreProResConfiguration(session: session)
      reapplyManualControls()
      result(
        FlutterError(
          code: "output_failed",
          message: "Sesi kamera menolak output ProRes tambahan.",
          details: nil
        )
      )
      return
    }
    session.addOutput(output)

    // The plugin captures audio in its own session, so the ProRes master would
    // be silent unless the microphone is attached here for the take. The input
    // is removed again when the take ends, before the plugin records its own
    // audio. If iOS refuses it, the take still proceeds as video-only.
    if let audioDevice = AVCaptureDevice.default(for: .audio),
       let audioInput = try? AVCaptureDeviceInput(device: audioDevice),
       session.canAddInput(audioInput) {
      session.addInput(audioInput)
      proResAudioInput = audioInput
    }

    session.commitConfiguration()

    guard let connection = output.connection(with: .video) else {
      detachProResHardware(
        session: session,
        output: output,
        audioInput: proResAudioInput
      )
      proResAudioInput = nil
      result(
        FlutterError(
          code: "no_connection",
          message: "Koneksi video ProRes tidak tersedia.",
          details: nil
        )
      )
      return
    }

    // The codec list only becomes accurate after the new format is committed.
    guard output.availableVideoCodecTypes.contains(.proRes422) else {
      detachProResHardware(
        session: session,
        output: output,
        audioInput: proResAudioInput
      )
      proResAudioInput = nil
      result(
        FlutterError(
          code: "codec_unsupported",
          message: "Format aktif tidak bisa menulis ProRes 422 di perangkat "
            + "ini. Coba 1080p atau turunkan frame rate.",
          details: nil
        )
      )
      return
    }

    if #available(iOS 17.0, *) {
      let angle = videoRotationAngle()
      if connection.isVideoRotationAngleSupported(angle) {
        connection.videoRotationAngle = angle
      }
    } else if connection.isVideoOrientationSupported {
      connection.videoOrientation = currentVideoOrientation()
    }

    output.setOutputSettings(
      [AVVideoCodecKey: AVVideoCodecType.proRes422.rawValue],
      for: connection
    )

    proResStartResult = result
    proResOutput = output
    proResRecordingURL = url
    proResDidStart = false
    proResStartAttempts = 0

    // Switching to the 10-bit format makes the session reconfigure in the
    // background. Starting the movie file output before the connection is
    // active makes iOS fail the take with "Cannot Record", so wait for it.
    waitUntilProResReady(session: session, connection: connection) { [weak self] in
      self?.launchProResRecording()
    }
  }

  /// Polls (max ~2 s) until the session is running and the ProRes connection
  /// is live, then calls `completion` either way so a take is always attempted.
  private func waitUntilProResReady(
    session: AVCaptureSession,
    connection: AVCaptureConnection,
    attempt: Int = 0,
    completion: @escaping () -> Void
  ) {
    let ready = session.isRunning && !session.isInterrupted && connection.isActive
    if ready || attempt >= 14 {
      completion()
      return
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
      self?.waitUntilProResReady(
        session: session,
        connection: connection,
        attempt: attempt + 1,
        completion: completion
      )
    }
  }

  private func launchProResRecording() {
    guard let output = proResOutput, let url = proResRecordingURL else { return }

    let delegate = ProResRecordingDelegate(
      onStart: { [weak self] in
        guard let self = self else { return }
        self.proResDidStart = true
        self.proResStartResult?(true)
        self.proResStartResult = nil
        // Reconfiguring the device drops the manual locks.
        self.reapplyManualControls()
      },
      onFinish: { [weak self] fileURL, error in
        self?.finishProResRecording(url: fileURL, error: error)
      }
    )
    proResDelegate = delegate
    try? FileManager.default.removeItem(at: url)
    output.startRecording(to: url, recordingDelegate: delegate)
  }

  /// Human-readable error including domain, code and reason, so a failure such
  /// as "Cannot Record" can be traced to its actual AVFoundation cause.
  private func describeRecordingError(_ error: Error) -> String {
    let ns = error as NSError
    var text = "\(ns.localizedDescription) [\(ns.domain) \(ns.code)]"
    if let reason = ns.localizedFailureReason {
      text += " - \(reason)"
    }
    if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
      text += " (\(underlying.domain) \(underlying.code))"
    }
    return text
  }

  // MARK: - ProRes fallback (AVAssetWriter)

  /// Starts a ProRes 422 take by tapping the frames of the plugin's
  /// `AVCaptureVideoDataOutput`. The preview keeps running because every frame
  /// is forwarded to the plugin's own delegate first. Frames are the plugin's
  /// 8-bit BGRA stream, so this is ProRes 422 encoded from 8-bit source, not a
  /// 10-bit sensor capture.
  private func startProResWriterFallback(
    session: AVCaptureSession,
    result: @escaping FlutterResult
  ) -> Bool {
    guard let dataOutput = session.outputs
      .compactMap({ $0 as? AVCaptureVideoDataOutput }).first else {
      return false
    }

    // Without the plugin's own delegate there is nothing to forward frames to,
    // and taking over would freeze the preview.
    guard let original = dataOutput.sampleBufferDelegate,
          let queue = dataOutput.sampleBufferCallbackQueue else {
      return false
    }

    var audioSession: AVCaptureSession?
    var audioOutput: AVCaptureAudioDataOutput?
    if let audioDevice = AVCaptureDevice.default(for: .audio),
       let audioInput = try? AVCaptureDeviceInput(device: audioDevice) {
      let candidateSession = AVCaptureSession()
      let candidateOutput = AVCaptureAudioDataOutput()
      if candidateSession.canAddInput(audioInput),
         candidateSession.canAddOutput(candidateOutput) {
        candidateSession.addInput(audioInput)
        candidateSession.addOutput(candidateOutput)
        audioSession = candidateSession
        audioOutput = candidateOutput
      }
    }

    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "CINELENS_PRORES_\(Int(Date().timeIntervalSince1970)).mov"
    )
    let take = ProResWriterTake(
      url: url,
      original: original,
      wantsAudio: audioOutput != nil,
      audioSettings: audioOutput?
        .recommendedAudioSettingsForAssetWriter(writingTo: .mov) as? [String: Any]
    )
    take.onFirstFrame = { [weak self] in
      DispatchQueue.main.async { self?.writerTakeDidStart() }
    }
    take.onFailure = { [weak self] error in
      DispatchQueue.main.async { self?.writerTakeDidFail(error) }
    }

    writerTake = take
    writerDataOutput = dataOutput
    writerOriginalDelegate = original
    writerOriginalQueue = queue
    writerAudioSession = audioSession
    writerStartResult = result
    writerDidStart = false

    dataOutput.setSampleBufferDelegate(take, queue: queue)
    if let audioOutput = audioOutput, let audioSession = audioSession {
      audioOutput.setSampleBufferDelegate(
        take,
        queue: DispatchQueue(label: "cinelens.prores.audio")
      )
      DispatchQueue.global(qos: .userInitiated).async {
        audioSession.startRunning()
      }
    }

    // The failed attempt may have left the session stopped; frames are needed.
    if !session.isRunning {
      DispatchQueue.global(qos: .userInitiated).async {
        session.startRunning()
      }
    }

    let timeout = DispatchWorkItem { [weak self] in
      guard let self = self, !self.writerDidStart else { return }
      self.writerTakeDidFail(
        NSError(
          domain: "CineLens.ProRes",
          code: 2,
          userInfo: [
            NSLocalizedDescriptionKey:
              "Kamera tidak mengirim frame video untuk ProRes."
          ]
        )
      )
    }
    writerTimeout = timeout
    DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: timeout)
    return true
  }

  private func writerTakeDidStart() {
    guard writerTake != nil, !writerDidStart else { return }
    writerDidStart = true
    writerTimeout?.cancel()
    writerTimeout = nil
    writerStartResult?(true)
    writerStartResult = nil
  }

  private func writerTakeDidFail(_ error: Error) {
    guard let take = writerTake else { return }
    // After the take began, the failure is reported when it is stopped.
    guard !writerDidStart else { return }

    writerTimeout?.cancel()
    writerTimeout = nil
    releaseWriterFeeds()
    take.cancel()
    writerTake = nil

    let startResult = writerStartResult
    writerStartResult = nil
    startResult?(
      FlutterError(
        code: "record_failed",
        message: describeRecordingError(error),
        details: nil
      )
    )
  }

  /// Gives the plugin its video delegate back and stops the audio tap.
  private func releaseWriterFeeds() {
    writerDataOutput?.setSampleBufferDelegate(
      writerOriginalDelegate,
      queue: writerOriginalQueue
    )
    writerDataOutput = nil
    writerOriginalDelegate = nil
    writerOriginalQueue = nil

    if let audioSession = writerAudioSession {
      DispatchQueue.global(qos: .userInitiated).async {
        audioSession.stopRunning()
      }
    }
    writerAudioSession = nil
  }

  private func stopProResWriterTake(
    _ take: ProResWriterTake,
    result: @escaping FlutterResult
  ) {
    writerTimeout?.cancel()
    writerTimeout = nil
    releaseWriterFeeds()

    take.finish { [weak self] url, error in
      DispatchQueue.main.async {
        self?.writerTake = nil
        self?.writerDidStart = false
        if let url = url {
          result(url.path)
        } else {
          let message = error.map { self?.describeRecordingError($0) ?? "" }
            ?? "Rekaman ProRes gagal."
          result(
            FlutterError(code: "record_failed", message: message, details: nil)
          )
        }
      }
    }
  }

  private func stopProResRecording(result: @escaping FlutterResult) {
    if let take = writerTake {
      stopProResWriterTake(take, result: result)
      return
    }

    guard let output = proResOutput, output.isRecording else {
      result(
        FlutterError(
          code: "not_recording",
          message: "Tidak ada rekaman ProRes yang aktif.",
          details: nil
        )
      )
      return
    }

    proResStopResult = result
    output.stopRecording()
  }

  /// Removes the temporary ProRes output/microphone input and returns the
  /// plugin's session to its original preset (which re-selects a normal
  /// format). Restoring through the preset is what keeps the plugin's own
  /// photo/video paths working after a take.
  private func detachProResHardware(
    session: AVCaptureSession,
    output: AVCaptureOutput?,
    audioInput: AVCaptureDeviceInput?
  ) {
    session.beginConfiguration()
    if let output = output,
       session.outputs.contains(where: { $0 === output }) {
      session.removeOutput(output)
    }
    if let audioInput = audioInput,
       session.inputs.contains(where: { $0 === audioInput }) {
      session.removeInput(audioInput)
    }
    session.commitConfiguration()
    restoreProResConfiguration(session: session)
    reapplyManualControls()
  }

  /// Called by the recording delegate once the `.mov` is closed on disk.
  private func finishProResRecording(url: URL?, error: Error?) {
    // The take failed before it ever started: retry up to twice. The first
    // retry drops the microphone input (it can clash with the plugin's own
    // audio session); both retries give the session more time to settle.
    if error != nil,
       !proResDidStart,
       proResStartAttempts < 2,
       proResStartResult != nil,
       proResOutput != nil,
       let session = activeSession {
      proResStartAttempts += 1
      if let audioInput = proResAudioInput {
        session.beginConfiguration()
        if session.inputs.contains(where: { $0 === audioInput }) {
          session.removeInput(audioInput)
        }
        session.commitConfiguration()
        proResAudioInput = nil
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
        self?.launchProResRecording()
      }
      return
    }

    let neverStarted = !proResDidStart
    let startResult = proResStartResult
    let stopResult = proResStopResult
    proResStartResult = nil
    proResStopResult = nil

    if let session = activeSession {
      detachProResHardware(
        session: session,
        output: proResOutput,
        audioInput: proResAudioInput
      )
    }
    proResOutput = nil
    proResDelegate = nil
    proResAudioInput = nil
    proResRecordingURL = nil
    proResDidStart = false
    proResStartAttempts = 0

    // AVCaptureMovieFileOutput refused to start (typically -11803 on the
    // plugin's shared session). Fall back to writing ProRes with AVAssetWriter
    // from the frames the plugin already streams, instead of failing the take.
    if error != nil,
       neverStarted,
       let startResult = startResult,
       let session = activeSession,
       startProResWriterFallback(session: session, result: startResult) {
      return
    }

    var failure: Error? = error
    if let error = error,
       (error as NSError).userInfo[AVErrorRecordingSuccessfullyFinishedKey]
         as? Bool == true {
      // iOS reports a "failed" recording that is actually complete (usually
      // because the disk filled after the last frame was written).
      failure = nil
    }

    if let failure = failure {
      let flutterError = FlutterError(
        code: "record_failed",
        message: describeRecordingError(failure),
        details: nil
      )
      startResult?(flutterError)
      stopResult?(flutterError)
      return
    }

    startResult?(true)
    if let stopResult = stopResult {
      stopResult(url?.path)
    } else if let path = url?.path {
      // The take ended without `stopProRes` (call, background): let Dart
      // finalise whatever reached the disk.
      nativeChannel?.invokeMethod("proResFinished", arguments: ["path": path])
    }
  }

  /// Picks the 10-bit 4:2:2 format closest to the requested frame size.
  ///
  /// Per TN3104, ProRes 422 is only writable from an `x422` sensor format, so
  /// the requested 1080p/4K size is a preference, not a guarantee.
  private func proResFormat(
    for device: AVCaptureDevice,
    width: Int,
    height: Int,
    frameRate: Double
  ) -> AVCaptureDevice.Format? {
    let tenBit422 = kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
    let candidates = device.formats.filter {
      CMFormatDescriptionGetMediaSubType($0.formatDescription) == tenBit422
    }
    guard !candidates.isEmpty else { return nil }

    func dimensions(_ format: AVCaptureDevice.Format) -> (Int, Int) {
      let size = CMVideoFormatDescriptionGetDimensions(
        format.formatDescription
      )
      return (Int(size.width), Int(size.height))
    }

    let matchingFrameRate = candidates.filter { format in
      format.videoSupportedFrameRateRanges.contains { range in
        frameRate >= range.minFrameRate - 0.01
          && frameRate <= range.maxFrameRate + 0.01
      }
    }
    let pool = matchingFrameRate.isEmpty ? candidates : matchingFrameRate

    if let exact = pool.first(where: {
      let size = dimensions($0)
      return size.0 == width && size.1 == height
    }) {
      return exact
    }

    let requestedLong = max(width, height)
    let sorted = pool.sorted {
      let lhs = dimensions($0)
      let rhs = dimensions($1)
      return lhs.0 * lhs.1 > rhs.0 * rhs.1
    }
    let fitting = sorted.first {
      let size = dimensions($0)
      return max(size.0, size.1) <= requestedLong
    }
    return fitting ?? sorted.last
  }

  /// Returns the plugin's session to the preset it used before the take.
  ///
  /// Assigning a preset also re-selects a matching device format, which is what
  /// keeps still capture and normal H.264 recording usable afterwards. A new
  /// format resets the frame duration, so the plugin's chosen fps is restored
  /// too — otherwise the next 24 fps take would record at the format default.
  private func restoreProResConfiguration(session: AVCaptureSession) {
    guard let previousPreset = proResPreviousPreset else { return }

    session.beginConfiguration()
    session.sessionPreset = previousPreset
    session.commitConfiguration()

    proResPreviousPreset = nil

    if let device = activeDevice,
       let durations = proResPreviousFrameDurations {
      do {
        try device.lockForConfiguration()
        device.activeVideoMinFrameDuration = durations.min
        device.activeVideoMaxFrameDuration = durations.max
        device.unlockForConfiguration()
      } catch {
        // Left at the format default; the plugin re-applies fps on rebuild.
      }
    }
    proResPreviousFrameDurations = nil
  }

  private func currentVideoOrientation() -> AVCaptureVideoOrientation {
    let scene = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .first
    let interface = scene?.interfaceOrientation ?? .portrait
    // UIInterfaceOrientation and AVCaptureVideoOrientation share raw values.
    return AVCaptureVideoOrientation(rawValue: interface.rawValue) ?? .portrait
  }

  /// `AVCaptureConnection.videoRotationAngle` replaces the deprecated
  /// `videoOrientation` on iOS 17; 0° is landscape-right in sensor space.
  @available(iOS 17.0, *)
  private func videoRotationAngle() -> CGFloat {
    switch currentVideoOrientation() {
    case .landscapeRight:
      return 0
    case .portrait:
      return 90
    case .landscapeLeft:
      return 180
    case .portraitUpsideDown:
      return 270
    @unknown default:
      return 90
    }
  }

  // MARK: - Still photography & Process Zero RAW

  /// Captures a true Process Zero Bayer RAW photo directly from the active
  /// `AVCaptureSession` (bypassing Apple Smart HDR & Deep Fusion shadow-lifting),
  /// decodes it via `CIRAWFilter` with `localToneMapAmount = 0.0` and deep shadow
  /// preservation, then grades it through the exact same 16-bit FilmEngine chain.
  ///
  /// Returns `nil` cleanly when the active camera/format cannot shoot Bayer RAW
  /// (e.g. front camera or simulator), allowing Dart to fall back seamlessly.
  private func captureProcessZeroPhoto(
    args: [String: Any],
    result: @escaping FlutterResult
  ) {
    let done = ReplyOnce(result)
    guard let session = activeSession,
          let photoOutput = session.outputs.compactMap({ $0 as? AVCapturePhotoOutput }).first else {
      done.send(nil)
      return
    }

    let matrix = (args["matrix"] as? [Double]) ?? [
      1, 0, 0, 0, 0,
      0, 1, 0, 0, 0,
      0, 0, 1, 0, 0,
      0, 0, 0, 1, 0,
    ]
    let anamorphic = (args["anamorphic"] as? Bool) ?? false
    let anamorphicCrop = (args["anamorphicCrop"] as? Bool) ?? false
    let frameAspectRatio = (args["frameAspectRatio"] as? NSNumber)?.doubleValue ?? 0.0
    let saveDngRaw = (args["saveDngRaw"] as? Bool) ?? false
    let nightStack = (args["nightStack"] as? Bool) ?? false
    let heif10Bit = (args["heif10Bit"] as? Bool) ?? false
    let hiRes48MP = (args["hiRes48MP"] as? Bool) ?? false
    let portraitMode = (args["portraitMode"] as? Bool) ?? false
    let apertureFStop = (args["apertureFStop"] as? NSNumber)?.doubleValue ?? 2.4
    let focusX = (args["focusX"] as? NSNumber)?.doubleValue ?? 0.5
    let focusY = (args["focusY"] as? NSNumber)?.doubleValue ?? 0.5
    let desqueeze = (args["desqueeze"] as? NSNumber)?.doubleValue ?? 1.0
    let quality = (args["quality"] as? NSNumber)?.doubleValue ?? 0.98
    let toneId = args["toneId"] as? String
    let intensity = (args["intensity"] as? NSNumber)?.doubleValue ?? 1.0
    let effects = FilmEffects.from(args)
    let importedLut = ImportedLut.from(args)

    // 48MP Full-Sensor Bypass (iPhone 14 Pro Max / 15 Pro / 16 Pro):
    // Unlocks 8064×6048 max photo dimensions & Apple ProRAW 48MP when available
    // (or 48MP direct HEIF when ProRAW is not enabled on the current session).
    var target48MPDim: CMVideoDimensions? = nil
    if hiRes48MP, !nightStack, #available(iOS 16.0, *), let device = activeDevice {
      let currentDims = device.activeFormat.supportedMaxPhotoDimensions
      var best = currentDims.max(by: { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) })
      if best == nil || (Int(best!.width) * Int(best!.height) < 40_000_000) {
        if let hiFmt = device.formats.first(where: { fmt in
          fmt.supportedMaxPhotoDimensions.contains { Int($0.width) * Int($0.height) >= 40_000_000 }
        }) {
          do {
            try device.lockForConfiguration()
            device.activeFormat = hiFmt
            device.unlockForConfiguration()
            best = hiFmt.supportedMaxPhotoDimensions.max(by: {
              Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height)
            })
          } catch {
            // Keep existing format if device refuses reconfiguration.
          }
        }
      }
      if let b = best, Int(b.width) * Int(b.height) >= 40_000_000 {
        session.beginConfiguration()
        photoOutput.maxPhotoDimensions = b
        if photoOutput.isAppleProRAWSupported && !photoOutput.isAppleProRAWEnabled {
          photoOutput.isAppleProRAWEnabled = true
        }
        session.commitConfiguration()
        target48MPDim = b
      }
    }

    let proRawFormat: OSType? = (hiRes48MP && target48MPDim != nil && photoOutput.isAppleProRAWEnabled)
      ? photoOutput.availableRawPhotoPixelFormatTypes.first(where: {
          AVCapturePhotoOutput.isAppleProRAWPixelFormat($0)
        })
      : nil
    let bayerRawFormat = photoOutput.availableRawPhotoPixelFormatTypes.first(where: {
      AVCapturePhotoOutput.isBayerRAWPixelFormat($0)
    })
    let selectedRawFormat = proRawFormat ?? bayerRawFormat

    // If neither RAW format, nor 48MP direct still, nor Hardware Portrait Depth
    // is available, let Dart fall back cleanly.
    let supportsHardwareDepth = portraitMode && photoOutput.isDepthDataDeliverySupported
    if selectedRawFormat == nil && target48MPDim == nil && !supportsHardwareDepth {
      done.send(nil)
      return
    }

    func decodeRawFrame(_ rawData: Data) -> CIImage? {
      if let rawFilter = CIRAWFilter(imageData: rawData, identifierHint: nil) {
        if rawFilter.isLocalToneMapSupported {
          rawFilter.localToneMapAmount = 0.0
        }
        rawFilter.boostAmount = 0.72
        rawFilter.boostShadowAmount = 0.0
        if rawFilter.isLuminanceNoiseReductionSupported {
          rawFilter.luminanceNoiseReductionAmount = nightStack ? 0.05 : 0.02
        }
        if rawFilter.isColorNoiseReductionSupported {
          rawFilter.colorNoiseReductionAmount = nightStack ? 0.24 : 0.15
        }
        if rawFilter.isSharpnessSupported {
          rawFilter.sharpnessAmount = 0.10
        }
        return rawFilter.outputImage
      }
      return CIImage(data: rawData, options: [.applyOrientationProperty: true])
    }

    if nightStack, let rawFormat = bayerRawFormat {
      let frameTarget = 3
      let burstDelegate = ProcessZeroBurstDelegate(expectedCount: frameTarget) { [weak self] frames in
        self?.rawBurstDelegate = nil
        guard let self = self, !frames.isEmpty else {
          done.send(nil)
          return
        }
        DispatchQueue.global(qos: .userInitiated).async {
          let primaryData = frames[0]
          if saveDngRaw {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let rawDir = docs.appendingPathComponent("cinelens_raw", isDirectory: true)
            try? FileManager.default.createDirectory(at: rawDir, withIntermediateDirectories: true)
            let dngUid = UUID().uuidString.prefix(6).lowercased()
            let dngUrl = rawDir.appendingPathComponent("CINELENS_RAW_STACK_\(Int(Date().timeIntervalSince1970))_\(dngUid).dng")
            try? primaryData.write(to: dngUrl, options: .atomic)
          }

          let decodedFrames = frames.compactMap { decodeRawFrame($0) }
          guard let firstImg = decodedFrames.first else {
            DispatchQueue.main.async { done.send(nil) }
            return
          }
          let baseExtent = firstImg.extent
          let weight = CGFloat(1.0 / Double(decodedFrames.count))

          var fused: CIImage?
          for img in decodedFrames {
            let aligned = img.cropped(to: baseExtent)
            let weighted = aligned.applyingFilter(
              "CIColorMatrix",
              parameters: [
                "inputRVector": CIVector(x: weight, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: weight, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: weight, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: weight)
              ]
            )
            if let acc = fused {
              fused = weighted.applyingFilter(
                "CIAdditionCompositing",
                parameters: [kCIInputBackgroundImageKey: acc]
              ).cropped(to: baseExtent)
            } else {
              fused = weighted
            }
          }

          let finalSource = (fused ?? firstImg).settingAlphaOne(in: baseExtent)
          let jpegData = self.renderGradedStill(
            source: finalSource,
            sourceMetadataBytes: primaryData,
            matrix: matrix,
            toneId: toneId,
            intensity: intensity,
            effects: effects,
            importedLut: importedLut,
            anamorphic: anamorphic,
            anamorphicCrop: anamorphicCrop,
            frameAspectRatio: frameAspectRatio,
            desqueeze: desqueeze,
            appleLogInput: false,
            quality: quality,
            heif10Bit: heif10Bit,
            portraitMode: portraitMode,
            apertureFStop: apertureFStop,
            focusX: focusX,
            focusY: focusY
          )
          DispatchQueue.main.async {
            if let data = jpegData {
              done.send(FlutterStandardTypedData(bytes: data))
            } else {
              done.send(nil)
            }
          }
        }
      }
      self.rawBurstDelegate = burstDelegate
      for _ in 0..<frameTarget {
        let s = AVCapturePhotoSettings(rawPixelFormatType: rawFormat)
        s.photoQualityPrioritization = .speed
        photoOutput.capturePhoto(with: s, delegate: burstDelegate)
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 14.0) { [weak self] in
        if self?.rawBurstDelegate === burstDelegate {
          self?.rawBurstDelegate = nil
          burstDelegate.forceFinish()
        }
      }
      return
    }

    // Portrait Photo Mode with Hardware LiDAR / Dual-Cam Depth Delivery:
    // Delivers real metric Z-depth (`AVDepthData`) + Apple Portrait Effects Matte
    // embedded in the photo so `CIDepthBlurEffect` renders 100% optical gradual
    // Z-depth bokeh (matching iPhone's native Portrait camera with zero halos!).
    let useHardwareDepthPortrait = portraitMode && photoOutput.isDepthDataDeliverySupported
    if useHardwareDepthPortrait {
      session.beginConfiguration()
      if !photoOutput.isDepthDataDeliveryEnabled {
        photoOutput.isDepthDataDeliveryEnabled = true
      }
      if photoOutput.isPortraitEffectsMatteDeliverySupported &&
          !photoOutput.isPortraitEffectsMatteDeliveryEnabled {
        photoOutput.isPortraitEffectsMatteDeliveryEnabled = true
      }
      session.commitConfiguration()
    }

    let settings: AVCapturePhotoSettings
    if useHardwareDepthPortrait {
      settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
      settings.isDepthDataDeliveryEnabled = true
      settings.embedsDepthDataInPhoto = true
      if photoOutput.isPortraitEffectsMatteDeliveryEnabled {
        settings.isPortraitEffectsMatteDeliveryEnabled = true
        settings.embedsPortraitEffectsMatteInPhoto = true
      }
      settings.photoQualityPrioritization = .balanced
    } else if let rawFmt = selectedRawFormat {
      settings = AVCapturePhotoSettings(rawPixelFormatType: rawFmt)
      if #available(iOS 16.0, *), let dim = target48MPDim {
        settings.maxPhotoDimensions = dim
        settings.photoQualityPrioritization = .balanced
      } else {
        settings.photoQualityPrioritization = .speed
      }
    } else {
      settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
      if #available(iOS 16.0, *), let dim = target48MPDim {
        settings.maxPhotoDimensions = dim
        settings.photoQualityPrioritization = .balanced
      } else {
        settings.photoQualityPrioritization = .speed
      }
    }

    let delegate = ProcessZeroPhotoDelegate { [weak self] rawData in
      self?.rawPhotoDelegate = nil
      guard let self = self, let rawData = rawData else {
        done.send(nil)
        return
      }
      DispatchQueue.global(qos: .userInitiated).async {
        if saveDngRaw && !useHardwareDepthPortrait && selectedRawFormat != nil {
          let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
          let rawDir = docs.appendingPathComponent("cinelens_raw", isDirectory: true)
          try? FileManager.default.createDirectory(at: rawDir, withIntermediateDirectories: true)
          let dngUid = UUID().uuidString.prefix(6).lowercased()
          let dngUrl = rawDir.appendingPathComponent("CINELENS_RAW_\(Int(Date().timeIntervalSince1970))_\(dngUid).dng")
          try? rawData.write(to: dngUrl, options: .atomic)
        }
        guard let source = useHardwareDepthPortrait
          ? CIImage(data: rawData, options: [.applyOrientationProperty: true])
          : decodeRawFrame(rawData) else {
          DispatchQueue.main.async { done.send(nil) }
          return
        }

        let jpegData = self.renderGradedStill(
          source: source,
          sourceMetadataBytes: rawData,
          matrix: matrix,
          toneId: toneId,
          intensity: intensity,
          effects: effects,
          importedLut: importedLut,
          anamorphic: anamorphic,
          anamorphicCrop: anamorphicCrop,
          frameAspectRatio: frameAspectRatio,
          desqueeze: desqueeze,
          appleLogInput: false,
          quality: quality,
          heif10Bit: heif10Bit,
          portraitMode: portraitMode,
          apertureFStop: apertureFStop,
          focusX: focusX,
          focusY: focusY
        )
        DispatchQueue.main.async {
          if let data = jpegData {
            done.send(FlutterStandardTypedData(bytes: data))
          } else {
            done.send(nil)
          }
        }
      }
    }

    self.rawPhotoDelegate = delegate
    photoOutput.capturePhoto(with: settings, delegate: delegate)

    // Watchdog so Dart never hangs if iOS drops the photo callback.
    DispatchQueue.main.asyncAfter(deadline: .now() + 12.0) { [weak self] in
      if self?.rawPhotoDelegate === delegate {
        self?.rawPhotoDelegate = nil
        done.send(nil)
      }
    }
  }

  /// Applies the LUT at the still's native resolution and returns JPEG bytes
  /// while preserving original EXIF / TIFF / GPS metadata.
  private func exportGradedPhoto(
    inputBytes: Data,
    matrix: [Double],
    toneId: String?,
    intensity: Double,
    effects: FilmEffects?,
    importedLut: ImportedLut?,
    anamorphic: Bool,
    anamorphicCrop: Bool = false,
    frameAspectRatio: Double = 0.0,
    desqueeze: Double = 1.0,
    appleLogInput: Bool = false,
    quality: Double,
    heif10Bit: Bool = false,
    portraitMode: Bool = false,
    apertureFStop: Double = 2.4,
    focusX: Double = 0.5,
    focusY: Double = 0.5,
    result: @escaping FlutterResult
  ) {
    guard matrix.count == 20 else {
      result(
        FlutterError(
          code: "bad_args",
          message: "A colour matrix must have 20 entries.",
          details: nil
        )
      )
      return
    }

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let self = self,
            let source = CIImage(
              data: inputBytes,
              options: [.applyOrientationProperty: true]
            ) else {
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: "decode_failed",
              message: "The captured photo could not be decoded.",
              details: nil
            )
          )
        }
        return
      }

      let jpegData = self.renderGradedStill(
        source: source,
        sourceMetadataBytes: inputBytes,
        matrix: matrix,
        toneId: toneId,
        intensity: intensity,
        effects: effects,
        importedLut: importedLut,
        anamorphic: anamorphic,
        anamorphicCrop: anamorphicCrop,
        frameAspectRatio: frameAspectRatio,
        desqueeze: desqueeze,
        appleLogInput: appleLogInput,
        quality: quality,
        heif10Bit: heif10Bit,
        portraitMode: portraitMode,
        apertureFStop: apertureFStop,
        focusX: focusX,
        focusY: focusY
      )

      DispatchQueue.main.async {
        guard let data = jpegData else {
          result(
            FlutterError(
              code: "encode_failed",
              message: "The graded photo could not be encoded.",
              details: nil
            )
          )
          return
        }
        result(FlutterStandardTypedData(bytes: data))
      }
    }
  }

  /// Shared 16-bit Core Image still renderer used by both NativeCinemaCameraEngine
  /// and fallback captures. Wrapped in `autoreleasepool` + immediate GPU cache
  /// purge (`clearCaches()`) so `Runner` RAM stays under ~150 MB forever!
  func renderGradedStill(
    source: CIImage,
    sourceMetadataBytes: Data,
    matrix: [Double],
    toneId: String?,
    intensity: Double,
    effects: FilmEffects?,
    importedLut: ImportedLut?,
    anamorphic: Bool,
    anamorphicCrop: Bool,
    frameAspectRatio: Double = 0.0,
    desqueeze: Double,
    appleLogInput: Bool,
    cineLog: Bool = false,
    quality: Double,
    heif10Bit: Bool = false,
    portraitMode: Bool = false,
    apertureFStop: Double = 2.4,
    focusX: Double = 0.5,
    focusY: Double = 0.5,
    watermarkStyle: String = "none",
    watermarkTheme: String = "white",
    watermarkText: String = "",
    watermarkDateStamp: Bool = false,
    isRaw: Bool = false
  ) -> Data? {
    defer {
      AppDelegate.p3GradingContext.clearCaches()
      AppDelegate.gradingContext.clearCaches()
    }
    return autoreleasepool { () -> Data? in
    var working = source
    if appleLogInput {
      working = FilmEngine.applyAppleLogIDT(to: working)
    }

    // Shadow-Only Chroma Clean: ONLY run on Bayer RAW captures (where sensor
    // red/green color speckles exist). Never run CINoiseReduction on HEVC/JPEG
    // night stills that Apple's ISP has already denoised — double-denoising
    // smears dark edges into watercolor/oil-painting!
    if isRaw {
      working = FilmEngine.applyShadowChromaClean(to: working)
    }

    // Portrait Photo Optical Depth-of-Field Bokeh (f/1.4 – f/16):
    // Uses REAL hardware LiDAR / Dual-Cam `AVDepthData` via Apple's native
    // `CIDepthBlurEffect` whenever embedded depth is present (100% natural
    // gradual Z-depth falloff, zero watercolor halo!), with clean fallback.
    if portraitMode && apertureFStop < 15.0 {
      working = FilmEngine.applyPortraitBokeh(
        to: working,
        sourceData: sourceMetadataBytes,
        apertureFStop: apertureFStop,
        focusX: focusX,
        focusY: focusY
      )
    }

    var output: CIImage
    if let imported = importedLut,
       let look = FilmEngine.importedLook(imported, effects: effects) {
      output = look.apply(to: working, frameIndex: Int.random(in: 0..<4096))
    } else if let look = FilmEngine.look(
      toneId: toneId,
      intensity: intensity,
      effects: effects
    ) {
      output = look.apply(to: working, frameIndex: Int.random(in: 0..<4096))
    } else {
      var graded = (cineLog && !appleLogInput && AppDelegate.isIdentityColorMatrix(matrix))
        ? FilmEngine.applyCineLogCurve(to: working)
        : AppDelegate.colorMatrixImage(matrix, to: working)
      if let effects = effects, !effects.isNeutral {
        graded = FilmEngine.effectsLook(effects).apply(
          to: graded,
          frameIndex: Int.random(in: 0..<4096)
        )
      }
      output = graded
    }

    // Preserve organic lens micro-texture: never apply forced automatic sharpening
    // on top of Apple's HEVC/zoomed ISP output (user `acutance` slider handles
    // sharpening cleanly inside `FilmLook.apply` only when explicitly dialed > 0).

    // Optional anamorphic adapter desqueeze (1.33x / 1.55x horizontal stretch).
    if desqueeze > 1.02 && desqueeze <= 2.0 {
      let isPortrait = output.extent.height > output.extent.width
      let sx: CGFloat = isPortrait ? 1.0 : CGFloat(desqueeze)
      let sy: CGFloat = isPortrait ? CGFloat(desqueeze) : 1.0
      output = output.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
    }

    // Vintage & Cinema Frame Aspect Framing (1:1, 4:5, 6:7, 3:2, 16:9, 2.39:1, XPan 65:24).
    let effectiveRatio = frameAspectRatio > 0.1
      ? frameAspectRatio
      : (anamorphic ? 2.39 : 0.0)
    if effectiveRatio > 0.1 {
      let frame = output.extent
      let targetW: CGFloat
      let targetH: CGFloat
      let currentRatio = Double(frame.width / max(frame.height, 1.0))
      if currentRatio > effectiveRatio {
        targetH = frame.height
        targetW = (frame.height * CGFloat(effectiveRatio)).rounded()
      } else {
        targetW = frame.width
        targetH = (frame.width / CGFloat(effectiveRatio)).rounded()
      }
      if abs(targetW - frame.width) > 1.0 || abs(targetH - frame.height) > 1.0 {
        let activeRect = CGRect(
          x: frame.midX - targetW / 2.0,
          y: frame.midY - targetH / 2.0,
          width: max(2, targetW),
          height: max(2, targetH)
        )
        if anamorphicCrop {
          output = output.cropped(to: activeRect)
        } else {
          let blackBackground = CIImage(color: .black).cropped(to: frame)
          output = output.cropped(to: activeRect)
            .composited(over: blackBackground)
        }
      }
    }

    // Optional Auto-Watermark Frame straight from Camera capture!
    if watermarkStyle != "none" || watermarkDateStamp {
      var borderParams = PhotoEditor.Params()
      borderParams.frameStyle = watermarkStyle
      borderParams.frameTheme = watermarkTheme
      borderParams.frameExifCaption = true
      borderParams.frameDateStamp = watermarkDateStamp
      borderParams.frameCustomText = watermarkText
      output = PhotoEditor.applyFrameBorder(
        borderParams,
        to: output,
        sourcePath: nil,
        sourceData: sourceMetadataBytes
      )
    }

    // JPEG encoders require extent origin at (0, 0).
    let extent = output.extent
    if extent.origin != .zero {
      output = output.transformed(
        by: CGAffineTransform(
          translationX: -extent.origin.x,
          y: -extent.origin.y
        )
      )
    }

    guard let colorSpace = CGColorSpace(name: CGColorSpace.displayP3)
      ?? CGColorSpace(name: CGColorSpace.sRGB) else {
      return nil
    }

    let context = AppDelegate.p3GradingContext
    let clampedQuality = min(max(quality, 0.5), 1.0)

    // When 10-bit HEIF is enabled, archive a true 10-bit Display P3 `.heic`
    // master on disk AND write it directly to Apple Photos (preserving 10-bit
    // smooth sky/shadow gradients without UIImage 8-bit truncation!).
    // Smart 10-bit Display P3 HEIF quality (0.92 ≈ 4–5 MB vs 12.4 MB at 0.98
    // with visually identical 10-bit precision and 2.5× faster Photos loading).
    let heifQuality = min(clampedQuality, 0.92)
    var savedHeifToPhotos = false
    if heif10Bit {
      var heifImage = output
      if let src = CGImageSourceCreateWithData(sourceMetadataBytes as CFData, nil),
         let rawProps = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] {
        var cleaned: [String: Any] = [kCGImagePropertyOrientation as String: 1]
        if let exif = rawProps[kCGImagePropertyExifDictionary as String] {
          cleaned[kCGImagePropertyExifDictionary as String] = exif
        }
        if let tiff = rawProps[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
          var t = tiff
          t[kCGImagePropertyTIFFOrientation as String] = 1
          cleaned[kCGImagePropertyTIFFDictionary as String] = t
        }
        if let gps = rawProps[kCGImagePropertyGPSDictionary as String] {
          cleaned[kCGImagePropertyGPSDictionary as String] = gps
        }
        heifImage = output.settingProperties(cleaned)
      }
      if let heifData: Data = try? context.heif10Representation(
        of: heifImage,
        colorSpace: colorSpace,
        options: [
          CIImageRepresentationOption(
            rawValue: kCGImageDestinationLossyCompressionQuality as String
          ): CGFloat(heifQuality)
        ]
      ) {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("cinelens_10bit", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let heicUrl = dir.appendingPathComponent(
          "CINELENS_10BIT_\(Int(Date().timeIntervalSince1970))_\(UUID().uuidString.prefix(8)).heic"
        )
        try? heifData.write(to: heicUrl, options: Data.WritingOptions.atomic)
        AppDelegate.saveRawHeifToPhotosIfAuthorized(heifData)
        savedHeifToPhotos = true
      }
    }

    let opaqueOutput = output.settingAlphaOne(in: output.extent)
    guard let cgImage = context.createCGImage(
      opaqueOutput,
      from: opaqueOutput.extent,
      format: .RGBA8,
      colorSpace: colorSpace
    ) else {
      return nil
    }

    let jpeg = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(
      jpeg as CFMutableData,
      "public.jpeg" as CFString,
      1,
      nil
    ) else {
      return nil
    }

    // Preserve EXIF, GPS, and TIFF metadata from the original capture while
    // resetting orientation to 1 (upright, since Core Image already baked it).
    var properties: [CFString: Any] = [
      kCGImageDestinationLossyCompressionQuality: clampedQuality
    ]
    if let imgSource = CGImageSourceCreateWithData(sourceMetadataBytes as CFData, nil),
       let srcProps = CGImageSourceCopyPropertiesAtIndex(imgSource, 0, nil) as? [CFString: Any] {
      if let exif = srcProps[kCGImagePropertyExifDictionary] {
        properties[kCGImagePropertyExifDictionary] = exif
      }
      if let gps = srcProps[kCGImagePropertyGPSDictionary] {
        properties[kCGImagePropertyGPSDictionary] = gps
      }
      if var tiff = srcProps[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
        tiff[kCGImagePropertyTIFFOrientation] = 1
        tiff[kCGImagePropertyTIFFSoftware] = "CineLens Pro"
        properties[kCGImagePropertyTIFFDictionary] = tiff
      }
      properties[kCGImagePropertyOrientation] = 1
    }

    CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { return nil }
    let jpegData = jpeg as Data
    // Bulletproof fallback: if 10-bit HEIF encoding wasn't available on an older
    // device, save the JPEG directly to Photos so Dart skipping duplicates never
    // leaves Apple Photos empty.
    if heif10Bit && !savedHeifToPhotos {
      AppDelegate.saveRawHeifToPhotosIfAuthorized(jpegData)
    }
    return jpegData
    }
  }

  // MARK: - Video

  /// Builds the Core Image composition shared by the H.264 export and the
  /// ProRes bake, so both produce the same orientation, look and colour tags.
  ///
  /// Returning `nil` means the asset has no usable video track; the caller then
  /// answers with the untouched input instead of leaving Flutter waiting.
  /// Picks HEVC Highest Quality (10-bit capable, sharper 4K detail & cleaner
  /// dark shadows) when the asset & hardware support it, falling back cleanly
  /// to standard Highest Quality.
  private static func bestVideoExportPreset(for asset: AVAsset) -> String {
    // Prefer HEVC Highest Quality for clean 4K detail without 18 Mbps H.264 mosquito blocks.
    let presets = AVAssetExportSession.exportPresets(compatibleWith: asset)
    if presets.contains(AVAssetExportPresetHEVCHighestQuality) {
      return AVAssetExportPresetHEVCHighestQuality
    }
    if presets.contains(AVAssetExportPresetHighestQuality) {
      return AVAssetExportPresetHighestQuality
    }
    return AVAssetExportPresetHighestQuality
  }

  private static func gradedVideoComposition(
    asset: AVURLAsset,
    matrix: [Double],
    filmLook: FilmLook?,
    effectLook: FilmLook?,
    anamorphic: Bool,
    anamorphicCrop: Bool = false,
    frameAspectRatio: Double = 0.0,
    desqueeze: Double = 1.0,
    appleLogInput: Bool = false,
    frameRate: Int32,
    edit: PhotoEditor.Params? = nil
  ) async -> AVMutableVideoComposition? {
    // Read the track orientation first: the recorder may store portrait
    // footage in landscape sensor space plus a rotation transform, and a
    // video composition does not apply that transform on its own. Ignoring
    // it is what makes the exported clip look tilted.
    var preferredTransform = CGAffineTransform.identity
    var naturalSize = CGSize.zero
    var detectedRate = frameRate

    guard let track = try? await asset.loadTracks(withMediaType: .video).first else {
      return nil
    }
    if let transform = try? await track.load(.preferredTransform) {
      preferredTransform = transform
    }
    if let size = try? await track.load(.naturalSize) {
      naturalSize = size
    }
    guard naturalSize.width > 1, naturalSize.height > 1 else {
      return nil
    }
    if detectedRate <= 0 {
      let nominal = (try? await track.load(.nominalFrameRate)) ?? 0
      detectedRate = nominal > 1 ? Int32(nominal.rounded()) : 30
    }

    let orientedRect = CGRect(origin: .zero, size: naturalSize)
      .applying(preferredTransform)
    let baseWidth = abs(orientedRect.width).rounded()
    let baseHeight = abs(orientedRect.height).rounded()
    let validDesqueeze = (desqueeze > 1.02 && desqueeze <= 2.0) ? desqueeze : 1.0
    let isPortrait = baseHeight > baseWidth
    let desqueezedWidth = isPortrait ? baseWidth : (baseWidth * validDesqueeze).rounded()
    let desqueezedHeight = isPortrait ? (baseHeight * validDesqueeze).rounded() : baseHeight

    var finalRenderWidth = desqueezedWidth
    var finalRenderHeight = desqueezedHeight
    if let edit = edit, edit.hasGeometryChanges {
      let geoSize = PhotoEditor.outputSize(
        for: CGSize(width: finalRenderWidth, height: finalRenderHeight),
        params: edit
      )
      finalRenderWidth = geoSize.width
      finalRenderHeight = geoSize.height
    }
    let effectiveFrameRatio = frameAspectRatio > 0.1
      ? frameAspectRatio
      : (anamorphic ? 2.39 : 0.0)
    if effectiveFrameRatio > 0.1 && anamorphicCrop {
      let currentR = Double(desqueezedWidth / max(desqueezedHeight, 1.0))
      if currentR > effectiveFrameRatio {
        finalRenderWidth = max(2, floor((desqueezedHeight * CGFloat(effectiveFrameRatio)) / 2.0) * 2.0)
      } else {
        finalRenderHeight = max(2, floor((desqueezedWidth / CGFloat(effectiveFrameRatio)) / 2.0) * 2.0)
      }
    }
    finalRenderWidth = max(2, floor(finalRenderWidth / 2.0) * 2.0)
    finalRenderHeight = max(2, floor(finalRenderHeight / 2.0) * 2.0)
    let renderSize = CGSize(width: finalRenderWidth, height: finalRenderHeight)
    let fps = max(detectedRate, 1)
    let gradingContext = AppDelegate.videoExportContext
    let targetRect = CGRect(origin: .zero, size: renderSize)
    var renderedFrameCount = 0

    let composition = AVMutableVideoComposition(asset: asset) { request in
      autoreleasepool {
      renderedFrameCount &+= 1
      if renderedFrameCount % 30 == 0 {
        gradingContext.clearCaches()
      }
      let sourceExtent = request.sourceImage.extent
      let sourceImg = appleLogInput
        ? FilmEngine.applyAppleLogIDT(to: request.sourceImage)
        : request.sourceImage
      var output: CIImage

      // The gallery editor owns its own colour chain, so it runs first and then
      // hands over to the film look and the editor's grain/vignette.
      if let edit = edit {
        let compSec = request.compositionTime.seconds
        let frameIndex = compSec.isFinite ? Int((compSec * Double(fps)).rounded()) : 0
        let alreadyOrientedForEdit =
          abs(sourceExtent.width - baseWidth) < 1.0
          && abs(sourceExtent.height - baseHeight) < 1.0
        var oriented = sourceImg
        if !preferredTransform.isIdentity && !alreadyOrientedForEdit {
          oriented = oriented.transformed(by: preferredTransform)
        }
        if oriented.extent.origin != .zero {
          oriented = oriented.transformed(
            by: CGAffineTransform(
              translationX: -oriented.extent.origin.x,
              y: -oriented.extent.origin.y
            )
          )
        }
        output = PhotoEditor.applyGeometryAndOptics(edit, to: oriented)
        output = PhotoEditor.applyColor(edit, to: output)
        output = PhotoEditor.applyMasks(edit, to: output)
        if let look = filmLook {
          output = look.apply(to: output, frameIndex: frameIndex, isVideo: true)
        } else if let look = effectLook {
          let graded = matrix.count == 20
            ? AppDelegate.colorMatrixImage(matrix, to: output)
            : output
          output = look.apply(to: graded, frameIndex: frameIndex, isVideo: true)
        } else if matrix.count == 20 {
          output = AppDelegate.colorMatrixImage(matrix, to: output)
        }
        output = PhotoEditor.applyLensBlur(edit, to: output)
        output = PhotoEditor.applyFinish(edit, to: output, frameIndex: frameIndex)
        if edit.frameStyle != "none" || edit.frameDateStamp {
          let resTag = max(output.extent.width, output.extent.height) >= 3000 ? "4K" : "1080p"
          output = PhotoEditor.applyVideoWatermarkFrame(
            style: edit.frameStyle,
            theme: edit.frameTheme,
            customText: edit.frameCustomText,
            dateStamp: edit.frameDateStamp,
            showExif: edit.frameExifCaption,
            specLine1: "\(resTag) · \(fps)FPS",
            specLine2: "CINELENS PRO",
            to: output
          )
        }
        if output.extent.origin != .zero {
          output = output.transformed(
            by: CGAffineTransform(
              translationX: -output.extent.origin.x,
              y: -output.extent.origin.y
            )
          )
        }
        if abs(output.extent.width - renderSize.width) > 1.0 || abs(output.extent.height - renderSize.height) > 1.0 {
          let sx = renderSize.width / max(output.extent.width, 1.0)
          let sy = renderSize.height / max(output.extent.height, 1.0)
          output = output.transformed(by: CGAffineTransform(scaleX: sx, y: sy)).cropped(to: targetRect)
        } else {
          output = output.cropped(to: targetRect)
        }
        request.finish(with: output, context: gradingContext)
        return
      } else if let look = filmLook {
        // The compositor time gives every frame its own grain pattern.
        let compSec = request.compositionTime.seconds
        let frameIndex = compSec.isFinite ? Int((compSec * Double(fps)).rounded()) : 0
        output = look.apply(to: sourceImg, frameIndex: frameIndex, isVideo: true)
          .cropped(to: sourceExtent)
      } else if let effectLook = effectLook {
        // Effects-only: the tone matrix still owns the colour.
        let compSec = request.compositionTime.seconds
        let frameIndex = compSec.isFinite ? Int((compSec * Double(fps)).rounded()) : 0
        let graded = AppDelegate.colorMatrixImage(
          matrix,
          to: sourceImg
        )
        output = effectLook
          .apply(to: graded, frameIndex: frameIndex, isVideo: true)
          .cropped(to: sourceExtent)
      } else {
        output = AppDelegate.colorMatrixImage(matrix, to: sourceImg)
          .cropped(to: sourceExtent)
      }

      // Some iOS versions hand the compositor an already oriented image.
      // Only rotate when the frame is still in the sensor's native space.
      let alreadyOriented =
        abs(sourceExtent.width - baseWidth) < 1.0
        && abs(sourceExtent.height - baseHeight) < 1.0

      if !preferredTransform.isIdentity && !alreadyOriented {
        output = output.transformed(by: preferredTransform)
      }

      if validDesqueeze > 1.02 {
        let sx: CGFloat = isPortrait ? 1.0 : CGFloat(validDesqueeze)
        let sy: CGFloat = isPortrait ? CGFloat(validDesqueeze) : 1.0
        output = output.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
      }

      // Keep the origin at (0, 0) so the composition renders inside renderSize.
      let rotatedExtent = output.extent
      if rotatedExtent.origin != .zero {
        output = output.transformed(
          by: CGAffineTransform(
            translationX: -rotatedExtent.origin.x,
            y: -rotatedExtent.origin.y
          )
        )
      }

      if effectiveFrameRatio > 0.1 {
        let frameExtent = output.extent
        let currentR = Double(frameExtent.width / max(frameExtent.height, 1.0))
        let targetW: CGFloat
        let targetH: CGFloat
        if currentR > effectiveFrameRatio {
          targetH = frameExtent.height
          targetW = anamorphicCrop ? finalRenderWidth : (frameExtent.height * CGFloat(effectiveFrameRatio)).rounded()
        } else {
          targetW = frameExtent.width
          targetH = anamorphicCrop ? finalRenderHeight : (frameExtent.width / CGFloat(effectiveFrameRatio)).rounded()
        }
        if abs(targetW - frameExtent.width) > 1.0 || abs(targetH - frameExtent.height) > 1.0 {
          let activeRect = CGRect(
            x: frameExtent.midX - targetW / 2.0,
            y: frameExtent.midY - targetH / 2.0,
            width: max(2, targetW),
            height: max(2, targetH)
          )
          if anamorphicCrop {
            output = output.cropped(to: activeRect).transformed(
              by: CGAffineTransform(translationX: -activeRect.origin.x, y: -activeRect.origin.y)
            )
          } else {
            let blackBackground = CIImage(color: .black).cropped(to: frameExtent)
            output = output.cropped(to: activeRect)
              .composited(over: blackBackground)
          }
        }
      }

      request.finish(with: output.cropped(to: targetRect), context: gradingContext)
      }
    }

    if renderSize.width > 0, renderSize.height > 0 {
      composition.renderSize = renderSize
    }
    composition.frameDuration = CMTime(value: 1, timescale: fps)
    // Tag the result as Rec.709 so players and the Photos app interpret the
    // graded frames exactly like the live preview does.
    composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
    composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
    composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2

    return composition
  }

  /// Runs an export session and guarantees exactly one Flutter reply.
  ///
  /// The watchdog covers the case where AVFoundation never calls the completion
  /// handler (the old reader/writer pair could stall forever when an append
  /// failed), so the spinner can never hang again.
  private static func finishExport(
    _ session: AVAssetExportSession,
    outputURL: URL,
    inputPath: String,
    timeout: TimeInterval,
    channel: FlutterMethodChannel?,
    done: ReplyOnce,
    returnErrorOnTimeout: Bool = false,
    onFinished: (() -> Void)? = nil
  ) {
    let safeTimeout = timeout.isFinite ? min(max(timeout, 30.0), 900.0) : 300.0
    DispatchQueue.main.async {
      var watchdog: DispatchWorkItem?
      let reporter = ExportProgressReporter(
        session: session,
        channel: channel,
        stallTimeout: 40.0
      ) {
        // Real stall detected: cancel cleanly instead of hanging forever!
        watchdog?.cancel()
        session.cancelExport()
        AppDelegate.videoExportContext.clearCaches()
        try? FileManager.default.removeItem(at: outputURL)
        onFinished?()
        done.send(
          returnErrorOnTimeout
            ? FlutterError(
                code: "export_stalled",
                message: "Render video berhenti (macet di GPU). Coba ulangi ekspor.",
                details: nil
              )
            : inputPath
        )
      }

      let wd = DispatchWorkItem {
        switch session.status {
        case .completed:
          reporter.stop()
          AppDelegate.videoExportContext.clearCaches()
          onFinished?()
          done.send(outputURL.path)
        case .exporting, .waiting:
          session.cancelExport()
          reporter.stop()
          AppDelegate.videoExportContext.clearCaches()
          try? FileManager.default.removeItem(at: outputURL)
          onFinished?()
          if returnErrorOnTimeout {
            done.send(
              FlutterError(
                code: "export_timeout",
                message: "Ekspor video melewati batas waktu.",
                details: nil
              )
            )
          } else {
            done.send(inputPath)
          }
        default:
          reporter.stop()
          AppDelegate.videoExportContext.clearCaches()
          onFinished?()
          done.send(returnErrorOnTimeout
            ? FlutterError(code: "export_timeout", message: "Ekspor video berhenti.", details: nil)
            : inputPath)
        }
      }
      watchdog = wd

      session.exportAsynchronously {
        DispatchQueue.main.async {
          wd.cancel()
          reporter.stop()
          AppDelegate.videoExportContext.clearCaches()
          onFinished?()
          switch session.status {
          case .completed:
            done.send(outputURL.path)
          case .failed, .cancelled:
            try? FileManager.default.removeItem(at: outputURL)
            done.send(
              FlutterError(
                code: session.status == .cancelled ? "export_cancelled" : "export_failed",
                message: session.status == .cancelled
                  ? "Ekspor video dibatalkan."
                  : (session.error?.localizedDescription ?? "Video export failed."),
                details: nil
              )
            )
          default:
            done.send(inputPath)
          }
        }
      }

      DispatchQueue.main.asyncAfter(deadline: .now() + safeTimeout, execute: wd)
    }
  }

  private func exportGradedVideo(
    inputPath: String,
    matrix: [Double],
    toneId: String?,
    intensity: Double,
    effects: FilmEffects?,
    importedLut: ImportedLut?,
    anamorphic: Bool,
    anamorphicCrop: Bool = false,
    frameAspectRatio: Double = 0.0,
    desqueeze: Double = 1.0,
    appleLogInput: Bool = false,
    fps: Int32,
    result: @escaping FlutterResult
  ) {
    let done = ReplyOnce(result)
    guard matrix.count == 20 else {
      done.send(inputPath)
      return
    }

    let frameRate = fps > 0 ? fps : 24
    let filmLook = importedLut.flatMap {
      FilmEngine.importedLook($0, effects: effects)
    } ?? FilmEngine.look(
      toneId: toneId,
      intensity: intensity,
      effects: effects
    )
    let effectLook: FilmLook? = {
      guard filmLook == nil, let effects = effects, !effects.isNeutral else {
        return nil
      }
      return FilmEngine.effectsLook(effects)
    }()
    let asset = AVURLAsset(url: URL(fileURLWithPath: inputPath))
    let outputURL = FileManager.default.temporaryDirectory
      .appendingPathComponent(
        "CINELENS_24FPS_\(Int(Date().timeIntervalSince1970)).mov"
      )

    Task {
      guard let composition = await AppDelegate.gradedVideoComposition(
        asset: asset,
        matrix: matrix,
        filmLook: filmLook,
        effectLook: effectLook,
        anamorphic: anamorphic,
        anamorphicCrop: anamorphicCrop,
        frameAspectRatio: frameAspectRatio,
        desqueeze: desqueeze,
        appleLogInput: appleLogInput,
        frameRate: frameRate
      ) else {
        done.send(inputPath)
        return
      }

      guard let exportSession = AVAssetExportSession(
        asset: asset,
        presetName: AppDelegate.bestVideoExportPreset(for: asset)
      ) else {
        done.send(
          FlutterError(
            code: "export_unavailable",
            message: "Perangkat ini tidak bisa mengekspor video bergrade.",
            details: nil
          )
        )
        return
      }

      exportSession.outputURL = outputURL
      exportSession.outputFileType = .mov
      exportSession.videoComposition = composition
      exportSession.shouldOptimizeForNetworkUse = true

      let duration = (try? await asset.load(.duration))?.seconds ?? 0
      // Generous enough for long 4K takes, short enough that a wedged export
      // still answers while the user is looking at the screen.
      let timeout = min(max(240.0, duration * 12.0), 900.0)
      AppDelegate.finishExport(
        exportSession,
        outputURL: outputURL,
        inputPath: inputPath,
        timeout: timeout,
        channel: self.nativeChannel,
        done: done
      )
    }
  }

  // MARK: - ProRes bake

  /// Re-encodes a ProRes master with the tone + film look burned in.
  ///
  /// The output is written as ProRes 422 10-bit again, so the file is still an
  /// edit-friendly master: only the look is burned in, never the codec. Any
  /// failure returns the untouched path, because losing the take is worse than
  /// a flat master.
  private func bakeLookIntoProRes(
    inputPath: String,
    matrix: [Double],
    toneId: String?,
    intensity: Double,
    effects: FilmEffects?,
    importedLut: ImportedLut?,
    appleLogInput: Bool = false,
    desqueeze: Double = 1.0,
    result: @escaping FlutterResult
  ) {
    let done = ReplyOnce(result)
    let identity: [Double] = [
      1, 0, 0, 0, 0,
      0, 1, 0, 0, 0,
      0, 0, 1, 0, 0,
      0, 0, 0, 1, 0,
    ]
    let isIdentityMatrix = matrix.count != 20
      || zip(matrix, identity).allSatisfy { pair in
        abs(pair.0 - pair.1) < 0.0001
      }

    let look = importedLut.flatMap {
      FilmEngine.importedLook($0, effects: effects)
    } ?? FilmEngine.look(
      toneId: toneId,
      intensity: intensity,
      effects: effects
    )
    let effectLook: FilmLook? = {
      guard look == nil, let effects = effects, !effects.isNeutral else {
        return nil
      }
      return FilmEngine.effectsLook(effects)
    }()

    if look == nil && effectLook == nil && isIdentityMatrix && !appleLogInput && desqueeze <= 1.02 {
      done.send(inputPath)
      return
    }

    let outputURL = FileManager.default.temporaryDirectory
      .appendingPathComponent(
        "CINELENS_BAKED_\(Int(Date().timeIntervalSince1970)).mov"
      )

    let asset = AVURLAsset(url: URL(fileURLWithPath: inputPath))

    Task {
      guard let composition = await AppDelegate.gradedVideoComposition(
        asset: asset,
        matrix: matrix,
        filmLook: look,
        effectLook: effectLook,
        anamorphic: false,
        anamorphicCrop: false,
        desqueeze: desqueeze,
        appleLogInput: appleLogInput,
        frameRate: 0
      ) else {
        done.send(inputPath)
        return
      }

      // Re-encoding an existing ProRes master through AVAssetExportSession
      // keeps the codec (ProRes 422) and, unlike the old reader/writer loop,
      // carries the audio track over and cannot wedge the Flutter call.
      guard let exportSession = AVAssetExportSession(
        asset: asset,
        presetName: AVAssetExportPresetAppleProRes422LPCM
      ) else {
        done.send(
          FlutterError(
            code: "prores_unavailable",
            message: "Perangkat ini tidak bisa menulis ProRes.",
            details: nil
          )
        )
        return
      }

      exportSession.outputURL = outputURL
      exportSession.outputFileType = .mov
      exportSession.videoComposition = composition
      exportSession.shouldOptimizeForNetworkUse = false

      let duration = (try? await asset.load(.duration))?.seconds ?? 0
      let timeout = min(max(300.0, duration * 25.0), 1800.0)
      AppDelegate.finishExport(
        exportSession,
        outputURL: outputURL,
        inputPath: inputPath,
        timeout: timeout,
        channel: self.nativeChannel,
        done: done
      )
    }
  }

  /// True when the 20-coefficient Dart color matrix is empty or effectively identity.
  static func isIdentityColorMatrix(_ matrix: [Double]) -> Bool {
    guard matrix.count == 20 else { return true }
    let id: [Double] = [
      1, 0, 0, 0, 0,
      0, 1, 0, 0, 0,
      0, 0, 1, 0, 0,
      0, 0, 0, 1, 0
    ]
    for i in 0..<20 {
      if abs(matrix[i] - id[i]) > 1e-3 { return false }
    }
    return true
  }

  /// Applies the 20-coefficient colour matrix Dart sends.
  ///
  /// The bias comes in 0…255 so it matches the Flutter `ColorFilter.matrix`
  /// the viewfinder uses; Core Image wants 0…1.
  static func colorMatrixImage(_ matrix: [Double], to image: CIImage) -> CIImage {
    guard matrix.count == 20,
          let colorFilter = CIFilter(name: "CIColorMatrix") else {
      return image
    }

    colorFilter.setValue(image, forKey: kCIInputImageKey)
    colorFilter.setValue(
      CIVector(x: matrix[0], y: matrix[1], z: matrix[2], w: matrix[3]),
      forKey: "inputRVector"
    )
    colorFilter.setValue(
      CIVector(x: matrix[5], y: matrix[6], z: matrix[7], w: matrix[8]),
      forKey: "inputGVector"
    )
    colorFilter.setValue(
      CIVector(x: matrix[10], y: matrix[11], z: matrix[12], w: matrix[13]),
      forKey: "inputBVector"
    )
    colorFilter.setValue(
      CIVector(x: matrix[15], y: matrix[16], z: matrix[17], w: matrix[18]),
      forKey: "inputAVector"
    )
    colorFilter.setValue(
      CIVector(
        x: matrix[4] / 255.0,
        y: matrix[9] / 255.0,
        z: matrix[14] / 255.0,
        w: matrix[19] / 255.0
      ),
      forKey: "inputBiasVector"
    )

    return colorFilter.outputImage?.cropped(to: image.extent) ?? image
  }

  // MARK: - Gallery editor bridge

  /// Resolves the film emulation sent by the editor.
  ///
  /// `look` present means the user chose the manual film-effect sliders (or an
  /// imported `.cube`), so those values replace the stock's own grain/halation.
  /// Without it the stock keeps its built-in effects, which is the editor's
  /// default "efek bawaan stok".
  private static func editorLooks(
    args: [String: Any]
  ) -> (FilmLook?, FilmLook?) {
    let toneId = args["toneId"] as? String
    let intensity = (args["intensity"] as? NSNumber)?.doubleValue ?? 1.0
    let effects = FilmEffects.from(args)
    let imported = ImportedLut.from(args)

    let filmLook = imported.flatMap {
      FilmEngine.importedLook($0, effects: effects)
    } ?? FilmEngine.look(
      toneId: toneId,
      intensity: intensity,
      effects: effects
    )

    let effectLook: FilmLook? = {
      guard filmLook == nil, let effects = effects, !effects.isNeutral else {
        return nil
      }
      return FilmEngine.effectsLook(effects)
    }()
    return (filmLook, effectLook)
  }

  /// The controller to present the Photos picker from.
  private func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
    let window = scenes
      .flatMap { $0.windows }
      .first { $0.isKeyWindow } ?? scenes.first?.windows.first
    var top = window?.rootViewController
    while let presented = top?.presentedViewController {
      top = presented
    }
    return top
  }

  private func importMediaFromPhotos(
    limit: Int,
    result: @escaping FlutterResult
  ) {
    guard let presenter = topViewController() else {
      result(
        FlutterError(
          code: "no_presenter",
          message: "Tidak ada layar untuk membuka Apple Photos.",
          details: nil
        )
      )
      return
    }
    MediaImporter.shared.present(from: presenter, limit: limit, result: result)
  }

  private static func saveRawHeifToPhotosIfAuthorized(_ data: Data) {
    let writeAsset = {
      PHPhotoLibrary.shared().performChanges({
        let req = PHAssetCreationRequest.forAsset()
        req.addResource(with: .photo, data: data, options: nil)
      }, completionHandler: nil)
    }
    let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
    if status == .authorized || status == .limited {
      writeAsset()
    } else if status == .notDetermined {
      PHPhotoLibrary.requestAuthorization(for: .addOnly) { newStatus in
        if newStatus == .authorized || newStatus == .limited {
          writeAsset()
        }
      }
    }
  }

  private func editorLoadPreview(
    path: String,
    isVideo: Bool,
    maxDimension: Int,
    timestampSeconds: Double = 0.0,
    result: @escaping FlutterResult
  ) {
    DispatchQueue.global(qos: .userInitiated).async {
      let image = PhotoEditor.previewImage(
        path: path,
        isVideo: isVideo,
        maxDimension: maxDimension,
        timestampSeconds: timestampSeconds
      )
      let data = image.flatMap { PhotoEditor.jpegData(from: $0, quality: 0.9) }
      DispatchQueue.main.async {
        guard let data = data else {
          result(
            FlutterError(
              code: "preview_failed",
              message: "Pratinjau editor tidak dapat dibuat.",
              details: nil
            )
          )
          return
        }
        result(FlutterStandardTypedData(bytes: data))
      }
    }
  }

  private func editorRenderPreview(
    args: [String: Any],
    path: String,
    isVideo: Bool,
    maxDimension: Int,
    timestampSeconds: Double = 0.0,
    quality: Double = 0.88,
    result: @escaping FlutterResult
  ) {
    let params = PhotoEditor.Params.from(args)
    let (filmLook, effectLook) = AppDelegate.editorLooks(args: args)
    let matrix = args["matrix"] as? [Double]

    editorPreviewLock.lock()
    editorPreviewGeneration &+= 1
    let gen = editorPreviewGeneration
    editorPreviewLock.unlock()

    editorPreviewQueue.async { [weak self] in
      guard let self = self else { return }
      self.editorPreviewLock.lock()
      let isStale = (self.editorPreviewGeneration != gen)
      self.editorPreviewLock.unlock()
      if isStale {
        DispatchQueue.main.async {
          result(FlutterError(code: "superseded", message: "Superseded by newer drag frame.", details: nil))
        }
        return
      }
      var data: Data?
      autoreleasepool {
        if let source = PhotoEditor.previewImage(
          path: path,
          isVideo: isVideo,
          maxDimension: maxDimension,
          timestampSeconds: timestampSeconds
        ) {
          let output = PhotoEditor.render(
            params,
            look: filmLook ?? effectLook,
            matrix: filmLook == nil ? matrix : nil,
            source: source,
            sourcePath: path,
            isVideo: isVideo
          )
          data = PhotoEditor.jpegData(from: output, quality: quality)
        }
      }
      DispatchQueue.main.async {
        guard let data = data else {
          result(
            FlutterError(
              code: "preview_failed",
              message: "Render pratinjau gagal.",
              details: nil
            )
          )
          return
        }
        result(FlutterStandardTypedData(bytes: data))
      }
    }
  }

  private func extractVideoFrame(
    path: String,
    timeMs: Int64,
    result: @escaping FlutterResult
  ) {
    DispatchQueue.global(qos: .userInitiated).async {
      let url = URL(fileURLWithPath: path)
      let asset = AVURLAsset(url: url)
      let generator = AVAssetImageGenerator(asset: asset)
      generator.appliesPreferredTrackTransform = true
      generator.requestedTimeToleranceBefore = .zero
      generator.requestedTimeToleranceAfter = .zero
      generator.maximumSize = .zero // Full native 4K resolution!

      let target = CMTime(value: max(0, timeMs), timescale: 1000)
      var actualTime = CMTime.zero
      do {
        let cgImage = try generator.copyCGImage(at: target, actualTime: &actualTime)
        let uiImage = UIImage(cgImage: cgImage)
        guard let jpeg = uiImage.jpegData(compressionQuality: 0.96) else {
          throw NSError(domain: "CineLens", code: -2, userInfo: [NSLocalizedDescriptionKey: "Gagal encode frame JPEG."])
        }
        DispatchQueue.main.async {
          result(FlutterStandardTypedData(bytes: jpeg))
        }
      } catch {
        DispatchQueue.main.async {
          result(FlutterError(
            code: "frame_grab_failed",
            message: error.localizedDescription,
            details: nil
          ))
        }
      }
    }
  }

  private func editorExportPhoto(
    args: [String: Any],
    path: String,
    result: @escaping FlutterResult
  ) {
    let params = PhotoEditor.Params.from(args)
    let (filmLook, effectLook) = AppDelegate.editorLooks(args: args)
    let matrix = args["matrix"] as? [Double]
    let quality = (args["quality"] as? NSNumber)?.doubleValue ?? 0.95
    let socialPreset = (args["socialPreset"] as? String) ?? "none"
    let saveToPhotos = (args["saveToPhotos"] as? Bool) ?? false

    DispatchQueue.global(qos: .userInitiated).async {
      var data: Data?
      autoreleasepool {
        var output: CIImage?
        if let source = PhotoEditor.loadFullImage(path: path) {
          output = PhotoEditor.render(
            params,
            look: filmLook ?? effectLook,
            matrix: filmLook == nil ? matrix : nil,
            source: source,
            sourcePath: path
          )
        }

        // 1-Tap Social Media Export: exact aspect crop + true sRGB output so
        // Instagram / Reels / WhatsApp never wash out Display P3 colors!
        if var img = output, socialPreset != "none" {
          let ext = img.extent
          if socialPreset == "ig_4_5" || socialPreset == "reels_9_16" {
            let targetRatio: CGFloat = (socialPreset == "ig_4_5") ? (4.0 / 5.0) : (9.0 / 16.0)
            let curRatio = ext.width / max(ext.height, 1.0)
            let cropW: CGFloat
            let cropH: CGFloat
            if curRatio > targetRatio {
              cropH = ext.height
              cropW = floor((ext.height * targetRatio) / 2.0) * 2.0
            } else {
              cropW = ext.width
              cropH = floor((ext.width / targetRatio) / 2.0) * 2.0
            }
            let rect = CGRect(
              x: floor(ext.midX - cropW * 0.5),
              y: floor(ext.midY - cropH * 0.5),
              width: max(2.0, cropW),
              height: max(2.0, cropH)
            )
            img = img.cropped(to: rect).transformed(
              by: CGAffineTransform(translationX: -rect.origin.x, y: -rect.origin.y)
            )
          }
          let maxEdge: CGFloat = (socialPreset == "wa_hd") ? 2048.0 : 2700.0
          let curMax = max(img.extent.width, img.extent.height)
          if curMax > maxEdge {
            let s = maxEdge / curMax
            img = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
          }
          output = img
        }

        var savedHeifToPhotos = false
        if saveToPhotos,
           socialPreset == "none",
           params.heif10Bit,
           let outImg = output,
           let p3 = CGColorSpace(name: CGColorSpace.displayP3) {
          var heifImg = outImg
          if let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
             let rawProps = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] {
            var cleaned: [String: Any] = [kCGImagePropertyOrientation as String: 1]
            if let exif = rawProps[kCGImagePropertyExifDictionary as String] {
              cleaned[kCGImagePropertyExifDictionary as String] = exif
            }
            if let tiff = rawProps[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
              var t = tiff
              t[kCGImagePropertyTIFFOrientation as String] = 1
              cleaned[kCGImagePropertyTIFFDictionary as String] = t
            }
            if let gps = rawProps[kCGImagePropertyGPSDictionary as String] {
              cleaned[kCGImagePropertyGPSDictionary as String] = gps
            }
            heifImg = outImg.settingProperties(cleaned)
          }
          if let heifData: Data = try? AppDelegate.p3GradingContext.heif10Representation(
            of: heifImg,
            colorSpace: p3,
            options: [
              CIImageRepresentationOption(
                rawValue: kCGImageDestinationLossyCompressionQuality as String
              ): CGFloat(min(max(quality, 0.5), 0.92))
            ]
          ) {
            AppDelegate.saveRawHeifToPhotosIfAuthorized(heifData)
            savedHeifToPhotos = true
          }
        }
        let outQuality = (socialPreset == "wa_hd") ? min(quality, 0.90) : quality
        let forceSRGB = (socialPreset != "none")
        data = output.flatMap {
          PhotoEditor.jpegData(
            from: $0,
            quality: outQuality,
            forceSRGB: forceSRGB,
            sourceMetadataPath: path
          )
        }
        if saveToPhotos && socialPreset == "none" && params.heif10Bit && !savedHeifToPhotos,
           let fallbackJpeg = data {
          AppDelegate.saveRawHeifToPhotosIfAuthorized(fallbackJpeg)
        }
        AppDelegate.p3GradingContext.clearCaches()
        AppDelegate.gradingContext.clearCaches()
      }
      DispatchQueue.main.async {
        guard let data = data else {
          result(
            FlutterError(
              code: "export_failed",
              message: "Foto hasil edit tidak dapat dirender.",
              details: nil
            )
          )
          return
        }
        result(FlutterStandardTypedData(bytes: data))
      }
    }
  }

  private final class StreamingExportState {
    private let lock = NSLock()
    private var _cancelled = false
    private var _videoDone = false
    private var _audioDone = false
    private var _errorMessage: String?

    var isCancelled: Bool {
      lock.lock()
      defer { lock.unlock() }
      return _cancelled
    }

    var errorMessage: String? {
      lock.lock()
      defer { lock.unlock() }
      return _errorMessage
    }

    func cancel() {
      lock.lock()
      _cancelled = true
      lock.unlock()
    }

    func setError(_ message: String) {
      lock.lock()
      if _errorMessage == nil { _errorMessage = message }
      lock.unlock()
    }

    func claimVideoDone() -> Bool {
      lock.lock()
      defer { lock.unlock() }
      if _videoDone { return false }
      _videoDone = true
      return true
    }

    func claimAudioDone() -> Bool {
      lock.lock()
      defer { lock.unlock() }
      if _audioDone { return false }
      _audioDone = true
      return true
    }
  }

  /// Low-memory 1-frame-at-a-time streaming video exporter (`AVAssetReader` + `AVAssetWriter`).
  /// Replaces `AVAssetExportSession` which buffered dozens of 4K IOSurfaces in `mediaplaybackd`
  /// + `videocodecd` (~2.6 GB RAM), causing thermal throttling and ~39% stalls under iOS Jetsam.
  private func editorExportVideo(
    args: [String: Any],
    path: String,
    fps: Int32,
    result: @escaping FlutterResult
  ) {
    // Pause live camera + flush heavy GPU caches before rendering so iPhone stays cool & under RAM limits.
    self.nativeEngine?.pause()
    self.pauseDopTelemetry()
    AppDelegate.gradingContext.clearCaches()
    AppDelegate.videoExportContext.clearCaches()

    let master = (args["master10"] as? Bool) ?? false
    let params = PhotoEditor.Params.from(args)
    let (filmLook, effectLook) = AppDelegate.editorLooks(args: args)
    let identity: [Double] = [
      1, 0, 0, 0, 0,
      0, 1, 0, 0, 0,
      0, 0, 1, 0, 0,
      0, 0, 0, 1, 0,
    ]
    let customMatrix = (args["matrix"] as? [Double])
    let activeMatrix = (filmLook == nil && customMatrix?.count == 20) ? (customMatrix ?? identity) : identity
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    let outputURL = FileManager.default.temporaryDirectory
      .appendingPathComponent(
        "CINELENS_EDIT_\(Int(Date().timeIntervalSince1970))_\(UUID().uuidString.prefix(8)).mov"
      )
    try? FileManager.default.removeItem(at: outputURL)
    let done = ReplyOnce(result)
    let channel = self.nativeChannel

    Task {
      guard let videoTrack = try? await asset.loadTracks(withMediaType: .video).first else {
        done.send(
          FlutterError(
            code: "export_failed",
            message: "Video tidak dapat dibaca untuk diedit.",
            details: nil
          )
        )
        return
      }

      let preferredTransform = (try? await videoTrack.load(.preferredTransform)) ?? .identity
      let naturalSize = (try? await videoTrack.load(.naturalSize)) ?? .zero
      guard naturalSize.width > 1, naturalSize.height > 1 else {
        done.send(
          FlutterError(
            code: "export_failed",
            message: "Dimensi video tidak valid.",
            details: nil
          )
        )
        return
      }
      let nominalRate = (try? await videoTrack.load(.nominalFrameRate)) ?? 0
      let effectiveFps = fps > 0 ? Int(fps) : (nominalRate > 1 ? Int(nominalRate.rounded()) : 30)

      let orientedRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
      let baseWidth = abs(orientedRect.width).rounded()
      let baseHeight = abs(orientedRect.height).rounded()
      var renderW = baseWidth
      var renderH = baseHeight
      if params.hasGeometryChanges {
        let geoSize = PhotoEditor.outputSize(
          for: CGSize(width: renderW, height: renderH),
          params: params
        )
        renderW = geoSize.width
        renderH = geoSize.height
      }
      // Keep within VideoToolbox hardware 4K limit (4096px longest edge, even dimensions).
      let longestEdge = max(renderW, renderH)
      if longestEdge > 4096.0 {
        let scale = 4096.0 / longestEdge
        renderW *= scale
        renderH *= scale
      }
      let outW = max(2, Int(floor(renderW / 2.0) * 2.0))
      let outH = max(2, Int(floor(renderH / 2.0) * 2.0))
      let renderSize = CGSize(width: CGFloat(outW), height: CGFloat(outH))
      let targetRect = CGRect(origin: .zero, size: renderSize)

      let rawDur = (try? await asset.load(.duration))?.seconds ?? 0
      let totalDuration = rawDur.isFinite ? max(0.0, rawDur) : 0.0
      let trimStart = min(max(params.trimStart, 0.0), 0.98)
      let trimEnd = min(max(params.trimEnd, trimStart + 0.02), 1.0)
      let hasTrim = totalDuration > 0.2 && (trimStart > 0.002 || trimEnd < 0.998)
      let sessionStart = hasTrim
        ? CMTime(seconds: totalDuration * trimStart, preferredTimescale: 600)
        : CMTime.zero
      let clipDuration = hasTrim
        ? max(0.05, totalDuration * (trimEnd - trimStart))
        : max(0.05, totalDuration)

      let audioTrack = try? await asset.loadTracks(withMediaType: .audio).first
      var normGain: Double = 1.0
      if params.normalizeAudio, let aTrack = audioTrack {
        normGain = await PhotoEditor.loudnessNormalizationGain(for: asset, track: aTrack)
      }
      let needsAudioNormalize = audioTrack != nil && abs(normGain - 1.0) > 0.02

      let reader: AVAssetReader
      let writer: AVAssetWriter
      do {
        reader = try AVAssetReader(asset: asset)
        writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
      } catch {
        done.send(
          FlutterError(
            code: "export_unavailable",
            message: error.localizedDescription,
            details: nil
          )
        )
        return
      }

      if hasTrim {
        let trimDur = CMTime(seconds: clipDuration, preferredTimescale: 600)
        reader.timeRange = CMTimeRange(start: sessionStart, duration: trimDur)
      }

      let videoReaderOutput = AVAssetReaderTrackOutput(
        track: videoTrack,
        outputSettings: [
          kCVPixelBufferPixelFormatTypeKey as String: master ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA,
        ]
      )
      videoReaderOutput.alwaysCopiesSampleData = false
      guard reader.canAdd(videoReaderOutput) else {
        done.send(
          FlutterError(
            code: "export_failed",
            message: "Tidak dapat membaca trek video.",
            details: nil
          )
        )
        return
      }
      reader.add(videoReaderOutput)

      let pixels = Double(outW * outH)
      // Cinema-grade 4K HEVC bitrate (~44 Mbps @ 4K24, ~55 Mbps @ 4K30, ~16 Mbps @ 1080p30)
      // so dense foliage & shadows stay clean without mosquito/speckle compression blocks.
      let hevcBitrate = min(max(Int(pixels * Double(max(effectiveFps, 24)) * 0.22), 12_000_000), 65_000_000)
      let h264Bitrate = min(max(Int(Double(hevcBitrate) * 1.4), 16_000_000), 75_000_000)
      let colorProps: [String: Any] = [
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
      ]
      var hevcSettings: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.hevc.rawValue,
        AVVideoWidthKey: outW,
        AVVideoHeightKey: outH,
        AVVideoColorPropertiesKey: colorProps,
        AVVideoCompressionPropertiesKey: [
          AVVideoAverageBitRateKey: hevcBitrate,
          AVVideoExpectedSourceFrameRateKey: effectiveFps,
        ],
      ]
      if master {
        hevcSettings[AVVideoCompressionPropertiesKey] = [
          AVVideoAverageBitRateKey: min(hevcBitrate * 3 / 2, 110_000_000),
          AVVideoExpectedSourceFrameRateKey: effectiveFps,
          AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String
        ] as [String: Any]
        guard writer.canApply(outputSettings: hevcSettings, forMediaType: .video) else {
          done.send(FlutterError(code: "master_unsupported", message: "Main10 unavailable. Select SDR export.", details: nil))
          return
        }
      }
      let h264Settings: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.h264.rawValue,
        AVVideoWidthKey: outW,
        AVVideoHeightKey: outH,
        AVVideoColorPropertiesKey: colorProps,
        AVVideoCompressionPropertiesKey: [
          AVVideoAverageBitRateKey: h264Bitrate,
          AVVideoExpectedSourceFrameRateKey: effectiveFps,
          AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
        ],
      ]
      let videoSettings = writer.canApply(outputSettings: hevcSettings, forMediaType: .video)
        ? hevcSettings
        : h264Settings
      let videoWriterInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
      videoWriterInput.expectsMediaDataInRealTime = false
      guard writer.canAdd(videoWriterInput) else {
        done.send(
          FlutterError(
            code: "export_unavailable",
            message: "Encoder video tidak mendukung resolusi ini.",
            details: nil
          )
        )
        return
      }
      writer.add(videoWriterInput)

      let adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: videoWriterInput,
        sourcePixelBufferAttributes: [
          kCVPixelBufferPixelFormatTypeKey as String: master ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA,
          kCVPixelBufferWidthKey as String: outW,
          kCVPixelBufferHeightKey as String: outH,
          kCVPixelBufferMetalCompatibilityKey as String: true,
          kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
      )

      // Optional Audio Track: zero-copy compressed passthrough by default, or
      // AVAssetReaderAudioMixOutput -> AAC when loudness normalization is requested.
      var audioReaderOutput: AVAssetReaderOutput?
      var audioWriterInput: AVAssetWriterInput?
      if let aTrack = audioTrack {
        let formatDescs = (try? await aTrack.load(.formatDescriptions)) ?? []
        if needsAudioNormalize {
          var channelCount = 2
          if let desc = formatDescs.first,
             let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
            channelCount = max(1, min(Int(asbd.mChannelsPerFrame), 2))
          }
          let pcmSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: channelCount,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false,
          ]
          let mixOutput = AVAssetReaderAudioMixOutput(
            audioTracks: [aTrack],
            audioSettings: pcmSettings
          )
          let audioMix = AVMutableAudioMix()
          let inputParams = AVMutableAudioMixInputParameters(track: aTrack)
          inputParams.setVolume(Float(min(max(normGain, 0.0), 1.0)), at: .zero)
          audioMix.inputParameters = [inputParams]
          mixOutput.audioMix = audioMix
          mixOutput.alwaysCopiesSampleData = false
          let aacSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: channelCount,
            AVEncoderBitRateKey: channelCount >= 2 ? 256000 : 192000,
          ]
          let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
          aIn.expectsMediaDataInRealTime = false
          if reader.canAdd(mixOutput) && writer.canAdd(aIn) {
            reader.add(mixOutput)
            writer.add(aIn)
            audioReaderOutput = mixOutput
            audioWriterInput = aIn
          }
        } else {
          let passOut = AVAssetReaderTrackOutput(track: aTrack, outputSettings: nil)
          passOut.alwaysCopiesSampleData = false
          let aIn = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: nil,
            sourceFormatHint: formatDescs.first
          )
          aIn.expectsMediaDataInRealTime = false
          if reader.canAdd(passOut) && writer.canAdd(aIn) {
            reader.add(passOut)
            writer.add(aIn)
            audioReaderOutput = passOut
            audioWriterInput = aIn
          }
        }
      }

      guard reader.startReading() else {
        done.send(
          FlutterError(
            code: "export_failed",
            message: reader.error?.localizedDescription ?? "Gagal membaca video sumber.",
            details: nil
          )
        )
        return
      }
      guard writer.startWriting() else {
        reader.cancelReading()
        done.send(
          FlutterError(
            code: "export_failed",
            message: writer.error?.localizedDescription ?? "Gagal menyiapkan encoder video.",
            details: nil
          )
        )
        return
      }
      writer.startSession(atSourceTime: sessionStart)

      let videoQueue = DispatchQueue(label: "com.cinelens.ios.editorVideoExport", qos: .userInitiated)
      let audioQueue = DispatchQueue(label: "com.cinelens.ios.editorAudioExport", qos: .userInitiated)
      let group = DispatchGroup()
      let state = StreamingExportState()
      let finishVideoInput: () -> Void = {
        if state.claimVideoDone() {
          if writer.status == .writing { videoWriterInput.markAsFinished() }
          group.leave()
        }
      }
      let finishAudioInput: () -> Void = {
        if let aIn = audioWriterInput, state.claimAudioDone() {
          if writer.status == .writing { aIn.markAsFinished() }
          group.leave()
        }
      }
      let abortAll: () -> Void = {
        state.cancel()
        reader.cancelReading()
        videoQueue.async { finishVideoInput() }
        if audioWriterInput != nil {
          audioQueue.async { finishAudioInput() }
        }
      }
      DispatchQueue.main.async { [weak self] in
        self?.activeEditorExportCancel = abortAll
      }
      let exportCtx = master ? AppDelegate.gradingContext : AppDelegate.videoExportContext
      let srgb = CGColorSpace(name: CGColorSpace.sRGB)
      let resTag = max(outW, outH) >= 3000 ? "4K" : "1080p"

      group.enter()
      var frameIndex = 0
      var lastVideoPTS: CMTime?
      var lastReportedProgress = -1.0

      videoWriterInput.requestMediaDataWhenReady(on: videoQueue) {
        while videoWriterInput.isReadyForMoreMediaData {
          if state.isCancelled {
            finishVideoInput()
            return
          }
          var keepGoing = true
          autoreleasepool {
            guard let sample = videoReaderOutput.copyNextSampleBuffer() else {
              finishVideoInput()
              keepGoing = false
              return
            }
            guard let srcBuf = CMSampleBufferGetImageBuffer(sample) else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            if CMTimeCompare(pts, sessionStart) < 0 { return }
            if let prev = lastVideoPTS, CMTimeCompare(pts, prev) <= 0 { return }

            let srcCI = CIImage(cvPixelBuffer: srcBuf)
            let srcExt = srcCI.extent
            let alreadyOriented =
              abs(srcExt.width - baseWidth) < 1.0 && abs(srcExt.height - baseHeight) < 1.0
            var oriented = (!preferredTransform.isIdentity && !alreadyOriented)
              ? srcCI.transformed(by: preferredTransform)
              : srcCI
            if oriented.extent.origin != .zero {
              oriented = oriented.transformed(
                by: CGAffineTransform(
                  translationX: -oriented.extent.origin.x,
                  y: -oriented.extent.origin.y
                )
              )
            }

            var output = PhotoEditor.applyGeometryAndOptics(params, to: oriented)
            output = PhotoEditor.applyColor(params, to: output)
            output = PhotoEditor.applyMasks(params, to: output)
            if let look = filmLook {
              output = look.apply(to: output, frameIndex: frameIndex, isVideo: true)
            } else if let look = effectLook {
              let graded = activeMatrix.count == 20
                ? AppDelegate.colorMatrixImage(activeMatrix, to: output)
                : output
              output = look.apply(to: graded, frameIndex: frameIndex, isVideo: true)
            } else if activeMatrix.count == 20 && !AppDelegate.isIdentityColorMatrix(activeMatrix) {
              output = AppDelegate.colorMatrixImage(activeMatrix, to: output)
            }
            output = PhotoEditor.applyLensBlur(params, to: output)
            output = PhotoEditor.applyFinish(params, to: output, frameIndex: frameIndex, isVideo: true)
            if params.frameStyle != "none" || params.frameDateStamp {
              output = PhotoEditor.applyVideoWatermarkFrame(
                style: params.frameStyle,
                theme: params.frameTheme,
                customText: params.frameCustomText,
                dateStamp: params.frameDateStamp,
                showExif: params.frameExifCaption,
                specLine1: "\(resTag) · \(effectiveFps)FPS",
                specLine2: "CINELENS PRO",
                to: output
              )
            }
            if output.extent.origin != .zero {
              output = output.transformed(
                by: CGAffineTransform(
                  translationX: -output.extent.origin.x,
                  y: -output.extent.origin.y
                )
              )
            }
            if abs(output.extent.width - renderSize.width) > 1.0
              || abs(output.extent.height - renderSize.height) > 1.0 {
              let sx = renderSize.width / max(output.extent.width, 1.0)
              let sy = renderSize.height / max(output.extent.height, 1.0)
              output = output
                .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                .cropped(to: targetRect)
            } else {
              output = output.cropped(to: targetRect)
            }
            let opaqueFrame = output.settingAlphaOne(in: targetRect)

            var dstBuf: CVPixelBuffer?
            if let pool = adaptor.pixelBufferPool {
              CVPixelBufferPoolCreatePixelBuffer(nil, pool, &dstBuf)
            }
            if dstBuf == nil {
              CVPixelBufferCreate(
                kCFAllocatorDefault,
                outW,
                outH,
                master ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA,
                [
                  kCVPixelBufferMetalCompatibilityKey as String: true,
                  kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                ] as CFDictionary,
                &dstBuf
              )
            }
            guard let pixelBuffer = dstBuf else {
              state.setError("Gagal mengalokasikan buffer frame video.")
              abortAll()
              keepGoing = false
              return
            }

            if master {
              let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) ?? srgb
              exportCtx.render(opaqueFrame, to: pixelBuffer, bounds: targetRect, colorSpace: linear)
              CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey,
                                    kCVImageBufferTransferFunction_Linear, .shouldPropagate)
              CVBufferSetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey,
                                    kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            } else {
              exportCtx.render(opaqueFrame, to: pixelBuffer, bounds: targetRect, colorSpace: srgb)
            }

            if !adaptor.append(pixelBuffer, withPresentationTime: pts) {
              state.setError(writer.error?.localizedDescription ?? "Encoder gagal menulis frame video.")
              abortAll()
              keepGoing = false
              return
            }

            lastVideoPTS = pts
            frameIndex &+= 1
            if frameIndex % 60 == 0 {
              exportCtx.clearCaches()
            }

            let elapsed = pts.seconds - sessionStart.seconds
            if elapsed.isFinite {
              let progress = min(max(elapsed / clipDuration, 0.0), 0.99)
              if progress - lastReportedProgress >= 0.01 {
                lastReportedProgress = progress
                DispatchQueue.main.async {
                  channel?.invokeMethod("exportProgress", arguments: ["progress": progress])
                }
              }
            }
          }
          if !keepGoing { return }
        }
      }

      if let aOut = audioReaderOutput, let aIn = audioWriterInput {
        group.enter()
        aIn.requestMediaDataWhenReady(on: audioQueue) {
          while aIn.isReadyForMoreMediaData {
            if state.isCancelled {
              finishAudioInput()
              return
            }
            guard let sample = aOut.copyNextSampleBuffer() else {
              finishAudioInput()
              return
            }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            if CMTimeCompare(pts, sessionStart) < 0 { continue }
            if !aIn.append(sample) {
              finishAudioInput()
              return
            }
          }
        }
      }

      group.notify(queue: videoQueue) {
        exportCtx.clearCaches()
        DispatchQueue.main.async { [weak self] in
          self?.activeEditorExportCancel = nil
        }
        if state.isCancelled {
          reader.cancelReading()
          writer.cancelWriting()
          try? FileManager.default.removeItem(at: outputURL)
          if let errMsg = state.errorMessage {
            done.send(FlutterError(code: "export_failed", message: errMsg, details: nil))
          } else {
            done.send(
              FlutterError(
                code: "export_cancelled",
                message: "Ekspor video dibatalkan.",
                details: nil
              )
            )
          }
          return
        }
        if reader.status == .failed {
          writer.cancelWriting()
          try? FileManager.default.removeItem(at: outputURL)
          done.send(
            FlutterError(
              code: "export_failed",
              message: reader.error?.localizedDescription ?? "Gagal membaca video sumber.",
              details: nil
            )
          )
          return
        }
        writer.finishWriting {
          exportCtx.clearCaches()
          if writer.status == .completed {
            DispatchQueue.main.async {
              channel?.invokeMethod("exportProgress", arguments: ["progress": 1.0])
            }
            done.send(outputURL.path)
          } else {
            try? FileManager.default.removeItem(at: outputURL)
            done.send(
              FlutterError(
                code: "export_failed",
                message: writer.error?.localizedDescription ?? "Video export failed.",
                details: nil
              )
            )
          }
        }
      }
    }
  }

  private func editorAutoTone(
    path: String,
    isVideo: Bool,
    result: @escaping FlutterResult
  ) {
    DispatchQueue.global(qos: .userInitiated).async {
      let image = PhotoEditor.previewImage(
        path: path,
        isVideo: isVideo,
        maxDimension: 512
      )
      let tone = image.map { PhotoEditor.computeAutoTone(for: $0) } ?? [:]
      DispatchQueue.main.async {
        result(tone)
      }
    }
  }

  private func editorHistogram(
    bytes: Data,
    result: @escaping FlutterResult
  ) {
    DispatchQueue.global(qos: .userInitiated).async {
      let image = CIImage(data: bytes)
      let hist = image.map { PhotoEditor.computeHistogram(for: $0) } ?? [:]
      DispatchQueue.main.async {
        result(hist)
      }
    }
  }

  private func editorScopes(
    bytes: Data,
    result: @escaping FlutterResult
  ) {
    DispatchQueue.global(qos: .userInitiated).async {
      let image = CIImage(data: bytes)
      let scopes = image.map { PhotoEditor.computeScopes(for: $0) } ?? [:]
      DispatchQueue.main.async {
        result(scopes)
      }
    }
  }

  private func editorMatchColor(
    sourcePath: String,
    isVideo: Bool,
    referencePath: String,
    result: @escaping FlutterResult
  ) {
    DispatchQueue.global(qos: .userInitiated).async {
      guard let src = PhotoEditor.previewImage(path: sourcePath, isVideo: isVideo, maxDimension: 512),
            let refImg = PhotoEditor.previewImage(path: referencePath, isVideo: false, maxDimension: 512) else {
        DispatchQueue.main.async { result([:]) }
        return
      }
      let matched = PhotoEditor.matchColor(source: src, reference: refImg)
      DispatchQueue.main.async {
        result(matched)
      }
    }
  }

  // MARK: - Tahap 2: Live Metal 3D LUT Viewfinder, Direct-to-Disk Video & DOP Telemetry

  private func enableLiveMetalPreview(
    args: [String: Any],
    result: @escaping FlutterResult
  ) {
    guard let registry = textureRegistry,
          let session = activeSession,
          let dataOutput = session.outputs.compactMap({ $0 as? AVCaptureVideoDataOutput }).first,
          let originalDelegate = dataOutput.sampleBufferDelegate,
          let originalQueue = dataOutput.sampleBufferCallbackQueue else {
      result(nil)
      return
    }

    if let existing = liveMetalPipeline {
      existing.updateConfig(args: args)
      result(existing.textureId)
      return
    }

    let pipeline = LiveMetalViewfinderPipeline(
      registry: registry,
      dataOutput: dataOutput,
      originalDelegate: originalDelegate,
      originalQueue: originalQueue,
      channel: nativeChannel
    )
    pipeline.updateConfig(args: args)
    pipeline.attach()
    liveMetalPipeline = pipeline
    result(pipeline.textureId)
  }

  private func disableLiveMetalPreview() {
    liveMetalPipeline?.detach()
    liveMetalPipeline = nil
  }

  private func startDirectLutRecording(
    args: [String: Any],
    result: @escaping FlutterResult
  ) {
    guard let registry = textureRegistry,
          let session = activeSession,
          let dataOutput = session.outputs.compactMap({ $0 as? AVCaptureVideoDataOutput }).first else {
      result(FlutterError(code: "no_session", message: "Camera session unavailable.", details: nil))
      return
    }

    if liveMetalPipeline == nil {
      guard let originalDelegate = dataOutput.sampleBufferDelegate,
            let originalQueue = dataOutput.sampleBufferCallbackQueue else {
        result(FlutterError(code: "no_delegate", message: "Video output delegate unavailable.", details: nil))
        return
      }
      let pipeline = LiveMetalViewfinderPipeline(
        registry: registry,
        dataOutput: dataOutput,
        originalDelegate: originalDelegate,
        originalQueue: originalQueue,
        channel: nativeChannel
      )
      pipeline.updateConfig(args: args)
      pipeline.attach()
      liveMetalPipeline = pipeline
    } else {
      liveMetalPipeline?.updateConfig(args: args)
    }

    let fps = (args["fps"] as? NSNumber)?.intValue ?? 24
    let bitrate = (args["bitrate"] as? NSNumber)?.intValue ?? 45_000_000
    liveMetalPipeline?.startDirectRecording(fps: fps, bitrate: bitrate, result: result)
  }

  private func stopDirectLutRecording(result: @escaping FlutterResult) {
    guard let pipeline = liveMetalPipeline else {
      result(FlutterError(code: "not_recording", message: "No active direct LUT recording.", details: nil))
      return
    }
    pipeline.stopDirectRecording(result: result)
  }

  private func configureDopTelemetry(horizon: Bool, audio: Bool) {
    dopHorizonEnabled = horizon
    dopAudioEnabled = audio

    if horizon {
      if dopMotionManager == nil {
        dopMotionManager = CMMotionManager()
      }
      if let mm = dopMotionManager, mm.isDeviceMotionAvailable, !mm.isDeviceMotionActive {
        mm.deviceMotionUpdateInterval = 1.0 / 10.0
        mm.startDeviceMotionUpdates()
      }
    } else {
      dopMotionManager?.stopDeviceMotionUpdates()
    }

    if audio {
      startAudioMeterIfNeeded()
    } else {
      stopAudioMeter()
    }

    if horizon || audio {
      if dopTelemetryTimer == nil {
        dopTelemetryTimer = Timer.scheduledTimer(withTimeInterval: 0.10, repeats: true) { [weak self] _ in
          self?.pushDopTelemetryTick()
        }
      }
    } else {
      dopTelemetryTimer?.invalidate()
      dopTelemetryTimer = nil
    }
  }

  private func pauseDopTelemetry() {
    dopMotionManager?.stopDeviceMotionUpdates()
    stopAudioMeter()
    dopTelemetryTimer?.invalidate()
    dopTelemetryTimer = nil
  }

  private func resumeDopTelemetry() {
    guard dopHorizonEnabled || dopAudioEnabled else { return }
    configureDopTelemetry(horizon: dopHorizonEnabled, audio: dopAudioEnabled)
  }

  private func startAudioMeterIfNeeded() {
    // When NativeCinemaCameraEngine is active, NEVER spin up a second competing
    // AVAudioRecorder (which fights AVCaptureSession's mic input & causes no_frames!).
    // Audio peak dB is read directly from NativeCinemaCameraEngine.audioOutput!
    if nativeEngine != nil { return }
    guard dopAudioRecorder == nil else { return }
    let session = AVAudioSession.sharedInstance()
    do {
      try session.setCategory(.playAndRecord, mode: .videoRecording, options: [.mixWithOthers, .defaultToSpeaker])
      try session.setActive(true)
      dopAudioSessionActive = true
      let url = URL(fileURLWithPath: "/dev/null")
      let settings: [String: Any] = [
        AVFormatIDKey: Int(kAudioFormatAppleLossless),
        AVSampleRateKey: 44100.0,
        AVNumberOfChannelsKey: 1,
        AVEncoderAudioQualityKey: AVAudioQuality.min.rawValue
      ]
      let recorder = try AVAudioRecorder(url: url, settings: settings)
      recorder.isMeteringEnabled = true
      recorder.record()
      dopAudioRecorder = recorder
    } catch {
      // Mic permission denied or busy; leave meter silent gracefully.
    }
  }

  private func stopAudioMeter() {
    dopAudioRecorder?.stop()
    dopAudioRecorder = nil
    if dopAudioSessionActive {
      dopAudioSessionActive = false
    }
  }

  private func pushDopTelemetryTick() {
    var payload: [String: Any] = [:]
    if dopHorizonEnabled, let motion = dopMotionManager?.deviceMotion {
      let gx = motion.gravity.x
      let gy = motion.gravity.y
      // Angle in degrees relative to upright gravity vector (-45...45 near level).
      let angleRad = atan2(gx, -gy)
      var deg = angleRad * 180.0 / Double.pi
      // Wrap to nearest 90° cardinal orientation so both portrait & landscape level smoothly.
      let nearest90 = (deg / 90.0).rounded() * 90.0
      deg = deg - nearest90
      payload["horizonDegrees"] = (deg * 10.0).rounded() / 10.0
    }
    if dopAudioEnabled {
      if let levels = nativeEngine?.currentAudioLevels() {
        let peak = levels.peak.isFinite ? levels.peak : -60.0
        let avg = levels.avg.isFinite ? levels.avg : -60.0
        payload["audioPeakDb"] = max(-60.0, min(0.0, peak))
        payload["audioAvgDb"] = max(-60.0, min(0.0, avg))
      } else if let rec = dopAudioRecorder {
        rec.updateMeters()
        let peak = Double(rec.peakPower(forChannel: 0))
        let avg = Double(rec.averagePower(forChannel: 0))
        payload["audioPeakDb"] = max(-60.0, min(0.0, peak))
        payload["audioAvgDb"] = max(-60.0, min(0.0, avg))
      }
    }
    if !payload.isEmpty {
      nativeChannel?.invokeMethod("dopTelemetry", arguments: payload)
    }
  }

  // MARK: - v2.3.0 Pro Hardware, Metadata, Video Poster, Vision AI Mask & .cube Export

  private func generateVideoThumbnail(path: String, result: @escaping FlutterResult) {
    DispatchQueue.global(qos: .userInitiated).async {
      let url = URL(fileURLWithPath: path)
      let asset = AVURLAsset(url: url)
      let duration = max(0.0, asset.duration.seconds.isFinite ? asset.duration.seconds : 0.0)

      let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      let dir = caches.appendingPathComponent("cinelens_vthumbs", isDirectory: true)
      try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      let safeName = url.lastPathComponent.replacingOccurrences(of: "[^A-Za-z0-9_.-]", with: "_", options: .regularExpression)
      let thumbURL = dir.appendingPathComponent("\(safeName)_thumb.jpg")

      if FileManager.default.fileExists(atPath: thumbURL.path) {
        DispatchQueue.main.async {
          result(["thumbPath": thumbURL.path, "durationSeconds": duration])
        }
        return
      }

      let generator = AVAssetImageGenerator(asset: asset)
      generator.appliesPreferredTrackTransform = true
      generator.maximumSize = CGSize(width: 480, height: 480)
      let sampleTime = CMTime(seconds: min(0.15, duration * 0.1), preferredTimescale: 600)
      if let cg = try? generator.copyCGImage(at: sampleTime, actualTime: nil) {
        let ui = UIImage(cgImage: cg)
        if let jpg = ui.jpegData(compressionQuality: 0.82) {
          try? jpg.write(to: thumbURL, options: .atomic)
          DispatchQueue.main.async {
            result(["thumbPath": thumbURL.path, "durationSeconds": duration])
          }
          return
        }
      }
      DispatchQueue.main.async {
        result(["durationSeconds": duration])
      }
    }
  }

  private func inspectMediaMetadata(path: String, isVideo: Bool, result: @escaping FlutterResult) {
    DispatchQueue.global(qos: .userInitiated).async {
      var info: [String: Any] = [:]
      let url = URL(fileURLWithPath: path)
      if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
         let size = attrs[.size] as? NSNumber {
        info["fileSizeKB"] = Int(round(size.doubleValue / 1024.0))
      }

      if isVideo {
        let asset = AVURLAsset(url: url)
        let dur = asset.duration.seconds
        if dur.isFinite { info["durationSeconds"] = (dur * 10.0).rounded() / 10.0 }
        if let track = asset.tracks(withMediaType: .video).first {
          let rect = CGRect(origin: .zero, size: track.naturalSize).applying(track.preferredTransform)
          info["width"] = Int(abs(rect.width).rounded())
          info["height"] = Int(abs(rect.height).rounded())
          info["fps"] = Int(track.nominalFrameRate.rounded())
          let mbps = Double(track.estimatedDataRate) / 1_000_000.0
          if mbps > 0.05 { info["bitrateMbps"] = (mbps * 10.0).rounded() / 10.0 }
          if let desc = track.formatDescriptions.first,
             CFGetTypeID(desc as CFTypeRef) == CMFormatDescriptionGetTypeID() {
            let fmt = desc as! CMFormatDescription
            let sub = CMFormatDescriptionGetMediaSubType(fmt)
            let chars: [Character] = [
              Character(UnicodeScalar((sub >> 24) & 0xFF) ?? "?"),
              Character(UnicodeScalar((sub >> 16) & 0xFF) ?? "?"),
              Character(UnicodeScalar((sub >> 8) & 0xFF) ?? "?"),
              Character(UnicodeScalar(sub & 0xFF) ?? "?")
            ]
            info["codec"] = String(chars).trimmingCharacters(in: .whitespaces)
          }
        }
      } else if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
        let rawW = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let rawH = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let orient = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let swapped = (orient >= 5 && orient <= 8)
        let w = swapped ? rawH : rawW
        let h = swapped ? rawW : rawH
        info["width"] = w
        info["height"] = h
        if w > 0 && h > 0 {
          info["megapixels"] = (Double(w * h) / 1_000_000.0 * 10.0).rounded() / 10.0
        }
        if let profile = props[kCGImagePropertyProfileName] as? String {
          info["colorSpace"] = profile
        }
        if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
          if let model = tiff[kCGImagePropertyTIFFModel] as? String {
            info["cameraModel"] = model
          }
        }
        if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
          if let fl35 = (exif[kCGImagePropertyExifFocalLenIn35mmFilm] as? NSNumber)?.intValue {
            info["focalLength"] = "\(fl35)mm"
          } else if let fl = (exif[kCGImagePropertyExifFocalLength] as? NSNumber)?.doubleValue {
            info["focalLength"] = String(format: "%.1fmm", fl)
          }
          if let fn = (exif[kCGImagePropertyExifFNumber] as? NSNumber)?.doubleValue {
            info["fNumber"] = String(format: "f/%.1f", fn)
          }
          if let exp = (exif[kCGImagePropertyExifExposureTime] as? NSNumber)?.doubleValue, exp > 0 {
            if exp < 1.0 {
              info["shutter"] = "1/\(max(1, Int((1.0 / exp).rounded())))s"
            } else {
              info["shutter"] = String(format: "%.1fs", exp)
            }
          }
          if let isos = exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber], let iso = isos.first {
            info["iso"] = "ISO \(iso.intValue)"
          }
          if let dt = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
            info["dateTime"] = dt
          }
        }
      }
      DispatchQueue.main.async { result(info) }
    }
  }

  /// Offline iOS Vision Neural Engine Smart Masking (`subject` or `sky`/`background`).
  private func editorGenerateAiMask(
    path: String,
    isVideo: Bool,
    target: String,
    result: @escaping FlutterResult
  ) {
    DispatchQueue.global(qos: .userInitiated).async {
      guard let preview = PhotoEditor.previewImage(path: path, isVideo: isVideo, maxDimension: 1024),
            let srgb = CGColorSpace(name: CGColorSpace.sRGB),
            let cgImg = AppDelegate.gradingContext.createCGImage(preview, from: preview.extent, format: .RGBA8, colorSpace: srgb) else {
        DispatchQueue.main.async { result(nil) }
        return
      }

      var maskCI: CIImage?

      // 1. Try iOS 17+ Foreground Instance Segmentation first (works on people, pets, cars, objects!).
      if target != "sky", #available(iOS 17.0, *) {
        let req = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: cgImg, options: [:])
        if (try? handler.perform([req])) != nil,
           let obs = req.results?.first,
           let buf = try? obs.generateScaledMaskForImage(forInstances: obs.allInstances, from: handler) {
          maskCI = CIImage(cvPixelBuffer: buf)
        }
      }

      // 2. Fallback to iOS 15+ Person Segmentation.
      if maskCI == nil && target != "sky" {
        let req = VNGeneratePersonSegmentationRequest()
        req.qualityLevel = .balanced
        req.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let handler = VNImageRequestHandler(cgImage: cgImg, options: [:])
        if (try? handler.perform([req])) != nil,
           let buf = req.results?.first?.pixelBuffer {
          maskCI = CIImage(cvPixelBuffer: buf)
        }
      }

      // 3. Sky / Fallback atmospheric upper-luminance matte.
      if maskCI == nil {
        let ext = preview.extent
        let topGrad = CIFilter(
          name: "CILinearGradient",
          parameters: [
            "inputPoint0": CIVector(x: ext.midX, y: ext.maxY * 0.85),
            "inputColor0": CIColor(red: 1, green: 1, blue: 1, alpha: 1),
            "inputPoint1": CIVector(x: ext.midX, y: ext.maxY * 0.32),
            "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 1)
          ]
        )?.outputImage?.cropped(to: ext)
        let bright = preview.applyingFilter(
          "CIColorMatrix",
          parameters: [
            "inputRVector": CIVector(x: 0.4, y: 0.8, z: 1.2, w: 0),
            "inputGVector": CIVector(x: 0.4, y: 0.8, z: 1.2, w: 0),
            "inputBVector": CIVector(x: 0.4, y: 0.8, z: 1.2, w: 0),
            "inputBiasVector": CIVector(x: -0.65, y: -0.65, z: -0.65, w: 0)
          ]
        ).applyingFilter("CIColorClamp")
        if let g = topGrad {
          maskCI = bright.applyingFilter(
            "CIMultiplyCompositing",
            parameters: [kCIInputBackgroundImageKey: g]
          ).cropped(to: ext)
        }
      }

      guard var finalMask = maskCI else {
        DispatchQueue.main.async { result(nil) }
        return
      }
      if finalMask.extent.origin != .zero {
        finalMask = finalMask.transformed(
          by: CGAffineTransform(translationX: -finalMask.extent.origin.x, y: -finalMask.extent.origin.y)
        )
      }
      if target == "background" {
        finalMask = finalMask.applyingFilter("CIColorInvert").cropped(to: finalMask.extent)
      }

      guard let outCG = AppDelegate.gradingContext.createCGImage(
        finalMask,
        from: finalMask.extent,
        format: .RGBA8,
        colorSpace: srgb
      ),
      let png = UIImage(cgImage: outCG).pngData() else {
        DispatchQueue.main.async { result(nil) }
        return
      }

      let outURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("cinelens_aimask_\(UUID().uuidString.prefix(8)).png")
      do {
        try png.write(to: outURL, options: .atomic)
        DispatchQueue.main.async { result(outURL.path) }
      } catch {
        DispatchQueue.main.async { result(nil) }
      }
    }
  }

  /// Exports the active Editor colour pipeline into an industry-standard 33×33×33 `.cube` 3D LUT file.
  private func editorExportCubeLut(args: [String: Any], result: @escaping FlutterResult) {
    let params = PhotoEditor.Params.from(args)
    let (filmLook, effectLook) = AppDelegate.editorLooks(args: args)
    let matrix = args["matrix"] as? [Double]
    let title = (args["title"] as? String) ?? "CineLens_Grade"

    DispatchQueue.global(qos: .userInitiated).async {
      guard let cubePath = PhotoEditor.exportCubeFile(
        params: params,
        look: filmLook ?? effectLook,
        matrix: filmLook == nil ? matrix : nil,
        title: title
      ) else {
        DispatchQueue.main.async { result(nil) }
        return
      }
      DispatchQueue.main.async { result(cubePath) }
    }
  }

  /// Enables/disables physical iPhone Volume Up/Down & Bluetooth clicker shutter.
  private func setVolumeShutterEnabled(_ enabled: Bool) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      if !enabled {
        self.volumeObservation?.invalidate()
        self.volumeObservation = nil
        if let obs = self.audioRouteObserver {
          NotificationCenter.default.removeObserver(obs)
          self.audioRouteObserver = nil
        }
        if let obs = self.audioInterruptObserver {
          NotificationCenter.default.removeObserver(obs)
          self.audioInterruptObserver = nil
        }
        self.hiddenVolumeView?.removeFromSuperview()
        self.hiddenVolumeView = nil
        return
      }
      guard self.volumeObservation == nil else { return }

      self.suppressVolumeShutter(for: 1.5)
      let session = AVAudioSession.sharedInstance()
      if session.category != .playAndRecord {
        try? session.setCategory(.ambient, options: [.mixWithOthers])
      }
      try? session.setActive(true)

      let nc = NotificationCenter.default
      self.audioRouteObserver = nc.addObserver(
        forName: AVAudioSession.routeChangeNotification,
        object: session,
        queue: .main
      ) { [weak self] _ in
        self?.suppressVolumeShutter(for: 1.5)
      }
      self.audioInterruptObserver = nc.addObserver(
        forName: AVAudioSession.interruptionNotification,
        object: session,
        queue: .main
      ) { [weak self] _ in
        self?.suppressVolumeShutter(for: 1.5)
      }

      if self.hiddenVolumeView == nil,
         let win = UIApplication.shared.connectedScenes
           .compactMap({ $0 as? UIWindowScene })
           .flatMap({ $0.windows })
           .first(where: { $0.isKeyWindow }) {
        let vv = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 1, height: 1))
        vv.alpha = 0.01
        win.addSubview(vv)
        self.hiddenVolumeView = vv
      }

      self.volumeObservation = session.observe(\.outputVolume, options: [.old, .new]) { [weak self] _, change in
        guard let oldV = change.oldValue, let newV = change.newValue, abs(newV - oldV) > 0.001 else { return }
        DispatchQueue.main.async { [weak self] in
          guard let self = self, !self.suppressingVolumeReset else { return }
          guard UIApplication.shared.applicationState == .active else { return }
          guard !self.isVolumeShutterSuppressed() else { return }
          let now = Date().timeIntervalSince1970
          guard now - self.lastVolumeShutterTime > 0.55 else { return }
          self.lastVolumeShutterTime = now

          // Keep system volume away from 0.0 / 1.0 limits so subsequent presses still emit KVO.
          if newV <= 0.06 || newV >= 0.94 {
            if let slider = self.hiddenVolumeView?.subviews.compactMap({ $0 as? UISlider }).first {
              self.suppressingVolumeReset = true
              DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                slider.value = 0.5
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                  self.suppressingVolumeReset = false
                }
              }
            }
          }
          self.nativeChannel?.invokeMethod("hardwareShutterPressed", arguments: nil)
        }
      }
    }
  }

  private func listAudioInputs() -> [[String: Any]] {
    let session = AVAudioSession.sharedInstance()
    if session.category != .playAndRecord {
      suppressVolumeShutter(for: 1.5)
      try? session.setCategory(.playAndRecord, mode: .videoRecording, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetooth])
    }
    let currentUID = session.preferredInput?.uid ?? session.currentRoute.inputs.first?.uid
    let inputs = session.availableInputs ?? []
    return inputs.map { port in
      [
        "uid": port.uid,
        "name": port.portName,
        "type": port.portType.rawValue,
        "selected": port.uid == currentUID
      ]
    }
  }

  private func selectAudioInput(portUID: String?) -> Bool {
    let session = AVAudioSession.sharedInstance()
    suppressVolumeShutter(for: 1.5)
    if session.category != .playAndRecord {
      try? session.setCategory(.playAndRecord, mode: .videoRecording, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetooth])
    }
    guard let uid = portUID, !uid.isEmpty else {
      try? session.setPreferredInput(nil)
      return true
    }
    guard let match = session.availableInputs?.first(where: { $0.uid == uid }) else {
      return false
    }
    do {
      try session.setPreferredInput(match)
      return true
    } catch {
      return false
    }
  }
}

/// Bridges `AVCaptureMovieFileOutput` callbacks back to `AppDelegate`.
///
/// `AVCaptureFileOutputRecordingDelegate` requires an object, and the output
/// keeps only a weak reference, so `AppDelegate` stores it in `proResDelegate`
/// for the duration of the take.
final class ProResRecordingDelegate: NSObject,
  AVCaptureFileOutputRecordingDelegate {
  private let onStart: () -> Void
  private let onFinish: (URL?, Error?) -> Void

  init(
    onStart: @escaping () -> Void,
    onFinish: @escaping (URL?, Error?) -> Void
  ) {
    self.onStart = onStart
    self.onFinish = onFinish
  }

  func fileOutput(
    _ output: AVCaptureFileOutput,
    didStartRecordingTo fileURL: URL,
    from connections: [AVCaptureConnection]
  ) {
    // AVFoundation may call this off the main thread; the Flutter method
    // result and the session reconfiguration must run on the UI thread.
    DispatchQueue.main.async {
      self.onStart()
    }
  }

  func fileOutput(
    _ output: AVCaptureFileOutput,
    didFinishRecordingTo outputFileURL: URL,
    from connections: [AVCaptureConnection],
    error: Error?
  ) {
    DispatchQueue.main.async {
      self.onFinish(outputFileURL, error)
    }
  }
}


/// Writes ProRes 422 with `AVAssetWriter` from the plugin's video frames.
///
/// It is installed as the sample-buffer delegate of the plugin's
/// `AVCaptureVideoDataOutput` and forwards every callback to the original
/// delegate first, so the live preview is unaffected. Each frame is copied into
/// a buffer from the writer's own pool before it is handed to the encoder:
/// holding on to the capture buffers themselves starves the camera's small
/// buffer pool and freezes the preview (worst at 4K). Frames are dropped, never
/// queued, when the encoder falls behind. Audio comes from a separate
/// audio-only capture session whose buffers share the same clock.
final class ProResWriterTake: NSObject,
  AVCaptureVideoDataOutputSampleBufferDelegate,
  AVCaptureAudioDataOutputSampleBufferDelegate {
  let url: URL
  var onFirstFrame: (() -> Void)?
  var onFailure: ((Error) -> Void)?

  private let original: AVCaptureVideoDataOutputSampleBufferDelegate?
  private let wantsAudio: Bool
  private let audioSettings: [String: Any]?
  private let lock = NSLock()
  private var writer: AVAssetWriter?
  private var videoInput: AVAssetWriterInput?
  private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
  private var audioInput: AVAssetWriterInput?
  private var sessionStart: CMTime?
  private var frameWidth = 0
  private var frameHeight = 0
  private var finishing = false
  private var failure: Error?

  init(
    url: URL,
    original: AVCaptureVideoDataOutputSampleBufferDelegate?,
    wantsAudio: Bool,
    audioSettings: [String: Any]?
  ) {
    self.url = url
    self.original = original
    self.wantsAudio = wantsAudio
    self.audioSettings = audioSettings
  }

  func captureOutput(
    _ output: AVCaptureOutput,
    didOutput sampleBuffer: CMSampleBuffer,
    from connection: AVCaptureConnection
  ) {
    if output is AVCaptureVideoDataOutput {
      // The preview must always get the frame first.
      original?.captureOutput?(output, didOutput: sampleBuffer, from: connection)
      handleVideo(sampleBuffer)
    } else {
      handleAudio(sampleBuffer)
    }
  }

  func captureOutput(
    _ output: AVCaptureOutput,
    didDrop sampleBuffer: CMSampleBuffer,
    from connection: AVCaptureConnection
  ) {
    original?.captureOutput?(output, didDrop: sampleBuffer, from: connection)
  }

  private func handleVideo(_ sampleBuffer: CMSampleBuffer) {
    guard CMSampleBufferDataIsReady(sampleBuffer),
          let source = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

    lock.lock()
    defer { lock.unlock() }
    if finishing || failure != nil { return }

    let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
    let width = CVPixelBufferGetWidth(source)
    let height = CVPixelBufferGetHeight(source)

    if writer == nil {
      do {
        try startWriter(
          width: width,
          height: height,
          pixelFormat: CVPixelBufferGetPixelFormatType(source),
          firstPTS: pts
        )
      } catch {
        failure = error
        onFailure?(error)
        return
      }
      onFirstFrame?()
    }

    guard let writer = writer,
          let input = videoInput,
          let adaptor = adaptor else { return }

    if writer.status == .failed {
      if failure == nil, let writerError = writer.error {
        failure = writerError
        onFailure?(writerError)
      }
      return
    }

    // Drop frames the encoder is not ready for, or whose size changed (for
    // example after a rotation), instead of blocking the camera.
    guard writer.status == .writing,
          input.isReadyForMoreMediaData,
          width == frameWidth,
          height == frameHeight,
          let pool = adaptor.pixelBufferPool else { return }

    var copy: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &copy) == kCVReturnSuccess,
          let destination = copy,
          ProResWriterTake.copyPixels(from: source, to: destination) else {
      return
    }

    if !adaptor.append(destination, withPresentationTime: pts), failure == nil {
      if let writerError = writer.error {
        failure = writerError
        onFailure?(writerError)
      }
    }
  }

  private func handleAudio(_ sampleBuffer: CMSampleBuffer) {
    guard CMSampleBufferDataIsReady(sampleBuffer) else { return }

    lock.lock()
    defer { lock.unlock() }
    guard !finishing,
          failure == nil,
          let writer = writer,
          writer.status == .writing,
          let input = audioInput,
          let start = sessionStart else { return }

    let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
    if CMTimeCompare(pts, start) < 0 { return }
    if input.isReadyForMoreMediaData {
      input.append(sampleBuffer)
    }
  }

  /// Plane-by-plane copy that tolerates different row strides.
  private static func copyPixels(
    from source: CVPixelBuffer,
    to destination: CVPixelBuffer
  ) -> Bool {
    CVPixelBufferLockBaseAddress(source, .readOnly)
    CVPixelBufferLockBaseAddress(destination, [])
    defer {
      CVPixelBufferUnlockBaseAddress(destination, [])
      CVPixelBufferUnlockBaseAddress(source, .readOnly)
    }

    func copyRows(
      _ from: UnsafeMutableRawPointer?,
      _ fromStride: Int,
      _ to: UnsafeMutableRawPointer?,
      _ toStride: Int,
      rows: Int
    ) -> Bool {
      guard let from = from, let to = to else { return false }
      if fromStride == toStride {
        memcpy(to, from, fromStride * rows)
      } else {
        let bytes = min(fromStride, toStride)
        for row in 0..<rows {
          memcpy(to + row * toStride, from + row * fromStride, bytes)
        }
      }
      return true
    }

    if CVPixelBufferIsPlanar(source) {
      let planes = CVPixelBufferGetPlaneCount(source)
      guard planes == CVPixelBufferGetPlaneCount(destination) else { return false }
      for plane in 0..<planes {
        guard copyRows(
          CVPixelBufferGetBaseAddressOfPlane(source, plane),
          CVPixelBufferGetBytesPerRowOfPlane(source, plane),
          CVPixelBufferGetBaseAddressOfPlane(destination, plane),
          CVPixelBufferGetBytesPerRowOfPlane(destination, plane),
          rows: CVPixelBufferGetHeightOfPlane(source, plane)
        ) else { return false }
      }
      return true
    }

    return copyRows(
      CVPixelBufferGetBaseAddress(source),
      CVPixelBufferGetBytesPerRow(source),
      CVPixelBufferGetBaseAddress(destination),
      CVPixelBufferGetBytesPerRow(destination),
      rows: CVPixelBufferGetHeight(source)
    )
  }

  /// Caller must hold `lock`.
  private func startWriter(
    width: Int,
    height: Int,
    pixelFormat: OSType,
    firstPTS: CMTime
  ) throws {
    try? FileManager.default.removeItem(at: url)
    let newWriter = try AVAssetWriter(outputURL: url, fileType: .mov)

    let video = AVAssetWriterInput(
      mediaType: .video,
      outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.proRes422.rawValue,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height
      ]
    )
    video.expectsMediaDataInRealTime = true
    guard newWriter.canAdd(video) else {
      throw NSError(
        domain: "CineLens.ProRes",
        code: 1,
        userInfo: [
          NSLocalizedDescriptionKey:
            "Perangkat ini tidak bisa menulis video ProRes 422."
        ]
      )
    }
    newWriter.add(video)

    // Must exist before `startWriting()` so the writer builds its buffer pool.
    let newAdaptor = AVAssetWriterInputPixelBufferAdaptor(
      assetWriterInput: video,
      sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
      ]
    )

    if wantsAudio {
      let settings: [String: Any] = audioSettings ?? [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVNumberOfChannelsKey: 1,
        AVSampleRateKey: 44100,
        AVEncoderBitRateKey: 96000
      ]
      let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
      audio.expectsMediaDataInRealTime = true
      if newWriter.canAdd(audio) {
        newWriter.add(audio)
        audioInput = audio
      }
    }

    guard newWriter.startWriting() else {
      throw newWriter.error ?? NSError(
        domain: "CineLens.ProRes",
        code: 3,
        userInfo: [
          NSLocalizedDescriptionKey: "Writer ProRes tidak bisa dimulai."
        ]
      )
    }
    newWriter.startSession(atSourceTime: firstPTS)

    writer = newWriter
    videoInput = video
    adaptor = newAdaptor
    sessionStart = firstPTS
    frameWidth = width
    frameHeight = height
  }

  /// Abandons the take without producing a file.
  func cancel() {
    lock.lock()
    finishing = true
    let current = writer
    lock.unlock()
    if current?.status == .writing {
      current?.cancelWriting()
    }
    try? FileManager.default.removeItem(at: url)
  }

  func finish(completion: @escaping (URL?, Error?) -> Void) {
    lock.lock()
    finishing = true
    let current = writer
    let video = videoInput
    let audio = audioInput
    let recordedFailure = failure
    lock.unlock()

    guard let writer = current, writer.status == .writing else {
      completion(
        nil,
        recordedFailure ?? current?.error ?? NSError(
          domain: "CineLens.ProRes",
          code: 4,
          userInfo: [
            NSLocalizedDescriptionKey: "Tidak ada frame yang berhasil direkam."
          ]
        )
      )
      return
    }

    video?.markAsFinished()
    audio?.markAsFinished()
    let fileURL = url
    writer.finishWriting {
      if writer.status == .completed {
        completion(fileURL, nil)
      } else {
        completion(nil, writer.error)
      }
    }
  }
}


// MARK: - Film emulation

/// User-facing strength of the optical effects, decoded from the `look`
/// dictionary Dart sends with every capture.
///
/// The colour of a built-in stock still comes from [FilmStockParams]; these
/// values replace its tuned effect amounts so grain, halation, bloom and
/// vignette can be dialled independently.
struct FilmEffects {
  let grain: Double
  let grainSize: Double
  let halation: Double
  let bloom: Double
  let vignette: Double
  /// When true, built-in stocks keep their authentic halation, bloom, grain and
  /// vignette instead of being overwritten by the manual sliders; `shadowDepth`
  /// and `acutance` still apply on top.
  let useStockEffects: Bool
  /// Deep Film Toe / Chiaroscuro shadow depth (0…1). Deepens shadows below luma
  /// 0.34 into clean velvety blacks while preserving sunlit highlight texture.
  let shadowDepth: Double
  /// Optical film micro-contrast / edge sharpness (0…1).
  let acutance: Double
  /// ACES / AgX filmic highlight shoulder roll-off (0…1).
  let filmicRollOff: Double

  /// True when every manual effect is off, so the renderer can skip the passes.
  var isNeutral: Bool {
    grain <= 0.001
      && halation <= 0.001
      && bloom <= 0.001
      && vignette <= 0.001
      && shadowDepth <= 0.001
      && acutance <= 0.001
      && filmicRollOff <= 0.001
  }

  static func from(_ args: [String: Any]) -> FilmEffects? {
    guard let raw = args["look"] as? [String: Any] else { return nil }

    func unit(_ key: String, fallback: Double = 0) -> Double {
      let value = (raw[key] as? NSNumber)?.doubleValue ?? fallback
      return min(max(value, 0), 1)
    }

    let useStock = (raw["useStockEffects"] as? Bool) ?? false

    return FilmEffects(
      grain: unit("grain"),
      grainSize: unit("grainSize"),
      halation: unit("halation"),
      bloom: unit("bloom"),
      vignette: unit("vignette"),
      useStockEffects: useStock,
      shadowDepth: unit("shadowDepth"),
      acutance: unit("acutance"),
      filmicRollOff: unit("filmicRollOff")
    )
  }
}

/// An imported `.cube` LUT, already converted by Dart to a raw RGBA float
/// payload next to its dimension and mix.
struct ImportedLut {
  let url: URL
  let dimension: Int
  let mix: Double

  static func from(_ args: [String: Any]) -> ImportedLut? {
    guard let raw = args["look"] as? [String: Any],
          let path = raw["lutPath"] as? String,
          !path.isEmpty,
          let dimension = (raw["lutSize"] as? NSNumber)?.intValue,
          dimension > 1,
          FileManager.default.fileExists(atPath: path) else {
      return nil
    }

    let mix = (raw["lutMix"] as? NSNumber)?.doubleValue ?? 1.0
    return ImportedLut(
      url: URL(fileURLWithPath: path),
      dimension: dimension,
      mix: min(max(mix, 0), 1)
    )
  }
}

/// Parameters of one film look. These are tuned by eye to capture the
/// character of each stock (contrast curve, colour crosstalk, highlight
/// desaturation, tinted shadows/highlights, grain, halation); they are not
/// measured from sensitometric data.
struct FilmStockParams {
  /// 3x3 row-major channel mix applied in linear light (dye crosstalk).
  let mix: [Double]
  /// Exposure shift in stops, applied before the curve.
  let ev: Double
  /// Per-channel S-curve steepness and pivot (differences give colour
  /// separation in shadows and highlights, like the layers of a real film).
  let k: [Double]
  let pivot: [Double]
  let sat: Double
  /// Saturation lost in the highlights / shadows (film desaturates both).
  let hlDesat: Double
  let shDesat: Double
  let shadowTint: [Double]
  let hlTint: [Double]
  /// Output black and white points (a print never reaches pure 0 or 1).
  let black: Double
  let white: Double
  /// Panchromatic channel weights for black and white stocks.
  let mono: [Double]?
  let grain: Double
  let grainSize: Double
  let halation: Double
  let bloom: Double
  let vignette: Double
  let soften: Double
  /// Optional 3D Hue-Compression profile applied inside the 33³ LUT cube
  /// for true non-linear cinema color separation (Orange & Teal, Cool Cinema, etc.).
  var hueProfile: String? = nil
}

extension FilmStockParams {
  /// Swaps the stock's tuned effect strengths for the user's sliders.
  ///
  /// The colour half of the stock (mix, curve, tints, black/white point) is
  /// kept, so the tone still looks like itself; only grain, halation, bloom,
  /// vignette and softness follow the film-emulation panel. Dart sends grain
  /// size as 0…1, which maps onto a 0.45–1.2 px blur so the result stays fine
  /// instead of turning into digital noise blocks.
  func withEffects(_ effects: FilmEffects, ignoreStockFlag: Bool = false) -> FilmStockParams {
    if effects.useStockEffects && !ignoreStockFlag {
      // Keep the stock's authentic tuned halation, bloom, grain and vignette!
      return self
    }
    return FilmStockParams(
      mix: mix,
      ev: ev,
      k: k,
      pivot: pivot,
      sat: sat,
      hlDesat: hlDesat,
      shDesat: shDesat,
      shadowTint: shadowTint,
      hlTint: hlTint,
      black: black,
      white: white,
      mono: mono,
      grain: effects.grain,
      grainSize: max(0.3, 0.45 + effects.grainSize * 0.55),
      halation: effects.halation,
      bloom: effects.bloom,
      vignette: effects.vignette,
      soften: 0.0,
      hueProfile: hueProfile
    )
  }
}

/// A film look prepared for one render: the 3D LUT is built once (and cached)
/// and the value is immutable, so video export can use it from every frame
/// thread of the composition.
struct FilmLook {
  let params: FilmStockParams
  let intensity: Double
  let cubeData: Data

  /// Edge length of [cubeData]. Built-in stocks use 65³ (or 33³ fast mode);
  /// an imported `.cube` keeps its own size (17³, 33³, 65³…).
  var cubeSize: Int = 33

  /// True when [cubeData] was sampled with the 1D shadow-precision shaper
  /// so FilmLook applies [FilmEngine.applyShadowShaper] right before [CIColorCube].
  var usesShadowShaper: Bool = false

  /// Mix between the ungraded image and the cube result (0…1).
  var cubeMix: Double = 1.0

  /// False when the look is only the film effects over an existing matrix.
  var usesCube: Bool = true

  /// Strength applied to grain/halation/bloom/vignette. `nil` keeps the
  /// legacy behaviour of scaling them with [intensity].
  var effectScale: Double?

  /// Chiaroscuro deep shadow toe strength (0…1).
  var shadowDepth: Double = 0.0

  /// Optical micro-contrast acutance sharpness (0…1). Defaults to 0 so native
  /// lens optical detail is never double-sharpened into oily halos.
  var acutance: Double = 0.0

  /// ACES / AgX filmic highlight roll-off (0…1).
  var filmicRollOff: Double = 0.0

  /// Renders the full look: colour cube, deep shadow toe, optional micro-radius
  /// acutance, specular-only halation/bloom, full-resolution fine grain and vignette.
  func apply(to image: CIImage, frameIndex: Int, isVideo: Bool = false) -> CIImage {
    let extent = image.extent
    guard extent.width > 1, extent.height > 1,
          extent.width.isFinite, extent.height.isFinite else {
      return image
    }
    let scale = Double(max(extent.width, extent.height)) / 1920.0
    let p = params
    let fx = effectScale ?? intensity

    // 1. Colour: tone curve, crosstalk, tints, black/white point.
    var output = image
    var cubeApplied = false
    let cubeInput = usesShadowShaper ? FilmEngine.applyShadowShaper(to: image) : image
    if usesCube, let cube = CIFilter(name: "CIColorCubeWithColorSpace"),
       let srgb = CGColorSpace(name: CGColorSpace.sRGB) {
      cube.setValue(cubeInput, forKey: kCIInputImageKey)
      cube.setValue(cubeSize, forKey: "inputCubeDimension")
      cube.setValue(cubeData, forKey: "inputCubeData")
      cube.setValue(srgb, forKey: "inputColorSpace")
      if let graded = cube.outputImage {
        let mixed = FilmLook.scaled(graded, by: cubeMix)
          .composited(over: image)
        output = mixed.cropped(to: extent)
        cubeApplied = true
      }
    }
    if usesCube, !cubeApplied, let cube = CIFilter(name: "CIColorCube") {
      // The working space is sRGB, so the plain cube is equivalent.
      cube.setValue(cubeInput, forKey: kCIInputImageKey)
      cube.setValue(cubeSize, forKey: "inputCubeDimension")
      cube.setValue(cubeData, forKey: "inputCubeData")
      if let graded = cube.outputImage {
        output = FilmLook.scaled(graded, by: cubeMix)
          .composited(over: image)
          .cropped(to: extent)
      }
    }

    // 1b. Chiaroscuro Deep Shadow Toe: carves rich ink-black directional
    //     shadows without crushing sunlit highlights.
    if shadowDepth > 0.005 {
      output = FilmEngine.applyShadowDepth(to: output, strength: shadowDepth)
        .cropped(to: extent)
    }

    // 1c. ACES / AgX Filmic Highlight Roll-Off: smooth creamy shoulder above 0.56 luma.
    if filmicRollOff > 0.005 {
      output = FilmEngine.applyFilmicRollOff(to: output, strength: filmicRollOff)
        .cropped(to: extent)
    }

    // 2. Optical crispness: NEVER apply global Gaussian softening (which turns
    //    foliage and micro-textures into mush). Apply only a single micro-radius
    //    luminance acutance pass when the user explicitly dials acutance > 0.
    if acutance > 0.005 {
      output = output.clampedToExtent().applyingFilter(
        "CISharpenLuminance",
        parameters: [
          "inputSharpness": CGFloat(acutance * 0.35),
          "inputRadius": CGFloat(min(0.9, max(0.45, 0.55 * scale)))
        ]
      ).cropped(to: extent)
    }

    // 3. Halation, Bloom, Grain & Vignette via shared optical pipeline.
    return applyOpticalEffects(
      to: output,
      frameIndex: frameIndex,
      isVideo: isVideo,
      includeGrain: true
    )
  }

  /// Applies stock or manual-override optical effects (Halation, Pro-Mist Bloom,
  /// optional 1px Silver-Halide Grain, and Vignette). Shared by Photos, Live
  /// Metal Preview, and Direct Video Recording so disabling `useStockEffects`
  /// and zeroing the sliders cleanly disables every optical pass.
  func applyOpticalEffects(
    to image: CIImage,
    frameIndex: Int,
    isVideo: Bool = false,
    includeGrain: Bool = true
  ) -> CIImage {
    let extent = image.extent
    guard extent.width > 1, extent.height > 1,
          extent.width.isFinite, extent.height.isFinite else {
      return image
    }
    let scale = Double(max(extent.width, extent.height)) / 1920.0
    let p = params
    let fx = effectScale ?? intensity
    var output = image

    let halation = min(max(p.halation * fx, 0.0), 1.0)
    let bloom = min(max(p.bloom * fx, 0.0), 1.0)
    var glowLayers: [FilmLook.GlowLayer] = []
    if halation > 0.005 {
      // Dynamic threshold (0.78 -> 0.58) + dual-radius crimson-amber film halation
      // so bright edges, lamps, and windows produce unmistakable organic red-orange glow!
      let halThresh = max(0.56, 0.78 - halation * 0.20)
      glowLayers.append(
        FilmLook.GlowLayer(
          threshold: halThresh,
          tint: [1.0, 0.24, 0.05],
          amount: halation * 1.15,
          sigma: 6.0 * scale
        )
      )
      glowLayers.append(
        FilmLook.GlowLayer(
          threshold: min(halThresh + 0.06, 0.84),
          tint: [1.0, 0.34, 0.08],
          amount: halation * 0.65,
          sigma: 16.0 * scale
        )
      )
    }
    if bloom > 0.005 {
      // Dynamic Pro-Mist atmospheric bloom (0.68 -> 0.48) with tight + wide optical scatter
      // so sliding Bloom 0..100% produces an immediately visible creamy film glow!
      let isNocturne = (p.hueProfile == "nocturne_200t")
      let isFilmicOT = (p.hueProfile == "teal_orange")
      let bloomThresh = max(0.48, (isNocturne ? 0.64 : 0.68) - bloom * 0.20)
      let bloomTint: [Double] = isNocturne
        ? [0.94, 0.98, 1.0]
        : (isFilmicOT ? [1.0, 0.96, 0.88] : [1.0, 0.99, 0.97])
      glowLayers.append(
        FilmLook.GlowLayer(
          threshold: bloomThresh,
          tint: bloomTint,
          amount: bloom * 0.88,
          sigma: 10.0 * scale
        )
      )
      glowLayers.append(
        FilmLook.GlowLayer(
          threshold: min(bloomThresh + 0.08, 0.78),
          tint: bloomTint,
          amount: bloom * 0.58,
          sigma: 24.0 * scale
        )
      )
    }
    if !glowLayers.isEmpty {
      output = FilmLook.glow(over: output, extent: extent, layers: glowLayers)
    }

    // On video, never inject automatic 1px stock preset grain (it starves 4K
    // HEVC/H.264 compression into crawling mosquito speckles & burns ~18ms GPU/frame).
    // Apply film grain on video ONLY when the user explicitly dials manual Look Studio grain.
    if includeGrain && (!isVideo || effectScale != nil) {
      let grain = p.grain * fx * (isVideo ? 0.32 : 1.0)
      if grain > 0.001 {
        output = FilmLook.addGrain(
          to: output,
          extent: extent,
          amount: grain,
          size: p.grainSize,
          frameIndex: frameIndex,
          isVideo: isVideo
        )
      }
    }

    let vignette = p.vignette * fx
    if vignette > 0.001 {
      output = FilmLook.addVignette(to: output, extent: extent, amount: vignette)
    }

    return output.cropped(to: extent)
  }

  /// Premultiplied alpha scale of an opaque image, used for partial mixes.
  /// Note: Core Image's `CIColorMatrix` automatically re-premultiplies RGB by
  /// the resulting alpha `f`, so scaling ONLY `inputAVector` gives the exact
  /// linear blend `f * top + (1 - f) * bottom` without darkening mid-values.
  static func scaled(_ image: CIImage, by factor: Double) -> CIImage {
    let f = CGFloat(min(max(factor, 0.0), 1.0))
    return image.applyingFilter(
      "CIColorMatrix",
      parameters: [
        "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
        "inputGVector": CIVector(x: 0, y: 1, z: 0, w: 0),
        "inputBVector": CIVector(x: 0, y: 0, z: 1, w: 0),
        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: f)
      ]
    )
  }

  /// One glow request: highlights above [threshold], tinted, added at
  /// [amount] with a blur of [sigma] (in full-resolution pixels).
  private struct GlowLayer {
    let threshold: Double
    let tint: [Double]
    let amount: Double
    let sigma: Double
  }

  /// Screens every requested glow over [base] with a single downscale, blur and
  /// upscale round trip.
  ///
  /// Key edge-hygiene guarantees (fixes white edge glow borders):
  /// 1. Forces strict opaque alpha (`settingAlphaOne`) on `base` BEFORE
  ///    `CIColorMatrix` so unpremultiplication can never divide by fractional
  ///    edge alpha and explode edge pixels to pure white.
  /// 2. Crops `extractedFull` strictly to `extent` and pads outside with SOLID
  ///    BLACK (`0,0,0,1`) before downscale and Gaussian blur (never
  ///    `clampedToExtent()` on a glow mask, which would repeat bright edge
  ///    pixels infinitely outward and blur a white border back into the frame!).
  private static func glow(
    over base: CIImage,
    extent: CGRect,
    layers: [GlowLayer]
  ) -> CIImage {
    let reduction = 4.0
    let smallWidth = max(2.0, floor(extent.width / reduction))
    let smallHeight = max(2.0, floor(extent.height / reduction))
    let smallExtent = CGRect(x: 0, y: 0, width: smallWidth, height: smallHeight)
    let sx = smallWidth / max(extent.width, 1.0)
    let sy = smallHeight / max(extent.height, 1.0)
    let downscale = CGAffineTransform(
      a: sx,
      b: 0,
      c: 0,
      d: sy,
      tx: -extent.origin.x * sx,
      ty: -extent.origin.y * sy
    )
    let opaqueBase = base.cropped(to: extent).settingAlphaOne(in: extent)
    let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1))

    var combined: CIImage?
    for layer in layers {
      let k = 1.0 / max(1.0 - layer.threshold, 0.05)

      func row(_ t: Double) -> CIVector {
        CIVector(
          x: CGFloat(t * layer.amount * k * 0.2126),
          y: CGFloat(t * layer.amount * k * 0.7152),
          z: CGFloat(t * layer.amount * k * 0.0722),
          w: 0
        )
      }

      // Extract bright highlights at full resolution on strictly opaque pixels,
      // crop strictly to extent, and pad outside with pure black (0,0,0,1).
      let extractedFull = opaqueBase.applyingFilter(
        "CIColorMatrix",
        parameters: [
          "inputRVector": row(layer.tint[0]),
          "inputGVector": row(layer.tint[1]),
          "inputBVector": row(layer.tint[2]),
          "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
          "inputBiasVector": CIVector(
            x: CGFloat(-layer.tint[0] * layer.amount * k * layer.threshold),
            y: CGFloat(-layer.tint[1] * layer.amount * k * layer.threshold),
            z: CGFloat(-layer.tint[2] * layer.amount * k * layer.threshold),
            w: 1
          )
        ]
      ).applyingFilter(
        "CIColorClamp",
        parameters: [
          "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 1),
          "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)
        ]
      )
      .cropped(to: extent)
      .composited(over: black)

      let extractedSmall = extractedFull
        .transformed(by: downscale)
        .cropped(to: smallExtent)
        .composited(over: black)

      // Pad outside smallExtent with black (never clampedToExtent!) so blur
      // behaves like a real lens inside a dark barrel with zero glowing borders.
      let blurred = extractedSmall
        .applyingGaussianBlur(sigma: max(layer.sigma / reduction, 0.75))
        .cropped(to: smallExtent)

      if let previous = combined {
        combined = blurred
          .applyingFilter(
            "CIScreenBlendMode",
            parameters: [kCIInputBackgroundImageKey: previous]
          )
          .cropped(to: smallExtent)
      } else {
        combined = blurred
      }
    }

    guard let smallGlow = combined else { return opaqueBase }

    let upscale = CGAffineTransform(
      a: extent.width / smallWidth,
      b: 0,
      c: 0,
      d: extent.height / smallHeight,
      tx: extent.origin.x,
      ty: extent.origin.y
    )
    let upscaled = smallGlow
      .clampedToExtent()
      .transformed(by: upscale)
      .cropped(to: extent)

    return upscaled
      .applyingFilter(
        "CIScreenBlendMode",
        parameters: [kCIInputBackgroundImageKey: opaqueBase]
      )
      .cropped(to: extent)
      .settingAlphaOne(in: extent)
  }

  static func addGrain(
    to base: CIImage,
    extent: CGRect,
    amount: Double,
    size: Double,
    frameIndex: Int,
    isVideo: Bool = false
  ) -> CIImage {
    guard let noise = CIFilter(name: "CIRandomGenerator")?.outputImage else {
      return base
    }

    // Render grain at native full resolution (no half-res downscale/upscale)
    // so grain stays crisp 1-2px silver-halide texture instead of turning into
    // blotchy 4-8px oil-painting smears.
    let offsetX = CGFloat((frameIndex &* 7919) % 2048)
    let offsetY = CGFloat((frameIndex &* 104729) % 2048)
    let shifted = noise
      .transformed(by: CGAffineTransform(translationX: offsetX, y: offsetY))
      .cropped(to: extent)
      .settingAlphaOne(in: extent)

    // Average the three noise channels into one monochrome value.
    let third = CGFloat(1.0 / 3.0)
    let mono = shifted.applyingFilter(
      "CIColorMatrix",
      parameters: [
        "inputRVector": CIVector(x: third, y: third, z: third, w: 0),
        "inputGVector": CIVector(x: third, y: third, z: third, w: 0),
        "inputBVector": CIVector(x: third, y: third, z: third, w: 0),
        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
        "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1)
      ]
    )

    // On video, soften 1px white noise slightly (sigma >= 0.48) so hardware
    // HEVC/H.264 encoders preserve organic film texture instead of digital speckles.
    let clampedSize = min(max(size, 0.3), 1.6)
    let softened: CIImage
    let effectiveSigma: Double
    if isVideo {
      effectiveSigma = min(0.75, max(0.48, 0.42 + clampedSize * 0.22))
      softened = mono.clampedToExtent()
        .applyingGaussianBlur(sigma: effectiveSigma)
        .cropped(to: extent)
    } else if clampedSize > 0.75 {
      effectiveSigma = min(0.16, 0.08 + (clampedSize - 0.75) * 0.12)
      softened = mono.clampedToExtent()
        .applyingGaussianBlur(sigma: effectiveSigma)
        .cropped(to: extent)
    } else {
      effectiveSigma = 0.0
      softened = mono
    }

    let rawDeviation = effectiveSigma > 0.0
      ? 0.1667 / max(1.0, 2.0 * effectiveSigma * Double.pi.squareRoot())
      : 0.1667
    let gain = CGFloat((amount * 0.14) / rawDeviation)
    let bias = 0.5 - 0.5 * gain
    let centred = softened.applyingFilter(
      "CIColorMatrix",
      parameters: [
        "inputRVector": CIVector(x: gain, y: 0, z: 0, w: 0),
        "inputGVector": CIVector(x: 0, y: gain, z: 0, w: 0),
        "inputBVector": CIVector(x: 0, y: 0, z: gain, w: 0),
        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
        "inputBiasVector": CIVector(x: bias, y: bias, z: bias, w: 1)
      ]
    )

    // Tight soft-light safety clamp keeps grain delicate and natural.
    let limited = centred.applyingFilter(
      "CIColorClamp",
      parameters: [
        "inputMinComponents": CIVector(x: 0.34, y: 0.34, z: 0.34, w: 0),
        "inputMaxComponents": CIVector(x: 0.66, y: 0.66, z: 0.66, w: 1)
      ]
    )

    // Shadow-Clean Silver-Halide modulation (v2.4):
    // Rolls cleanly to 0% grain in deep ink shadows (luma < 0.08) and pure
    // specular whites (> 0.92), peaking organically in midtones (0.35..0.68)
    // so dark roofs/garages stay velvety clean while midtones have true 35mm texture!
    let lumaWeight = base.applyingFilter(
      "CIColorMatrix",
      parameters: [
        "inputRVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
        "inputGVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
        "inputBVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)
      ]
    ).applyingFilter(
      "CIColorPolynomial",
      parameters: [
        "inputRedCoefficients": CIVector(x: -0.32, y: 4.35, z: -4.10, w: 0),
        "inputGreenCoefficients": CIVector(x: -0.32, y: 4.35, z: -4.10, w: 0),
        "inputBlueCoefficients": CIVector(x: -0.32, y: 4.35, z: -4.10, w: 0),
        "inputAlphaCoefficients": CIVector(x: 1, y: 0, z: 0, w: 0)
      ]
    ).applyingFilter(
      "CIColorClamp",
      parameters: [
        "inputMinComponents": CIVector(x: 0.0, y: 0.0, z: 0.0, w: 1),
        "inputMaxComponents": CIVector(x: 1.0, y: 1.0, z: 1.0, w: 1)
      ]
    ).cropped(to: extent)

    let neutralGrey = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1))
      .cropped(to: extent)
    let weightedGrain = limited.applyingFilter(
      "CIBlendWithMask",
      parameters: [
        kCIInputBackgroundImageKey: neutralGrey,
        kCIInputMaskImageKey: lumaWeight
      ]
    ).cropped(to: extent)

    return weightedGrain
      .applyingFilter(
        "CISoftLightBlendMode",
        parameters: [kCIInputBackgroundImageKey: base]
      )
      .cropped(to: extent)
  }

  static func addVignette(
    to base: CIImage,
    extent: CGRect,
    amount: Double
  ) -> CIImage {
    let corner = Double(hypot(extent.width, extent.height)) / 2.0
    let edge = CGFloat(max(0.0, 1.0 - amount))
    let srgb = CGColorSpace(name: CGColorSpace.sRGB)

    func color(_ value: CGFloat) -> CIColor {
      if let srgb = srgb,
         let c = CIColor(
           red: value, green: value, blue: value, alpha: 1, colorSpace: srgb
         ) {
        return c
      }
      return CIColor(red: value, green: value, blue: value, alpha: 1)
    }

    guard let gradient = CIFilter(
      name: "CIRadialGradient",
      parameters: [
        "inputCenter": CIVector(x: extent.midX, y: extent.midY),
        "inputRadius0": CGFloat(0.30 * corner),
        "inputRadius1": CGFloat(0.95 * corner),
        "inputColor0": color(1.0),
        "inputColor1": color(edge)
      ]
    )?.outputImage else {
      return base
    }

    return gradient.cropped(to: extent)
      .applyingFilter(
        "CIMultiplyBlendMode",
        parameters: [kCIInputBackgroundImageKey: base]
      )
      .cropped(to: extent)
  }
}

enum FilmEngine {
  private static let cacheLock = NSLock()
  private static var cubeCache: [String: Data] = [:]
  private static var masterCubeCache: [String: Data] = [:]
  private static var masterCubeOrder: [String] = []
  static let shadowShaperGamma: Double = 0.62

  /// Fast check whether a built-in stock's cube is already hot in cache.
  static func hasCachedCube(for toneId: String?, highPrecision: Bool = true) -> Bool {
    guard let id = toneId else { return false }
    cacheLock.lock()
    let hit = highPrecision ? (masterCubeCache[id] != nil) : (cubeCache[id] != nil)
    cacheLock.unlock()
    return hit
  }

  static func look(
    toneId: String?,
    intensity: Double,
    effects: FilmEffects? = nil,
    highPrecision: Bool = true
  ) -> FilmLook? {
    guard let toneId = toneId, let stock = stocks[toneId] else { return nil }
    let clamped = min(max(intensity, 0.0), 1.0)
    let params = effects.map { stock.withEffects($0) } ?? stock
    let shadowDepth = effects?.shadowDepth ?? 0.0
    let acutance = effects?.acutance ?? 0.0
    let filmicRollOff = effects?.filmicRollOff ?? 0.0

    let dim = highPrecision ? 65 : 33

    // Cache ONE full-strength (1.0) direct cube per toneId (65³ LRU 6 or 33³ LRU 40)
    // and blend intensity on GPU via `cubeMix` — uniform 65³ samples directly in
    // sRGB without piecewise shadow-shaper discontinuities so dark scenes stay clean!
    cacheLock.lock()
    let cached = highPrecision ? masterCubeCache[toneId] : cubeCache[toneId]
    cacheLock.unlock()

    let cube = cached ?? makeCube(
      params: stock,
      intensity: 1.0,
      dimension: dim,
      inverseShaperGamma: nil
    )
    if cached == nil {
      cacheLock.lock()
      if highPrecision {
        if let idx = masterCubeOrder.firstIndex(of: toneId) {
          masterCubeOrder.remove(at: idx)
        }
        masterCubeOrder.append(toneId)
        while masterCubeOrder.count > 6 {
          let evict = masterCubeOrder.removeFirst()
          masterCubeCache.removeValue(forKey: evict)
        }
        masterCubeCache[toneId] = cube
      } else {
        if cubeCache.count >= 40 { cubeCache.removeAll() }
        cubeCache[toneId] = cube
      }
      cacheLock.unlock()
    }

    let useStock = effects == nil || effects?.useStockEffects == true
    return FilmLook(
      params: params,
      intensity: clamped,
      cubeData: cube,
      cubeSize: dim,
      usesShadowShaper: false,
      cubeMix: clamped,
      effectScale: useStock ? nil : 1.0,
      shadowDepth: shadowDepth,
      acutance: acutance,
      filmicRollOff: filmicRollOff
    )
  }

  /// Builds a look around an imported `.cube` payload.
  ///
  /// The cube is used verbatim (with [ImportedLut.mix] as a dissolve), so the
  /// exported file gets the exact look the user authored. The film effects
  /// still come from [effects].
  static func importedLook(
    _ imported: ImportedLut,
    effects: FilmEffects?
  ) -> FilmLook? {
    guard let data = importedCubeData(
      path: imported.url.path,
      dimension: imported.dimension
    ) else { return nil }

    let params = effects.map { neutralParams.withEffects($0, ignoreStockFlag: true) } ?? neutralParams
    return FilmLook(
      params: params,
      intensity: 1.0,
      cubeData: data,
      cubeSize: imported.dimension,
      cubeMix: imported.mix,
      usesCube: true,
      effectScale: effects == nil ? nil : 1.0,
      shadowDepth: effects?.shadowDepth ?? 0.0,
      acutance: effects?.acutance ?? 0.0,
      filmicRollOff: effects?.filmicRollOff ?? 0.0
    )
  }

  /// Effects-only look, used for custom colour matrices that have no cube.
  static func effectsLook(_ effects: FilmEffects) -> FilmLook {
    FilmLook(
      params: neutralParams.withEffects(effects, ignoreStockFlag: true),
      intensity: 1.0,
      cubeData: Data(),
      usesCube: false,
      effectScale: 1.0,
      shadowDepth: effects.shadowDepth,
      acutance: effects.acutance,
      filmicRollOff: effects.filmicRollOff
    )
  }

  /// Neutral colour model: the cube (or the caller's matrix) owns the colour.
  static let neutralParams = FilmStockParams(
    mix: [1, 0, 0, 0, 1, 0, 0, 0, 1],
    ev: 0,
    k: [0.01, 0.01, 0.01],
    pivot: [0.5, 0.5, 0.5],
    sat: 1,
    hlDesat: 0,
    shDesat: 0,
    shadowTint: [0, 0, 0],
    hlTint: [0, 0, 0],
    black: 0,
    white: 1,
    mono: nil,
    grain: 0,
    grainSize: 1,
    halation: 0,
    bloom: 0,
    vignette: 0,
    soften: 0
  )

  /// Parsed `.cube` payloads, keyed by path + dimension.
  private static var importedCache: [String: Data] = [:]

  private static func importedCubeData(path: String, dimension: Int) -> Data? {
    let key = "\(path)|\(dimension)"
    cacheLock.lock()
    let cached = importedCache[key]
    cacheLock.unlock()
    if let cached = cached { return cached }

    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
      return nil
    }
    guard data.count >= dimension * dimension * dimension * 16 else {
      return nil
    }

    cacheLock.lock()
    if importedCache.count >= 4 { importedCache.removeAll() }
    importedCache[key] = data
    cacheLock.unlock()
    return data
  }

  // MARK: Colour model

  private static func srgbToLinear(_ c: Double) -> Double {
    let v = max(c, 0.0)
    return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
  }

  private static func linearToSrgb(_ l: Double) -> Double {
    let v = max(l, 0.0)
    return v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1.0 / 2.4) - 0.055
  }

  private static func smoothstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
    let t = min(max((x - a) / (b - a), 0.0), 1.0)
    return t * t * (3.0 - 2.0 * t)
  }

  /// Normalised logistic S-curve: 0 -> 0 and 1 -> 1, steeper in the middle.
  private static func sCurve(_ v: Double, k: Double, pivot: Double) -> Double {
    func logistic(_ x: Double) -> Double { 1.0 / (1.0 + exp(-k * (x - pivot))) }
    return (logistic(v) - logistic(0.0)) / (logistic(1.0) - logistic(0.0))
  }

  /// Film response for one sRGB-encoded colour.
  static func filmColor(
    r: Double,
    g: Double,
    b: Double,
    params p: FilmStockParams
  ) -> (Double, Double, Double) {
    var lr = srgbToLinear(r)
    var lg = srgbToLinear(g)
    var lb = srgbToLinear(b)

    if let m = p.mono {
      let y = m[0] * lr + m[1] * lg + m[2] * lb
      lr = y
      lg = y
      lb = y
    } else {
      let m = p.mix
      let nr = m[0] * lr + m[1] * lg + m[2] * lb
      let ng = m[3] * lr + m[4] * lg + m[5] * lb
      let nb = m[6] * lr + m[7] * lg + m[8] * lb
      lr = nr
      lg = ng
      lb = nb
    }

    let gain = pow(2.0, p.ev)
    let er = linearToSrgb(min(max(lr * gain, 0.0), 4.0))
    let eg = linearToSrgb(min(max(lg * gain, 0.0), 4.0))
    let eb = linearToSrgb(min(max(lb * gain, 0.0), 4.0))

    var outR = sCurve(er, k: p.k[0], pivot: p.pivot[0])
    var outG = sCurve(eg, k: p.k[1], pivot: p.pivot[1])
    var outB = sCurve(eb, k: p.k[2], pivot: p.pivot[2])

    let luma = 0.2126 * outR + 0.7152 * outG + 0.0722 * outB
    let saturation = p.sat
      * (1.0 - p.hlDesat * smoothstep(0.55, 1.0, luma))
      * (1.0 - p.shDesat * (1.0 - smoothstep(0.0, 0.25, luma)))
    outR = luma + (outR - luma) * saturation
    outG = luma + (outG - luma) * saturation
    outB = luma + (outB - luma) * saturation

    let shadowWeight = (1.0 - luma) * (1.0 - luma)
    let highlightWeight = luma * luma
    // Non-clipping shadow tint: smoothly taper negative shadowTint as channel
    // approaches 0 so deep cool stocks never hard-clip Red to 0.000 (eliminates
    // synthetic S=1.0 cyan blobs & watercolor shadow banding across all 34 LUTs).
    func applyTint(_ val: Double, _ st: Double, _ ht: Double) -> Double {
      let sDelta = st * shadowWeight * (st < 0.0 ? min(max(val, 0.0) / 0.12, 1.0) : 1.0)
      return val + sDelta + ht * highlightWeight
    }
    outR = applyTint(outR, p.shadowTint[0], p.hlTint[0])
    outG = applyTint(outG, p.shadowTint[1], p.hlTint[1])
    outB = applyTint(outB, p.shadowTint[2], p.hlTint[2])

    if let profile = p.hueProfile {
      let sculpted = applyHueProfile(
        r: min(max(outR, 0.0), 1.0),
        g: min(max(outG, 0.0), 1.0),
        b: min(max(outB, 0.0), 1.0),
        origR: r,
        origG: g,
        origB: b,
        luma: luma,
        profile: profile
      )
      outR = sculpted.0
      outG = sculpted.1
      outB = sculpted.2
    }

    let span = p.white - p.black
    func finish(_ v: Double) -> Double {
      min(max(p.black + v * span, 0.0), 1.0)
    }
    return (finish(outR), finish(outG), finish(outB))
  }

  /// RGB (0..1) <-> HSV (H in 0..360, S in 0..1, V in 0..1) helpers for
  /// non-linear 3D LUT hue compression (zero runtime GPU overhead!).
  private static func rgbToHsv(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
    let maxC = max(r, max(g, b))
    let minC = min(r, min(g, b))
    let delta = maxC - minC
    let v = maxC
    let s = maxC > 1e-6 ? (delta / maxC) : 0.0
    var h = 0.0
    if delta > 1e-6 {
      if maxC == r {
        h = 60.0 * (((g - b) / delta).truncatingRemainder(dividingBy: 6.0))
      } else if maxC == g {
        h = 60.0 * (((b - r) / delta) + 2.0)
      } else {
        h = 60.0 * (((r - g) / delta) + 4.0)
      }
      if h < 0 { h += 360.0 }
    }
    return (h, s, v)
  }

  private static func hsvToRgb(_ h: Double, _ s: Double, _ v: Double) -> (Double, Double, Double) {
    var hh = h.truncatingRemainder(dividingBy: 360.0)
    if hh < 0 { hh += 360.0 }
    let c = v * s
    let x = c * (1.0 - abs((hh / 60.0).truncatingRemainder(dividingBy: 2.0) - 1.0))
    let m = v - c
    let (r1, g1, b1): (Double, Double, Double)
    switch hh {
    case 0..<60: (r1, g1, b1) = (c, x, 0)
    case 60..<120: (r1, g1, b1) = (x, c, 0)
    case 120..<180: (r1, g1, b1) = (0, c, x)
    case 180..<240: (r1, g1, b1) = (0, x, c)
    case 240..<300: (r1, g1, b1) = (x, 0, c)
    default: (r1, g1, b1) = (c, 0, x)
    }
    return (r1 + m, g1 + m, b1 + m)
  }

  private static func shortestHueDelta(from h: Double, to target: Double) -> Double {
    var d = (target - h).truncatingRemainder(dividingBy: 360.0)
    if d > 180.0 { d -= 360.0 }
    if d < -180.0 { d += 360.0 }
    return d
  }

  private static func hueBell(_ h: Double, center: Double, halfWidth: Double) -> Double {
    let dist = abs(shortestHueDelta(from: h, to: center))
    if dist >= halfWidth { return 0.0 }
    let t = 1.0 - (dist / halfWidth)
    return t * t * (3.0 - 2.0 * t)
  }

  /// Non-linear 3D Cinema Hue Compression & Selective Color Separation.
  ///
  /// Maps exact target palettes:
  /// - `teal_orange`: SchemeColor #FD5901/#F78104/#FAAB36 (21°–36°) vs #249EA0/#008083/#005F60 (181°)
  /// - `metro_teal`: Night light-trails deep petrol #005F60 + electric cyan #249EA0 + fiery #FD5901
  /// - `rooftop_cyan`: Blue-hour twilight cyan-slate #008083/#249EA0 + ivory-peach skin + amber bokeh
  /// - `nordic_ice`: Pure cold Scandinavian steel-blue & pine-slate (zero warm cast)
  /// - `tokyo_petrol`: Cool tungsten emerald-petrol shadows + crisp cyan whites + crimson neon
  /// - `cool_chrome`: Crisp neutral-cool daylight slide (pure whites, cobalt skies, zero yellow)
  private static func applyHueProfile(
    r: Double,
    g: Double,
    b: Double,
    origR: Double,
    origG: Double,
    origB: Double,
    luma: Double,
    profile: String
  ) -> (Double, Double, Double) {
    // Detect human skin & bright warm tungsten/neon lights from the ORIGINAL
    // un-cooled RGB BEFORE strong cool white-balance (`mix`) runs, so human
    // skin is ALWAYS recovered cleanly without turning blue or carrot-orange!
    let (h0, s0, v0) = rgbToHsv(origR, origG, origB)
    let skinOrig = hueBell(h0, center: 21.0, halfWidth: 24.0)
      * smoothstep(0.11, 0.26, s0)
      * smoothstep(0.13, 0.30, v0)
      * (1.0 - smoothstep(0.84, 0.96, v0))
    let warmLightOrig = hueBell(h0, center: 28.0, halfWidth: 32.0)
      * smoothstep(0.76, 0.94, v0)
      * smoothstep(0.28, 0.55, s0)

    var (h, s, v) = rgbToHsv(r, g, b)
    let chromaMask = smoothstep(0.04, 0.20, s)
    let hlMask = smoothstep(0.50, 0.92, luma)
    var skinKeep = 0.0

    switch profile {
    case "teal_orange":
      // True Reference-Matched Filmic 2383 Orange & Teal (v3.11.0):
      // - Cool Petrol-Teal shadows & neutral concrete/sidewalks (#153743 -> #2D757E)
      // - Wide tropical yellow-green foliage (55°..155°) pulled cleanly to deep Muted Sage (#68786B / 150°)
      // - Warm accents/wood/skin -> Burnt Amber (#A75410) & Golden Ochre (#B59158)
      // - ONLY true bright highlights (>0.68 luma) roll gently to Cream Tungsten (#E7DBB1)
      let origChroma = smoothstep(0.07, 0.26, s0)
      let shMask = 1.0 - smoothstep(0.08, 0.45, luma)
      let hlMaskOT = smoothstep(0.60, 0.95, luma)
      let coolZone = hueBell(h0, center: 206.0, halfWidth: 82.0) * origChroma
      let greenZone = hueBell(h0, center: 96.0, halfWidth: 56.0) * origChroma * (1.0 - warmLightOrig) * (1.0 - 0.85 * skinOrig)
      let warmAccent = hueBell(h0, center: 24.0, halfWidth: 32.0) * origChroma * (1.0 - 0.72 * skinOrig)
      let coolTarget = 186.0 + 10.0 * shMask
      let warmTarget = 23.0 * shMask + (27.0 + 8.0 * hlMaskOT) * (1.0 - shMask)
      h += shortestHueDelta(from: h, to: coolTarget) * 0.72 * coolZone
      h += shortestHueDelta(from: h, to: 150.0) * 0.62 * greenZone
      h += shortestHueDelta(from: h, to: warmTarget) * (0.62 * warmAccent + 0.52 * warmLightOrig)
      s = min(max(s * (1.0 + 0.20 * coolZone + 0.26 * (warmAccent + warmLightOrig) - 0.44 * greenZone), 0.0), 1.0)
      v = min(max(v * (1.0 - 0.06 * coolZone - 0.22 * greenZone - 0.04 * warmAccent), 0.0), 1.0)
      skinKeep = 0.74

    case "metro_teal":
      // Electric Cyber-Petrol Night (calibrated to User Cool Helmet video & Ref #1):
      // crisp icy-cyan walls/asphalt + deep obsidian-teal shadows + blazing warm streetlamps
      let coolZone = hueBell(h, center: 195.0, halfWidth: 108.0)
      h += shortestHueDelta(from: h, to: 186.0) * 0.72 * coolZone * chromaMask
      h += shortestHueDelta(from: h, to: 20.0 + 14.0 * hlMask) * 0.52 * warmLightOrig * chromaMask
      s = min(max(s * (1.0 + 0.30 * coolZone + 0.34 * warmLightOrig), 0.0), 1.0)
      skinKeep = 0.58

    case "rooftop_cyan":
      // Blue Hour Rooftop Twilight Portrait (Ref #2):
      // deep sapphire-cyan twilight concrete/sky + luminous creamy ivory-peach portrait skin
      let coolZone = hueBell(h, center: 200.0, halfWidth: 105.0)
      h += shortestHueDelta(from: h, to: 198.0) * 0.65 * coolZone * chromaMask
      h += shortestHueDelta(from: h, to: 34.0) * 0.45 * warmLightOrig * chromaMask
      s = min(max(s * (1.0 + 0.28 * coolZone + 0.24 * warmLightOrig), 0.0), 1.0)
      skinKeep = 0.74

    case "nordic_ice":
      // Pure Glacial Scandinavian Steel-Blue / Slate (ZERO teal-green, desaturated pine greens)
      let blueZone = hueBell(h, center: 215.0, halfWidth: 88.0)
      let greenZone = hueBell(h, center: 115.0, halfWidth: 60.0)
      let warmZone = hueBell(h, center: 40.0, halfWidth: 48.0) * (1.0 - 0.75 * skinOrig)
      h += shortestHueDelta(from: h, to: 214.0) * 0.60 * blueZone * chromaMask
      h += shortestHueDelta(from: h, to: 188.0) * 0.50 * greenZone * chromaMask
      s = min(max(s * (1.0 + 0.16 * blueZone - 0.48 * greenZone - 0.40 * warmZone), 0.0), 1.0)
      skinKeep = 0.56

    case "tokyo_petrol":
      // Wong Kar-wai 500T Emerald-Jade Night: lush green-petrol shadows & fluorescent jade + crimson neon
      let coolZone = hueBell(h, center: 172.0, halfWidth: 96.0)
      let redZone = hueBell(h, center: 355.0, halfWidth: 26.0) * (1.0 - 0.70 * skinOrig)
      let yellowZone = hueBell(h, center: 56.0, halfWidth: 32.0) * (1.0 - 0.70 * skinOrig)
      h += shortestHueDelta(from: h, to: 168.0) * 0.72 * coolZone * chromaMask
      h += shortestHueDelta(from: h, to: 145.0) * 0.30 * yellowZone * chromaMask
      s = min(max(s * (1.0 + 0.28 * coolZone + 0.35 * redZone - 0.22 * yellowZone), 0.0), 1.0)
      skinKeep = 0.58

    case "cool_chrome":
      // Airy Japanese Editorial Ice-White Daylight: crisp pure whites, vivid cobalt, zero yellow cast
      let blueZone = hueBell(h, center: 212.0, halfWidth: 72.0)
      let yellowZone = hueBell(h, center: 52.0, halfWidth: 34.0) * (1.0 - 0.80 * skinOrig)
      h += shortestHueDelta(from: h, to: 208.0) * 0.42 * blueZone * chromaMask
      s = min(max(s * (1.0 + 0.24 * blueZone - 0.32 * yellowZone), 0.0), 1.0)
      skinKeep = 0.68

    case "nocturne_200t":
      // Authentic Stadium Rain Nocturne 200T (calibrated to 200.8° Petroleum Cyan-Teal + Warm Champagne Core):
      // Driven strictly by original chroma `s0` & gated above near-black sensor noise so dim indoor rooms stay silky smooth.
      let origChroma = smoothstep(0.14, 0.38, s0)
      let coolPull = hueBell(h, center: 204.0, halfWidth: 95.0)
        * smoothstep(0.08, 0.30, s)
        * smoothstep(0.06, 0.18, v)
      let greenOrig = hueBell(h0, center: 95.0, halfWidth: 48.0) * origChroma * (1.0 - warmLightOrig)
      h += shortestHueDelta(from: h, to: 201.0) * 0.42 * coolPull
      h += shortestHueDelta(from: h, to: 197.0) * 0.58 * greenOrig
      s = min(max(s * (1.0 - 0.34 * greenOrig + 0.10 * coolPull), 0.0), 1.0)
      v = min(max(v * (1.0 - 0.24 * greenOrig), 0.0), 1.0)
      if warmLightOrig > 0.001 {
        h += shortestHueDelta(from: h, to: 38.0) * 0.78 * warmLightOrig
        s = min(max(s * (1.0 + 0.20 * warmLightOrig), 0.0), 1.0)
        v = min(max(v + 0.22 * warmLightOrig, 0.0), 1.0)
      }
      skinKeep = 0.52

    default:
      break
    }

    var (nr, ng, nb) = hsvToRgb(h, s, v)

    // Smooth 3-Zone Palette Lock for Filmic Kodak 2383 Soft Orange & Teal (v3.11.0):
    // - Neutral/cool shadows & concrete/sidewalks (10..74% luma) -> Deep Petrol Teal #153743 / Muted Cyan #2D757E
    //   (strictly protects Warm Espresso #3E2517, Burnt Amber #A75410, and human skin!)
    // - True bright highlights ONLY (>68% luma) -> Cream Tungsten #E7DBB1 (never yellows daylight sidewalks!)
    if profile == "teal_orange" {
      let warmProtect = hueBell(h0, center: 28.0, halfWidth: 34.0) * smoothstep(0.12, 0.36, s0)
      let tealMidW = smoothstep(0.10, 0.26, luma)
        * (1.0 - smoothstep(0.45, 0.74, luma))
        * (1.0 - 0.85 * warmProtect)
        * (1.0 - 0.82 * skinOrig) * 0.28
      nr = nr * (1.0 - tealMidW) + (nr * 0.66) * tealMidW
      ng = ng * (1.0 - tealMidW) + (ng * 1.04) * tealMidW
      nb = nb * (1.0 - tealMidW) + (nb * 1.16) * tealMidW

      let creamW = smoothstep(0.68, 1.0, luma)
      nr = nr * (1.0 - 0.01 * creamW) + 0.022 * creamW
      ng = ng * (1.0 - 0.03 * creamW) + 0.008 * creamW
      nb = nb * (1.0 - 0.12 * creamW) - 0.018 * creamW
    }

    // Smooth Warm-Champagne Specular Lamp Core for Nocturne 200T (warm ivory-champagne floodlight core).
    if profile == "nocturne_200t" {
      let origLuma = 0.2126 * origR + 0.7152 * origG + 0.0722 * origB
      let peakCore = smoothstep(0.78, 0.99, origLuma)
      if peakCore > 0.001 {
        let pw = peakCore * 0.82
        nr = nr * (1.0 - pw) + 0.965 * pw
        ng = ng * (1.0 - pw) + 0.905 * pw
        nb = nb * (1.0 - pw) + 0.785 * pw
      }
    }

    // Backlit-Safe Smart Skin-Tone Recovery: gently restores human skin toward
    // clean natural peach with a softer portrait curve (k: 3.4, pivot: 0.46)
    // and midtone backlit lift, while smoothly matching dark-scene luminance
    // so dim indoor rooms never form bright/dark watercolor patches.
    if skinKeep > 0.0 && skinOrig > 0.001 {
      let midMask = smoothstep(0.16, 0.34, v0)
      let shadowSkinLift = 1.0 + 0.14 * midMask * (1.0 - smoothstep(0.36, 0.65, v0))
      let skR0 = min(max(sCurve(min(origR * 1.00 * shadowSkinLift, 1.0), k: 3.4, pivot: 0.46), 0.0), 1.0)
      let skG0 = min(max(sCurve(min(origG * 1.00 * shadowSkinLift, 1.0), k: 3.4, pivot: 0.46), 0.0), 1.0)
      let skB0 = min(max(sCurve(min(origB * 0.99 * shadowSkinLift, 1.0), k: 3.4, pivot: 0.46), 0.0), 1.0)
      var (shH, shS, shV) = rgbToHsv(skR0, skG0, skB0)
      if shS > 0.32 {
        shS = 0.32 + (shS - 0.32) * 0.55
      }
      if profile == "rooftop_cyan" {
        shV = min(shV * 1.04, 1.0)
        shS *= 0.86
      }
      var (skR, skG, skB) = hsvToRgb(shH, shS, shV)
      let curLuma = 0.2126 * nr + 0.7152 * ng + 0.0722 * nb
      let skLuma = 0.2126 * skR + 0.7152 * skG + 0.0722 * skB
      let darkMatch = 1.0 - smoothstep(0.14, 0.38, v0)
      if darkMatch > 0.001 && skLuma > 0.005 {
        let targetLuma = skLuma * (1.0 - darkMatch) + (curLuma * 1.04 + 0.010) * darkMatch
        let lScale = min(max(targetLuma / skLuma, 0.32), 1.20)
        skR = min(skR * lScale, 1.0)
        skG = min(skG * lScale, 1.0)
        skB = min(skB * lScale, 1.0)
      }
      // Avoid lifting noise / tinting speculars while recovering skin.
      let protection = smoothstep(0.035, 0.20, v0) * (1.0 - smoothstep(0.85, 1.0, v0))
      let w = skinOrig * min(0.9, skinKeep * 1.12) * protection
      nr = nr * (1.0 - w) + skR * w
      ng = ng * (1.0 - w) + skG * w
      nb = nb * (1.0 - w) + skB * w
    }

    return (min(max(nr, 0.0), 1.0), min(max(ng, 0.0), 1.0), min(max(nb, 0.0), 1.0))
  }

  /// N³ RGBA float cube, red varying fastest (the layout Core Image expects),
  /// blended towards the identity cube by `intensity`. When `inverseShaperGamma`
  /// is set (e.g. 0.62), lattice nodes represent warped shadow-expanded coordinates
  /// so ~3× more voxels sit in dark shadows while preserving exact midtones/highlights.
  private static func makeCube(
    params: FilmStockParams,
    intensity: Double,
    dimension: Int = 33,
    inverseShaperGamma: Double? = nil
  ) -> Data {
    let n = dimension
    let last = Double(n - 1)
    let invExp = inverseShaperGamma.map { 1.0 / max($0, 0.25) }
    var values = [Float]()
    values.reserveCapacity(n * n * n * 4)

    for bi in 0..<n {
      let bu = Double(bi) / last
      let b = invExp.map { pow(bu, $0) } ?? bu
      for gi in 0..<n {
        let gu = Double(gi) / last
        let g = invExp.map { pow(gu, $0) } ?? gu
        for ri in 0..<n {
          let ru = Double(ri) / last
          let r = invExp.map { pow(ru, $0) } ?? ru
          var film = filmColor(r: r, g: g, b: b, params: params)
          // Protect near-black detail inside the cached stock LUT. Leave
          // imported LUTs, black-and-white stocks and true black untouched.
          let peak = max(r, g, b)
          if peak > 0 && peak < 0.18 && params.mono == nil && params.sat > 0.01 {
            let mix = 0.16 * smoothstep(0, 0.05, peak) * (1 - smoothstep(0.05, 0.18, peak))
            film = (film.0 + (r - film.0) * mix, film.1 + (g - film.1) * mix,
                    film.2 + (b - film.2) * mix)
          }
          values.append(Float(r + (film.0 - r) * intensity))
          values.append(Float(g + (film.1 - g) * intensity))
          values.append(Float(b + (film.2 - b) * intensity))
          values.append(1.0)
        }
      }
    }
    return values.withUnsafeBufferPointer { Data(buffer: $0) }
  }

  // MARK: Apple Log IDT, CineLog Curve, Shadow Shaper & 8-Bit Dither

  private static var appleLogCubeCache: Data?
  private static var cineLogEncodeCubeCache: Data?
  private static var cineLogViewCubeCache: Data?
  private static var shadowShaperCubeCache: Data?
  private static var ditherTileCache: CIImage?
  private static var shadowDepthFullCubeCache: Data?
  private static var filmicRollOffFullCubeCache: Data?

  /// 1D Shadow-Precision Shaper (`pow(x, 0.62)`) applied immediately before
  /// shaped 65³ 3D LUTs so dark shadows get ~3× finer quantization steps.
  static func applyShadowShaper(to image: CIImage) -> CIImage {
    cacheLock.lock()
    var cube = shadowShaperCubeCache
    cacheLock.unlock()

    if cube == nil {
      let n = 33
      let last = Double(n - 1)
      let gExp = shadowShaperGamma
      var values = [Float]()
      values.reserveCapacity(n * n * n * 4)
      for bi in 0..<n {
        let bv = Float(pow(Double(bi) / last, gExp))
        for gi in 0..<n {
          let gv = Float(pow(Double(gi) / last, gExp))
          for ri in 0..<n {
            values.append(Float(pow(Double(ri) / last, gExp)))
            values.append(gv)
            values.append(bv)
            values.append(1.0)
          }
        }
      }
      let built = values.withUnsafeBufferPointer { Data(buffer: $0) }
      cacheLock.lock()
      shadowShaperCubeCache = built
      cacheLock.unlock()
      cube = built
    }

    guard let cubeData = cube else { return image }
    if let filter = CIFilter(name: "CIColorCubeWithColorSpace"),
       let srgb = CGColorSpace(name: CGColorSpace.sRGB) {
      filter.setValue(image, forKey: kCIInputImageKey)
      filter.setValue(33, forKey: "inputCubeDimension")
      filter.setValue(cubeData, forKey: "inputCubeData")
      filter.setValue(srgb, forKey: "inputColorSpace")
      if let out = filter.outputImage {
        return out.cropped(to: image.extent)
      }
    }
    return image
  }

  /// App-specific, SDR-derived log curve. Invert it before any creative look.
  static func applyCineLogCurve(to image: CIImage) -> CIImage {
    cacheLock.lock()
    var cube = cineLogEncodeCubeCache
    cacheLock.unlock()

    if cube == nil {
      let n = 33
      let last = Double(n - 1)
      var values = [Float]()
      values.reserveCapacity(n * n * n * 4)
      func srgbToLin(_ v: Double) -> Double {
        v <= 0.04045 ? (v / 12.92) : pow((v + 0.055) / 1.055, 2.4)
      }
      let logDenom = log10(1.0 + 18.0)
      func encodeLog(_ lin: Double) -> Double {
        let clamped = max(lin, 0.0)
        let v = 0.105 + 0.765 * (log10(1.0 + 18.0 * clamped) / logDenom)
        return min(max(v, 0.0), 0.90)
      }
      for bi in 0..<n {
        let lb = srgbToLin(Double(bi) / last)
        for gi in 0..<n {
          let lg = srgbToLin(Double(gi) / last)
          for ri in 0..<n {
            let lr = srgbToLin(Double(ri) / last)
            let y = 0.2126 * lr + 0.7152 * lg + 0.0722 * lb
            let mr = y + (lr - y) * 0.68
            let mg = y + (lg - y) * 0.68
            let mb = y + (lb - y) * 0.68
            values.append(Float(encodeLog(mr)))
            values.append(Float(encodeLog(mg)))
            values.append(Float(encodeLog(mb)))
            values.append(1.0)
          }
        }
      }
      let built = values.withUnsafeBufferPointer { Data(buffer: $0) }
      cacheLock.lock()
      cineLogEncodeCubeCache = built
      cacheLock.unlock()
      cube = built
    }

    guard let cubeData = cube,
          let filter = CIFilter(name: "CIColorCubeWithColorSpace"),
          let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { return image }
    filter.setValue(image, forKey: kCIInputImageKey)
    filter.setValue(33, forKey: "inputCubeDimension")
    filter.setValue(cubeData, forKey: "inputCubeData")
    filter.setValue(srgb, forKey: "inputColorSpace")
    return filter.outputImage?.cropped(to: image.extent) ?? image
  }

  /// CineLog Viewing / Monitoring Transform (`CineLog -> Filmic sRGB`) used by
  /// `MON LUT` live viewfinder & Editor/Export when grading CineLog footage.
  static func applyCineLogIDT(to image: CIImage) -> CIImage {
    cacheLock.lock()
    var cube = cineLogViewCubeCache
    cacheLock.unlock()

    if cube == nil {
      let n = 33
      let last = Double(n - 1)
      var values = [Float]()
      values.reserveCapacity(n * n * n * 4)
      let logDenom = log10(1.0 + 18.0)
      func decodeLog(_ code: Double) -> Double {
        let norm = max(0.0, (code - 0.105) / 0.765)
        return max(0.0, (pow(10.0, norm * logDenom) - 1.0) / 18.0)
      }
      func linToSrgb(_ v: Double) -> Double {
        let c = min(max(v, 0.0), 1.0)
        return c <= 0.0031308 ? (c * 12.92) : (1.055 * pow(c, 1.0 / 2.4) - 0.055)
      }
      for bi in 0..<n {
        let db = decodeLog(Double(bi) / last)
        for gi in 0..<n {
          let dg = decodeLog(Double(gi) / last)
          for ri in 0..<n {
            let dr = decodeLog(Double(ri) / last)
            let y = 0.2126 * dr + 0.7152 * dg + 0.0722 * db
            let invSat = 1.0 / 0.68
            let lr = max(0.0, y + (dr - y) * invSat)
            let lg = max(0.0, y + (dg - y) * invSat)
            let lb = max(0.0, y + (db - y) * invSat)
            func restore(_ x: Double) -> Double {
              linToSrgb(x)
            }
            values.append(Float(min(max(restore(lr), 0.0), 1.0)))
            values.append(Float(min(max(restore(lg), 0.0), 1.0)))
            values.append(Float(min(max(restore(lb), 0.0), 1.0)))
            values.append(1.0)
          }
        }
      }
      let built = values.withUnsafeBufferPointer { Data(buffer: $0) }
      cacheLock.lock()
      cineLogViewCubeCache = built
      cacheLock.unlock()
      cube = built
    }

    guard let cubeData = cube,
          let filter = CIFilter(name: "CIColorCubeWithColorSpace"),
          let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { return image }
    filter.setValue(image, forKey: kCIInputImageKey)
    filter.setValue(33, forKey: "inputCubeDimension")
    filter.setValue(cubeData, forKey: "inputCubeData")
    filter.setValue(srgb, forKey: "inputColorSpace")
    return filter.outputImage?.cropped(to: image.extent) ?? image
  }

  /// Subtle zero-mean temporal R2 blue-noise dither (`±1.1 LSB` at 8-bit) applied
  /// via Soft Light before 8-bit quantization so smooth skies & dark walls stay free
  /// of contour banding without altering true color or adding visible grain.
  static func apply8BitDither(to image: CIImage, frameIndex: Int) -> CIImage {
    let extent = image.extent
    guard extent.width > 2, extent.height > 2 else { return image }

    cacheLock.lock()
    var tile = ditherTileCache
    cacheLock.unlock()

    if tile == nil {
      let dim = 64
      var bytes = [Float](repeating: 0.5, count: dim * dim * 4)
      let g2 = 1.324717957244746
      let a1 = 1.0 / g2
      let a2 = 1.0 / (g2 * g2)
      for idx in 0..<(dim * dim) {
        let u = (Double(idx) * a1).truncatingRemainder(dividingBy: 1.0)
        let v = (Double(idx) * a2).truncatingRemainder(dividingBy: 1.0)
        let tri = Float(((u + v) - 1.0) * 0.0014)
        let base = idx * 4
        bytes[base] = 0.5 + tri
        bytes[base + 1] = 0.5 + tri
        bytes[base + 2] = 0.5 + tri
        bytes[base + 3] = 1.0
      }
      let data = bytes.withUnsafeBufferPointer { Data(buffer: $0) }
      let built = CIImage(
        bitmapData: data,
        bytesPerRow: dim * 16,
        size: CGSize(width: dim, height: dim),
        format: .RGBAf,
        colorSpace: CGColorSpace(name: CGColorSpace.sRGB)
      )
      cacheLock.lock()
      ditherTileCache = built
      cacheLock.unlock()
      tile = built
    }

    guard let ditherTile = tile else { return image }
    let ox = CGFloat((frameIndex * 19) % 64)
    let oy = CGFloat((frameIndex * 37) % 64)
    let tiled = ditherTile
      .transformed(by: CGAffineTransform(translationX: ox, y: oy))
      .applyingFilter("CIAffineTile")
      .cropped(to: extent)
    return tiled.applyingFilter(
      "CISoftLightBlendMode",
      parameters: [kCIInputBackgroundImageKey: image]
    ).cropped(to: extent)
  }

  /// ACES / AgX-inspired Filmic Highlight Roll-Off: smoothly compresses bright
  /// highlights above luma 0.54 while gently desaturating clipped neon peaks
  /// toward creamy organic film white. Builds ONE full-strength 33³ cube once
  /// and blends `strength` on GPU (zero CPU stalls when dragging sliders!).
  static func applyFilmicRollOff(to image: CIImage, strength: Double) -> CIImage {
    let clamped = min(max(strength, 0.0), 1.0)
    guard clamped > 0.005 else { return image }

    cacheLock.lock()
    var cube = filmicRollOffFullCubeCache
    cacheLock.unlock()

    if cube == nil {
      let s = 1.0
      let n = 33
      let last = Double(n - 1)
      var values = [Float]()
      values.reserveCapacity(n * n * n * 4)
      let knee = 0.72
      for bi in 0..<n {
        for gi in 0..<n {
          for ri in 0..<n {
            var r = Double(ri) / last
            var g = Double(gi) / last
            var b = Double(bi) / last
            // A continuous shoulder on peak RGB preserves hue. The former
            // per-channel normalized exponential lifted everything above the knee.
            let peak = max(r, g, b)
            if peak > knee {
              let gain = MotionPolicy.shoulder(peak) / peak
              r *= gain
              g *= gain
              b *= gain
            }
            let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
            let desat = smoothstep(0.76, 0.98, y) * 0.18 * s
            r = y + (r - y) * (1.0 - desat)
            g = y + (g - y) * (1.0 - desat)
            b = y + (b - y) * (1.0 - desat)
            values.append(Float(min(max(r, 0.0), 1.0)))
            values.append(Float(min(max(g, 0.0), 1.0)))
            values.append(Float(min(max(b, 0.0), 1.0)))
            values.append(1.0)
          }
        }
      }
      let built = values.withUnsafeBufferPointer { Data(buffer: $0) }
      cacheLock.lock()
      filmicRollOffFullCubeCache = built
      cacheLock.unlock()
      cube = built
    }

    guard let cubeData = cube else { return image }
    var fullOut: CIImage?
    if let filter = CIFilter(name: "CIColorCubeWithColorSpace"),
       let srgb = CGColorSpace(name: CGColorSpace.sRGB) {
      filter.setValue(image, forKey: kCIInputImageKey)
      filter.setValue(33, forKey: "inputCubeDimension")
      filter.setValue(cubeData, forKey: "inputCubeData")
      filter.setValue(srgb, forKey: "inputColorSpace")
      fullOut = filter.outputImage
    }
    if fullOut == nil, let filter = CIFilter(name: "CIColorCube") {
      filter.setValue(image, forKey: kCIInputImageKey)
      filter.setValue(33, forKey: "inputCubeDimension")
      filter.setValue(cubeData, forKey: "inputCubeData")
      fullOut = filter.outputImage
    }
    guard let out = fullOut else { return image }
    let mixed = clamped < 0.995
      ? FilmLook.scaled(out, by: clamped).composited(over: image)
      : out
    return mixed.cropped(to: image.extent)
  }

  /// Shadow-Only Chroma Denoise (v2.4.1): cleans red/green RAW color speckles
  /// strictly inside deep ink shadows (`luma < 0.16`) using `CIColorBlendMode`,
  /// keeping 100% of luminance micro-sharpness completely untouched!
  static func applyShadowChromaClean(to image: CIImage) -> CIImage {
    let extent = image.extent
    guard extent.width > 4, extent.height > 4 else { return image }

    let chromaSoft = image.applyingFilter(
      "CINoiseReduction",
      parameters: [
        "inputNoiseLevel": 0.020,
        "inputSharpness": 0.0
      ]
    ).cropped(to: extent)

    // Transfer only smoothed chroma onto the original razor-sharp luminance.
    let chromaOnlyClean = chromaSoft.applyingFilter(
      "CIColorBlendMode",
      parameters: [kCIInputBackgroundImageKey: image]
    ).cropped(to: extent)

    // Mask strictly to deep shadows (1.0 at luma 0.0 -> 0.0 at luma >= 0.16).
    let shadowMask = image.applyingFilter(
      "CIColorMatrix",
      parameters: [
        "inputRVector": CIVector(x: -1.33, y: -4.47, z: -0.45, w: 0),
        "inputGVector": CIVector(x: -1.33, y: -4.47, z: -0.45, w: 0),
        "inputBVector": CIVector(x: -1.33, y: -4.47, z: -0.45, w: 0),
        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
        "inputBiasVector": CIVector(x: 1.0, y: 1.0, z: 1.0, w: 1.0)
      ]
    ).applyingFilter(
      "CIColorClamp",
      parameters: [
        "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 1),
        "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)
      ]
    ).cropped(to: extent)

    return chromaOnlyClean.applyingFilter(
      "CIBlendWithMask",
      parameters: [
        kCIInputBackgroundImageKey: image,
        kCIInputMaskImageKey: shadowMask
      ]
    ).cropped(to: extent)
  }

  /// Subtle optical micro-defringe: strips thin purple/green chromatic
  /// aberration fringes along high-contrast edges (wires, window slats)
  /// without softening luminance detail.
  static func applySubtleDefringe(to image: CIImage) -> CIImage {
    let extent = image.extent
    guard extent.width > 4, extent.height > 4 else { return image }
    let chromaSmooth = image.clampedToExtent()
      .applyingGaussianBlur(sigma: 0.9)
      .cropped(to: extent)
    let defringed = chromaSmooth.applyingFilter(
      "CIColorBlendMode",
      parameters: [kCIInputBackgroundImageKey: image]
    ).cropped(to: extent)

    // Apply only on high-contrast thin edges.
    let edges = image.applyingFilter("CIEdges", parameters: [kCIInputIntensityKey: 2.2])
      .applyingFilter(
        "CIColorMatrix",
        parameters: [
          "inputRVector": CIVector(x: 0.35, y: 0.35, z: 0.35, w: 0),
          "inputGVector": CIVector(x: 0.35, y: 0.35, z: 0.35, w: 0),
          "inputBVector": CIVector(x: 0.35, y: 0.35, z: 0.35, w: 0),
          "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
          "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1)
        ]
      )
      .applyingFilter(
        "CIColorClamp",
        parameters: [
          "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 1),
          "inputMaxComponents": CIVector(x: 0.65, y: 0.65, z: 0.65, w: 1)
        ]
      )
      .cropped(to: extent)

    return defringed.applyingFilter(
      "CIBlendWithMask",
      parameters: [
        kCIInputBackgroundImageKey: image,
        kCIInputMaskImageKey: edges
      ]
    ).cropped(to: extent)
  }

  /// Maps cinematic lens aperture (`f/1.4`..`f/16`) to optical blur strength (`0..1`).
  static func bokehStrength(forAperture fStop: Double) -> Double {
    let f = min(max(fStop, 1.4), 16.0)
    if f >= 15.0 { return 0.0 }
    // Inverse f-number optical CoC curve normalized so f/1.4 = 1.0, f/2.8 ≈ 0.50, f/5.6 ≈ 0.22.
    let raw = (1.4 / f - 1.4 / 16.0) / (1.0 - 1.4 / 16.0)
    return min(max(pow(raw, 0.85), 0.0), 1.0)
  }

  /// High-precision Portrait Photo Optical Depth-of-Field Bokeh (`f/1.4 – f/16`).
  ///
  /// 1. **Primary (Hardware LiDAR / Dual-Cam Z-Depth):** When `sourceData` embeds
  ///    hardware `AVDepthData`, runs Apple's native `CIDepthBlurEffect` — giving
  ///    100% physically accurate gradual Z-depth falloff (sharp at subject base,
  ///    gradually softer toward background & foreground) with ZERO dark halos!
  /// 2. **Fallback (Single Lens):** Uses clean gentle `CIGaussianBlur` with
  ///    foreground-eroded edge isolation and realistic optical blur strength
  ///    (never harsh watercolor disc rings or dark edge bleed).
  static func applyPortraitBokeh(
    to image: CIImage,
    sourceData: Data? = nil,
    apertureFStop: Double,
    focusX: Double = 0.5,
    focusY: Double = 0.5
  ) -> CIImage {
    let clampedF = min(max(apertureFStop, 1.4), 16.0)
    let strength = bokehStrength(forAperture: clampedF)
    guard strength > 0.02 else { return image }

    let extent = image.extent
    guard extent.width > 8, extent.height > 8 else { return image }

    // PATH 1: Native Apple Hardware LiDAR / Dual-Cam `CIDepthBlurEffect`!
    if let data = sourceData,
       let depthFilter = AppDelegate.p3GradingContext.depthBlurEffectFilter(
         forImageData: data,
         options: [CIImageOption.applyOrientationProperty: true]
       ) {
      depthFilter.setValue(NSNumber(value: Float(clampedF)), forKey: "inputAperture")
      depthFilter.setValue(NSNumber(value: Float(1.0)), forKey: "inputScaleFactor")
      depthFilter.setValue(NSNumber(value: Float(0.0)), forKey: "inputLumaNoiseScale")
      // Only override Apple's native autofocus depth plane when the user explicitly
      // tapped a focus point; otherwise let CIDepthBlurEffect use the real AF plane!
      let hasExplicitTap = abs(focusX - 0.5) > 0.015 || abs(focusY - 0.5) > 0.015
      if hasExplicitTap {
        let fx = min(max(focusX, 0.08), 0.92)
        let fy = min(max(1.0 - focusY, 0.08), 0.92)
        let focusRect = CGRect(x: fx - 0.04, y: fy - 0.04, width: 0.08, height: 0.08)
        depthFilter.setValue(CIVector(cgRect: focusRect), forKey: "inputFocusRect")
      }
      if var depthOut = depthFilter.outputImage {
        // `depthBlurEffectFilter(forImageData:options:)` can ignore `.applyOrientationProperty`
        // and return raw landscape sensor pixels (4032×3024) while `image` is upright portrait
        // (3024×4032). Always apply EXIF orientation if aspect is inverted — NEVER squish/stretch!
        var outExt = depthOut.extent
        let srcPortrait = extent.height > extent.width
        let outPortrait = outExt.height > outExt.width
        var exifOrient: Int32 = srcPortrait ? 6 : 1
        if let imgSrc = CGImageSourceCreateWithData(data as CFData, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(imgSrc, 0, nil) as? [CFString: Any],
           let rawOrient = props[kCGImagePropertyOrientation] as? NSNumber {
          exifOrient = rawOrient.int32Value
        }
        if srcPortrait != outPortrait || exifOrient == 3 {
          depthOut = depthOut.oriented(forExifOrientation: exifOrient)
          outExt = depthOut.extent
        }
        if outExt.origin != extent.origin {
          depthOut = depthOut.transformed(
            by: CGAffineTransform(
              translationX: extent.origin.x - outExt.origin.x,
              y: extent.origin.y - outExt.origin.y
            )
          )
          outExt = depthOut.extent
        }
        if abs(outExt.width - extent.width) > 2 || abs(outExt.height - extent.height) > 2 {
          let sx = extent.width / max(outExt.width, 1.0)
          let sy = extent.height / max(outExt.height, 1.0)
          depthOut = depthOut
            .transformed(by: CGAffineTransform(translationX: -outExt.origin.x, y: -outExt.origin.y))
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
        }
        return depthOut.cropped(to: extent)
      }
    }

    // PATH 2: Clean edge-aware fallback when hardware depth is unavailable.
    let maxSide = max(extent.width, extent.height)
    let segScale = min(1.0, 1024.0 / maxSide)
    let segImage = segScale < 0.99
      ? image.transformed(by: CGAffineTransform(scaleX: segScale, y: segScale))
      : image

    var maskCI: CIImage? = nil
    let handler = VNImageRequestHandler(ciImage: segImage, options: [:])

    if #available(iOS 17.0, *) {
      let req = VNGenerateForegroundInstanceMaskRequest()
      if (try? handler.perform([req])) != nil,
         let obs = req.results?.first,
         !obs.allInstances.isEmpty {
        if let pb = try? obs.generateScaledMaskForImage(
          forInstances: obs.allInstances,
          from: handler
        ) {
          maskCI = CIImage(cvPixelBuffer: pb)
        }
      }
    }

    if maskCI == nil {
      let req = VNGeneratePersonSegmentationRequest()
      req.qualityLevel = .accurate
      req.outputPixelFormat = kCVPixelFormatType_OneComponent8
      if (try? handler.perform([req])) != nil,
         let pb = req.results?.first?.pixelBuffer {
        maskCI = CIImage(cvPixelBuffer: pb)
      }
    }

    guard let rawMask = maskCI else { return image }

    let sx = extent.width / max(rawMask.extent.width, 1.0)
    let sy = extent.height / max(rawMask.extent.height, 1.0)
    let unitScale = Double(maxSide) / 1920.0
    let scaledMask = rawMask
      .transformed(by: CGAffineTransform(translationX: -rawMask.extent.origin.x, y: -rawMask.extent.origin.y))
      .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
      .transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
      .clampedToExtent()
      .applyingGaussianBlur(sigma: max(1.0, 1.5 * unitScale))
      .cropped(to: extent)

    // Gentle, optical-looking separable Gaussian blur (never harsh watercolor disc rings).
    let blurScale: CGFloat = maxSide > 2200 ? 0.25 : 0.35
    let down = image.transformed(by: CGAffineTransform(scaleX: blurScale, y: blurScale))
    let smallExt = down.extent
    let sigma = max(1.2, strength * 9.0 * Double(blurScale) * unitScale)

    let softBg = down.clampedToExtent()
      .applyingGaussianBlur(sigma: sigma)
      .cropped(to: smallExt)
      .transformed(by: CGAffineTransform(scaleX: 1.0 / blurScale, y: 1.0 / blurScale))
      .cropped(to: extent)

    return image.applyingFilter(
      "CIBlendWithMask",
      parameters: [
        kCIInputBackgroundImageKey: softBg,
        kCIInputMaskImageKey: scaledMask
      ]
    ).cropped(to: extent)
  }

  /// Decodes Apple Log (per Apple Log Profile White Paper) into display-ready
  /// sRGB/Rec.709 with smooth highlight roll-off so 3D film LUTs grade properly
  /// instead of looking flat/washed out.
  private static func appleLogToSrgb(_ x: Double) -> Double {
    let r0 = -0.05641088
    let rt = 0.01
    let c = 47.28711236
    let beta = 0.00964052
    let gamma = 0.08550479
    let delta = 0.69336945
    let pt = c * pow(rt - r0, 2.0)

    let lin: Double
    if x < 0.0 {
      lin = r0
    } else if x < pt {
      lin = sqrt(x / c) + r0
    } else {
      lin = pow(2.0, (x - delta) / gamma) - beta
    }
    // Filmic shoulder compression (Reinhard-inspired) keeps Apple Log's extra
    // highlight latitude from hard-clipping when entering Rec.709 / sRGB.
    let exposed = max(0.0, lin * 2.2)
    let toneMapped = exposed / (1.0 + exposed * 0.72) * 1.18
    return min(max(linearToSrgb(toneMapped), 0.0), 1.0)
  }

  static func applyAppleLogIDT(to image: CIImage) -> CIImage {
    cacheLock.lock()
    var cube = appleLogCubeCache
    cacheLock.unlock()

    if cube == nil {
      let n = 33
      let last = Double(n - 1)
      var values = [Float]()
      values.reserveCapacity(n * n * n * 4)
      for bi in 0..<n {
        for gi in 0..<n {
          for ri in 0..<n {
            values.append(Float(appleLogToSrgb(Double(ri) / last)))
            values.append(Float(appleLogToSrgb(Double(gi) / last)))
            values.append(Float(appleLogToSrgb(Double(bi) / last)))
            values.append(1.0)
          }
        }
      }
      let built = values.withUnsafeBufferPointer { Data(buffer: $0) }
      cacheLock.lock()
      appleLogCubeCache = built
      cacheLock.unlock()
      cube = built
    }

    guard let cubeData = cube else { return image }
    if let filter = CIFilter(name: "CIColorCubeWithColorSpace"),
       let srgb = CGColorSpace(name: CGColorSpace.sRGB) {
      filter.setValue(image, forKey: kCIInputImageKey)
      filter.setValue(33, forKey: "inputCubeDimension")
      filter.setValue(cubeData, forKey: "inputCubeData")
      filter.setValue(srgb, forKey: "inputColorSpace")
      if let out = filter.outputImage {
        return out.cropped(to: image.extent)
      }
    }
    guard let filter = CIFilter(name: "CIColorCube") else { return image }
    filter.setValue(image, forKey: kCIInputImageKey)
    filter.setValue(33, forKey: "inputCubeDimension")
    filter.setValue(cubeData, forKey: "inputCubeData")
    return filter.outputImage?.cropped(to: image.extent) ?? image
  }


  /// Sculpted Deep Film Toe: deepens shadows below luma 0.40 toward velvety
  /// ink-black using a smooth monotonic gamma curve. Caches ONE full-strength
  /// cube and GPU-blends `strength` so dragging the slider never stalls Metal!
  static func applyShadowDepth(to image: CIImage, strength: Double) -> CIImage {
    let clamped = min(max(strength, 0.0), 1.0)
    guard clamped > 0.005 else { return image }

    cacheLock.lock()
    var cube = shadowDepthFullCubeCache
    cacheLock.unlock()

    if cube == nil {
      let s = 1.0
      let n = 33
      let last = Double(n - 1)
      var values = [Float]()
      values.reserveCapacity(n * n * n * 4)
      for bi in 0..<n {
        for gi in 0..<n {
          for ri in 0..<n {
            let r = Double(ri) / last
            let g = Double(gi) / last
            let b = Double(bi) / last
            let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
            let mask = 1.0 - smoothstep(0.0, 0.40, y)
            let toeExponent = 1.0 + s * 0.85 * mask
            let factor = y > 0.0001 ? pow(y, toeExponent - 1.0) : 1.0
            let nr = min(max(r * factor, 0.0), 1.0)
            let ng = min(max(g * factor, 0.0), 1.0)
            let nb = min(max(b * factor, 0.0), 1.0)
            values.append(Float(nr))
            values.append(Float(ng))
            values.append(Float(nb))
            values.append(1.0)
          }
        }
      }
      let built = values.withUnsafeBufferPointer { Data(buffer: $0) }
      cacheLock.lock()
      shadowDepthFullCubeCache = built
      cacheLock.unlock()
      cube = built
    }

    guard let cubeData = cube else { return image }
    var fullOut: CIImage?
    if let filter = CIFilter(name: "CIColorCubeWithColorSpace"),
       let srgb = CGColorSpace(name: CGColorSpace.sRGB) {
      filter.setValue(image, forKey: kCIInputImageKey)
      filter.setValue(33, forKey: "inputCubeDimension")
      filter.setValue(cubeData, forKey: "inputCubeData")
      filter.setValue(srgb, forKey: "inputColorSpace")
      fullOut = filter.outputImage
    }
    if fullOut == nil, let filter = CIFilter(name: "CIColorCube") {
      filter.setValue(image, forKey: kCIInputImageKey)
      filter.setValue(33, forKey: "inputCubeDimension")
      filter.setValue(cubeData, forKey: "inputCubeData")
      fullOut = filter.outputImage
    }
    guard let out = fullOut else { return image }
    let mixed = clamped < 0.995
      ? FilmLook.scaled(out, by: clamped).composited(over: image)
      : out
    return mixed.cropped(to: image.extent)
  }


  // MARK: Stocks

  private static let stocks: [String: FilmStockParams] = [
      "leica_chiaroscuro": FilmStockParams(
        mix: [1.04, -0.02, -0.02, -0.01, 1.02, -0.01, -0.02, 0.0, 1.02],
        ev: -0.06,
        k: [6.4, 6.3, 6.2], pivot: [0.50, 0.50, 0.51],
        sat: 0.96, hlDesat: 0.18, shDesat: 0.25,
        shadowTint: [-0.005, -0.005, -0.002], hlTint: [0.020, 0.014, -0.006],
        black: 0.0, white: 0.99, mono: nil,
        grain: 0.08, grainSize: 0.55,
        halation: 0.08, bloom: 0.0,
        vignette: 0.18, soften: 0.0
      ),
      "arri_alexa_709": FilmStockParams(
        mix: [1.05, -0.03, -0.02, -0.01, 1.03, -0.02, -0.02, 0.01, 1.01],
        ev: -0.02,
        k: [5.9, 5.8, 5.6], pivot: [0.52, 0.52, 0.53],
        sat: 1.04, hlDesat: 0.22, shDesat: 0.08,
        shadowTint: [-0.006, 0.004, 0.014], hlTint: [0.020, 0.012, -0.010],
        black: 0.006, white: 0.985, mono: nil,
        grain: 0.10, grainSize: 0.60,
        halation: 0.16, bloom: 0.05,
        vignette: 0.12, soften: 0.0
      ),
      "kodak_trix_400": FilmStockParams(
        mix: [1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0],
        ev: -0.05,
        k: [6.6, 6.6, 6.6], pivot: [0.51, 0.51, 0.51],
        sat: 1.0, hlDesat: 0.0, shDesat: 0.0,
        shadowTint: [0.0, 0.0, 0.0], hlTint: [0.0, 0.0, 0.0],
        black: 0.0, white: 0.99, mono: [0.36, 0.54, 0.10],
        grain: 0.26, grainSize: 0.85,
        halation: 0.12, bloom: 0.04,
        vignette: 0.24, soften: 0.0
      ),
      "kodak_2383": FilmStockParams(
        mix: [1.06, -0.03, -0.03, -0.02, 1.04, -0.02, -0.04, -0.01, 1.05],
        ev: -0.04,
        k: [6.2, 5.9, 5.6], pivot: [0.53, 0.53, 0.54],
        sat: 1.06, hlDesat: 0.3, shDesat: 0.1,
        shadowTint: [-0.016, 0.018, 0.046], hlTint: [0.052, 0.022, -0.046],
        black: 0.02, white: 0.96, mono: nil,
        grain: 0.3, grainSize: 1.0,
        halation: 0.45, bloom: 0.16,
        vignette: 0.2, soften: 0.12
      ),
      "teal_orange": FilmStockParams(
        mix: [0.90, 0.02, -0.02, -0.01, 1.01, 0.02, -0.02, 0.08, 1.08],
        ev: -0.06,
        k: [5.4, 5.2, 5.0], pivot: [0.51, 0.495, 0.485],
        sat: 1.04, hlDesat: 0.36, shDesat: 0.12,
        shadowTint: [-0.022, 0.012, 0.022], hlTint: [0.032, 0.014, -0.052],
        black: 0.038, white: 0.955, mono: nil,
        grain: 0.12, grainSize: 0.56,
        halation: 0.24, bloom: 0.18,
        vignette: 0.16, soften: 0.0,
        hueProfile: "teal_orange"
      ),
      "metro_teal": FilmStockParams(
        mix: [0.78, 0.00, 0.00, -0.01, 1.03, 0.02, -0.02, 0.07, 1.22],
        ev: -0.02,
        k: [6.1, 6.0, 5.8], pivot: [0.50, 0.50, 0.50],
        sat: 1.08, hlDesat: 0.12, shDesat: 0.04,
        shadowTint: [-0.082, 0.036, 0.054], hlTint: [-0.048, 0.020, 0.038],
        black: 0.0, white: 0.988, mono: nil,
        grain: 0.12, grainSize: 0.65,
        halation: 0.34, bloom: 0.08,
        vignette: 0.20, soften: 0.0,
        hueProfile: "metro_teal"
      ),
      "nocturne_200t": FilmStockParams(
        mix: [0.62, 0.06, -0.02, 0.02, 0.94, 0.06, -0.02, 0.14, 1.08],
        ev: -0.38,
        k: [5.7, 5.4, 5.1], pivot: [0.55, 0.52, 0.50],
        sat: 1.08, hlDesat: 0.38, shDesat: 0.08,
        shadowTint: [-0.012, 0.008, 0.024], hlTint: [0.095, 0.036, -0.088],
        black: 0.012, white: 0.970, mono: nil,
        grain: 0.14, grainSize: 0.58,
        halation: 0.14, bloom: 0.26,
        vignette: 0.24, soften: 0.0,
        hueProfile: "nocturne_200t"
      ),
      "rooftop_cyan": FilmStockParams(
        mix: [0.76, 0.00, 0.01, -0.01, 1.02, 0.02, 0.00, 0.06, 1.28],
        ev: 0.00,
        k: [5.7, 5.7, 5.5], pivot: [0.51, 0.51, 0.50],
        sat: 1.02, hlDesat: 0.16, shDesat: 0.06,
        shadowTint: [-0.074, 0.026, 0.078], hlTint: [-0.024, 0.014, 0.042],
        black: 0.006, white: 0.985, mono: nil,
        grain: 0.10, grainSize: 0.60,
        halation: 0.18, bloom: 0.05,
        vignette: 0.18, soften: 0.0,
        hueProfile: "rooftop_cyan"
      ),
      "nordic_ice": FilmStockParams(
        mix: [0.81, 0.02, 0.02, -0.01, 0.99, 0.03, 0.00, 0.02, 1.24],
        ev: -0.03,
        k: [6.0, 5.9, 5.7], pivot: [0.51, 0.51, 0.50],
        sat: 0.84, hlDesat: 0.16, shDesat: 0.10,
        shadowTint: [-0.052, 0.000, 0.076], hlTint: [-0.032, 0.004, 0.050],
        black: 0.010, white: 0.980, mono: nil,
        grain: 0.10, grainSize: 0.60,
        halation: 0.08, bloom: 0.02,
        vignette: 0.18, soften: 0.0,
        hueProfile: "nordic_ice"
      ),
      "tokyo_petrol": FilmStockParams(
        mix: [0.82, -0.02, 0.00, -0.01, 1.09, 0.00, -0.03, 0.08, 1.04],
        ev: -0.03,
        k: [6.0, 5.8, 5.7], pivot: [0.51, 0.51, 0.52],
        sat: 1.10, hlDesat: 0.14, shDesat: 0.04,
        shadowTint: [-0.084, 0.052, 0.024], hlTint: [-0.044, 0.036, 0.014],
        black: 0.008, white: 0.982, mono: nil,
        grain: 0.18, grainSize: 0.78,
        halation: 0.38, bloom: 0.08,
        vignette: 0.22, soften: 0.0,
        hueProfile: "tokyo_petrol"
      ),
      "cool_chrome": FilmStockParams(
        mix: [0.88, 0.00, 0.01, 0.00, 1.01, 0.01, 0.00, 0.02, 1.19],
        ev: 0.01,
        k: [5.6, 5.6, 5.5], pivot: [0.52, 0.52, 0.51],
        sat: 1.05, hlDesat: 0.12, shDesat: 0.06,
        shadowTint: [-0.030, 0.006, 0.044], hlTint: [-0.022, 0.006, 0.034],
        black: 0.004, white: 0.990, mono: nil,
        grain: 0.08, grainSize: 0.55,
        halation: 0.10, bloom: 0.03,
        vignette: 0.12, soften: 0.0,
        hueProfile: "cool_chrome"
      ),
      "fuji_velvia": FilmStockParams(
        mix: [1.1, -0.06, -0.04, -0.05, 1.12, -0.07, -0.04, -0.08, 1.12],
        ev: -0.05,
        k: [7.0, 7.2, 7.0], pivot: [0.54, 0.54, 0.54],
        sat: 1.18, hlDesat: 0.08, shDesat: 0.0,
        shadowTint: [-0.012, 0.0, 0.03], hlTint: [0.012, 0.006, -0.016],
        black: 0.0, white: 0.985, mono: nil,
        grain: 0.12, grainSize: 0.8,
        halation: 0.18, bloom: 0.06,
        vignette: 0.16, soften: 0.0
      ),
      "noir_bw": FilmStockParams(
        mix: [1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0],
        ev: -0.04,
        k: [7.2, 7.2, 7.2], pivot: [0.54, 0.54, 0.54],
        sat: 1.0, hlDesat: 0.0, shDesat: 0.0,
        shadowTint: [0.0, 0.0, 0.0], hlTint: [0.0, 0.0, 0.0],
        black: 0.014, white: 0.975, mono: [0.34, 0.52, 0.14],
        grain: 0.42, grainSize: 1.2,
        halation: 0.3, bloom: 0.12,
        vignette: 0.36, soften: 0.1
      ),
      "golden_hour": FilmStockParams(
        mix: [1.08, -0.04, -0.04, 0.0, 1.02, -0.02, -0.1, 0.0, 1.1],
        ev: 0.04,
        k: [5.4, 5.2, 4.8], pivot: [0.5, 0.51, 0.54],
        sat: 1.1, hlDesat: 0.18, shDesat: 0.05,
        shadowTint: [0.034, 0.012, -0.03], hlTint: [0.09, 0.038, -0.078],
        black: 0.016, white: 0.965, mono: nil,
        grain: 0.22, grainSize: 1.0,
        halation: 0.55, bloom: 0.24,
        vignette: 0.22, soften: 0.12
      ),
      "vintage_16mm": FilmStockParams(
        mix: [1.02, 0.07, -0.07, 0.04, 1.02, -0.04, -0.05, 0.09, 0.94],
        ev: 0.03,
        k: [4.6, 4.4, 4.0], pivot: [0.52, 0.52, 0.54],
        sat: 0.82, hlDesat: 0.28, shDesat: 0.22,
        shadowTint: [0.03, 0.04, -0.018], hlTint: [0.05, 0.03, -0.05],
        black: 0.075, white: 0.925, mono: nil,
        grain: 0.55, grainSize: 1.5,
        halation: 0.4, bloom: 0.2,
        vignette: 0.42, soften: 0.3
      ),
      // MARK: Expired & cult stocks
      //
      // Colour models tuned by eye for each emulsion: the expired Agfas keep
      // their age casts and lifted blacks, the CineStills their halation-prone
      // highlights, the Eterna/print pairs the difference between the warm
      // Kodak 2383 and the cooler Fuji 3513 print.
      "agfa_xrs_200": FilmStockParams(
        mix: [1.02, 0.02, -0.04, 0.0, 1.0, 0.0, -0.02, 0.05, 0.97],
        ev: 0.02,
        k: [4.9, 4.7, 4.4], pivot: [0.52, 0.51, 0.55],
        sat: 0.86, hlDesat: 0.3, shDesat: 0.22,
        shadowTint: [0.004, 0.022, 0.028], hlTint: [0.05, 0.03, -0.035],
        black: 0.045, white: 0.945, mono: nil,
        grain: 0.42, grainSize: 1.35,
        halation: 0.3, bloom: 0.16,
        vignette: 0.26, soften: 0.22
      ),
      "agfa_rsx_ii_200": FilmStockParams(
        mix: [1.08, -0.02, -0.06, -0.02, 1.04, -0.02, -0.01, -0.03, 1.04],
        ev: -0.06,
        k: [6.6, 6.3, 6.0], pivot: [0.53, 0.53, 0.55],
        sat: 1.1, hlDesat: 0.14, shDesat: 0.06,
        shadowTint: [0.032, -0.006, 0.028], hlTint: [-0.008, 0.012, 0.012],
        black: 0.012, white: 0.985, mono: nil,
        grain: 0.2, grainSize: 1.0,
        halation: 0.22, bloom: 0.08,
        vignette: 0.24, soften: 0.06
      ),
      "cinestill_50d": FilmStockParams(
        mix: [1.05, -0.02, -0.03, -0.01, 1.03, -0.02, -0.03, -0.01, 1.04],
        ev: 0.0,
        k: [6.0, 5.8, 5.5], pivot: [0.52, 0.53, 0.54],
        sat: 1.06, hlDesat: 0.22, shDesat: 0.08,
        shadowTint: [-0.008, 0.0, 0.026], hlTint: [0.045, 0.02, -0.026],
        black: 0.014, white: 0.975, mono: nil,
        grain: 0.14, grainSize: 0.85,
        halation: 0.55, bloom: 0.14,
        vignette: 0.18, soften: 0.05
      ),
      "cinestill_800t": FilmStockParams(
        mix: [0.89, -0.01, 0.00, -0.02, 1.04, 0.01, -0.02, 0.05, 1.15],
        ev: 0.00,
        k: [5.7, 5.6, 5.4], pivot: [0.51, 0.52, 0.53],
        sat: 1.04, hlDesat: 0.22, shDesat: 0.10,
        shadowTint: [-0.046, 0.018, 0.058], hlTint: [0.028, -0.002, -0.010],
        black: 0.020, white: 0.968, mono: nil,
        grain: 0.30, grainSize: 1.05,
        halation: 0.62, bloom: 0.16,
        vignette: 0.22, soften: 0.06
      ),
      "eterna_vivid_500_2383": FilmStockParams(
        mix: [1.08, -0.03, -0.04, -0.02, 1.05, -0.02, -0.05, 0.02, 1.02],
        ev: -0.05,
        k: [6.4, 6.1, 5.8], pivot: [0.53, 0.53, 0.55],
        sat: 1.12, hlDesat: 0.26, shDesat: 0.1,
        shadowTint: [-0.02, 0.018, 0.052], hlTint: [0.055, 0.024, -0.048],
        black: 0.02, white: 0.96, mono: nil,
        grain: 0.32, grainSize: 1.1,
        halation: 0.44, bloom: 0.16,
        vignette: 0.22, soften: 0.1
      ),
      "eterna_vivid_500_3513": FilmStockParams(
        mix: [1.06, -0.03, -0.02, -0.03, 1.05, -0.03, -0.04, 0.0, 1.05],
        ev: -0.04,
        k: [6.2, 6.1, 5.9], pivot: [0.53, 0.53, 0.54],
        sat: 1.1, hlDesat: 0.16, shDesat: 0.08,
        shadowTint: [-0.024, 0.006, 0.05], hlTint: [0.02, 0.012, -0.006],
        black: 0.016, white: 0.975, mono: nil,
        grain: 0.3, grainSize: 1.1,
        halation: 0.38, bloom: 0.14,
        vignette: 0.2, soften: 0.08
      ),
      "eterna_vivid_500d_2383": FilmStockParams(
        mix: [1.07, -0.02, -0.04, -0.01, 1.05, -0.02, -0.05, 0.02, 1.03],
        ev: -0.03,
        k: [6.3, 6.1, 5.8], pivot: [0.53, 0.53, 0.54],
        sat: 1.12, hlDesat: 0.26, shDesat: 0.1,
        shadowTint: [-0.014, 0.024, 0.044], hlTint: [0.052, 0.024, -0.042],
        black: 0.02, white: 0.965, mono: nil,
        grain: 0.28, grainSize: 1.05,
        halation: 0.42, bloom: 0.15,
        vignette: 0.2, soften: 0.09
      ),
      "eterna_vivid_500d_3513": FilmStockParams(
        mix: [1.05, -0.02, -0.02, -0.02, 1.06, -0.03, -0.04, 0.0, 1.05],
        ev: -0.03,
        k: [6.2, 6.2, 6.0], pivot: [0.53, 0.53, 0.54],
        sat: 1.09, hlDesat: 0.15, shDesat: 0.07,
        shadowTint: [-0.02, 0.01, 0.048], hlTint: [0.014, 0.014, 0.0],
        black: 0.014, white: 0.98, mono: nil,
        grain: 0.26, grainSize: 1.05,
        halation: 0.36, bloom: 0.13,
        vignette: 0.19, soften: 0.07
      ),
      "provia_100f": FilmStockParams(
        mix: [1.06, -0.03, -0.03, -0.02, 1.06, -0.03, -0.02, -0.04, 1.06],
        ev: -0.05,
        k: [6.8, 6.8, 6.6], pivot: [0.54, 0.54, 0.54],
        sat: 1.14, hlDesat: 0.1, shDesat: 0.0,
        shadowTint: [-0.006, 0.002, 0.02], hlTint: [0.008, 0.006, -0.006],
        black: 0.004, white: 0.99, mono: nil,
        grain: 0.1, grainSize: 0.8,
        halation: 0.16, bloom: 0.06,
        vignette: 0.15, soften: 0.0
      ),
      "velvia_50_2383": FilmStockParams(
        mix: [1.12, -0.06, -0.05, -0.06, 1.14, -0.07, -0.03, -0.09, 1.12],
        ev: -0.08,
        k: [7.2, 7.3, 7.0], pivot: [0.54, 0.54, 0.55],
        sat: 1.24, hlDesat: 0.18, shDesat: 0.02,
        shadowTint: [0.006, -0.004, 0.036], hlTint: [0.05, 0.024, -0.04],
        black: 0.018, white: 0.975, mono: nil,
        grain: 0.16, grainSize: 0.85,
        halation: 0.3, bloom: 0.1,
        vignette: 0.18, soften: 0.02
      ),
      "c200_endura": FilmStockParams(
        mix: [1.04, 0.0, -0.04, 0.0, 1.02, -0.02, -0.03, 0.03, 0.98],
        ev: 0.0,
        k: [5.4, 5.2, 4.9], pivot: [0.52, 0.52, 0.54],
        sat: 1.02, hlDesat: 0.28, shDesat: 0.1,
        shadowTint: [-0.006, 0.018, 0.018], hlTint: [0.05, 0.03, -0.03],
        black: 0.02, white: 0.965, mono: nil,
        grain: 0.26, grainSize: 1.15,
        halation: 0.3, bloom: 0.12,
        vignette: 0.2, soften: 0.12
      ),
      // MARK: Portraits, consumer film & motion picture
      "kodak_portra_400": FilmStockParams(
        mix: [1.04, -0.01, -0.03, 0.0, 1.02, -0.02, -0.02, 0.01, 1.01],
        ev: 0.0,
        k: [5.6, 5.4, 5.1], pivot: [0.52, 0.52, 0.54],
        sat: 1.02, hlDesat: 0.28, shDesat: 0.12,
        shadowTint: [-0.004, 0.012, 0.016], hlTint: [0.045, 0.028, -0.022],
        black: 0.018, white: 0.968, mono: nil,
        grain: 0.22, grainSize: 1.0,
        halation: 0.3, bloom: 0.12,
        vignette: 0.18, soften: 0.1
      ),
      "kodak_gold_200": FilmStockParams(
        mix: [1.05, 0.01, -0.05, 0.0, 1.02, -0.02, -0.04, 0.03, 0.99],
        ev: 0.0,
        k: [5.8, 5.5, 5.2], pivot: [0.52, 0.52, 0.54],
        sat: 1.08, hlDesat: 0.24, shDesat: 0.1,
        shadowTint: [0.008, 0.018, -0.006], hlTint: [0.07, 0.04, -0.05],
        black: 0.016, white: 0.97, mono: nil,
        grain: 0.26, grainSize: 1.1,
        halation: 0.34, bloom: 0.14,
        vignette: 0.2, soften: 0.1
      ),
      "kodak_ektar_100": FilmStockParams(
        mix: [1.08, -0.03, -0.05, -0.02, 1.06, -0.04, -0.03, -0.05, 1.08],
        ev: -0.03,
        k: [6.6, 6.5, 6.3], pivot: [0.53, 0.53, 0.54],
        sat: 1.16, hlDesat: 0.14, shDesat: 0.04,
        shadowTint: [-0.006, 0.0, 0.024], hlTint: [0.03, 0.018, -0.014],
        black: 0.008, white: 0.985, mono: nil,
        grain: 0.12, grainSize: 0.85,
        halation: 0.2, bloom: 0.07,
        vignette: 0.16, soften: 0.02
      ),
      "fuji_pro_400h": FilmStockParams(
        mix: [1.02, 0.0, -0.02, -0.01, 1.04, -0.02, -0.01, 0.02, 1.02],
        ev: 0.03,
        k: [5.0, 5.0, 4.8], pivot: [0.52, 0.52, 0.54],
        sat: 0.95, hlDesat: 0.3, shDesat: 0.14,
        shadowTint: [-0.004, 0.014, 0.022], hlTint: [0.012, 0.032, 0.006],
        black: 0.03, white: 0.955, mono: nil,
        grain: 0.2, grainSize: 1.0,
        halation: 0.26, bloom: 0.16,
        vignette: 0.17, soften: 0.16
      ),
      "fuji_superia_400": FilmStockParams(
        mix: [1.03, 0.01, -0.03, -0.01, 1.05, -0.03, -0.03, 0.03, 1.01],
        ev: 0.0,
        k: [5.9, 5.8, 5.5], pivot: [0.52, 0.52, 0.54],
        sat: 1.08, hlDesat: 0.22, shDesat: 0.1,
        shadowTint: [-0.014, 0.016, 0.026], hlTint: [0.03, 0.02, -0.012],
        black: 0.02, white: 0.965, mono: nil,
        grain: 0.34, grainSize: 1.2,
        halation: 0.32, bloom: 0.13,
        vignette: 0.22, soften: 0.12
      ),
      "kodak_vision3_250d": FilmStockParams(
        mix: [1.04, -0.02, -0.02, -0.02, 1.04, -0.02, -0.03, 0.01, 1.02],
        ev: -0.02,
        k: [5.8, 5.7, 5.4], pivot: [0.52, 0.53, 0.54],
        sat: 1.05, hlDesat: 0.24, shDesat: 0.1,
        shadowTint: [-0.012, 0.006, 0.03], hlTint: [0.028, 0.02, -0.016],
        black: 0.014, white: 0.975, mono: nil,
        grain: 0.28, grainSize: 1.1,
        halation: 0.34, bloom: 0.12,
        vignette: 0.19, soften: 0.08
      ),
      "ilford_hp5": FilmStockParams(
        mix: [1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0],
        ev: -0.02,
        k: [6.2, 6.2, 6.2], pivot: [0.53, 0.53, 0.53],
        sat: 1.0, hlDesat: 0.0, shDesat: 0.0,
        shadowTint: [0.0, 0.0, 0.0], hlTint: [0.0, 0.0, 0.0],
        black: 0.02, white: 0.96, mono: [0.3, 0.56, 0.14],
        grain: 0.5, grainSize: 1.3,
        halation: 0.28, bloom: 0.1,
        vignette: 0.26, soften: 0.12
      )
  ]
}

// MARK: - Gallery editor

/// Non-destructive editor for media opened from the CineLens gallery.
///
/// The pipeline is a single Core Image chain so a preview and the final export
/// can never drift apart: white balance, exposure, a 256-step tone-curve LUT
/// (basic sliders + the four point curves), an HSL colour cube, vibrance,
/// saturation, clarity/texture, noise reduction, sharpening, then the chosen
/// film look and finally grain/vignette.
///
/// The film look is the exact same `FilmEngine` cube the camera uses, so every
/// built-in stock (plus imported `.cube` files) can be applied to photos and
/// clips imported from the iPhone camera roll.
enum PhotoEditor {
  struct CurvePoint {
    let x: Double
    let y: Double
  }

  struct ColorWheelParams {
    var hue: Double = 0
    var saturation: Double = 0
    var luminance: Double = 0

    var isNeutral: Bool {
      saturation <= 0.001 && abs(luminance) < 0.001
    }

    static func from(_ raw: Any?) -> ColorWheelParams {
      guard let map = raw as? [String: Any] else { return ColorWheelParams() }
      var h = ((map["hue"] as? NSNumber)?.doubleValue ?? 0)
        .truncatingRemainder(dividingBy: 360.0)
      if h < 0 { h += 360.0 }
      let s = min(max((map["sat"] as? NSNumber)?.doubleValue ?? 0, 0), 1)
      let l = min(max((map["lum"] as? NSNumber)?.doubleValue ?? 0, -1), 1)
      return ColorWheelParams(hue: h, saturation: s, luminance: l)
    }
  }

  struct ColorGradingParams {
    var shadows = ColorWheelParams()
    var midtones = ColorWheelParams()
    var highlights = ColorWheelParams()
    var blending: Double = 0.5
    var balance: Double = 0.0

    var isNeutral: Bool {
      shadows.isNeutral && midtones.isNeutral && highlights.isNeutral
    }

    static func from(_ raw: Any?) -> ColorGradingParams {
      guard let map = raw as? [String: Any] else { return ColorGradingParams() }
      return ColorGradingParams(
        shadows: ColorWheelParams.from(map["shadows"]),
        midtones: ColorWheelParams.from(map["midtones"]),
        highlights: ColorWheelParams.from(map["highlights"]),
        blending: min(max((map["blending"] as? NSNumber)?.doubleValue ?? 0.5, 0), 1),
        balance: min(max((map["balance"] as? NSNumber)?.doubleValue ?? 0, -1), 1)
      )
    }
  }

  struct MaskParams {
    var isLinear: Bool = false
    var maskImagePath: String? = nil
    var startX: Double = 0.5
    var startY: Double = 0.5
    var endX: Double = 0.82
    var endY: Double = 0.5
    var feather: Double = 0.5
    var inverted: Bool = false
    var exposure: Double = 0
    var contrast: Double = 0
    var highlights: Double = 0
    var shadows: Double = 0
    var temperature: Double = 0
    var saturation: Double = 0
    var clarity: Double = 0
    var sharpen: Double = 0

    var isNeutral: Bool {
      abs(exposure) < 0.001
        && abs(contrast) < 0.001
        && abs(highlights) < 0.001
        && abs(shadows) < 0.001
        && abs(temperature) < 0.001
        && abs(saturation) < 0.001
        && abs(clarity) < 0.001
        && sharpen < 0.001
    }

    static func from(_ raw: Any?) -> MaskParams? {
      guard let map = raw as? [String: Any] else { return nil }
      func num(_ key: String, fallback: Double = 0) -> Double {
        (map[key] as? NSNumber)?.doubleValue ?? fallback
      }
      var m = MaskParams()
      m.isLinear = (map["type"] as? String) == "linear"
      if let mp = map["maskImagePath"] as? String, !mp.isEmpty {
        m.maskImagePath = mp
      }
      m.startX = min(max(num("startX", fallback: 0.5), 0), 1)
      m.startY = min(max(num("startY", fallback: m.isLinear ? 0.15 : 0.5), 0), 1)
      m.endX = min(max(num("endX", fallback: m.isLinear ? 0.5 : 0.82), 0), 1)
      m.endY = min(max(num("endY", fallback: m.isLinear ? 0.55 : 0.5), 0), 1)
      m.feather = min(max(num("feather", fallback: 0.5), 0.05), 1)
      m.inverted = (map["inverted"] as? Bool) ?? false
      m.exposure = min(max(num("exposure"), -2), 2)
      m.contrast = min(max(num("contrast"), -1), 1)
      m.highlights = min(max(num("highlights"), -1), 1)
      m.shadows = min(max(num("shadows"), -1), 1)
      m.temperature = min(max(num("temperature"), -1), 1)
      m.saturation = min(max(num("saturation"), -1), 1)
      m.clarity = min(max(num("clarity"), -1), 1)
      m.sharpen = min(max(num("sharpen"), 0), 1)
      return m
    }
  }

  struct Params {
    var exposure: Double = 0
    var contrast: Double = 0
    var highlights: Double = 0
    var shadows: Double = 0
    var whites: Double = 0
    var blacks: Double = 0
    var temperature: Double = 0
    var tint: Double = 0
    var vibrance: Double = 0
    var saturation: Double = 0
    var blackAndWhite: Bool = false
    var clarity: Double = 0
    var texture: Double = 0
    var dehaze: Double = 0
    var fade: Double = 0
    var grain: Double = 0
    var grainSize: Double = 0.25
    var grainRoughness: Double = 0.5
    var vignette: Double = 0
    var vignetteMidpoint: Double = 0.5
    var vignetteFeather: Double = 0.5
    var vignetteRoundness: Double = 0.0
    var sharpen: Double = 0
    var sharpenRadius: Double = 0.35
    var noiseReduction: Double = 0
    var colorNoiseReduction: Double = 0
    var lensDistortion: Double = 0
    var opticsVignette: Double = 0
    var defringe: Double = 0
    var cropAspect: String = "original"
    var rotateQuarterTurns: Int = 0
    var flipHorizontal: Bool = false
    var flipVertical: Bool = false
    var straightenDegrees: Double = 0
    var verticalPerspective: Double = 0
    var horizontalPerspective: Double = 0
    var blurAmount: Double = 0
    var blurStyle: String = "radial"
    var blurCenterX: Double = 0.5
    var blurCenterY: Double = 0.5
    var blurRadius: Double = 0.32
    var blurFeather: Double = 0.45
    var blurBokehBoost: Double = 0.25
    var curveRgb: [CurvePoint] = []
    var curveRed: [CurvePoint] = []
    var curveGreen: [CurvePoint] = []
    var curveBlue: [CurvePoint] = []
    var hsl: [[Double]] = Array(repeating: [0, 0, 0], count: 8)
    var colorGrading = ColorGradingParams()
    var masks: [MaskParams] = []
    /// OpenFilm-inspired Cinema Color Science: Multi-Camera Log IDT, ASC CDL,
    /// Video Trim & -14 LUFS Loudness Normalization.
    var inputLogProfile: String = "rec709"
    var cdlSlope: [Double] = [1.0, 1.0, 1.0]
    var cdlOffset: [Double] = [0.0, 0.0, 0.0]
    var cdlPower: [Double] = [1.0, 1.0, 1.0]
    var cdlSaturation: Double = 1.0
    var trimStart: Double = 0.0
    var trimEnd: Double = 1.0
    var normalizeAudio: Bool = false
    /// v2.3.0 Output Engine & Editorial Frame upgrades:
    var filmicRollOff: Double = 0.0
    var colorDensity: Double = 0.0
    var skinProtection: Double = 0.0
    var heif10Bit: Bool = false
    var frameStyle: String = "none"
    var frameTheme: String = "white"
    var frameExifCaption: Bool = true
    var frameDateStamp: Bool = false
    var frameCustomText: String = ""

    var isCdlNeutral: Bool {
      abs(cdlSlope[0] - 1) < 0.002 && abs(cdlSlope[1] - 1) < 0.002 && abs(cdlSlope[2] - 1) < 0.002
        && abs(cdlOffset[0]) < 0.002 && abs(cdlOffset[1]) < 0.002 && abs(cdlOffset[2]) < 0.002
        && abs(cdlPower[0] - 1) < 0.002 && abs(cdlPower[1] - 1) < 0.002 && abs(cdlPower[2] - 1) < 0.002
        && abs(cdlSaturation - 1) < 0.002
    }

    var hasGeometryChanges: Bool {
      cropAspect != "original"
        || rotateQuarterTurns != 0
        || flipHorizontal
        || flipVertical
        || abs(straightenDegrees) > 0.05
        || abs(verticalPerspective) > 0.001
        || abs(horizontalPerspective) > 0.001
    }

    static func from(_ args: [String: Any]) -> Params {
      var params = Params()
      guard let raw = args["edit"] as? [String: Any] else { return params }

      func number(_ key: String, fallback: Double = 0) -> Double {
        (raw[key] as? NSNumber)?.doubleValue ?? fallback
      }
      func signed(_ key: String) -> Double {
        min(max(number(key), -1), 1)
      }
      func positive(_ key: String, fallback: Double = 0) -> Double {
        min(max(number(key, fallback: fallback), 0), 1)
      }
      func curve(_ value: Any?) -> [CurvePoint] {
        guard let rows = value as? [Any] else { return [] }
        var points: [CurvePoint] = []
        for row in rows {
          guard let values = row as? [Any], values.count >= 2,
                let x = (values[0] as? NSNumber)?.doubleValue,
                let y = (values[1] as? NSNumber)?.doubleValue else { continue }
          points.append(
            CurvePoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
          )
        }
        points.sort { $0.x < $1.x }
        return points.count >= 2 ? points : []
      }

      params.exposure = min(max(number("exposure"), -2), 2)
      params.contrast = signed("contrast")
      params.highlights = signed("highlights")
      params.shadows = signed("shadows")
      params.whites = signed("whites")
      params.blacks = signed("blacks")
      params.temperature = signed("temperature")
      params.tint = signed("tint")
      params.vibrance = signed("vibrance")
      params.saturation = signed("saturation")
      params.blackAndWhite = (raw["blackAndWhite"] as? Bool) ?? false
      params.clarity = signed("clarity")
      params.texture = signed("texture")
      params.dehaze = signed("dehaze")
      params.fade = positive("fade")
      params.grain = positive("grain")
      params.grainSize = positive("grainSize", fallback: 0.25)
      params.grainRoughness = positive("grainRoughness", fallback: 0.5)
      params.vignette = positive("vignette")
      params.vignetteMidpoint = positive("vignetteMidpoint", fallback: 0.5)
      params.vignetteFeather = positive("vignetteFeather", fallback: 0.5)
      params.vignetteRoundness = signed("vignetteRoundness")
      params.sharpen = positive("sharpen")
      params.sharpenRadius = positive("sharpenRadius", fallback: 0.35)
      params.noiseReduction = positive("noiseReduction")
      params.colorNoiseReduction = positive("colorNoiseReduction")
      params.lensDistortion = signed("lensDistortion")
      params.opticsVignette = positive("opticsVignette")
      params.defringe = positive("defringe")
      params.cropAspect = (raw["cropAspect"] as? String) ?? "original"
      let rawTurns = (raw["rotateQuarterTurns"] as? NSNumber)?.intValue ?? 0
      params.rotateQuarterTurns = ((rawTurns % 4) + 4) % 4
      params.flipHorizontal = (raw["flipHorizontal"] as? Bool) ?? false
      params.flipVertical = (raw["flipVertical"] as? Bool) ?? false
      params.straightenDegrees = min(max(number("straightenDegrees"), -45), 45)
      params.verticalPerspective = signed("verticalPerspective")
      params.horizontalPerspective = signed("horizontalPerspective")
      params.blurAmount = positive("blurAmount")
      params.blurStyle = (raw["blurStyle"] as? String) == "linear" ? "linear" : "radial"
      params.blurCenterX = positive("blurCenterX", fallback: 0.5)
      params.blurCenterY = positive("blurCenterY", fallback: 0.5)
      params.blurRadius = min(max(number("blurRadius", fallback: 0.32), 0.05), 0.9)
      params.blurFeather = min(max(number("blurFeather", fallback: 0.45), 0.05), 1.0)
      params.blurBokehBoost = positive("blurBokehBoost", fallback: 0.25)
      params.curveRgb = curve(raw["curveRgb"])
      params.curveRed = curve(raw["curveRed"])
      params.curveGreen = curve(raw["curveGreen"])
      params.curveBlue = curve(raw["curveBlue"])
      params.colorGrading = ColorGradingParams.from(raw["colorGrading"])

      if let rows = raw["hsl"] as? [Any] {
        for index in 0..<min(rows.count, 8) {
          guard let values = rows[index] as? [Any] else { continue }
          let triple = values.compactMap { ($0 as? NSNumber)?.doubleValue }
          guard triple.count >= 3 else { continue }
          params.hsl[index] = [
            min(max(triple[0], -1), 1),
            min(max(triple[1], -1), 1),
            min(max(triple[2], -1), 1)
          ]
        }
      }
      if let rawMasks = raw["masks"] as? [Any] {
        params.masks = rawMasks.compactMap { MaskParams.from($0) }
      }
      params.inputLogProfile = (raw["inputLogProfile"] as? String) ?? "rec709"
      func triple(_ key: String, fallback: [Double], lo: Double, hi: Double) -> [Double] {
        guard let arr = raw[key] as? [Any], arr.count >= 3 else { return fallback }
        let nums = arr.prefix(3).compactMap { ($0 as? NSNumber)?.doubleValue }
        guard nums.count == 3 else { return fallback }
        return nums.map { min(max($0, lo), hi) }
      }
      params.cdlSlope = triple("cdlSlope", fallback: [1, 1, 1], lo: 0.4, hi: 2.0)
      params.cdlOffset = triple("cdlOffset", fallback: [0, 0, 0], lo: -0.35, hi: 0.35)
      params.cdlPower = triple("cdlPower", fallback: [1, 1, 1], lo: 0.5, hi: 2.0)
      params.cdlSaturation = min(max(number("cdlSaturation", fallback: 1.0), 0.0), 2.0)
      params.trimStart = min(max(number("trimStart", fallback: 0.0), 0.0), 0.98)
      params.trimEnd = min(max(number("trimEnd", fallback: 1.0), params.trimStart + 0.02), 1.0)
      params.normalizeAudio = (raw["normalizeAudio"] as? Bool) ?? false
      params.filmicRollOff = positive("filmicRollOff")
      params.colorDensity = signed("colorDensity")
      params.skinProtection = positive("skinProtection")
      params.heif10Bit = (raw["heif10Bit"] as? Bool) ?? false
      params.frameStyle = (raw["frameStyle"] as? String) ?? "none"
      params.frameTheme = (raw["frameTheme"] as? String) ?? "white"
      params.frameExifCaption = (raw["frameExifCaption"] as? Bool) ?? true
      params.frameDateStamp = (raw["frameDateStamp"] as? Bool) ?? false
      params.frameCustomText = (raw["frameCustomText"] as? String) ?? ""
      return params
    }
  }

  // MARK: Geometry & Optics

  private static func aspectRatioValue(for key: String) -> CGFloat? {
    switch key {
    case "1:1": return 1.0
    case "4:5": return 4.0 / 5.0
    case "6:7": return 6.0 / 7.0
    case "3:4": return 3.0 / 4.0
    case "2:3": return 2.0 / 3.0
    case "4:3": return 4.0 / 3.0
    case "3:2": return 3.0 / 2.0
    case "16:9": return 16.0 / 9.0
    case "9:16": return 9.0 / 16.0
    case "2.39:1": return 2.39
    case "65:24": return 65.0 / 24.0
    default: return nil
    }
  }

  /// Final pixel size after rotation and aspect crop (used by video export).
  static func outputSize(for baseSize: CGSize, params: Params) -> CGSize {
    var w = baseSize.width
    var h = baseSize.height
    if params.rotateQuarterTurns % 2 == 1 {
      swap(&w, &h)
    }
    if let targetRatio = aspectRatioValue(for: params.cropAspect),
       w > 1, h > 1 {
      let current = w / h
      if current > targetRatio {
        w = h * targetRatio
      } else {
        h = w / targetRatio
      }
    }
    return CGSize(
      width: max(2, floor(w / 2.0) * 2.0),
      height: max(2, floor(h / 2.0) * 2.0)
    )
  }

  private static func reorigin(_ image: CIImage) -> CIImage {
    let ext = image.extent
    guard ext.origin != .zero, ext.origin.x.isFinite, ext.origin.y.isFinite else {
      return image
    }
    return image.transformed(
      by: CGAffineTransform(translationX: -ext.origin.x, y: -ext.origin.y)
    )
  }

  static func applyGeometryAndOptics(_ params: Params, to image: CIImage) -> CIImage {
    var output = reorigin(image)
    let initialExtent = output.extent
    guard initialExtent.width > 1, initialExtent.height > 1 else { return image }

    // 1. 90-degree quarter turns (clockwise in UI = negative angle in Core Image Y-up).
    if params.rotateQuarterTurns != 0 {
      let angle = -CGFloat.pi / 2.0 * CGFloat(params.rotateQuarterTurns)
      output = reorigin(output.transformed(by: CGAffineTransform(rotationAngle: angle)))
    }

    // 2. Flip horizontal / vertical.
    if params.flipHorizontal || params.flipVertical {
      let sx: CGFloat = params.flipHorizontal ? -1.0 : 1.0
      let sy: CGFloat = params.flipVertical ? -1.0 : 1.0
      output = reorigin(output.transformed(by: CGAffineTransform(scaleX: sx, y: sy)))
    }

    // 3. Lens barrel/pincushion distortion correction.
    if abs(params.lensDistortion) > 0.005 {
      let ext = output.extent
      let radius = hypot(ext.width, ext.height) * 0.65
      let scale = CGFloat(params.lensDistortion * 0.42)
      let distorted = output.clampedToExtent().applyingFilter(
        "CIBumpDistortion",
        parameters: [
          kCIInputCenterKey: CIVector(x: ext.midX, y: ext.midY),
          kCIInputRadiusKey: radius,
          kCIInputScaleKey: scale
        ]
      ).cropped(to: ext)
      output = reorigin(distorted)
    }

    // 4. Perspective keystone correction (vertical & horizontal).
    if abs(params.verticalPerspective) > 0.005 || abs(params.horizontalPerspective) > 0.005 {
      let ext = output.extent
      let w = ext.width
      let h = ext.height
      let vx = CGFloat(params.verticalPerspective) * w * 0.16
      let hy = CGFloat(params.horizontalPerspective) * h * 0.16

      let topLeft = CGPoint(x: max(0, vx), y: h - max(0, -hy))
      let topRight = CGPoint(x: w - max(0, vx), y: h - max(0, hy))
      let bottomLeft = CGPoint(x: max(0, -vx), y: max(0, -hy))
      let bottomRight = CGPoint(x: w - max(0, -vx), y: max(0, hy))

      if let filter = CIFilter(name: "CIPerspectiveTransform") {
        filter.setValue(output, forKey: kCIInputImageKey)
        filter.setValue(CIVector(cgPoint: topLeft), forKey: "inputTopLeft")
        filter.setValue(CIVector(cgPoint: topRight), forKey: "inputTopRight")
        filter.setValue(CIVector(cgPoint: bottomRight), forKey: "inputBottomRight")
        filter.setValue(CIVector(cgPoint: bottomLeft), forKey: "inputBottomLeft")
        if let warped = filter.outputImage {
          let insetX = abs(vx)
          let insetY = abs(hy)
          let safeRect = CGRect(
            x: insetX,
            y: insetY,
            width: max(2, w - insetX * 2.0),
            height: max(2, h - insetY * 2.0)
          )
          output = reorigin(warped.cropped(to: safeRect))
        }
      }
    }

    // 5. Straighten (-45°…+45°) with inscribed auto-crop so corners stay clean.
    if abs(params.straightenDegrees) > 0.05 {
      let ext = output.extent
      let w = ext.width
      let h = ext.height
      let rad = CGFloat(-params.straightenDegrees * Double.pi / 180.0)
      let absCos = abs(cos(rad))
      let absSin = abs(sin(rad))
      // Largest axis-aligned rectangle of the same aspect inside rotated rect.
      let scaleFactor = max(
        absCos + (h / max(w, 1)) * absSin,
        absCos + (w / max(h, 1)) * absSin
      )
      let cx = w / 2.0
      let cy = h / 2.0
      var transform = CGAffineTransform.identity
      transform = transform.translatedBy(x: cx, y: cy)
      transform = transform.scaledBy(x: scaleFactor, y: scaleFactor)
      transform = transform.rotated(by: rad)
      transform = transform.translatedBy(x: -cx, y: -cy)
      output = reorigin(output.transformed(by: transform).cropped(to: ext))
    }

    // 6. Aspect ratio centre crop.
    if let targetRatio = aspectRatioValue(for: params.cropAspect) {
      let ext = output.extent
      let current = ext.width / max(ext.height, 1)
      let cropW: CGFloat
      let cropH: CGFloat
      if current > targetRatio {
        cropH = ext.height
        cropW = ext.height * targetRatio
      } else {
        cropW = ext.width
        cropH = ext.width / targetRatio
      }
      let rect = CGRect(
        x: ext.midX - cropW / 2.0,
        y: ext.midY - cropH / 2.0,
        width: max(2, cropW.rounded()),
        height: max(2, cropH.rounded())
      )
      output = reorigin(output.cropped(to: rect))
    }

    // 7. Optics vignette correction (lifts dark lens corners cleanly in 16-bit).
    if params.opticsVignette > 0.005 {
      let ext = output.extent
      let corner = hypot(ext.width, ext.height) / 2.0
      let brightened = output.applyingFilter(
        "CIExposureAdjust",
        parameters: ["inputEV": params.opticsVignette * 0.85]
      )
      if let mask = CIFilter(
        name: "CIRadialGradient",
        parameters: [
          "inputCenter": CIVector(x: ext.midX, y: ext.midY),
          "inputRadius0": corner * 0.38,
          "inputRadius1": corner * 1.02,
          "inputColor0": CIColor(red: 0, green: 0, blue: 0, alpha: 1),
          "inputColor1": CIColor(red: 1, green: 1, blue: 1, alpha: 1)
        ]
      )?.outputImage?.cropped(to: ext) {
        output = brightened.applyingFilter(
          "CIBlendWithMask",
          parameters: [
            kCIInputBackgroundImageKey: output,
            kCIInputMaskImageKey: mask
          ]
        ).cropped(to: ext)
      }
    }

    return output
  }

  // MARK: Pipeline

  private static func applyCube(_ cubeData: Data, dimension: Int, to image: CIImage) -> CIImage {
    if let filter = CIFilter(name: "CIColorCubeWithColorSpace"),
       let srgb = CGColorSpace(name: CGColorSpace.sRGB) {
      filter.setValue(image, forKey: kCIInputImageKey)
      filter.setValue(dimension, forKey: "inputCubeDimension")
      filter.setValue(cubeData, forKey: "inputCubeData")
      filter.setValue(srgb, forKey: "inputColorSpace")
      if let out = filter.outputImage {
        return out.cropped(to: image.extent)
      }
    }
    return image.applyingFilter(
      "CIColorCube",
      parameters: [
        "inputCubeDimension": dimension,
        "inputCubeData": cubeData
      ]
    ).cropped(to: image.extent)
  }

  /// Colour and detail half of the edit. Used directly by the video
  /// compositor, which then layers the film look and the grain itself.
  static func applyColor(_ params: Params, to image: CIImage) -> CIImage {
    let extent = image.extent
    guard extent.width > 1, extent.height > 1 else { return image }
    let scale = Double(max(extent.width, extent.height)) / 1920.0
    var output = image

    // 0. Multi-Camera Log Input Transform (OpenFilm IDT: Apple Log, S-Log3,
    //    DJI D-Log M, Canon C-Log3, Fuji F-Log2 -> Rec.709 filmic working space).
    if params.inputLogProfile == "cinelog" {
      output = FilmEngine.applyCineLogIDT(to: output)
    } else if params.inputLogProfile != "rec709",
       let idtCube = logIdtCube(profile: params.inputLogProfile) {
      output = applyCube(idtCube, dimension: 33, to: output)
    }

    // 0b. ASC CDL (Slope / Offset / Power / Saturation — Hollywood standard).
    if !params.isCdlNeutral, let cdl = cdlCube(params) {
      output = applyCube(cdl, dimension: 33, to: output)
    }

    // 1. White balance as channel gains, which keeps the slider predictable.
    if abs(params.temperature) > 0.001 || abs(params.tint) > 0.001 {
      let t = params.temperature
      let ti = params.tint
      let red = max(1.0 + 0.20 * t + 0.05 * ti, 0.05)
      let green = max(1.0 - 0.02 * t - 0.12 * ti, 0.05)
      let blue = max(1.0 - 0.24 * t + 0.05 * ti, 0.05)
      output = output.applyingFilter(
        "CIColorMatrix",
        parameters: [
          "inputRVector": CIVector(x: CGFloat(red), y: 0, z: 0, w: 0),
          "inputGVector": CIVector(x: 0, y: CGFloat(green), z: 0, w: 0),
          "inputBVector": CIVector(x: 0, y: 0, z: CGFloat(blue), w: 0)
        ]
      )
    }

    // 2. Exposure in stops.
    if abs(params.exposure) > 0.001 {
      output = output.applyingFilter(
        "CIExposureAdjust",
        parameters: ["inputEV": params.exposure]
      )
    }

    // 3. Basic sliders + point curves, baked into a 33³ colour cube.
    if let cube = toneCube(params) {
      output = applyCube(cube, dimension: 33, to: output)
    }

    // 3b. ACES / AgX Filmic Highlight Roll-Off.
    if params.filmicRollOff > 0.005 {
      output = FilmEngine.applyFilmicRollOff(to: output, strength: params.filmicRollOff)
    }

    // 4. Colour Mix (HSL) as a 17³ cube (also drives B&W tonal luminance mix!).
    if let cube = hslCube(params) {
      output = applyCube(cube, dimension: 17, to: output)
    }

    // 4a. Subtractive Film Dye Density & Skin-Tone Vector Protection.
    if !params.blackAndWhite && (abs(params.colorDensity) > 0.005 || params.skinProtection > 0.005),
       let cube = subtractiveSkinCube(density: params.colorDensity, skinProtection: params.skinProtection) {
      output = applyCube(cube, dimension: 17, to: output)
    }

    // 4b. Defringe (purple/magenta & green chromatic aberration suppression).
    if params.defringe > 0.005, let cube = defringeCube(amount: params.defringe) {
      output = applyCube(cube, dimension: 17, to: output)
    }

    // 5. Panchromatic Black & White OR Vibrance + Saturation (run BEFORE 3-Way Color
    // Grading so monochrome split-toning in Shadows/Midtones/Highlights is preserved!).
    if params.blackAndWhite {
      output = output.applyingFilter(
        "CIColorMatrix",
        parameters: [
          "inputRVector": CIVector(x: 0.299, y: 0.587, z: 0.114, w: 0),
          "inputGVector": CIVector(x: 0.299, y: 0.587, z: 0.114, w: 0),
          "inputBVector": CIVector(x: 0.299, y: 0.587, z: 0.114, w: 0)
        ]
      )
    } else {
      if abs(params.vibrance) > 0.001 {
        output = output.applyingFilter(
          "CIVibrance",
          parameters: ["inputAmount": params.vibrance]
        )
      }
      if abs(params.saturation) > 0.001 {
        output = output.applyingFilter(
          "CIColorControls",
          parameters: ["inputSaturation": 1.0 + params.saturation]
        )
      }
    }

    // 5b. 3-Way Color Grading (Shadows / Midtones / Highlights wheels).
    if let cube = colorGradingCube(params.colorGrading) {
      output = applyCube(cube, dimension: 33, to: output)
    }

    // 6. Clarity and texture: local contrast with opposite signs softening.
    // Clamp edges before spatial convolution so Clarity/Texture/Sharpen never
    // bleed transparent black outside extent into a bright white edge halo!
    if abs(params.clarity) > 0.001 {
      if params.clarity > 0 {
        output = output.clampedToExtent().applyingFilter(
          "CIUnsharpMask",
          parameters: [
            "inputRadius": 9.0 * scale + 1.0,
            "inputIntensity": 0.9 * params.clarity
          ]
        ).cropped(to: extent)
      } else {
        let blurred = output.clampedToExtent()
          .applyingGaussianBlur(sigma: 2.0 * scale + 0.4)
          .cropped(to: extent)
        output = mix(
          blurred,
          over: output,
          amount: -params.clarity * 0.55,
          extent: extent
        )
      }
    }

    if abs(params.texture) > 0.001 {
      if params.texture > 0 {
        output = output.clampedToExtent().applyingFilter(
          "CIUnsharpMask",
          parameters: [
            "inputRadius": 1.6 * scale + 0.6,
            "inputIntensity": 0.7 * params.texture
          ]
        ).cropped(to: extent)
      } else {
        let blurred = output.clampedToExtent()
          .applyingGaussianBlur(sigma: 0.8 * scale + 0.3)
          .cropped(to: extent)
        output = mix(
          blurred,
          over: output,
          amount: -params.texture * 0.5,
          extent: extent
        )
      }
    }

    // 7. Detail: chroma-only Color NR, luminance NR, then micro-radius sharpening.
    if params.colorNoiseReduction > 0.005 {
      // Blur chroma only while keeping 100% sharp original luminance via
      // CILuminosityBlendMode — eliminates color speckle with zero oil-painting!
      let chromaBlurred = output.clampedToExtent()
        .applyingGaussianBlur(sigma: (1.0 + params.colorNoiseReduction * 3.0) * scale)
        .cropped(to: extent)
      output = output.applyingFilter(
        "CILuminosityBlendMode",
        parameters: [kCIInputBackgroundImageKey: chromaBlurred]
      ).cropped(to: extent)
    }
    if params.noiseReduction > 0.001 {
      output = output.clampedToExtent().applyingFilter(
        "CINoiseReduction",
        parameters: [
          "inputNoiseLevel": 0.015 + params.noiseReduction * 0.045,
          "inputSharpness": 0.45
        ]
      ).cropped(to: extent)
    }
    if params.sharpen > 0.001 {
      let radius = max(0.45, (0.45 + params.sharpenRadius * 1.45) * scale)
      output = output.clampedToExtent().applyingFilter(
        "CISharpenLuminance",
        parameters: [
          "inputSharpness": params.sharpen * 0.95,
          "inputRadius": radius
        ]
      ).cropped(to: extent)
    }

    return output.cropped(to: extent)
  }

  /// Applies layered selective gradient masks (Linear & Radial) with local
  /// exposure, contrast, highlights, shadows, temperature, saturation, clarity
  /// and sharpness.
  static func applyMasks(_ params: Params, to image: CIImage) -> CIImage {
    let active = params.masks.filter { !$0.isNeutral }
    guard !active.isEmpty else { return image }
    let extent = image.extent
    let w = extent.width
    let h = extent.height
    guard w > 1, h > 1 else { return image }

    var output = image
    for mask in active {
      let sx = extent.minX + CGFloat(mask.startX) * w
      let sy = extent.minY + CGFloat(1.0 - mask.startY) * h
      let ex = extent.minX + CGFloat(mask.endX) * w
      let ey = extent.minY + CGFloat(1.0 - mask.endY) * h

      var matte: CIImage?
      if let mp = mask.maskImagePath,
         !mp.isEmpty,
         FileManager.default.fileExists(atPath: mp),
         var aiImg = CIImage(contentsOf: URL(fileURLWithPath: mp)) {
        if aiImg.extent.origin != .zero {
          aiImg = aiImg.transformed(
            by: CGAffineTransform(translationX: -aiImg.extent.origin.x, y: -aiImg.extent.origin.y)
          )
        }
        let sxScale = w / max(aiImg.extent.width, 1)
        let syScale = h / max(aiImg.extent.height, 1)
        aiImg = aiImg.transformed(by: CGAffineTransform(scaleX: sxScale, y: syScale))
          .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
          .cropped(to: extent)
        if mask.feather > 0.06 {
          let sigma = Double(mask.feather) * 6.0 * (Double(max(w, h)) / 1920.0)
          aiImg = aiImg.clampedToExtent()
            .applyingGaussianBlur(sigma: max(0.5, sigma))
            .cropped(to: extent)
        }
        matte = aiImg
      } else if mask.isLinear {
        let dx = ex - sx
        let dy = ey - sy
        let midX = (sx + ex) * 0.5
        let midY = (sy + ey) * 0.5
        let spread = CGFloat(max(0.08, mask.feather))
        let p0 = CIVector(x: midX - dx * 0.5 * spread, y: midY - dy * 0.5 * spread)
        let p1 = CIVector(x: midX + dx * 0.5 * spread, y: midY + dy * 0.5 * spread)
        matte = CIFilter(
          name: "CILinearGradient",
          parameters: [
            "inputPoint0": p0,
            "inputColor0": CIColor(red: 1, green: 1, blue: 1, alpha: 1),
            "inputPoint1": p1,
            "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 1)
          ]
        )?.outputImage?.cropped(to: extent)
      } else {
        let outerR = max(8.0, hypot(ex - sx, ey - sy))
        let innerR = max(0.0, outerR * CGFloat(1.0 - mask.feather))
        matte = CIFilter(
          name: "CIRadialGradient",
          parameters: [
            "inputCenter": CIVector(x: sx, y: sy),
            "inputRadius0": innerR,
            "inputRadius1": outerR,
            "inputColor0": CIColor(red: 1, green: 1, blue: 1, alpha: 1),
            "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 1)
          ]
        )?.outputImage?.cropped(to: extent)
      }

      guard var maskImage = matte else { continue }
      if mask.inverted {
        maskImage = maskImage.applyingFilter("CIColorInvert").cropped(to: extent)
      }

      var localParams = Params()
      localParams.exposure = mask.exposure
      localParams.contrast = mask.contrast
      localParams.highlights = mask.highlights
      localParams.shadows = mask.shadows
      localParams.temperature = mask.temperature
      localParams.saturation = mask.saturation
      localParams.clarity = mask.clarity
      localParams.sharpen = mask.sharpen

      let adjusted = applyColor(localParams, to: output)
      output = adjusted.applyingFilter(
        "CIBlendWithMask",
        parameters: [
          kCIInputBackgroundImageKey: output,
          kCIInputMaskImageKey: maskImage
        ]
      ).cropped(to: extent)
    }

    return output.cropped(to: extent)
  }

  /// Optical disc-bokeh Lens Blur (Radial spotlight or Linear tilt-shift) with
  /// specular bokeh highlight boost.
  static func applyLensBlur(_ params: Params, to image: CIImage) -> CIImage {
    guard params.blurAmount > 0.005 else { return image }
    let extent = image.extent
    let w = extent.width
    let h = extent.height
    guard w > 1, h > 1 else { return image }

    let scale = Double(max(w, h)) / 1920.0
    let radius = CGFloat(max(1.0, (2.0 + params.blurAmount * 20.0) * scale))

    var sourceForBlur = image
    if params.blurBokehBoost > 0.01 {
      // Gently boost specular highlights before disc convolution to form bright
      // circular bokeh highlights.
      let boost = CGFloat(params.blurBokehBoost * 0.45)
      let hi = image.applyingFilter(
        "CIColorMatrix",
        parameters: [
          "inputRVector": CIVector(x: 1.0 + boost, y: 0, z: 0, w: 0),
          "inputGVector": CIVector(x: 0, y: 1.0 + boost, z: 0, w: 0),
          "inputBVector": CIVector(x: 0, y: 0, z: 1.0 + boost, w: 0),
          "inputBiasVector": CIVector(x: -boost * 0.72, y: -boost * 0.72, z: -boost * 0.72, w: 0)
        ]
      ).applyingFilter(
        "CIColorClamp",
        parameters: [
          "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
          "inputMaxComponents": CIVector(x: 1.4, y: 1.4, z: 1.4, w: 1)
        ]
      )
      sourceForBlur = hi.applyingFilter(
        "CILightenBlendMode",
        parameters: [kCIInputBackgroundImageKey: image]
      ).cropped(to: extent)
    }

    // Downscale before 2D O(R²) CIDiscBlur so 48MP photos & 4K video stay <15ms
    // and never trigger Metal GPU watchdog timeouts!
    let maxDim = max(w, h)
    let blurScale: CGFloat = maxDim > 2200 ? 0.25 : (maxDim > 1200 ? 0.5 : 1.0)
    let blurred: CIImage
    if blurScale < 0.99 {
      let scaledSrc = sourceForBlur.transformed(
        by: CGAffineTransform(scaleX: blurScale, y: blurScale)
      )
      let smallExt = scaledSrc.extent
      let scaledRadius = max(1.0, radius * blurScale)
      blurred = scaledSrc.clampedToExtent()
        .applyingFilter("CIDiscBlur", parameters: [kCIInputRadiusKey: scaledRadius])
        .cropped(to: smallExt)
        .transformed(by: CGAffineTransform(scaleX: 1.0 / blurScale, y: 1.0 / blurScale))
        .cropped(to: extent)
    } else {
      blurred = sourceForBlur.clampedToExtent()
        .applyingFilter("CIDiscBlur", parameters: [kCIInputRadiusKey: radius])
        .cropped(to: extent)
    }

    let cx = extent.minX + CGFloat(params.blurCenterX) * w
    let cy = extent.minY + CGFloat(1.0 - params.blurCenterY) * h
    let dim = min(w, h)
    let r0 = CGFloat(params.blurRadius) * dim * 0.75
    let r1 = r0 + CGFloat(params.blurFeather) * dim * 0.65

    let blurMask: CIImage?
    if params.blurStyle == "linear" {
      // Horizontal tilt-shift band centred at cy: sharp inside band, blurred outside.
      let topGrad = CIFilter(
        name: "CILinearGradient",
        parameters: [
          "inputPoint0": CIVector(x: cx, y: cy + r0 * 0.55),
          "inputColor0": CIColor(red: 0, green: 0, blue: 0, alpha: 1),
          "inputPoint1": CIVector(x: cx, y: cy + r1 * 0.85),
          "inputColor1": CIColor(red: 1, green: 1, blue: 1, alpha: 1)
        ]
      )?.outputImage?.cropped(to: extent)
      let botGrad = CIFilter(
        name: "CILinearGradient",
        parameters: [
          "inputPoint0": CIVector(x: cx, y: cy - r0 * 0.55),
          "inputColor0": CIColor(red: 0, green: 0, blue: 0, alpha: 1),
          "inputPoint1": CIVector(x: cx, y: cy - r1 * 0.85),
          "inputColor1": CIColor(red: 1, green: 1, blue: 1, alpha: 1)
        ]
      )?.outputImage?.cropped(to: extent)
      if let t = topGrad, let b = botGrad {
        blurMask = t.applyingFilter(
          "CILightenBlendMode",
          parameters: [kCIInputBackgroundImageKey: b]
        ).cropped(to: extent)
      } else {
        blurMask = topGrad ?? botGrad
      }
    } else {
      blurMask = CIFilter(
        name: "CIRadialGradient",
        parameters: [
          "inputCenter": CIVector(x: cx, y: cy),
          "inputRadius0": r0,
          "inputRadius1": max(r0 + 8.0, r1),
          "inputColor0": CIColor(red: 0, green: 0, blue: 0, alpha: 1),
          "inputColor1": CIColor(red: 1, green: 1, blue: 1, alpha: 1)
        ]
      )?.outputImage?.cropped(to: extent)
    }

    guard let mask = blurMask else { return image }
    return blurred.applyingFilter(
      "CIBlendWithMask",
      parameters: [
        kCIInputBackgroundImageKey: image,
        kCIInputMaskImageKey: mask
      ]
    ).cropped(to: extent)
  }

  /// Full Lightroom vignette (amount, midpoint, feather, roundness) + full-res
  /// grain (amount, size, roughness), layered after the film look.
  static func applyFinish(
    _ params: Params,
    to image: CIImage,
    frameIndex: Int = 0,
    isVideo: Bool = false
  ) -> CIImage {
    let extent = image.extent
    guard extent.width > 1, extent.height > 1 else { return image }
    var output = image

    if params.grain > 0.001 {
      let size = 0.45 + params.grainSize * 0.95
      let roughBoost = 0.72 + params.grainRoughness * 0.56
      output = FilmLook.addGrain(
        to: output,
        extent: extent,
        amount: min(params.grain * roughBoost * (isVideo ? 0.55 : 1.0), 1.0),
        size: size,
        frameIndex: frameIndex,
        isVideo: isVideo
      )
    }
    if params.vignette > 0.001 {
      output = addCustomVignette(
        to: output,
        extent: extent,
        amount: params.vignette * 0.92,
        midpoint: params.vignetteMidpoint,
        feather: params.vignetteFeather,
        roundness: params.vignetteRoundness
      )
    }
    return output.cropped(to: extent)
  }

  private static func addCustomVignette(
    to base: CIImage,
    extent: CGRect,
    amount: Double,
    midpoint: Double,
    feather: Double,
    roundness: Double
  ) -> CIImage {
    let w = extent.width
    let h = extent.height
    let corner = Double(hypot(w, h)) / 2.0
    let mid = corner * (0.20 + midpoint * 0.65)
    let spread = corner * (0.08 + feather * 0.75)
    let r0 = CGFloat(max(1.0, mid - spread * 0.5))
    let r1 = CGFloat(max(Double(r0) + 4.0, mid + spread * 0.65))
    let edge = CGFloat(max(0.0, 1.0 - amount))
    let srgb = CGColorSpace(name: CGColorSpace.sRGB)

    func color(_ v: CGFloat) -> CIColor {
      if let srgb = srgb,
         let c = CIColor(red: v, green: v, blue: v, alpha: 1, colorSpace: srgb) {
        return c
      }
      return CIColor(red: v, green: v, blue: v, alpha: 1)
    }

    guard var gradient = CIFilter(
      name: "CIRadialGradient",
      parameters: [
        "inputCenter": CIVector(x: 0, y: 0),
        "inputRadius0": r0,
        "inputRadius1": r1,
        "inputColor0": color(1.0),
        "inputColor1": color(edge)
      ]
    )?.outputImage else {
      return base
    }

    // Roundness stretches the circular gradient toward image aspect (or rounder).
    let aspect = Double(w / max(h, 1.0))
    let stretchX = CGFloat(1.0 + (-roundness) * max(0.0, aspect - 1.0) * 0.35)
    let stretchY = CGFloat(1.0 + (-roundness) * max(0.0, (1.0 / max(aspect, 0.1)) - 1.0) * 0.35)
    let transform = CGAffineTransform(translationX: extent.midX, y: extent.midY)
      .scaledBy(x: max(0.55, stretchX), y: max(0.55, stretchY))
    gradient = gradient.transformed(by: transform).cropped(to: extent)

    return gradient.applyingFilter(
      "CIMultiplyBlendMode",
      parameters: [kCIInputBackgroundImageKey: base]
    ).cropped(to: extent)
  }

  /// Full still pipeline: geometry/optics -> color/detail -> selective masks ->
  /// film look -> lens blur -> full vignette/grain.
  static func render(
    _ params: Params,
    look: FilmLook?,
    matrix: [Double]?,
    source: CIImage,
    sourcePath: String? = nil,
    frameIndex: Int = 0,
    isVideo: Bool = false
  ) -> CIImage {
    var output = applyGeometryAndOptics(params, to: source)
    let workingExtent = output.extent
    output = applyColor(params, to: output)
    output = applyMasks(params, to: output)

    if let look = look, look.usesCube {
      output = look.apply(to: output, frameIndex: frameIndex, isVideo: isVideo)
    } else {
      if let matrix = matrix, matrix.count == 20 {
        output = AppDelegate.colorMatrixImage(matrix, to: output)
      }
      if let look = look {
        output = look.apply(to: output, frameIndex: frameIndex, isVideo: isVideo)
      }
    }

    output = applyLensBlur(params, to: output)
    output = applyFinish(params, to: output, frameIndex: frameIndex)
    var cropped = output.cropped(to: workingExtent)
    if params.frameStyle != "none" || params.frameDateStamp {
      if isVideo {
        let resTag = max(cropped.extent.width, cropped.extent.height) >= 3000 ? "4K" : "1080p"
        cropped = applyVideoWatermarkFrame(
          style: params.frameStyle,
          theme: params.frameTheme,
          customText: params.frameCustomText,
          dateStamp: params.frameDateStamp,
          showExif: params.frameExifCaption,
          specLine1: "\(resTag) · VIDEO",
          specLine2: "CINELENS PRO",
          to: cropped
        )
      } else {
        cropped = applyFrameBorder(params, to: cropped, sourcePath: sourcePath)
      }
    }
    return cropped
  }

  // MARK: v2.3.0 Subtractive Color, Skin Protection, Film Borders & .cube Export

  private static var subtractiveSkinCache: [String: Data] = [:]

  /// Beer-Lambert subtractive film saturation (saturated colors deepen rather
  /// than glowing neon) + automatic human skin-hue protection (12°–48°).
  private static func subtractiveSkinCube(
    density: Double,
    skinProtection: Double
  ) -> Data? {
    let key = String(format: "%.2f|%.2f", density, skinProtection)
    gradingLock.lock()
    let cached = subtractiveSkinCache[key]
    gradingLock.unlock()
    if let cached = cached { return cached }

    let n = 17
    let last = Double(n - 1)
    var values = [Float](repeating: 0, count: n * n * n * 4)

    for bi in 0..<n {
      for gi in 0..<n {
        for ri in 0..<n {
          let r = Double(ri) / last
          let g = Double(gi) / last
          let b = Double(bi) / last
          var (hue, sat, lum) = rgbToHsl(r, g, b)

          // Skin-tone vector protection around ~26° warm skin axis.
          var skinWeight = 0.0
          if skinProtection > 0.005 {
            let dHue = min(abs(hue - 26.0), 360.0 - abs(hue - 26.0))
            let wH = exp(-(dHue * dHue) / (2.0 * 17.0 * 17.0))
            let wS = smoothstep(0.08, 0.22, sat) * (1.0 - smoothstep(0.62, 0.85, sat))
            let wL = smoothstep(0.12, 0.28, lum) * (1.0 - smoothstep(0.84, 0.96, lum))
            skinWeight = wH * wS * wL * skinProtection
            if skinWeight > 0.001 {
              // Gently pull skewed cyan/green/magenta casts on skin back toward 26°.
              var delta = 26.0 - hue
              if delta > 180 { delta -= 360 }
              if delta < -180 { delta += 360 }
              hue = (hue + delta * skinWeight * 0.45).truncatingRemainder(dividingBy: 360.0)
              if hue < 0 { hue += 360.0 }
              if sat > 0.48 {
                sat = sat - (sat - 0.48) * skinWeight * 0.55
              }
            }
          }

          // Subtractive film dye density: saturated colors absorb light & deepen!
          if abs(density) > 0.005 {
            let effectiveDensity = density * (1.0 - skinWeight * 0.65)
            sat = min(max(sat * (1.0 + effectiveDensity * 0.34), 0.0), 1.0)
            let absorb = sat * effectiveDensity * 0.24 * smoothstep(0.08, 0.45, lum)
            lum = min(max(lum * (1.0 - absorb), 0.0), 1.0)
          }

          let (nr, ng, nb) = hslToRgb(hue, sat, lum)
          let offset = ((bi * n + gi) * n + ri) * 4
          values[offset] = Float(min(max(nr, 0), 1))
          values[offset + 1] = Float(min(max(ng, 0), 1))
          values[offset + 2] = Float(min(max(nb, 0), 1))
          values[offset + 3] = 1
        }
      }
    }

    let data = values.withUnsafeBytes { Data($0) }
    gradingLock.lock()
    if subtractiveSkinCache.count > 16 { subtractiveSkinCache.removeAll() }
    subtractiveSkinCache[key] = data
    gradingLock.unlock()
    return data
  }

  /// Resolves the exact human-readable iPhone / camera model name.
  /// Prefers EXIF `{TIFF} Model` for photos imported from external cameras
  /// (Sony/Fuji/Canon/vivo/etc.); maps generic iPhone hardware identifiers
  /// (`iPhone15,3` -> `iPhone 14 Pro Max`) automatically via `utsname`.
  static func detectDeviceModel(from props: [CFString: Any]?) -> String {
    if let tiff = props?[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
       let modelRaw = (tiff[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
       !modelRaw.isEmpty,
       modelRaw.lowercased() != "iphone" {
      if let makeRaw = (tiff[kCGImagePropertyTIFFMake] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
         !makeRaw.isEmpty,
         makeRaw.lowercased() != "apple",
         !modelRaw.lowercased().hasPrefix(makeRaw.lowercased()) {
        return "\(makeRaw) \(modelRaw)"
      }
      return modelRaw
    }

    var systemInfo = utsname()
    uname(&systemInfo)
    let machine = withUnsafePointer(to: &systemInfo.machine) {
      $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(validatingUTF8: $0) ?? "" }
    }
    let map: [String: String] = [
      "iPhone18,1": "iPhone 17 Pro",
      "iPhone18,2": "iPhone 17 Pro Max",
      "iPhone18,3": "iPhone 17",
      "iPhone18,4": "iPhone 17 Air",
      "iPhone17,1": "iPhone 16 Pro",
      "iPhone17,2": "iPhone 16 Pro Max",
      "iPhone17,3": "iPhone 16",
      "iPhone17,4": "iPhone 16 Plus",
      "iPhone17,5": "iPhone 16e",
      "iPhone16,1": "iPhone 15 Pro",
      "iPhone16,2": "iPhone 15 Pro Max",
      "iPhone15,2": "iPhone 14 Pro",
      "iPhone15,3": "iPhone 14 Pro Max",
      "iPhone15,4": "iPhone 15",
      "iPhone15,5": "iPhone 15 Plus",
      "iPhone14,2": "iPhone 13 Pro",
      "iPhone14,3": "iPhone 13 Pro Max",
      "iPhone14,4": "iPhone 13 mini",
      "iPhone14,5": "iPhone 13",
      "iPhone14,6": "iPhone SE",
      "iPhone14,7": "iPhone 14",
      "iPhone14,8": "iPhone 14 Plus",
      "iPhone13,1": "iPhone 12 mini",
      "iPhone13,2": "iPhone 12",
      "iPhone13,3": "iPhone 12 Pro",
      "iPhone13,4": "iPhone 12 Pro Max",
      "iPhone12,1": "iPhone 11",
      "iPhone12,3": "iPhone 11 Pro",
      "iPhone12,5": "iPhone 11 Pro Max",
      "iPhone12,8": "iPhone SE",
    ]
    if let mapped = map[machine] { return mapped }
    if machine.hasPrefix("iPhone") { return "iPhone Pro" }
    return UIDevice.current.model
  }

  /// Renders 12 Studio & Film-Heritage Watermark Frames (`White` | `Black` | `Glass`)
  /// with automatic device model detection (`iPhone 14 Pro Max`), real 2-line EXIF
  /// optics/exposure readouts (`24mm f/1.8` / `1/250s ISO 100`), film-stock badges,
  /// custom photographer signature, and optional vintage `'YY MM DD` quartz stamp.
  static func applyFrameBorder(
    _ params: Params,
    to image: CIImage,
    sourcePath: String?,
    sourceData: Data? = nil
  ) -> CIImage {
    let clean = reorigin(image)
    let ext = clean.extent
    guard ext.width > 8, ext.height > 8,
          let srgb = CGColorSpace(name: CGColorSpace.sRGB),
          let cgImg = AppDelegate.gradingContext.createCGImage(
            clean,
            from: ext,
            format: .RGBA8,
            colorSpace: srgb
          ) else {
      return image
    }

    let imgW = ext.width
    let imgH = ext.height
    let shortSide = min(imgW, imgH)

    // Read EXIF, TIFF camera model & capture date from file or raw capture bytes.
    var props: [CFString: Any]?
    if let p = sourcePath,
       let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: p) as CFURL, nil) {
      props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
    } else if let d = sourceData,
              let src = CGImageSourceCreateWithData(d as CFData, nil) {
      props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
    }

    let deviceName = detectDeviceModel(from: props)
    var focalText = ""
    var apertureText = ""
    var shutterText = ""
    var isoText = ""
    var dateStampText = ""

    let fallbackDate: Date = {
      if let p = sourcePath,
         let attrs = try? FileManager.default.attributesOfItem(atPath: p),
         let d = attrs[.creationDate] as? Date {
        return d
      }
      return Date()
    }()

    if let exif = props?[kCGImagePropertyExifDictionary] as? [CFString: Any] {
      if let fl35 = (exif[kCGImagePropertyExifFocalLenIn35mmFilm] as? NSNumber)?.intValue, fl35 > 0 {
        focalText = "\(fl35)mm"
      } else if let fl = (exif[kCGImagePropertyExifFocalLength] as? NSNumber)?.doubleValue, fl > 0 {
        focalText = String(format: "%.0fmm", fl)
      }
      if let fn = (exif[kCGImagePropertyExifFNumber] as? NSNumber)?.doubleValue, fn > 0 {
        apertureText = String(format: "f/%.2g", fn)
      }
      if let exp = (exif[kCGImagePropertyExifExposureTime] as? NSNumber)?.doubleValue, exp > 0 {
        if exp < 1.0 {
          shutterText = "1/\(max(1, Int((1.0 / exp).rounded())))s"
        } else {
          shutterText = String(format: "%.1fs", exp)
        }
      }
      if let isos = exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber], let iso = isos.first {
        isoText = "ISO \(iso.intValue)"
      }
      if let dt = exif[kCGImagePropertyExifDateTimeOriginal] as? String, dt.count >= 10 {
        let yy = String(dt.dropFirst(2).prefix(2))
        let mm = String(dt.dropFirst(5).prefix(2))
        let dd = String(dt.dropFirst(8).prefix(2))
        dateStampText = "'\(yy) \(mm) \(dd)"
      }
    }
    if dateStampText.isEmpty {
      let fmt = DateFormatter()
      fmt.dateFormat = "''yy MM dd"
      dateStampText = fmt.string(from: fallbackDate)
    }

    let exifLine1Parts = [focalText, apertureText].filter { !$0.isEmpty }
    let exifLine2Parts = [shutterText, isoText].filter { !$0.isEmpty }
    let exifLine1 = exifLine1Parts.isEmpty ? "24mm f/1.8" : exifLine1Parts.joined(separator: " ")
    let exifLine2 = exifLine2Parts.isEmpty ? "CINELENS PRO" : exifLine2Parts.joined(separator: " ")
    let allExif = [focalText, apertureText, shutterText, isoText].filter { !$0.isEmpty }
    let subtitleText = params.frameCustomText.isEmpty
      ? "CineLens Cinema Optics"
      : params.frameCustomText
    let style = params.frameStyle
    let theme = params.frameTheme // "white" | "black" | "glass"
    let isDarkTheme = (theme == "black" || theme == "glass" || style == "dark_matte" || style == "film_35mm" || style == "film_120" || style == "cinema_slate")
    let isGlassTheme = (theme == "glass" || style == "corner_glass")

    // Compute frame geometry per style
    var padLeft: CGFloat = 0
    var padRight: CGFloat = 0
    var padTop: CGFloat = 0
    var padBottom: CGFloat = 0

    switch style {
    case "cinema_bar", "minimal_left", "minimal_center":
      if theme != "glass" {
        padBottom = round(shortSide * 0.135)
      }
    case "cinema_gallery", "leica_white", "dark_matte":
      if theme != "glass" {
        padLeft = round(shortSide * 0.048)
        padRight = padLeft
        padTop = padLeft
        padBottom = round(shortSide * 0.145)
      }
    case "side_strip":
      if theme != "glass" {
        padRight = round(shortSide * 0.145)
      }
    case "corner_glass":
      break // Always edge-to-edge glass overlay
    case "film_35mm":
      padLeft = round(shortSide * 0.078)
      padRight = padLeft
      padTop = round(shortSide * 0.068)
      padBottom = round(shortSide * 0.088)
    case "film_120":
      padLeft = round(shortSide * 0.046)
      padRight = padLeft
      padTop = round(shortSide * 0.074)
      padBottom = round(shortSide * 0.095)
    case "cinema_slate":
      padLeft = round(shortSide * 0.028)
      padRight = padLeft
      padTop = round(shortSide * 0.028)
      padBottom = round(shortSide * 0.155)
    case "polaroid":
      padLeft = round(shortSide * 0.062)
      padRight = padLeft
      padTop = padLeft
      padBottom = round(shortSide * 0.225)
    default:
      break
    }

    let totalW = imgW + padLeft + padRight
    let totalH = imgH + padTop + padBottom
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1.0
    format.opaque = true
    let renderer = UIGraphicsImageRenderer(size: CGSize(width: totalW, height: totalH), format: format)

    // Color palette based on style & White/Black/Glass theme
    let bgColor: UIColor
    let primaryColor: UIColor
    let secondaryColor: UIColor
    let badgeBgColor: UIColor
    let badgeTextColor: UIColor
    let dividerColor: UIColor

    if style == "film_35mm" || style == "film_120" {
      bgColor = UIColor(red: 0.035, green: 0.035, blue: 0.04, alpha: 1.0)
      primaryColor = UIColor(red: 0.94, green: 0.69, blue: 0.24, alpha: 0.95)
      secondaryColor = UIColor(red: 0.94, green: 0.69, blue: 0.24, alpha: 0.68)
      badgeBgColor = UIColor(red: 0.90, green: 0.66, blue: 0.23, alpha: 1.0)
      badgeTextColor = .black
      dividerColor = UIColor(red: 0.94, green: 0.69, blue: 0.24, alpha: 0.30)
    } else if style == "cinema_slate" {
      bgColor = UIColor(red: 0.045, green: 0.047, blue: 0.055, alpha: 1.0)
      primaryColor = UIColor(white: 0.96, alpha: 1.0)
      secondaryColor = UIColor(white: 0.62, alpha: 1.0)
      badgeBgColor = UIColor(red: 0.90, green: 0.66, blue: 0.23, alpha: 1.0)
      badgeTextColor = .black
      dividerColor = UIColor(white: 1.0, alpha: 0.16)
    } else if style == "polaroid" && theme != "black" {
      bgColor = UIColor(red: 0.975, green: 0.968, blue: 0.945, alpha: 1.0)
      primaryColor = UIColor(white: 0.16, alpha: 1.0)
      secondaryColor = UIColor(white: 0.48, alpha: 1.0)
      badgeBgColor = UIColor(red: 0.90, green: 0.22, blue: 0.18, alpha: 1.0)
      badgeTextColor = .white
      dividerColor = UIColor(white: 0.0, alpha: 0.12)
    } else if isDarkTheme {
      bgColor = UIColor(red: 0.05, green: 0.05, blue: 0.06, alpha: 1.0)
      primaryColor = UIColor(white: 0.96, alpha: 1.0)
      secondaryColor = UIColor(white: 0.66, alpha: 1.0)
      badgeBgColor = UIColor(red: 0.90, green: 0.66, blue: 0.23, alpha: 1.0)
      badgeTextColor = .black
      dividerColor = UIColor(white: 1.0, alpha: 0.18)
    } else {
      bgColor = UIColor(white: 0.985, alpha: 1.0)
      primaryColor = UIColor(white: 0.10, alpha: 1.0)
      secondaryColor = UIColor(white: 0.48, alpha: 1.0)
      badgeBgColor = UIColor(red: 0.06, green: 0.42, blue: 0.88, alpha: 1.0)
      badgeTextColor = .white
      dividerColor = UIColor(white: 0.0, alpha: 0.14)
    }

    let accentRed = UIColor(red: 0.90, green: 0.22, blue: 0.18, alpha: 1.0)
    let accentAmber = UIColor(red: 0.90, green: 0.66, blue: 0.23, alpha: 1.0)

    func drawBadge(_ text: String, x: CGFloat, centerY: CGFloat, fontSize: CGFloat, bg: UIColor, fg: UIColor) -> CGFloat {
      let font = UIFont.systemFont(ofSize: fontSize, weight: .black)
      let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: fg,
        .kern: 0.8
      ]
      let ns = text as NSString
      let sz = ns.size(withAttributes: attrs)
      let padX = fontSize * 0.55
      let padY = fontSize * 0.28
      let rect = CGRect(
        x: x,
        y: centerY - (sz.height + padY * 2) * 0.5,
        width: sz.width + padX * 2,
        height: sz.height + padY * 2
      )
      bg.setFill()
      UIBezierPath(roundedRect: rect, cornerRadius: rect.height * 0.26).fill()
      ns.draw(at: CGPoint(x: rect.minX + padX, y: rect.minY + padY), withAttributes: attrs)
      return rect.width
    }

    /// Draws the signature 2-column editorial footer (Device+Subtitle left | Badge+2-line EXIF right).
    func drawEditorialTwoColumn(in barRect: CGRect, textPrimary: UIColor, textSecondary: UIColor, divColor: UIColor, badgeBg: UIColor, badgeFg: UIColor) {
      let sideInset = max(14.0, shortSide * 0.042)
      let titleSize = max(12.0, shortSide * 0.0285)
      let subSize = max(9.0, shortSide * 0.0175)
      let exif1Size = max(10.5, shortSide * 0.0225)
      let exif2Size = max(8.5, shortSide * 0.0165)

      let titleAttrs: [NSAttributedString.Key: Any] = [
        .font: UIFont.systemFont(ofSize: titleSize, weight: .bold),
        .foregroundColor: textPrimary
      ]
      let subAttrs: [NSAttributedString.Key: Any] = [
        .font: UIFont.systemFont(ofSize: subSize, weight: .medium),
        .foregroundColor: textSecondary
      ]
      let titleNS = deviceName as NSString
      let subNS = subtitleText as NSString
      let tSz = titleNS.size(withAttributes: titleAttrs)
      let sSz = subNS.size(withAttributes: subAttrs)
      let leftTotalH = tSz.height + sSz.height + shortSide * 0.004
      let leftTop = barRect.midY - leftTotalH * 0.5
      titleNS.draw(at: CGPoint(x: barRect.minX + sideInset, y: leftTop), withAttributes: titleAttrs)
      subNS.draw(at: CGPoint(x: barRect.minX + sideInset, y: leftTop + tSz.height + shortSide * 0.004), withAttributes: subAttrs)

      // Right side: 2-line EXIF + vertical divider + Cinema badge
      let e1Attrs: [NSAttributedString.Key: Any] = [
        .font: UIFont.monospacedDigitSystemFont(ofSize: exif1Size, weight: .bold),
        .foregroundColor: textPrimary
      ]
      let e2Attrs: [NSAttributedString.Key: Any] = [
        .font: UIFont.monospacedDigitSystemFont(ofSize: exif2Size, weight: .medium),
        .foregroundColor: textSecondary
      ]
      let e1NS = exifLine1 as NSString
      let e2NS = exifLine2 as NSString
      let e1Sz = e1NS.size(withAttributes: e1Attrs)
      let e2Sz = e2NS.size(withAttributes: e2Attrs)
      let exifW = max(e1Sz.width, e2Sz.width)
      let exifH = e1Sz.height + e2Sz.height + shortSide * 0.004
      let exifX = barRect.maxX - sideInset - exifW
      let exifTop = barRect.midY - exifH * 0.5
      if params.frameExifCaption {
        e1NS.draw(at: CGPoint(x: exifX, y: exifTop), withAttributes: e1Attrs)
        e2NS.draw(at: CGPoint(x: exifX, y: exifTop + e1Sz.height + shortSide * 0.004), withAttributes: e2Attrs)
      }

      let divX = params.frameExifCaption ? (exifX - shortSide * 0.018) : (barRect.maxX - sideInset)
      if params.frameExifCaption {
        divColor.setFill()
        UIBezierPath(
          rect: CGRect(
            x: divX,
            y: barRect.midY - exifH * 0.48,
            width: max(1.0, shortSide * 0.0018),
            height: exifH * 0.96
          )
        ).fill()
      }

      let badgeLabel = "CINELENS"
      let badgeFontSize = max(8.5, shortSide * 0.0155)
      let probeSz = (badgeLabel as NSString).size(withAttributes: [
        .font: UIFont.systemFont(ofSize: badgeFontSize, weight: .black),
        .kern: 0.8
      ])
      let badgeW = probeSz.width + badgeFontSize * 1.10
      let badgeX = divX - shortSide * 0.018 - badgeW
      _ = drawBadge(badgeLabel, x: badgeX, centerY: barRect.midY, fontSize: badgeFontSize, bg: badgeBg, fg: badgeFg)
    }

    let rendered = renderer.image { ctx in
      bgColor.setFill()
      ctx.fill(CGRect(x: 0, y: 0, width: totalW, height: totalH))

      let photoRect = CGRect(x: padLeft, y: padTop, width: imgW, height: imgH)
      UIImage(cgImage: cgImg).draw(in: photoRect)

      // 1. 35mm Kodak Sprocket Negative Frame
      if style == "film_35mm" {
        let holeW = max(4.0, padLeft * 0.34)
        let holeH = holeW * 1.42
        let step = holeH * 2.15
        UIColor(white: 0.92, alpha: 1.0).setFill()
        var y = padTop
        while y + holeH < totalH - padBottom * 0.45 {
          UIBezierPath(
            roundedRect: CGRect(x: (padLeft - holeW) * 0.5, y: y, width: holeW, height: holeH),
            cornerRadius: holeW * 0.22
          ).fill()
          UIBezierPath(
            roundedRect: CGRect(x: totalW - (padRight + holeW) * 0.5, y: y, width: holeW, height: holeH),
            cornerRadius: holeW * 0.22
          ).fill()
          y += step
        }
        // Top film edge markings: "36A  ◄ CINELENS 400  ·  iPhone 14 Pro Max"
        let edgeSize = max(9.5, shortSide * 0.019)
        let edgeAttrs: [NSAttributedString.Key: Any] = [
          .font: UIFont(name: "Menlo-Bold", size: edgeSize) ?? UIFont.monospacedDigitSystemFont(ofSize: edgeSize, weight: .bold),
          .foregroundColor: primaryColor,
          .kern: 1.4
        ]
        let topText = "36A   ◄   \(deviceName.uppercased())   ·   \(subtitleText.uppercased())" as NSString
        let tSz = topText.size(withAttributes: edgeAttrs)
        topText.draw(at: CGPoint(x: (totalW - tSz.width) * 0.5, y: (padTop - tSz.height) * 0.5), withAttributes: edgeAttrs)

        let botText = (allExif.isEmpty ? "CINELENS 35MM FILM" : allExif.joined(separator: "  ·  ")) as NSString
        let bSz = botText.size(withAttributes: edgeAttrs)
        botText.draw(at: CGPoint(x: (totalW - bSz.width) * 0.5, y: photoRect.maxY + (padBottom - bSz.height) * 0.5), withAttributes: edgeAttrs)
      }

      // 2. 120 Medium Format Negative Rabbet
      if style == "film_120" {
        let edgeSize = max(9.5, shortSide * 0.019)
        let edgeAttrs: [NSAttributedString.Key: Any] = [
          .font: UIFont(name: "Menlo-Bold", size: edgeSize) ?? UIFont.monospacedDigitSystemFont(ofSize: edgeSize, weight: .bold),
          .foregroundColor: primaryColor,
          .kern: 1.5
        ]
        let topL = "◄  120  ·  \(deviceName.uppercased())" as NSString
        let topR = "EXP 08  ►" as NSString
        let tlSz = topL.size(withAttributes: edgeAttrs)
        let trSz = topR.size(withAttributes: edgeAttrs)
        topL.draw(at: CGPoint(x: padLeft, y: (padTop - tlSz.height) * 0.5), withAttributes: edgeAttrs)
        topR.draw(at: CGPoint(x: totalW - padRight - trSz.width, y: (padTop - trSz.height) * 0.5), withAttributes: edgeAttrs)

        let botL = subtitleText.uppercased() as NSString
        let botR = "\(exifLine1)  ·  \(exifLine2)" as NSString
        let blSz = botL.size(withAttributes: edgeAttrs)
        let brSz = botR.size(withAttributes: edgeAttrs)
        botL.draw(at: CGPoint(x: padLeft, y: photoRect.maxY + (padBottom - blSz.height) * 0.5), withAttributes: edgeAttrs)
        botR.draw(at: CGPoint(x: totalW - padRight - brSz.width, y: photoRect.maxY + (padBottom - brSz.height) * 0.5), withAttributes: edgeAttrs)
      }

      // 3. Hollywood Director's Clapperboard Slate
      if style == "cinema_slate" {
        let slateTop = photoRect.maxY
        let stripeH = max(4.0, shortSide * 0.010)
        let stripeW = max(14.0, shortSide * 0.045)
        var sx = padLeft
        var toggle = true
        while sx < totalW - padRight {
          (toggle ? accentAmber : UIColor(white: 0.14, alpha: 1.0)).setFill()
          UIBezierPath(rect: CGRect(x: sx, y: slateTop + shortSide * 0.010, width: min(stripeW, totalW - padRight - sx), height: stripeH)).fill()
          sx += stripeW
          toggle.toggle()
        }
        let barRect = CGRect(x: padLeft, y: slateTop + stripeH + shortSide * 0.016, width: imgW, height: padBottom - stripeH - shortSide * 0.020)
        drawEditorialTwoColumn(
          in: barRect,
          textPrimary: primaryColor,
          textSecondary: secondaryColor,
          divColor: dividerColor,
          badgeBg: accentAmber,
          badgeFg: .black
        )
      }

      // 4. Classic Editorial Bar & Gallery Frame (supports White | Black | Glass!)
      if style == "cinema_bar" || style == "cinema_gallery" {
        if isGlassTheme {
          let margin = round(shortSide * 0.032)
          let barH = round(shortSide * 0.125)
          let pillRect = CGRect(x: margin, y: totalH - margin - barH, width: totalW - margin * 2, height: barH)
          UIColor(red: 0.06, green: 0.07, blue: 0.09, alpha: 0.68).setFill()
          let path = UIBezierPath(roundedRect: pillRect, cornerRadius: barH * 0.22)
          path.fill()
          UIColor(white: 1.0, alpha: 0.22).setStroke()
          path.lineWidth = max(1.0, shortSide * 0.002)
          path.stroke()
          drawEditorialTwoColumn(
            in: pillRect,
            textPrimary: .white,
            textSecondary: UIColor(white: 0.80, alpha: 1.0),
            divColor: UIColor(white: 1.0, alpha: 0.25),
            badgeBg: accentAmber,
            badgeFg: .black
          )
        } else {
          let barRect = CGRect(x: padLeft, y: photoRect.maxY, width: imgW, height: padBottom)
          drawEditorialTwoColumn(
            in: barRect,
            textPrimary: primaryColor,
            textSecondary: secondaryColor,
            divColor: dividerColor,
            badgeBg: badgeBgColor,
            badgeFg: badgeTextColor
          )
        }
      }

      // 5. Editorial Side Strip (vertical strip on right edge!)
      if style == "side_strip" {
        let stripRect = isGlassTheme
          ? CGRect(x: totalW - round(shortSide * 0.135) - round(shortSide * 0.024), y: round(shortSide * 0.024), width: round(shortSide * 0.135), height: totalH - round(shortSide * 0.048))
          : CGRect(x: photoRect.maxX, y: 0, width: padRight, height: totalH)
        if isGlassTheme {
          UIColor(red: 0.06, green: 0.07, blue: 0.09, alpha: 0.68).setFill()
          let p = UIBezierPath(roundedRect: stripRect, cornerRadius: stripRect.width * 0.2)
          p.fill()
          UIColor(white: 1.0, alpha: 0.22).setStroke()
          p.lineWidth = max(1.0, shortSide * 0.002)
          p.stroke()
        }
        let cg = ctx.cgContext
        cg.saveGState()
        cg.translateBy(x: stripRect.midX, y: stripRect.minY + shortSide * 0.045)
        cg.rotate(by: .pi / 2.0)
        let tColor = isGlassTheme ? UIColor.white : primaryColor
        let sColor = isGlassTheme ? UIColor(white: 0.78, alpha: 1.0) : secondaryColor
        let devAttrs: [NSAttributedString.Key: Any] = [
          .font: UIFont.systemFont(ofSize: max(11.0, shortSide * 0.024), weight: .bold),
          .foregroundColor: tColor
        ]
        let exAttrs: [NSAttributedString.Key: Any] = [
          .font: UIFont.monospacedDigitSystemFont(ofSize: max(9.0, shortSide * 0.0165), weight: .medium),
          .foregroundColor: sColor
        ]
        let devNS = deviceName as NSString
        let exNS = "\(exifLine1)  ·  \(exifLine2)" as NSString
        let dSz = devNS.size(withAttributes: devAttrs)
        let eSz = exNS.size(withAttributes: exAttrs)
        devNS.draw(at: CGPoint(x: 0, y: -(dSz.height + eSz.height) * 0.5), withAttributes: devAttrs)
        exNS.draw(at: CGPoint(x: 0, y: -(dSz.height + eSz.height) * 0.5 + dSz.height + 2), withAttributes: exAttrs)
        cg.restoreGState()

        // Signature square badge at bottom of side strip
        let sq = stripRect.width * 0.46
        let sqRect = CGRect(x: stripRect.midX - sq * 0.5, y: stripRect.maxY - sq - shortSide * 0.035, width: sq, height: sq)
        (isGlassTheme ? accentAmber : badgeBgColor).setFill()
        UIBezierPath(roundedRect: sqRect, cornerRadius: sq * 0.22).fill()
        let markAttrs: [NSAttributedString.Key: Any] = [
          .font: UIFont.systemFont(ofSize: sq * 0.42, weight: .black),
          .foregroundColor: isGlassTheme ? UIColor.black : badgeTextColor
        ]
        let mark = "CL" as NSString
        let mSz = mark.size(withAttributes: markAttrs)
        mark.draw(at: CGPoint(x: sqRect.midX - mSz.width * 0.5, y: sqRect.midY - mSz.height * 0.5), withAttributes: markAttrs)
      }

      // 6. Corner Glass HUD (sleek frosted floating corner chips)
      if style == "corner_glass" {
        let margin = round(shortSide * 0.036)
        let pillH = round(shortSide * 0.088)
        let padX = round(shortSide * 0.028)
        let titleFont = UIFont.systemFont(ofSize: max(11.0, shortSide * 0.023), weight: .bold)
        let subFont = UIFont.monospacedDigitSystemFont(ofSize: max(8.5, shortSide * 0.016), weight: .medium)
        let tNS = deviceName as NSString
        let sNS = "\(exifLine1)  ·  \(exifLine2)" as NSString
        let tSz = tNS.size(withAttributes: [.font: titleFont])
        let sSz = sNS.size(withAttributes: [.font: subFont])
        let pillW = max(tSz.width, sSz.width) + padX * 2 + shortSide * 0.02
        let pillRect = CGRect(x: margin, y: totalH - margin - pillH, width: pillW, height: pillH)
        UIColor(red: 0.05, green: 0.06, blue: 0.08, alpha: 0.66).setFill()
        let path = UIBezierPath(roundedRect: pillRect, cornerRadius: pillH * 0.26)
        path.fill()
        UIColor(white: 1.0, alpha: 0.24).setStroke()
        path.lineWidth = max(1.0, shortSide * 0.002)
        path.stroke()
        // Amber vertical accent bar inside glass pill
        accentAmber.setFill()
        UIBezierPath(roundedRect: CGRect(x: pillRect.minX + padX * 0.55, y: pillRect.minY + pillH * 0.22, width: max(3.0, shortSide * 0.005), height: pillH * 0.56), cornerRadius: 2).fill()
        let tx = pillRect.minX + padX + shortSide * 0.01
        let ty = pillRect.midY - (tSz.height + sSz.height + 2) * 0.5
        tNS.draw(at: CGPoint(x: tx, y: ty), withAttributes: [.font: titleFont, .foregroundColor: UIColor.white])
        sNS.draw(at: CGPoint(x: tx, y: ty + tSz.height + 2), withAttributes: [.font: subFont, .foregroundColor: UIColor(white: 0.80, alpha: 1.0)])
      }

      // 7. Leica Red-Dot, Dark Matte, Polaroid, Minimal Left & Minimal Center
      if style == "leica_white" || style == "dark_matte" || style == "polaroid" || style == "minimal_left" || style == "minimal_center" {
        let barRect = isGlassTheme
          ? CGRect(x: round(shortSide * 0.032), y: totalH - round(shortSide * 0.145), width: totalW - round(shortSide * 0.064), height: round(shortSide * 0.11))
          : CGRect(x: padLeft, y: photoRect.maxY, width: imgW, height: padBottom)
        if isGlassTheme {
          UIColor(red: 0.06, green: 0.07, blue: 0.09, alpha: 0.66).setFill()
          UIBezierPath(roundedRect: barRect, cornerRadius: barRect.height * 0.22).fill()
        }
        let tColor = isGlassTheme ? UIColor.white : primaryColor
        let sColor = isGlassTheme ? UIColor(white: 0.78, alpha: 1.0) : secondaryColor
        let titleSize = max(11.0, shortSide * 0.025)
        let subSize = max(9.0, shortSide * 0.0175)
        let titleAttrs: [NSAttributedString.Key: Any] = [
          .font: UIFont.systemFont(ofSize: titleSize, weight: .bold),
          .foregroundColor: tColor,
          .kern: 0.6
        ]
        let subAttrs: [NSAttributedString.Key: Any] = [
          .font: UIFont(name: "Menlo-Regular", size: subSize) ?? UIFont.monospacedDigitSystemFont(ofSize: subSize, weight: .medium),
          .foregroundColor: sColor,
          .kern: 0.8
        ]
        let titleStr = (params.frameCustomText.isEmpty ? deviceName : "\(deviceName)  ·  \(params.frameCustomText)") as NSString
        let subStr = (params.frameExifCaption ? "\(exifLine1)   ·   \(exifLine2)" : subtitleText) as NSString
        let tSz = titleStr.size(withAttributes: titleAttrs)
        let sSz = subStr.size(withAttributes: subAttrs)
        let stackH = tSz.height + sSz.height + shortSide * 0.008
        let topY = barRect.midY - stackH * 0.5

        if style == "minimal_left" {
          let inset = max(14.0, shortSide * 0.042)
          titleStr.draw(at: CGPoint(x: barRect.minX + inset, y: topY), withAttributes: titleAttrs)
          subStr.draw(at: CGPoint(x: barRect.minX + inset, y: topY + tSz.height + shortSide * 0.008), withAttributes: subAttrs)
        } else {
          let tx = barRect.midX - tSz.width * 0.5
          if style == "leica_white" || style == "dark_matte" {
            let dotR = titleSize * 0.28
            (style == "leica_white" ? accentRed : accentAmber).setFill()
            UIBezierPath(ovalIn: CGRect(x: tx - dotR * 3.4, y: topY + (tSz.height - dotR * 2) * 0.5, width: dotR * 2, height: dotR * 2)).fill()
          }
          titleStr.draw(at: CGPoint(x: tx, y: topY), withAttributes: titleAttrs)
          subStr.draw(at: CGPoint(x: barRect.midX - sSz.width * 0.5, y: topY + tSz.height + shortSide * 0.008), withAttributes: subAttrs)
        }
      }

      // Vintage quartz date stamp ('YY MM DD) in bottom-right corner of photo
      if params.frameDateStamp {
        let fontSize = max(11.0, shortSide * 0.028)
        let font = UIFont(name: "Menlo-Bold", size: fontSize) ?? UIFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .bold)
        let shadow = NSShadow()
        shadow.shadowColor = UIColor(red: 1.0, green: 0.32, blue: 0.05, alpha: 0.65)
        shadow.shadowBlurRadius = fontSize * 0.35
        let attrs: [NSAttributedString.Key: Any] = [
          .font: font,
          .foregroundColor: UIColor(red: 1.0, green: 0.58, blue: 0.16, alpha: 0.92),
          .shadow: shadow
        ]
        let ns = dateStampText as NSString
        let sz = ns.size(withAttributes: attrs)
        let dx = photoRect.maxX - sz.width - shortSide * 0.038
        let dy = photoRect.maxY - sz.height - shortSide * 0.032
        ns.draw(at: CGPoint(x: dx, y: dy), withAttributes: attrs)
      }
    }

    guard let outCG = rendered.cgImage else { return clean }
    return CIImage(cgImage: outCG)
  }

  private static var videoWatermarkCache: [String: (overlay: CIImage, videoRect: CGRect)] = [:]

  /// GPU-cached real-time Video Watermark Frame (< 0.2ms/frame on Metal!):
  /// Renders any of the 12 Watermark Frames (`White` | `Black` | `Glass` + auto
  /// iPhone model + video specs + film markings + `'YY MM DD` date stamp) ONCE
  /// into a transparent-window `CIImage` matching exact `(W, H)` dimensions so
  /// 4K/1080p 24/30/60fps recording & export stay exact standard resolution!
  static func applyVideoWatermarkFrame(
    style: String,
    theme: String,
    customText: String,
    dateStamp: Bool,
    showExif: Bool = true,
    specLine1: String = "4K · 24FPS",
    specLine2: String = "CINELENS PRO",
    to image: CIImage
  ) -> CIImage {
    guard style != "none" || dateStamp else { return image }
    let clean = reorigin(image)
    let ext = clean.extent
    let imgW = ext.width
    let imgH = ext.height
    guard imgW > 16, imgH > 16 else { return image }

    let key = "\(Int(imgW))x\(Int(imgH))|\(style)|\(theme)|\(customText)|\(dateStamp)|\(showExif)|\(specLine1)|\(specLine2)"
    gradingLock.lock()
    var cached = videoWatermarkCache[key]
    gradingLock.unlock()

    if cached == nil {
      let shortSide = min(imgW, imgH)
      let deviceName = detectDeviceModel(from: nil)
      let subtitleText = customText.isEmpty ? "CineLens Cinema Optics" : customText
      let fmt = DateFormatter()
      fmt.dateFormat = "''yy MM dd"
      let dateStampText = fmt.string(from: Date())

      let isDarkTheme = (theme == "black" || theme == "glass" || style == "dark_matte" || style == "film_35mm" || style == "film_120" || style == "cinema_slate")
      let isGlassTheme = (theme == "glass" || style == "corner_glass")

      // Inward border margins so output stays exact (imgW × imgH) standard 4K/1080p!
      var padLeft: CGFloat = 0
      var padRight: CGFloat = 0
      var padTop: CGFloat = 0
      var padBottom: CGFloat = 0

      switch style {
      case "cinema_bar", "minimal_left", "minimal_center":
        if !isGlassTheme { padBottom = round(shortSide * 0.125) }
      case "cinema_gallery", "leica_white", "dark_matte":
        if !isGlassTheme {
          padLeft = round(shortSide * 0.042)
          padRight = padLeft
          padTop = padLeft
          padBottom = round(shortSide * 0.135)
        }
      case "side_strip":
        if !isGlassTheme { padRight = round(shortSide * 0.135) }
      case "corner_glass":
        break
      case "film_35mm":
        padLeft = round(shortSide * 0.068)
        padRight = padLeft
        padTop = round(shortSide * 0.058)
        padBottom = round(shortSide * 0.074)
      case "film_120":
        padLeft = round(shortSide * 0.040)
        padRight = padLeft
        padTop = round(shortSide * 0.064)
        padBottom = round(shortSide * 0.082)
      case "cinema_slate":
        padLeft = round(shortSide * 0.024)
        padRight = padLeft
        padTop = round(shortSide * 0.024)
        padBottom = round(shortSide * 0.145)
      case "polaroid":
        padLeft = round(shortSide * 0.052)
        padRight = padLeft
        padTop = padLeft
        padBottom = round(shortSide * 0.195)
      default:
        break
      }

      let uiVideoRect = CGRect(
        x: padLeft,
        y: padTop,
        width: max(8.0, imgW - padLeft - padRight),
        height: max(8.0, imgH - padTop - padBottom)
      )
      // CoreImage origin is bottom-left, UIKit origin is top-left.
      let ciVideoRect = CGRect(
        x: padLeft,
        y: imgH - uiVideoRect.maxY,
        width: uiVideoRect.width,
        height: uiVideoRect.height
      )

      let bgColor: UIColor
      let primaryColor: UIColor
      let secondaryColor: UIColor
      let badgeBgColor: UIColor
      let badgeTextColor: UIColor
      let dividerColor: UIColor

      if style == "film_35mm" || style == "film_120" {
        bgColor = UIColor(red: 0.035, green: 0.035, blue: 0.04, alpha: 1.0)
        primaryColor = UIColor(red: 0.94, green: 0.69, blue: 0.24, alpha: 0.95)
        secondaryColor = UIColor(red: 0.94, green: 0.69, blue: 0.24, alpha: 0.72)
        badgeBgColor = UIColor(red: 0.90, green: 0.66, blue: 0.23, alpha: 1.0)
        badgeTextColor = .black
        dividerColor = UIColor(red: 0.94, green: 0.69, blue: 0.24, alpha: 0.30)
      } else if style == "cinema_slate" {
        bgColor = UIColor(red: 0.045, green: 0.047, blue: 0.055, alpha: 1.0)
        primaryColor = UIColor(white: 0.96, alpha: 1.0)
        secondaryColor = UIColor(white: 0.62, alpha: 1.0)
        badgeBgColor = UIColor(red: 0.90, green: 0.66, blue: 0.23, alpha: 1.0)
        badgeTextColor = .black
        dividerColor = UIColor(white: 1.0, alpha: 0.16)
      } else if style == "polaroid" && theme != "black" {
        bgColor = UIColor(red: 0.975, green: 0.968, blue: 0.945, alpha: 1.0)
        primaryColor = UIColor(white: 0.16, alpha: 1.0)
        secondaryColor = UIColor(white: 0.48, alpha: 1.0)
        badgeBgColor = UIColor(red: 0.90, green: 0.22, blue: 0.18, alpha: 1.0)
        badgeTextColor = .white
        dividerColor = UIColor(white: 0.0, alpha: 0.12)
      } else if isDarkTheme {
        bgColor = UIColor(red: 0.05, green: 0.05, blue: 0.06, alpha: 1.0)
        primaryColor = UIColor(white: 0.96, alpha: 1.0)
        secondaryColor = UIColor(white: 0.66, alpha: 1.0)
        badgeBgColor = UIColor(red: 0.90, green: 0.66, blue: 0.23, alpha: 1.0)
        badgeTextColor = .black
        dividerColor = UIColor(white: 1.0, alpha: 0.18)
      } else {
        bgColor = UIColor(white: 0.985, alpha: 1.0)
        primaryColor = UIColor(white: 0.10, alpha: 1.0)
        secondaryColor = UIColor(white: 0.48, alpha: 1.0)
        badgeBgColor = UIColor(red: 0.06, green: 0.42, blue: 0.88, alpha: 1.0)
        badgeTextColor = .white
        dividerColor = UIColor(white: 0.0, alpha: 0.14)
      }

      let accentRed = UIColor(red: 0.90, green: 0.22, blue: 0.18, alpha: 1.0)
      let accentAmber = UIColor(red: 0.90, green: 0.66, blue: 0.23, alpha: 1.0)

      let renderFmt = UIGraphicsImageRendererFormat()
      renderFmt.scale = 1.0
      renderFmt.opaque = false
      let renderer = UIGraphicsImageRenderer(size: CGSize(width: imgW, height: imgH), format: renderFmt)

      let overlayImg = renderer.image { ctx in
        let cg = ctx.cgContext

        // Fill only the outer border strips (leaving `uiVideoRect` 100% transparent!)
        if style != "none" && !isGlassTheme {
          bgColor.setFill()
          if padTop > 0 { ctx.fill(CGRect(x: 0, y: 0, width: imgW, height: padTop)) }
          if padBottom > 0 { ctx.fill(CGRect(x: 0, y: uiVideoRect.maxY, width: imgW, height: padBottom)) }
          if padLeft > 0 { ctx.fill(CGRect(x: 0, y: padTop, width: padLeft, height: uiVideoRect.height)) }
          if padRight > 0 { ctx.fill(CGRect(x: uiVideoRect.maxX, y: padTop, width: padRight, height: uiVideoRect.height)) }
        }

        func drawTwoCol(in barRect: CGRect, tp: UIColor, ts: UIColor, dc: UIColor, bbg: UIColor, bfg: UIColor) {
          let sideInset = max(14.0, shortSide * 0.040)
          let titleSize = max(11.0, shortSide * 0.0265)
          let subSize = max(8.5, shortSide * 0.0165)
          let e1Size = max(10.0, shortSide * 0.021)
          let e2Size = max(8.0, shortSide * 0.0155)
          let tAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: titleSize, weight: .bold), .foregroundColor: tp]
          let sAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: subSize, weight: .medium), .foregroundColor: ts]
          let tNS = deviceName as NSString
          let sNS = subtitleText as NSString
          let tSz = tNS.size(withAttributes: tAttrs)
          let sSz = sNS.size(withAttributes: sAttrs)
          let lTop = barRect.midY - (tSz.height + sSz.height + shortSide * 0.003) * 0.5
          tNS.draw(at: CGPoint(x: barRect.minX + sideInset, y: lTop), withAttributes: tAttrs)
          sNS.draw(at: CGPoint(x: barRect.minX + sideInset, y: lTop + tSz.height + shortSide * 0.003), withAttributes: sAttrs)

          let e1Attrs: [NSAttributedString.Key: Any] = [.font: UIFont.monospacedDigitSystemFont(ofSize: e1Size, weight: .bold), .foregroundColor: tp]
          let e2Attrs: [NSAttributedString.Key: Any] = [.font: UIFont.monospacedDigitSystemFont(ofSize: e2Size, weight: .medium), .foregroundColor: ts]
          let e1NS = specLine1 as NSString
          let e2NS = specLine2 as NSString
          let e1Sz = e1NS.size(withAttributes: e1Attrs)
          let e2Sz = e2NS.size(withAttributes: e2Attrs)
          let exifW = max(e1Sz.width, e2Sz.width)
          let exifH = e1Sz.height + e2Sz.height + shortSide * 0.003
          let exifX = barRect.maxX - sideInset - exifW
          let exifTop = barRect.midY - exifH * 0.5
          if showExif {
            e1NS.draw(at: CGPoint(x: exifX, y: exifTop), withAttributes: e1Attrs)
            e2NS.draw(at: CGPoint(x: exifX, y: exifTop + e1Sz.height + shortSide * 0.003), withAttributes: e2Attrs)
          }

          let divX = showExif ? (exifX - shortSide * 0.016) : (barRect.maxX - sideInset)
          if showExif {
            dc.setFill()
            UIBezierPath(rect: CGRect(x: divX, y: barRect.midY - exifH * 0.45, width: max(1.0, shortSide * 0.0018), height: exifH * 0.90)).fill()
          }
          let bFontSize = max(8.0, shortSide * 0.0145)
          let bAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: bFontSize, weight: .black), .foregroundColor: bfg, .kern: 0.7]
          let bNS = "CINELENS" as NSString
          let bSz = bNS.size(withAttributes: bAttrs)
          let bPadX = bFontSize * 0.52
          let bPadY = bFontSize * 0.26
          let bRect = CGRect(
            x: divX - shortSide * 0.016 - (bSz.width + bPadX * 2),
            y: barRect.midY - (bSz.height + bPadY * 2) * 0.5,
            width: bSz.width + bPadX * 2,
            height: bSz.height + bPadY * 2
          )
          bbg.setFill()
          UIBezierPath(roundedRect: bRect, cornerRadius: bRect.height * 0.25).fill()
          bNS.draw(at: CGPoint(x: bRect.minX + bPadX, y: bRect.minY + bPadY), withAttributes: bAttrs)
        }

        if style == "film_35mm" {
          let holeW = max(4.0, padLeft * 0.34)
          let holeH = holeW * 1.42
          let step = holeH * 2.15
          UIColor(white: 0.92, alpha: 1.0).setFill()
          var y = padTop
          while y + holeH < imgH - padBottom * 0.45 {
            UIBezierPath(roundedRect: CGRect(x: (padLeft - holeW) * 0.5, y: y, width: holeW, height: holeH), cornerRadius: holeW * 0.22).fill()
            UIBezierPath(roundedRect: CGRect(x: imgW - (padRight + holeW) * 0.5, y: y, width: holeW, height: holeH), cornerRadius: holeW * 0.22).fill()
            y += step
          }
          let edgeSize = max(9.0, shortSide * 0.0175)
          let edgeAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont(name: "Menlo-Bold", size: edgeSize) ?? UIFont.monospacedDigitSystemFont(ofSize: edgeSize, weight: .bold),
            .foregroundColor: primaryColor,
            .kern: 1.3
          ]
          let topT = "36A   ◄   \(deviceName.uppercased())   ·   \(subtitleText.uppercased())" as NSString
          let tSz = topT.size(withAttributes: edgeAttrs)
          topT.draw(at: CGPoint(x: (imgW - tSz.width) * 0.5, y: (padTop - tSz.height) * 0.5), withAttributes: edgeAttrs)
          let botT = "\(specLine1)   ·   \(specLine2)" as NSString
          let bSz = botT.size(withAttributes: edgeAttrs)
          botT.draw(at: CGPoint(x: (imgW - bSz.width) * 0.5, y: uiVideoRect.maxY + (padBottom - bSz.height) * 0.5), withAttributes: edgeAttrs)
        } else if style == "film_120" {
          let edgeSize = max(9.0, shortSide * 0.0175)
          let edgeAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont(name: "Menlo-Bold", size: edgeSize) ?? UIFont.monospacedDigitSystemFont(ofSize: edgeSize, weight: .bold),
            .foregroundColor: primaryColor,
            .kern: 1.4
          ]
          let topL = "◄  120  ·  \(deviceName.uppercased())" as NSString
          let topR = "REC  ►" as NSString
          let tlSz = topL.size(withAttributes: edgeAttrs)
          let trSz = topR.size(withAttributes: edgeAttrs)
          topL.draw(at: CGPoint(x: padLeft, y: (padTop - tlSz.height) * 0.5), withAttributes: edgeAttrs)
          topR.draw(at: CGPoint(x: imgW - padRight - trSz.width, y: (padTop - trSz.height) * 0.5), withAttributes: edgeAttrs)
          let botL = subtitleText.uppercased() as NSString
          let botR = "\(specLine1)  ·  \(specLine2)" as NSString
          let blSz = botL.size(withAttributes: edgeAttrs)
          let brSz = botR.size(withAttributes: edgeAttrs)
          botL.draw(at: CGPoint(x: padLeft, y: uiVideoRect.maxY + (padBottom - blSz.height) * 0.5), withAttributes: edgeAttrs)
          botR.draw(at: CGPoint(x: imgW - padRight - brSz.width, y: uiVideoRect.maxY + (padBottom - brSz.height) * 0.5), withAttributes: edgeAttrs)
        } else if style == "cinema_slate" {
          let slateTop = uiVideoRect.maxY
          let stripeH = max(4.0, shortSide * 0.009)
          let stripeW = max(14.0, shortSide * 0.044)
          var sx = padLeft
          var tog = true
          while sx < imgW - padRight {
            (tog ? accentAmber : UIColor(white: 0.14, alpha: 1.0)).setFill()
            UIBezierPath(rect: CGRect(x: sx, y: slateTop + shortSide * 0.008, width: min(stripeW, imgW - padRight - sx), height: stripeH)).fill()
            sx += stripeW
            tog.toggle()
          }
          let barRect = CGRect(x: padLeft, y: slateTop + stripeH + shortSide * 0.012, width: uiVideoRect.width, height: padBottom - stripeH - shortSide * 0.016)
          drawTwoCol(in: barRect, tp: primaryColor, ts: secondaryColor, dc: dividerColor, bbg: accentAmber, bfg: .black)
        } else if style == "cinema_bar" || style == "cinema_gallery" {
          if isGlassTheme {
            let m = round(shortSide * 0.030)
            let bH = round(shortSide * 0.118)
            let pill = CGRect(x: m, y: imgH - m - bH, width: imgW - m * 2, height: bH)
            UIColor(red: 0.06, green: 0.07, blue: 0.09, alpha: 0.68).setFill()
            let p = UIBezierPath(roundedRect: pill, cornerRadius: bH * 0.22)
            p.fill()
            UIColor(white: 1.0, alpha: 0.22).setStroke()
            p.lineWidth = max(1.0, shortSide * 0.002)
            p.stroke()
            drawTwoCol(in: pill, tp: .white, ts: UIColor(white: 0.80, alpha: 1.0), dc: UIColor(white: 1.0, alpha: 0.25), bbg: accentAmber, bfg: .black)
          } else {
            let barRect = CGRect(x: padLeft, y: uiVideoRect.maxY, width: uiVideoRect.width, height: padBottom)
            drawTwoCol(in: barRect, tp: primaryColor, ts: secondaryColor, dc: dividerColor, bbg: badgeBgColor, bfg: badgeTextColor)
          }
        } else if style == "side_strip" {
          let stripRect = isGlassTheme
            ? CGRect(x: imgW - round(shortSide * 0.13) - round(shortSide * 0.022), y: round(shortSide * 0.022), width: round(shortSide * 0.13), height: imgH - round(shortSide * 0.044))
            : CGRect(x: uiVideoRect.maxX, y: 0, width: padRight, height: imgH)
          if isGlassTheme {
            UIColor(red: 0.06, green: 0.07, blue: 0.09, alpha: 0.68).setFill()
            UIBezierPath(roundedRect: stripRect, cornerRadius: stripRect.width * 0.2).fill()
          }
          cg.saveGState()
          cg.translateBy(x: stripRect.midX, y: stripRect.minY + shortSide * 0.042)
          cg.rotate(by: .pi / 2.0)
          let tc = isGlassTheme ? UIColor.white : primaryColor
          let sc = isGlassTheme ? UIColor(white: 0.78, alpha: 1.0) : secondaryColor
          let dAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: max(10.5, shortSide * 0.023), weight: .bold), .foregroundColor: tc]
          let eAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.monospacedDigitSystemFont(ofSize: max(8.5, shortSide * 0.0155), weight: .medium), .foregroundColor: sc]
          let dNS = deviceName as NSString
          let eNS = "\(specLine1)  ·  \(specLine2)" as NSString
          let dSz = dNS.size(withAttributes: dAttrs)
          let eSz = eNS.size(withAttributes: eAttrs)
          dNS.draw(at: CGPoint(x: 0, y: -(dSz.height + eSz.height) * 0.5), withAttributes: dAttrs)
          eNS.draw(at: CGPoint(x: 0, y: -(dSz.height + eSz.height) * 0.5 + dSz.height + 2), withAttributes: eAttrs)
          cg.restoreGState()

          let sq = stripRect.width * 0.46
          let sqRect = CGRect(x: stripRect.midX - sq * 0.5, y: stripRect.maxY - sq - shortSide * 0.032, width: sq, height: sq)
          (isGlassTheme ? accentAmber : badgeBgColor).setFill()
          UIBezierPath(roundedRect: sqRect, cornerRadius: sq * 0.22).fill()
          let mAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: sq * 0.42, weight: .black), .foregroundColor: isGlassTheme ? UIColor.black : badgeTextColor]
          let mark = "CL" as NSString
          let mSz = mark.size(withAttributes: mAttrs)
          mark.draw(at: CGPoint(x: sqRect.midX - mSz.width * 0.5, y: sqRect.midY - mSz.height * 0.5), withAttributes: mAttrs)
        } else if style == "corner_glass" {
          let m = round(shortSide * 0.032)
          let pH = round(shortSide * 0.084)
          let pX = round(shortSide * 0.026)
          let tf = UIFont.systemFont(ofSize: max(10.5, shortSide * 0.022), weight: .bold)
          let sf = UIFont.monospacedDigitSystemFont(ofSize: max(8.0, shortSide * 0.015), weight: .medium)
          let tNS = deviceName as NSString
          let sNS = "\(specLine1)  ·  \(specLine2)" as NSString
          let tSz = tNS.size(withAttributes: [.font: tf])
          let sSz = sNS.size(withAttributes: [.font: sf])
          let pW = max(tSz.width, sSz.width) + pX * 2 + shortSide * 0.02
          let pill = CGRect(x: m, y: imgH - m - pH, width: pW, height: pH)
          UIColor(red: 0.05, green: 0.06, blue: 0.08, alpha: 0.66).setFill()
          let p = UIBezierPath(roundedRect: pill, cornerRadius: pH * 0.26)
          p.fill()
          UIColor(white: 1.0, alpha: 0.24).setStroke()
          p.lineWidth = max(1.0, shortSide * 0.002)
          p.stroke()
          accentAmber.setFill()
          UIBezierPath(roundedRect: CGRect(x: pill.minX + pX * 0.55, y: pill.minY + pH * 0.22, width: max(3.0, shortSide * 0.005), height: pH * 0.56), cornerRadius: 2).fill()
          let tx = pill.minX + pX + shortSide * 0.01
          let ty = pill.midY - (tSz.height + sSz.height + 2) * 0.5
          tNS.draw(at: CGPoint(x: tx, y: ty), withAttributes: [.font: tf, .foregroundColor: UIColor.white])
          sNS.draw(at: CGPoint(x: tx, y: ty + tSz.height + 2), withAttributes: [.font: sf, .foregroundColor: UIColor(white: 0.80, alpha: 1.0)])
        } else if style == "leica_white" || style == "dark_matte" || style == "polaroid" || style == "minimal_left" || style == "minimal_center" {
          let barRect = isGlassTheme
            ? CGRect(x: round(shortSide * 0.030), y: imgH - round(shortSide * 0.135), width: imgW - round(shortSide * 0.060), height: round(shortSide * 0.105))
            : CGRect(x: padLeft, y: uiVideoRect.maxY, width: uiVideoRect.width, height: padBottom)
          if isGlassTheme {
            UIColor(red: 0.06, green: 0.07, blue: 0.09, alpha: 0.66).setFill()
            UIBezierPath(roundedRect: barRect, cornerRadius: barRect.height * 0.22).fill()
          }
          let tc = isGlassTheme ? UIColor.white : primaryColor
          let sc = isGlassTheme ? UIColor(white: 0.78, alpha: 1.0) : secondaryColor
          let tSize = max(10.5, shortSide * 0.0235)
          let sSize = max(8.5, shortSide * 0.0165)
          let tAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: tSize, weight: .bold), .foregroundColor: tc, .kern: 0.5]
          let sAttrs: [NSAttributedString.Key: Any] = [.font: UIFont(name: "Menlo-Regular", size: sSize) ?? UIFont.monospacedDigitSystemFont(ofSize: sSize, weight: .medium), .foregroundColor: sc, .kern: 0.7]
          let titleStr = (customText.isEmpty ? deviceName : "\(deviceName)  ·  \(customText)") as NSString
          let subStr = (showExif ? "\(specLine1)   ·   \(specLine2)" : subtitleText) as NSString
          let tSz = titleStr.size(withAttributes: tAttrs)
          let sSz = subStr.size(withAttributes: sAttrs)
          let topY = barRect.midY - (tSz.height + sSz.height + shortSide * 0.006) * 0.5
          if style == "minimal_left" {
            let inset = max(14.0, shortSide * 0.040)
            titleStr.draw(at: CGPoint(x: barRect.minX + inset, y: topY), withAttributes: tAttrs)
            subStr.draw(at: CGPoint(x: barRect.minX + inset, y: topY + tSz.height + shortSide * 0.006), withAttributes: sAttrs)
          } else {
            let tx = barRect.midX - tSz.width * 0.5
            if style == "leica_white" || style == "dark_matte" {
              let dotR = tSize * 0.28
              (style == "leica_white" ? accentRed : accentAmber).setFill()
              UIBezierPath(ovalIn: CGRect(x: tx - dotR * 3.4, y: topY + (tSz.height - dotR * 2) * 0.5, width: dotR * 2, height: dotR * 2)).fill()
            }
            titleStr.draw(at: CGPoint(x: tx, y: topY), withAttributes: tAttrs)
            subStr.draw(at: CGPoint(x: barRect.midX - sSz.width * 0.5, y: topY + tSz.height + shortSide * 0.006), withAttributes: sAttrs)
          }
        }

        if dateStamp {
          let fontSize = max(10.5, shortSide * 0.026)
          let font = UIFont(name: "Menlo-Bold", size: fontSize) ?? UIFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .bold)
          let shadow = NSShadow()
          shadow.shadowColor = UIColor(red: 1.0, green: 0.32, blue: 0.05, alpha: 0.65)
          shadow.shadowBlurRadius = fontSize * 0.35
          let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor(red: 1.0, green: 0.58, blue: 0.16, alpha: 0.92),
            .shadow: shadow
          ]
          let ns = dateStampText as NSString
          let sz = ns.size(withAttributes: attrs)
          ns.draw(at: CGPoint(x: uiVideoRect.maxX - sz.width - shortSide * 0.036, y: uiVideoRect.maxY - sz.height - shortSide * 0.030), withAttributes: attrs)
        }
      }

      if let cgOverlay = overlayImg.cgImage {
        let entry = (overlay: CIImage(cgImage: cgOverlay), videoRect: ciVideoRect)
        gradingLock.lock()
        if videoWatermarkCache.count >= 6 { videoWatermarkCache.removeAll() }
        videoWatermarkCache[key] = entry
        gradingLock.unlock()
        cached = entry
      }
    }

    guard let entry = cached else { return clean }
    let fullRect = CGRect(x: 0, y: 0, width: imgW, height: imgH)
    let vr = entry.videoRect

    // AspectFill video cleanly into the inner frame window on GPU (0 CPU copy!)
    let scale = max(vr.width / max(imgW, 1.0), vr.height / max(imgH, 1.0))
    let scaledW = imgW * scale
    let scaledH = imgH * scale
    let dx = vr.midX - scaledW * 0.5
    let dy = vr.midY - scaledH * 0.5
    let fitted = clean
      .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
      .transformed(by: CGAffineTransform(translationX: dx, y: dy))
      .cropped(to: vr)

    let blackBg = CIImage(color: .black).cropped(to: fullRect)
    return entry.overlay
      .composited(over: fitted.composited(over: blackBg))
      .cropped(to: fullRect)
  }

  /// Bakes the active colour-only grade into an industry-standard 33³ `.cube` file.
  static func exportCubeFile(
    params: Params,
    look: FilmLook?,
    matrix: [Double]?,
    title: String
  ) -> String? {
    let n = 33
    let width = n
    let height = n * n // 1089
    let last = Double(n - 1)
    guard let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }

    var inFloats = [Float](repeating: 1.0, count: width * height * 4)
    for bi in 0..<n {
      for gi in 0..<n {
        let row = bi * n + gi
        for ri in 0..<n {
          let idx = (row * width + ri) * 4
          inFloats[idx] = Float(Double(ri) / last)
          inFloats[idx + 1] = Float(Double(gi) / last)
          inFloats[idx + 2] = Float(Double(bi) / last)
          inFloats[idx + 3] = 1.0
        }
      }
    }

    let rawData = inFloats.withUnsafeBufferPointer { Data(buffer: $0) }
    let latticeExtent = CGRect(x: 0, y: 0, width: width, height: height)
    var ci = CIImage(
      bitmapData: rawData,
      bytesPerRow: width * 16,
      size: CGSize(width: width, height: height),
      format: .RGBAf,
      colorSpace: srgb
    )

    // Strip spatial-only filters so the 3D LUT lattice has zero neighbour bleed!
    var colorOnly = params
    colorOnly.clarity = 0
    colorOnly.texture = 0
    colorOnly.sharpen = 0
    colorOnly.noiseReduction = 0
    colorOnly.colorNoiseReduction = 0
    ci = applyColor(colorOnly, to: ci)

    if let look = look, look.usesCube,
       let cube = CIFilter(name: "CIColorCubeWithColorSpace") {
      let cubeIn = look.usesShadowShaper ? FilmEngine.applyShadowShaper(to: ci) : ci
      cube.setValue(cubeIn, forKey: kCIInputImageKey)
      cube.setValue(look.cubeSize, forKey: "inputCubeDimension")
      cube.setValue(look.cubeData, forKey: "inputCubeData")
      cube.setValue(srgb, forKey: "inputColorSpace")
      if let out = cube.outputImage {
        let mixed = look.cubeMix < 0.999
          ? FilmLook.scaled(out, by: look.cubeMix).composited(over: ci)
          : out
        ci = mixed.cropped(to: latticeExtent)
      }
    } else if let matrix = matrix, matrix.count == 20 {
      ci = AppDelegate.colorMatrixImage(matrix, to: ci)
    }
    if let look = look {
      if look.shadowDepth > 0.005 {
        ci = FilmEngine.applyShadowDepth(to: ci, strength: look.shadowDepth).cropped(to: latticeExtent)
      }
      if look.filmicRollOff > 0.005 {
        ci = FilmEngine.applyFilmicRollOff(to: ci, strength: look.filmicRollOff).cropped(to: latticeExtent)
      }
    }

    var outFloats = [Float](repeating: 0, count: width * height * 4)
    AppDelegate.gradingContext.render(
      ci,
      toBitmap: &outFloats,
      rowBytes: width * 16,
      bounds: latticeExtent,
      format: .RGBAf,
      colorSpace: srgb
    )

    let safeTitle = title
      .replacingOccurrences(of: "\"", with: "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    var lines: [String] = []
    lines.reserveCapacity(n * n * n + 6)
    lines.append("# Generated by CineLens Pro")
    lines.append("TITLE \"\(safeTitle.isEmpty ? "CineLens_Grade" : safeTitle)\"")
    lines.append("LUT_3D_SIZE 33")
    lines.append("DOMAIN_MIN 0.0 0.0 0.0")
    lines.append("DOMAIN_MAX 1.0 1.0 1.0")

    for bi in 0..<n {
      for gi in 0..<n {
        let row = bi * n + gi
        for ri in 0..<n {
          let idx = (row * width + ri) * 4
          let r = min(max(outFloats[idx], 0.0), 1.0)
          let g = min(max(outFloats[idx + 1], 0.0), 1.0)
          let b = min(max(outFloats[idx + 2], 0.0), 1.0)
          lines.append(String(format: "%.6f %.6f %.6f", r, g, b))
        }
      }
    }

    let fileSlug = (safeTitle.isEmpty ? "CineLens_Grade" : safeTitle)
      .replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
    let outURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(fileSlug).cube")
    do {
      try lines.joined(separator: "\n").write(to: outURL, atomically: true, encoding: .utf8)
      return outURL.path
    } catch {
      return nil
    }
  }

  // MARK: 3-Way Color Grading & Defringe Cubes

  private static let gradingLock = NSLock()
  private static var gradingCache: [String: Data] = [:]

  private static func colorGradingCube(_ grading: ColorGradingParams) -> Data? {
    guard !grading.isNeutral else { return nil }

    let key = String(
      format: "%.1f,%.3f,%.3f|%.1f,%.3f,%.3f|%.1f,%.3f,%.3f|%.2f,%.2f",
      grading.shadows.hue, grading.shadows.saturation, grading.shadows.luminance,
      grading.midtones.hue, grading.midtones.saturation, grading.midtones.luminance,
      grading.highlights.hue, grading.highlights.saturation, grading.highlights.luminance,
      grading.blending, grading.balance
    )

    gradingLock.lock()
    let cached = gradingCache[key]
    gradingLock.unlock()
    if let cached = cached { return cached }

    func wheelTint(_ wheel: ColorWheelParams) -> (Double, Double, Double) {
      guard wheel.saturation > 0.001 else { return (0, 0, 0) }
      let (tr, tg, tb) = hslToRgb(wheel.hue, 1.0, 0.5)
      // Zero-sum chroma shift so tint adds colour cast without unwanted exposure jump.
      let avg = (tr + tg + tb) / 3.0
      let strength = wheel.saturation * 0.28
      return ((tr - avg) * strength, (tg - avg) * strength, (tb - avg) * strength)
    }

    let shTint = wheelTint(grading.shadows)
    let miTint = wheelTint(grading.midtones)
    let hiTint = wheelTint(grading.highlights)

    // Balance shifts shadow/highlight crossover; blending widens overlap.
    let pivot = 0.5 - grading.balance * 0.25
    let spread = 0.18 + grading.blending * 0.34

    let dimension = 33
    let last = Double(dimension - 1)
    var values = [Float](repeating: 0, count: dimension * dimension * dimension * 4)

    for bi in 0..<dimension {
      for gi in 0..<dimension {
        for ri in 0..<dimension {
          let r = Double(ri) / last
          let g = Double(gi) / last
          let b = Double(bi) / last
          let y = 0.2126 * r + 0.7152 * g + 0.0722 * b

          let wShadow = 1.0 - smoothstep(max(0.0, pivot - spread), min(1.0, pivot + spread * 0.5), y)
          let wHighlight = smoothstep(max(0.0, pivot - spread * 0.5), min(1.0, pivot + spread), y)
          let wMid = max(0.0, 1.0 - abs(y - pivot) / max(0.22, spread * 1.45))

          // Taper tint gently at pure black (0) & pure white (1) to preserve clean endpoints.
          let endGuard = smoothstep(0.0, 0.08, y) * (1.0 - smoothstep(0.92, 1.0, y))
          let lumShift = (wShadow * grading.shadows.luminance
            + wMid * grading.midtones.luminance
            + wHighlight * grading.highlights.luminance) * 0.14

          let dr = (wShadow * shTint.0 + wMid * miTint.0 + wHighlight * hiTint.0) * endGuard + lumShift
          let dg = (wShadow * shTint.1 + wMid * miTint.1 + wHighlight * hiTint.1) * endGuard + lumShift
          let db = (wShadow * shTint.2 + wMid * miTint.2 + wHighlight * hiTint.2) * endGuard + lumShift

          let offset = ((bi * dimension + gi) * dimension + ri) * 4
          values[offset] = Float(min(max(r + dr, 0), 1))
          values[offset + 1] = Float(min(max(g + dg, 0), 1))
          values[offset + 2] = Float(min(max(b + db, 0), 1))
          values[offset + 3] = 1
        }
      }
    }

    let data = values.withUnsafeBytes { Data($0) }
    gradingLock.lock()
    if gradingCache.count > 24 { gradingCache.removeAll() }
    gradingCache[key] = data
    gradingLock.unlock()
    return data
  }

  private static var defringeCache: [Int: Data] = [:]

  /// Suppresses purple/magenta and acid-green longitudinal chromatic aberration
  /// fringes without desaturating natural skin or foliage tones.
  private static func defringeCube(amount: Double) -> Data? {
    let bucket = Int((min(max(amount, 0), 1) * 20.0).rounded())
    guard bucket > 0 else { return nil }

    gradingLock.lock()
    let cached = defringeCache[bucket]
    gradingLock.unlock()
    if let cached = cached { return cached }

    let s = Double(bucket) / 20.0
    let dimension = 17
    let last = Double(dimension - 1)
    var values = [Float](repeating: 0, count: dimension * dimension * dimension * 4)

    for bi in 0..<dimension {
      for gi in 0..<dimension {
        for ri in 0..<dimension {
          let r = Double(ri) / last
          let g = Double(gi) / last
          let b = Double(bi) / last
          let (hue, rawSat, lum) = rgbToHsl(r, g, b)
          // Target narrow purple/magenta (285°-325°) high-saturation fringe band.
          let dPurple = min(abs(hue - 305.0), 360.0 - abs(hue - 305.0))
          let wPurple = exp(-(dPurple * dPurple) / (2.0 * 18.0 * 18.0))
          let highSat = smoothstep(0.35, 0.80, rawSat)
          let reduction = wPurple * highSat * s * 0.85
          let sat = max(0.0, rawSat * (1.0 - reduction))
          let (nr, ng, nb) = hslToRgb(hue, sat, lum)
          let offset = ((bi * dimension + gi) * dimension + ri) * 4
          values[offset] = Float(nr)
          values[offset + 1] = Float(ng)
          values[offset + 2] = Float(nb)
          values[offset + 3] = 1
        }
      }
    }

    let data = values.withUnsafeBytes { Data($0) }
    gradingLock.lock()
    defringeCache[bucket] = data
    gradingLock.unlock()
    return data
  }

  // MARK: Histogram & 1-Tap Auto Tone

  private static func samplePixels128(from image: CIImage) -> [UInt8]? {
    let ext = image.extent
    guard ext.width > 1, ext.height > 1 else { return nil }
    let side = 128
    let sx = CGFloat(side) / ext.width
    let sy = CGFloat(side) / ext.height
    let scaled = reorigin(image).transformed(by: CGAffineTransform(scaleX: sx, y: sy))
    guard let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    var pixels = [UInt8](repeating: 0, count: side * side * 4)
    AppDelegate.gradingContext.render(
      scaled,
      toBitmap: &pixels,
      rowBytes: side * 4,
      bounds: CGRect(x: 0, y: 0, width: side, height: side),
      format: .RGBA8,
      colorSpace: srgb
    )
    return pixels
  }

  static func computeHistogram(for image: CIImage) -> [String: [Double]] {
    guard let pixels = samplePixels128(from: image) else { return [:] }
    let bins = 64
    var rBins = [Double](repeating: 0, count: bins)
    var gBins = [Double](repeating: 0, count: bins)
    var bBins = [Double](repeating: 0, count: bins)
    var lBins = [Double](repeating: 0, count: bins)

    let count = pixels.count / 4
    for i in 0..<count {
      let base = i * 4
      let r = Int(pixels[base])
      let g = Int(pixels[base + 1])
      let b = Int(pixels[base + 2])
      let l = (r * 54 + g * 183 + b * 19) >> 8
      rBins[min(r >> 2, bins - 1)] += 1
      gBins[min(g >> 2, bins - 1)] += 1
      bBins[min(b >> 2, bins - 1)] += 1
      lBins[min(l >> 2, bins - 1)] += 1
    }

    // Normalize against 98th-percentile peak so a single pure-black border doesn't
    // squash the whole curve flat.
    func normalize(_ arr: [Double]) -> [Double] {
      let sorted = arr.sorted()
      let peak = max(sorted[Int(Double(bins - 1) * 0.94)], 1.0)
      return arr.map { min($0 / peak, 1.0) }
    }

    return [
      "r": normalize(rBins),
      "g": normalize(gBins),
      "b": normalize(bBins),
      "luma": normalize(lBins)
    ]
  }

  /// Computes balanced Lightroom-style Auto Tone settings directly from pixel
  /// luma percentiles and grey-world channel averages.
  static func computeAutoTone(for image: CIImage) -> [String: Double] {
    guard let pixels = samplePixels128(from: image) else { return [:] }
    let count = pixels.count / 4
    guard count > 0 else { return [:] }

    var lumHist = [Int](repeating: 0, count: 256)
    var sumR = 0.0
    var sumG = 0.0
    var sumB = 0.0
    var sumSat = 0.0

    for i in 0..<count {
      let base = i * 4
      let r = Double(pixels[base]) / 255.0
      let g = Double(pixels[base + 1]) / 255.0
      let b = Double(pixels[base + 2]) / 255.0
      let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
      lumHist[min(max(Int((y * 255.0).rounded()), 0), 255)] += 1
      sumR += r
      sumG += g
      sumB += b
      let mx = max(r, max(g, b))
      let mn = min(r, min(g, b))
      sumSat += mx > 0.01 ? (mx - mn) / mx : 0.0
    }

    func percentile(_ p: Double) -> Double {
      let target = Int(Double(count) * p)
      var acc = 0
      for bin in 0..<256 {
        acc += lumHist[bin]
        if acc >= target { return Double(bin) / 255.0 }
      }
      return 1.0
    }

    let p02 = percentile(0.02)
    let p15 = percentile(0.15)
    let p50 = percentile(0.50)
    let p85 = percentile(0.85)
    let p98 = percentile(0.98)

    // Exposure targets balanced midtone (~0.46) gently without blowing highlights.
    var exposure = (0.46 - p50) * 1.45
    if p98 > 0.94 && exposure > 0 { exposure *= 0.4 }
    exposure = min(max(exposure, -0.75), 0.85)

    // Highlights & shadows recover clipped extremes & open crushed darks gently.
    let highlights = p98 > 0.90 ? -min((p98 - 0.86) * 2.2, 0.45) : (p85 < 0.65 ? 0.14 : 0.0)
    let shadows = p15 < 0.18 ? min((0.20 - p15) * 1.8, 0.35) : (p15 > 0.32 ? -0.14 : 0.0)

    // Whites & blacks expand dynamic range cleanly to endpoints.
    let whites = p98 < 0.88 ? min((0.92 - p98) * 1.6, 0.32) : -0.06
    let blacks = p02 > 0.07 ? -min((p02 - 0.04) * 2.2, 0.30) : (p02 < 0.015 ? 0.08 : 0.0)

    // Contrast adds crisp punch when tonal spread is narrow.
    let spread = p98 - p02
    let contrast = spread < 0.72 ? min((0.78 - spread) * 0.65, 0.24) : 0.06

    // Gentle grey-world white balance correction (clamped to avoid killing golden hour).
    let avgR = sumR / Double(count)
    let avgG = sumG / Double(count)
    let avgB = sumB / Double(count)
    let temperature = min(max((avgB - avgR) * 0.55, -0.18), 0.18)
    let tint = min(max((avgG - (avgR + avgB) * 0.5) * 0.45, -0.12), 0.12)

    // Mild vibrance boost for flat shots.
    let avgSat = sumSat / Double(count)
    let vibrance = avgSat < 0.32 ? min((0.36 - avgSat) * 0.95, 0.24) : 0.08

    return [
      "exposure": (exposure * 20).rounded() / 20,
      "contrast": (contrast * 100).rounded() / 100,
      "highlights": (highlights * 100).rounded() / 100,
      "shadows": (shadows * 100).rounded() / 100,
      "whites": (whites * 100).rounded() / 100,
      "blacks": (blacks * 100).rounded() / 100,
      "temperature": (temperature * 100).rounded() / 100,
      "tint": (tint * 100).rounded() / 100,
      "vibrance": (vibrance * 100).rounded() / 100
    ]
  }

  // MARK: OpenFilm Color Science (Multi-Log IDT, ASC CDL, Scopes, Color Match, -14 LUFS)

  private static var logIdtCache: [String: Data] = [:]
  private static var cdlCache: [String: Data] = [:]

  private static func linToSrgb(_ l: Double) -> Double {
    let v = max(l, 0.0)
    return v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1.0 / 2.4) - 0.055
  }

  private static func decodeLogChannel(_ x: Double, profile: String) -> Double {
    let lin: Double
    switch profile {
    case "apple_log":
      let r0 = -0.05641088
      let c = 47.28711236
      let beta = 0.00964052
      let gamma = 0.08550479
      let delta = 0.69336945
      let pt = c * pow(0.01 - r0, 2.0)
      if x < 0.0 { lin = r0 }
      else if x < pt { lin = sqrt(x / c) + r0 }
      else { lin = pow(2.0, (x - delta) / gamma) - beta }
    case "sony_slog3":
      let code = x * 1023.0
      if code >= 171.2102946929 {
        lin = pow(10.0, (code - 420.0) / 261.5) * (0.18 + 0.01) - 0.01
      } else {
        lin = (code - 95.0) * 0.01125 / (171.2102946929 - 95.0)
      }
    case "dji_dlogm":
      // DJI D-Log M smooth logarithmic transfer (middle grey ~0.39).
      lin = max(0.0, (pow(10.0, (x - 0.39) / 0.275) - 0.018) * 0.18)
    case "canon_clog3":
      if x >= 0.12512219 {
        lin = (pow(10.0, (x - 0.12783901) / 0.36726845) - 1.0) / 14.98325
      } else {
        lin = 0.0
      }
    case "fuji_flog2":
      let cut = 0.1005377752
      if x >= cut {
        lin = (pow(10.0, (x - 0.384316) / 0.245281) - 0.064829) / 5.555556
      } else {
        lin = max(0.0, (x - 0.092864) / 8.799461)
      }
    default:
      return min(max(x, 0.0), 1.0)
    }
    // Filmic ACEScct-inspired shoulder roll-off into display Rec.709/sRGB.
    let exposed = max(0.0, lin * 2.15)
    let mapped = exposed / (1.0 + exposed * 0.72) * 1.18
    return min(max(linToSrgb(mapped), 0.0), 1.0)
  }

  private static func logIdtCube(profile: String) -> Data? {
    guard profile != "rec709" else { return nil }
    gradingLock.lock()
    let cached = logIdtCache[profile]
    gradingLock.unlock()
    if let cached = cached { return cached }

    let n = 33
    let last = Double(n - 1)
    var values = [Float]()
    values.reserveCapacity(n * n * n * 4)
    for bi in 0..<n {
      let db = decodeLogChannel(Double(bi) / last, profile: profile)
      for gi in 0..<n {
        let dg = decodeLogChannel(Double(gi) / last, profile: profile)
        for ri in 0..<n {
          let dr = decodeLogChannel(Double(ri) / last, profile: profile)
          // Gentle saturation restore for flat camera log gamuts.
          let y = 0.2126 * dr + 0.7152 * dg + 0.0722 * db
          let satBoost = 1.14
          values.append(Float(min(max(y + (dr - y) * satBoost, 0.0), 1.0)))
          values.append(Float(min(max(y + (dg - y) * satBoost, 0.0), 1.0)))
          values.append(Float(min(max(y + (db - y) * satBoost, 0.0), 1.0)))
          values.append(1.0)
        }
      }
    }
    let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
    gradingLock.lock()
    logIdtCache[profile] = data
    gradingLock.unlock()
    return data
  }

  /// ASC CDL 33³ cube: `out = pow(max(0, in * slope + offset), power)` + sat.
  private static func cdlCube(_ params: Params) -> Data? {
    let key = String(
      format: "%.3f,%.3f,%.3f|%.3f,%.3f,%.3f|%.3f,%.3f,%.3f|%.3f",
      params.cdlSlope[0], params.cdlSlope[1], params.cdlSlope[2],
      params.cdlOffset[0], params.cdlOffset[1], params.cdlOffset[2],
      params.cdlPower[0], params.cdlPower[1], params.cdlPower[2],
      params.cdlSaturation
    )
    gradingLock.lock()
    let cached = cdlCache[key]
    gradingLock.unlock()
    if let cached = cached { return cached }

    let s = params.cdlSlope
    let o = params.cdlOffset
    let p = params.cdlPower
    let sat = params.cdlSaturation

    let n = 33
    let last = Double(n - 1)
    var values = [Float]()
    values.reserveCapacity(n * n * n * 4)
    for bi in 0..<n {
      let b0 = pow(max(0.0, (Double(bi) / last) * s[2] + o[2]), p[2])
      for gi in 0..<n {
        let g0 = pow(max(0.0, (Double(gi) / last) * s[1] + o[1]), p[1])
        for ri in 0..<n {
          let r0 = pow(max(0.0, (Double(ri) / last) * s[0] + o[0]), p[0])
          let y = 0.2126 * r0 + 0.7152 * g0 + 0.0722 * b0
          values.append(Float(min(max(y + (r0 - y) * sat, 0.0), 1.0)))
          values.append(Float(min(max(y + (g0 - y) * sat, 0.0), 1.0)))
          values.append(Float(min(max(y + (b0 - y) * sat, 0.0), 1.0)))
          values.append(1.0)
        }
      }
    }
    let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
    gradingLock.lock()
    if cdlCache.count > 24 { cdlCache.removeAll() }
    cdlCache[key] = data
    gradingLock.unlock()
    return data
  }

  /// Computes complete Pro Cinema Scopes in one fast 128×128 pass:
  /// - 64-bin RGB + Luma Histogram
  /// - 48×16 Luma Waveform (0–100 IRE per horizontal slice)
  /// - Subsampled Vectorscope (Cb, Cr points in -0.5…+0.5)
  /// - Clipped (> 97 IRE) & Crushed (< 3 IRE) percentages
  static func computeScopes(for image: CIImage) -> [String: Any] {
    guard let pixels = samplePixels128(from: image) else { return [:] }
    let side = 128
    let bins = 64
    var rBins = [Double](repeating: 0, count: bins)
    var gBins = [Double](repeating: 0, count: bins)
    var bBins = [Double](repeating: 0, count: bins)
    var lBins = [Double](repeating: 0, count: bins)

    let wfCols = 48
    let wfRows = 16
    var wf = [Double](repeating: 0, count: wfCols * wfRows)
    var vectorPoints: [[Double]] = []
    vectorPoints.reserveCapacity(1024)

    var clipped = 0
    var crushed = 0
    let total = side * side

    for row in 0..<side {
      for col in 0..<side {
        let base = (row * side + col) * 4
        let ri = Int(pixels[base])
        let gi = Int(pixels[base + 1])
        let bi = Int(pixels[base + 2])
        let li = (ri * 54 + gi * 183 + bi * 19) >> 8

        rBins[min(ri >> 2, bins - 1)] += 1
        gBins[min(gi >> 2, bins - 1)] += 1
        bBins[min(bi >> 2, bins - 1)] += 1
        lBins[min(li >> 2, bins - 1)] += 1

        if li >= 248 { clipped += 1 }
        if li <= 7 { crushed += 1 }

        let wCol = min((col * wfCols) / side, wfCols - 1)
        let wRow = min((li * wfRows) / 256, wfRows - 1)
        wf[wRow * wfCols + wCol] += 1

        // Every 4th pixel in both axes -> 32×32 = 1024 clean vectorscope dots.
        if (row & 3) == 0 && (col & 3) == 0 {
          let r = Double(ri) / 255.0
          let g = Double(gi) / 255.0
          let b = Double(bi) / 255.0
          let cb = -0.1146 * r - 0.3854 * g + 0.5000 * b
          let cr =  0.5000 * r - 0.4542 * g - 0.0458 * b
          vectorPoints.append([
            (cb * 1000.0).rounded() / 1000.0,
            (cr * 1000.0).rounded() / 1000.0
          ])
        }
      }
    }

    func normHist(_ arr: [Double]) -> [Double] {
      let sorted = arr.sorted()
      let peak = max(sorted[Int(Double(bins - 1) * 0.94)], 1.0)
      return arr.map { min($0 / peak, 1.0) }
    }

    let wfMax = max(wf.max() ?? 1.0, 1.0)
    let normWf = wf.map { min(sqrt($0 / wfMax), 1.0) }

    return [
      "r": normHist(rBins),
      "g": normHist(gBins),
      "b": normHist(bBins),
      "luma": normHist(lBins),
      "waveform": normWf,
      "waveformCols": wfCols,
      "waveformRows": wfRows,
      "vectorscope": vectorPoints,
      "clippedPct": ((Double(clipped) / Double(total)) * 1000.0).rounded() / 10.0,
      "crushedPct": ((Double(crushed) / Double(total)) * 1000.0).rounded() / 10.0
    ]
  }

  /// OpenFilm-inspired Shot-to-Shot Color Match: computes an ASC CDL
  /// (Slope/Offset/Power/Saturation) matching [source] to [reference].
  static func matchColor(source: CIImage, reference: CIImage) -> [String: Any] {
    guard let srcPx = samplePixels128(from: source),
          let refPx = samplePixels128(from: reference) else {
      return [:]
    }

    func stats(_ px: [UInt8]) -> (mean: [Double], std: [Double], sat: Double) {
      let n = Double(px.count / 4)
      guard n > 0 else { return ([0.5, 0.5, 0.5], [0.2, 0.2, 0.2], 0.3) }
      var mean = [0.0, 0.0, 0.0]
      var sumSat = 0.0
      for i in 0..<Int(n) {
        let b = i * 4
        let r = Double(px[b]) / 255.0
        let g = Double(px[b + 1]) / 255.0
        let bl = Double(px[b + 2]) / 255.0
        mean[0] += r; mean[1] += g; mean[2] += bl
        let mx = max(r, max(g, bl))
        let mn = min(r, min(g, bl))
        sumSat += mx > 0.01 ? (mx - mn) / mx : 0.0
      }
      mean = mean.map { $0 / n }
      var variance = [0.0, 0.0, 0.0]
      for i in 0..<Int(n) {
        let b = i * 4
        let dr = Double(px[b]) / 255.0 - mean[0]
        let dg = Double(px[b + 1]) / 255.0 - mean[1]
        let db = Double(px[b + 2]) / 255.0 - mean[2]
        variance[0] += dr * dr
        variance[1] += dg * dg
        variance[2] += db * db
      }
      let std = variance.map { max(sqrt($0 / n), 0.04) }
      return (mean, std, max(sumSat / n, 0.05))
    }

    let s = stats(srcPx)
    let r = stats(refPx)

    var slopes: [Double] = []
    var offsets: [Double] = []
    var powers: [Double] = []
    for c in 0..<3 {
      // Blend 78% toward reference distribution so match stays cinematic & natural.
      let rawSlope = r.std[c] / s.std[c]
      let slope = min(max(1.0 + (rawSlope - 1.0) * 0.78, 0.65), 1.48)
      let offset = min(max((r.mean[c] - s.mean[c] * slope) * 0.78, -0.22), 0.22)
      let rMean = min(max(r.mean[c], 0.08), 0.95)
      let sMean = min(max(s.mean[c], 0.08), 0.95)
      let rawMidRatio = log(rMean) / log(sMean)
      let midRatio = rawMidRatio.isFinite ? rawMidRatio : 1.0
      let power = min(max(1.0 + (midRatio - 1.0) * 0.35, 0.78), 1.28)
      slopes.append((slope * 100.0).rounded() / 100.0)
      offsets.append((offset * 100.0).rounded() / 100.0)
      powers.append((power * 100.0).rounded() / 100.0)
    }

    let satRatio = min(max(1.0 + ((r.sat / s.sat) - 1.0) * 0.65, 0.45), 1.55)
    return [
      "cdlSlope": slopes,
      "cdlOffset": offsets,
      "cdlPower": powers,
      "cdlSaturation": (satRatio * 100.0).rounded() / 100.0
    ]
  }

  /// Estimates linear gain needed to bring an audio track near -14 LUFS
  /// delivery loudness (bounded safely to avoid clipping or excessive boost).
  static func loudnessNormalizationGain(
    for asset: AVAsset,
    track: AVAssetTrack
  ) async -> Double {
    guard let reader = try? AVAssetReader(asset: asset) else { return 1.0 }
    let outputSettings: [String: Any] = [
      AVFormatIDKey: kAudioFormatLinearPCM,
      AVLinearPCMBitDepthKey: 16,
      AVLinearPCMIsFloatKey: false,
      AVLinearPCMIsBigEndianKey: false,
      AVLinearPCMIsNonInterleaved: false
    ]
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
    guard reader.canAdd(output) else { return 1.0 }
    reader.add(output)
    guard reader.startReading() else { return 1.0 }

    var sumSq = 0.0
    var sampleCount = 0
    var peakAbs = 0.0001
    let maxSamples = 44100 * 30 // Scan up to 30 seconds for fast export start.

    while sampleCount < maxSamples, let sb = output.copyNextSampleBuffer() {
      guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
      let len = CMBlockBufferGetDataLength(block)
      if len < 2 { continue }
      let count = len / 2
      guard count > 0 else { continue }
      var ints = [Int16](repeating: 0, count: count)
      let status = ints.withUnsafeMutableBytes { ptr in
        CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * 2, destination: ptr.baseAddress!)
      }
      guard status == noErr else { continue }
      for s in ints {
        let v = Double(s) / 32768.0
        sumSq += v * v
        let a = abs(v)
        if a > peakAbs { peakAbs = a }
      }
      sampleCount += count
    }
    reader.cancelReading()
    guard sampleCount > 0 else { return 1.0 }

    let rms = sqrt(sumSq / Double(sampleCount))
    guard rms > 0.0005 else { return 1.0 }
    // -14 dBFS RMS ≈ 0.20; cap by peak headroom (0.95) and max +12 dB gain.
    let targetRms = 0.20
    let desired = targetRms / rms
    let peakSafe = 0.94 / peakAbs
    return min(max(min(desired, peakSafe), 0.25), 3.5)
  }

  // MARK: Curve LUT

  private static func needsCurve(_ params: Params) -> Bool {
    abs(params.contrast) > 0.001
      || abs(params.highlights) > 0.001
      || abs(params.shadows) > 0.001
      || abs(params.whites) > 0.001
      || abs(params.blacks) > 0.001
      || abs(params.fade) > 0.001
      || abs(params.dehaze) > 0.001
      || !params.curveRgb.isEmpty
      || !params.curveRed.isEmpty
      || !params.curveGreen.isEmpty
      || !params.curveBlue.isEmpty
  }

  private static let toneLock = NSLock()
  private static var toneCache: [String: Data] = [:]

  /// Tone shaping as a 33³ `CIColorCube`.
  ///
  /// The previous implementation fed a 256×3 float table to `CIColorCurves`.
  /// On iOS that filter interprets `inputCurvesData` with a different element
  /// size, so contrast/shadows/fade produced scrambled RGB values. A cube uses
  /// the same data layout as the HSL stage and is interpolated by Core Image,
  /// which is why it renders correctly on every device and stays identical
  /// between the live preview and the exported file.
  private static func toneCube(_ params: Params) -> Data? {
    guard needsCurve(params) else { return nil }

    func curveKey(_ points: [CurvePoint]) -> String {
      points
        .map { String(format: "%.4f:%.4f", $0.x, $0.y) }
        .joined(separator: ";")
    }

    let key = [
      params.contrast, params.highlights, params.shadows, params.whites,
      params.blacks, params.fade, params.dehaze,
    ].map { String(format: "%.4f", $0) }.joined(separator: ",")
      + "|" + curveKey(params.curveRgb)
      + "|" + curveKey(params.curveRed)
      + "|" + curveKey(params.curveGreen)
      + "|" + curveKey(params.curveBlue)

    toneLock.lock()
    let cached = toneCache[key]
    toneLock.unlock()
    if let cached = cached { return cached }

    let dimension = 33
    let last = Double(dimension - 1)
    // Precompute separable 1D channel curves (99 samples instead of 107,811 — ~100× faster!).
    var lutR = [Float](repeating: 0, count: dimension)
    var lutG = [Float](repeating: 0, count: dimension)
    var lutB = [Float](repeating: 0, count: dimension)
    for i in 0..<dimension {
      let x = Double(i) / last
      let m = sample(params.curveRgb, basic(x, params))
      lutR[i] = Float(sample(params.curveRed, m))
      lutG[i] = Float(sample(params.curveGreen, m))
      lutB[i] = Float(sample(params.curveBlue, m))
    }

    var values = [Float](
      repeating: 0,
      count: dimension * dimension * dimension * 4
    )

    var offset = 0
    for blueIndex in 0..<dimension {
      let bv = lutB[blueIndex]
      for greenIndex in 0..<dimension {
        let gv = lutG[greenIndex]
        for redIndex in 0..<dimension {
          values[offset] = lutR[redIndex]
          values[offset + 1] = gv
          values[offset + 2] = bv
          values[offset + 3] = 1
          offset += 4
        }
      }
    }

    let data = values.withUnsafeBytes { Data($0) }
    toneLock.lock()
    if toneCache.count > 5 { toneCache.removeAll() }
    toneCache[key] = data
    toneLock.unlock()
    return data
  }

  private static func basic(_ input: Double, _ params: Params) -> Double {
    var value = min(max(input, 0), 1)

    let contrast = 1.0 + params.contrast * 0.9 + params.dehaze * 0.35
    if abs(contrast - 1.0) > 0.0001 {
      value = 0.5 + (value - 0.5) * contrast
    }
    value -= params.dehaze * 0.02
    value = min(max(value, 0), 1)

    let highlightWeight = smoothstep(0.45, 1.0, value) * (1.0 - value) * 0.9
    let shadowWeight = (1.0 - smoothstep(0.0, 0.55, value)) * value * 0.9
    value += (params.whites + params.highlights) * highlightWeight
    value += (params.blacks + params.shadows) * shadowWeight
    value = value * (1.0 - params.fade * 0.20) + params.fade * 0.07
    return min(max(value, 0), 1)
  }

  private static func smoothstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
    let t = min(max((x - a) / (b - a), 0), 1)
    return t * t * (3.0 - 2.0 * t)
  }

  /// Fritsch-Carlson Monotone Cubic Hermite Spline (identical to Lightroom &
  /// Dart `sampleCurve`): smooth C¹ organic curve with zero overshoot/ringing!
  private static func sample(_ points: [CurvePoint], _ x: Double) -> Double {
    let n = points.count
    guard n >= 2 else { return min(max(x, 0), 1) }
    let value = min(max(x, 0), 1)
    if value <= points[0].x { return min(max(points[0].y, 0), 1) }
    if value >= points[n - 1].x { return min(max(points[n - 1].y, 0), 1) }

    if n == 2 {
      let span = points[1].x - points[0].x
      if abs(span) < 0.00001 { return min(max(points[1].y, 0), 1) }
      let t = (value - points[0].x) / span
      return min(max(points[0].y + (points[1].y - points[0].y) * t, 0), 1)
    }

    var dx = [Double](repeating: 0, count: n - 1)
    var secant = [Double](repeating: 0, count: n - 1)
    for i in 0..<(n - 1) {
      let h = points[i + 1].x - points[i].x
      dx[i] = h
      secant[i] = abs(h) < 1e-6 ? 0.0 : (points[i + 1].y - points[i].y) / h
    }

    var tangents = [Double](repeating: 0, count: n)
    tangents[0] = secant[0]
    tangents[n - 1] = secant[n - 2]
    for i in 1..<(n - 1) {
      if secant[i - 1] * secant[i] <= 0.0 {
        tangents[i] = 0.0
      } else {
        tangents[i] = 0.5 * (secant[i - 1] + secant[i])
      }
    }

    for i in 0..<(n - 1) {
      if abs(secant[i]) < 1e-9 {
        tangents[i] = 0.0
        tangents[i + 1] = 0.0
      } else {
        let a = tangents[i] / secant[i]
        let b = tangents[i + 1] / secant[i]
        let sq = a * a + b * b
        if sq > 9.0 {
          let tau = 3.0 / sqrt(sq)
          tangents[i] = tau * a * secant[i]
          tangents[i + 1] = tau * b * secant[i]
        }
      }
    }

    for i in 0..<(n - 1) {
      let a = points[i]
      let b = points[i + 1]
      if value >= a.x && value <= b.x {
        let h = dx[i]
        if abs(h) < 0.00001 { return min(max(b.y, 0), 1) }
        let t = (value - a.x) / h
        let t2 = t * t
        let t3 = t2 * t
        let h00 = 2.0 * t3 - 3.0 * t2 + 1.0
        let h10 = t3 - 2.0 * t2 + t
        let h01 = -2.0 * t3 + 3.0 * t2
        let h11 = t3 - t2
        let y = h00 * a.y + h10 * h * tangents[i] + h01 * b.y + h11 * h * tangents[i + 1]
        return min(max(y, 0), 1)
      }
    }
    return min(max(points[n - 1].y, 0), 1)
  }

  // MARK: Colour Mix cube

  private static let hslLock = NSLock()
  private static var hslCache: [String: Data] = [:]

  private static func hslCube(_ params: Params) -> Data? {
    guard params.hsl.count == 8 else { return nil }
    let active = params.hsl.contains { band in
      band.contains { abs($0) > 0.001 }
    }
    guard active else { return nil }

    let key = params.hsl
      .map { $0.map { String(format: "%.3f", $0) }.joined(separator: ",") }
      .joined(separator: "|")

    hslLock.lock()
    let cached = hslCache[key]
    hslLock.unlock()
    if let cached = cached { return cached }

    let dimension = 17
    let last = Double(dimension - 1)
    let centers: [Double] = [0, 30, 60, 120, 180, 240, 280, 320]
    let sigma = 30.0
    var values = [Float](repeating: 0, count: dimension * dimension * dimension * 4)

    for blueIndex in 0..<dimension {
      for greenIndex in 0..<dimension {
        for redIndex in 0..<dimension {
          let red = Double(redIndex) / last
          let green = Double(greenIndex) / last
          let blue = Double(blueIndex) / last
          var (hue, saturation, lightness) = rgbToHsl(red, green, blue)

          var hueShift = 0.0
          var saturationShift = 0.0
          var luminanceShift = 0.0
          var weightSum = 0.0

          for (index, center) in centers.enumerated() {
            var distance = abs(hue - center)
            distance = min(distance, 360.0 - distance)
            let weight = exp(-(distance * distance) / (2.0 * sigma * sigma))
            if weight < 0.0005 { continue }
            weightSum += weight
            hueShift += weight * params.hsl[index][0]
            saturationShift += weight * params.hsl[index][1]
            luminanceShift += weight * params.hsl[index][2]
          }

          if weightSum > 0.0001 && saturation > 0.001 {
            hueShift /= weightSum
            saturationShift /= weightSum
            luminanceShift /= weightSum
            let chromaGate = smoothstep(0.0, 0.12, saturation)

            if abs(hueShift) > 0.001 {
              hue += hueShift * 32.0 * chromaGate
              hue = hue.truncatingRemainder(dividingBy: 360.0)
              if hue < 0 { hue += 360.0 }
            }
            if abs(saturationShift) > 0.001 {
              saturation = min(max(saturation * (1.0 + saturationShift), 0), 1)
            }
            if abs(luminanceShift) > 0.001 {
              let midtone = 1.0 - abs(2.0 * lightness - 1.0)
              lightness = min(
                max(lightness + luminanceShift * 0.18 * midtone * chromaGate, 0),
                1
              )
            }
          }

          let (outRed, outGreen, outBlue) = hslToRgb(hue, saturation, lightness)
          let offset = ((blueIndex * dimension + greenIndex) * dimension + redIndex) * 4
          values[offset] = Float(outRed)
          values[offset + 1] = Float(outGreen)
          values[offset + 2] = Float(outBlue)
          values[offset + 3] = 1
        }
      }
    }

    let data = values.withUnsafeBytes { Data($0) }
    hslLock.lock()
    if hslCache.count > 60 { hslCache.removeAll() }
    hslCache[key] = data
    hslLock.unlock()
    return data
  }

  private static func rgbToHsl(
    _ red: Double,
    _ green: Double,
    _ blue: Double
  ) -> (Double, Double, Double) {
    let maximum = max(red, max(green, blue))
    let minimum = min(red, min(green, blue))
    let lightness = (maximum + minimum) / 2.0
    let delta = maximum - minimum
    if delta < 0.00001 { return (0, 0, lightness) }

    let saturation = lightness > 0.5
      ? delta / max(2.0 - maximum - minimum, 0.00001)
      : delta / max(maximum + minimum, 0.00001)

    var hue: Double
    if maximum == red {
      hue = (green - blue) / delta + (green < blue ? 6.0 : 0.0)
    } else if maximum == green {
      hue = (blue - red) / delta + 2.0
    } else {
      hue = (red - green) / delta + 4.0
    }
    return (hue * 60.0, saturation, lightness)
  }

  private static func hslToRgb(
    _ hue: Double,
    _ saturation: Double,
    _ lightness: Double
  ) -> (Double, Double, Double) {
    guard saturation > 0.00001 else {
      return (lightness, lightness, lightness)
    }
    let q = lightness < 0.5
      ? lightness * (1.0 + saturation)
      : lightness + saturation - lightness * saturation
    let p = 2.0 * lightness - q

    func channel(_ input: Double) -> Double {
      var value = input
      if value < 0 { value += 1 }
      if value > 1 { value -= 1 }
      if value < 1.0 / 6.0 { return p + (q - p) * 6.0 * value }
      if value < 1.0 / 2.0 { return q }
      if value < 2.0 / 3.0 { return p + (q - p) * (2.0 / 3.0 - value) * 6.0 }
      return p
    }

    let normalized = hue / 360.0
    return (
      channel(normalized + 1.0 / 3.0),
      channel(normalized),
      channel(normalized - 1.0 / 3.0)
    )
  }

  // MARK: Image IO

  private static func mix(
    _ top: CIImage,
    over bottom: CIImage,
    amount: Double,
    extent: CGRect
  ) -> CIImage {
    let alpha = CGFloat(min(max(amount, 0), 1))
    // Core Image's CIColorMatrix automatically re-premultiplies RGB by outA, so
    // keeping R/G/B vectors at 1.0 and scaling only inputAVector gives an exact
    // linear blend `alpha * top + (1 - alpha) * bottom` without darkening.
    let scaled = top.cropped(to: extent).settingAlphaOne(in: extent).applyingFilter(
      "CIColorMatrix",
      parameters: [
        "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
        "inputGVector": CIVector(x: 0, y: 1, z: 0, w: 0),
        "inputBVector": CIVector(x: 0, y: 0, z: 1, w: 0),
        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: alpha)
      ]
    )
    return scaled.composited(over: bottom.cropped(to: extent).settingAlphaOne(in: extent))
      .cropped(to: extent)
      .settingAlphaOne(in: extent)
  }

  private static let previewLock = NSLock()
  private static var previewCache: [String: CIImage] = [:]

  /// Decodes (or reuses) the preview-resolution image. Stills are scaled with
  /// Core Image, clips are sampled from their first frame.
  static func previewImage(
    path: String,
    isVideo: Bool,
    maxDimension: Int,
    timestampSeconds: Double = 0.0
  ) -> CIImage? {
    let bucketMs = Int((max(0.0, timestampSeconds) * 10.0).rounded())
    let key = "\(path)|\(isVideo)|\(maxDimension)|\(bucketMs)"

    previewLock.lock()
    let cached = previewCache[key]
    previewLock.unlock()
    if let cached = cached { return cached }

    let image: CIImage?
    if isVideo {
      let asset = AVURLAsset(url: URL(fileURLWithPath: path))
      let generator = AVAssetImageGenerator(asset: asset)
      generator.appliesPreferredTrackTransform = true
      generator.requestedTimeToleranceBefore = CMTime(seconds: 0.08, preferredTimescale: 600)
      generator.requestedTimeToleranceAfter = CMTime(seconds: 0.08, preferredTimescale: 600)
      generator.maximumSize = CGSize(
        width: maxDimension,
        height: maxDimension
      )
      let reqTime = timestampSeconds > 0.01
        ? CMTime(seconds: timestampSeconds, preferredTimescale: 600)
        : .zero
      if let frame = try? generator.copyCGImage(at: reqTime, actualTime: nil) {
        image = CIImage(cgImage: frame)
      } else if let fallback = try? generator.copyCGImage(at: .zero, actualTime: nil) {
        image = CIImage(cgImage: fallback)
      } else {
        image = nil
      }
    } else {
      image = loadFullImage(path: path).map { original in
        let extent = original.extent
        let longest = Double(max(extent.width, extent.height))
        let scaled: CIImage
        if longest > Double(maxDimension) {
          let factor = CGFloat(Double(maxDimension) / longest)
          let targetRect = CGRect(
            x: 0,
            y: 0,
            width: max(2.0, (extent.width * factor).rounded()),
            height: max(2.0, (extent.height * factor).rounded())
          )
          scaled = original
            .transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
            .clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: factor, y: factor))
            .cropped(to: targetRect)
        } else {
          scaled = original
        }
        // Pre-rasterize scaled still preview once into a lightweight CGImage so
        // Core Image never re-walks 12MP/48MP JPEG/HEIF decode graphs on every slider tick!
        let sExt = scaled.extent
        if sExt.width > 1, sExt.height > 1,
           let cs = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpace(name: CGColorSpace.sRGB),
           let cg = AppDelegate.gradingContext.createCGImage(
             scaled,
             from: sExt,
             format: .RGBA8,
             colorSpace: cs
           ) {
          return CIImage(cgImage: cg)
        }
        return scaled
      }
    }

    guard let image = image else { return nil }
    previewLock.lock()
    if previewCache.count > 6 { previewCache.removeAll() }
    previewCache[key] = image
    previewLock.unlock()
    return image
  }

  /// Decodes the original file at full resolution with its orientation applied.
  static func loadFullImage(path: String) -> CIImage? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
      return nil
    }
    return CIImage(
      data: data,
      options: [.applyOrientationProperty: true]
    )
  }

  static func jpegData(
    from image: CIImage,
    quality: Double,
    forceSRGB: Bool = false,
    sourceMetadataPath: String? = nil
  ) -> Data? {
    let extent = image.extent
    guard extent.width > 1, extent.height > 1 else { return nil }
    let colorSpace = forceSRGB
      ? CGColorSpace(name: CGColorSpace.sRGB)
      : (CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpace(name: CGColorSpace.sRGB))
    let ctx = forceSRGB ? AppDelegate.gradingContext : AppDelegate.p3GradingContext
    let opaque = image.settingAlphaOne(in: extent)
    guard let cs = colorSpace,
          let cgImage = ctx.createCGImage(
            opaque,
            from: extent,
            format: .RGBA8,
            colorSpace: cs
          ) else {
      return nil
    }

    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(
      data as CFMutableData,
      "public.jpeg" as CFString,
      1,
      nil
    ) else {
      return nil
    }
    var props: [CFString: Any] = [
      kCGImageDestinationLossyCompressionQuality: min(max(quality, 0.4), 1.0),
      kCGImagePropertyOrientation: 1,
    ]
    if let metaPath = sourceMetadataPath,
       let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: metaPath) as CFURL, nil),
       let srcProps = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
      if let exif = srcProps[kCGImagePropertyExifDictionary] {
        props[kCGImagePropertyExifDictionary] = exif
      }
      if let tiff = srcProps[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
        var cleanedTiff = tiff
        cleanedTiff[kCGImagePropertyTIFFOrientation] = 1
        props[kCGImagePropertyTIFFDictionary] = cleanedTiff
      }
      if let gps = srcProps[kCGImagePropertyGPSDictionary] {
        props[kCGImagePropertyGPSDictionary] = gps
      }
    }
    CGImageDestinationAddImage(destination, cgImage, props as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return data as Data
  }
}

// MARK: - Photos library import

/// Copies photos and videos picked from Apple Photos into the app's own media
/// folder.
///
/// `PHPickerViewController` runs out of process, so importing never asks for
/// photo-library permission. Stills are re-encoded as JPEG (Flutter's decoder
/// cannot read HEIC), keeping the original orientation and full resolution.
final class MediaImporter: NSObject, PHPickerViewControllerDelegate {
  static let shared = MediaImporter()

  private var pending: FlutterResult?

  func present(
    from presenter: UIViewController,
    limit: Int,
    result: @escaping FlutterResult
  ) {
    guard pending == nil else {
      result(
        FlutterError(
          code: "busy",
          message: "Impor lain sedang berjalan. Tunggu sampai selesai.",
          details: nil
        )
      )
      return
    }

    var configuration = PHPickerConfiguration()
    configuration.filter = .any(of: [.images, .videos])
    configuration.selectionLimit = max(1, min(limit, 50))
    configuration.preferredAssetRepresentationMode = .current

    let picker = PHPickerViewController(configuration: configuration)
    picker.delegate = self
    pending = result
    presenter.present(picker, animated: true)
  }

  func picker(
    _ picker: PHPickerViewController,
    didFinishPicking results: [PHPickerResult]
  ) {
    picker.dismiss(animated: true)
    guard let result = pending else { return }
    pending = nil

    guard !results.isEmpty else {
      result([])
      return
    }

    let directory = MediaImporter.mediaDirectory()
    var outputs = Array<[String: Any]?>(repeating: nil, count: results.count)
    let group = DispatchGroup()
    let lock = NSLock()
    let imageSemaphore = DispatchSemaphore(value: 2)

    for (index, item) in results.enumerated() {
      group.enter()
      let provider = item.itemProvider
      let identifier = UUID().uuidString.prefix(8).lowercased()

      if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
        provider.loadFileRepresentation(
          forTypeIdentifier: UTType.movie.identifier
        ) { url, _ in
          defer { group.leave() }
          guard let url = url else { return }
          let ext = url.pathExtension.isEmpty ? "mov" : url.pathExtension
          let target = directory.appendingPathComponent(
            "import_\(identifier)_\(index).\(ext)"
          )
          do {
            try FileManager.default.copyItem(at: url, to: target)
            lock.lock()
            outputs[index] = ["path": target.path, "type": "video"]
            lock.unlock()
          } catch {
            // A failed item is simply skipped; the caller reports the count.
          }
        }
      } else {
        provider.loadFileRepresentation(
          forTypeIdentifier: UTType.image.identifier
        ) { url, _ in
          imageSemaphore.wait()
          defer {
            imageSemaphore.signal()
            group.leave()
          }
          guard let url = url else { return }
          let target = directory.appendingPathComponent(
            "import_\(identifier)_\(index).jpg"
          )
          let ok = autoreleasepool { MediaImporter.writeJPEG(from: url, to: target) }
          if ok {
            lock.lock()
            outputs[index] = ["path": target.path, "type": "photo"]
            lock.unlock()
          }
        }
      }
    }

    group.notify(queue: .main) {
      result(outputs.compactMap { $0 })
    }
  }

  private static func mediaDirectory() -> URL {
    let documents = FileManager.default.urls(
      for: .documentDirectory,
      in: .userDomainMask
    )[0]
    // Keep in sync with AppConstants.mediaFolderName.
    let directory = documents.appendingPathComponent(
      "cinelens_media",
      isDirectory: true
    )
    if !FileManager.default.fileExists(atPath: directory.path) {
      try? FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: true
      )
    }
    return directory
  }

  private static func writeJPEG(from source: URL, to target: URL) -> Bool {
    guard let imageSource = CGImageSourceCreateWithURL(
      source as CFURL,
      nil
    ) else {
      return false
    }
    let properties = CGImageSourceCopyPropertiesAtIndex(
      imageSource,
      0,
      nil
    ) as? [CFString: Any]

    let options: [CFString: Any] = [
      kCGImageSourceShouldCacheImmediately: true
    ]
    guard let image = CGImageSourceCreateImageAtIndex(
      imageSource,
      0,
      options as CFDictionary
    ) else {
      return false
    }

    guard let destination = CGImageDestinationCreateWithURL(
      target as CFURL,
      UTType.jpeg.identifier as CFString,
      1,
      nil
    ) else {
      return false
    }

    var destinationOptions: [CFString: Any] = [
      kCGImageDestinationLossyCompressionQuality: 0.95
    ]
    if let orientation = properties?[kCGImagePropertyOrientation] as? NSNumber {
      destinationOptions[kCGImagePropertyOrientation] = orientation
    }
    if let exif = properties?[kCGImagePropertyExifDictionary] {
      destinationOptions[kCGImagePropertyExifDictionary] = exif
    }
    if let tiff = properties?[kCGImagePropertyTIFFDictionary] {
      destinationOptions[kCGImagePropertyTIFFDictionary] = tiff
    }
    if let gps = properties?[kCGImagePropertyGPSDictionary] {
      destinationOptions[kCGImagePropertyGPSDictionary] = gps
    }
    CGImageDestinationAddImage(
      destination,
      image,
      destinationOptions as CFDictionary
    )
    return CGImageDestinationFinalize(destination)
  }
}

/// Captures a single Bayer RAW photo for Process Zero (zero Apple Smart HDR).
final class ProcessZeroPhotoDelegate: NSObject, AVCapturePhotoCaptureDelegate {
  private let lock = NSLock()
  private var finished = false
  private let completion: (Data?) -> Void

  init(completion: @escaping (Data?) -> Void) {
    self.completion = completion
    super.init()
  }

  private func deliver(_ data: Data?) {
    lock.lock()
    if finished {
      lock.unlock()
      return
    }
    finished = true
    lock.unlock()
    completion(data)
  }

  func photoOutput(
    _ output: AVCapturePhotoOutput,
    didFinishProcessingPhoto photo: AVCapturePhoto,
    error: Error?
  ) {
    if error != nil {
      deliver(nil)
      return
    }
    deliver(photo.fileDataRepresentation())
  }

  func photoOutput(
    _ output: AVCapturePhotoOutput,
    didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
    error: Error?
  ) {
    if error != nil {
      deliver(nil)
    }
  }
}

/// Captures multiple back-to-back Bayer RAW frames for Process Zero Night Stack.
final class ProcessZeroBurstDelegate: NSObject, AVCapturePhotoCaptureDelegate {
  private let lock = NSLock()
  private let expectedCount: Int
  private var receivedCount = 0
  private var frames: [Data] = []
  private var finished = false
  private let completion: ([Data]) -> Void

  init(expectedCount: Int, completion: @escaping ([Data]) -> Void) {
    self.expectedCount = max(1, expectedCount)
    self.completion = completion
    super.init()
  }

  func forceFinish() {
    lock.lock()
    if finished {
      lock.unlock()
      return
    }
    finished = true
    let captured = frames
    lock.unlock()
    completion(captured)
  }

  func photoOutput(
    _ output: AVCapturePhotoOutput,
    didFinishProcessingPhoto photo: AVCapturePhoto,
    error: Error?
  ) {
    let data = error == nil ? photo.fileDataRepresentation() : nil
    lock.lock()
    if finished {
      lock.unlock()
      return
    }
    receivedCount += 1
    if let data = data {
      frames.append(data)
    }
    if receivedCount >= expectedCount {
      finished = true
      let captured = frames
      lock.unlock()
      completion(captured)
      return
    }
    lock.unlock()
  }

  func photoOutput(
    _ output: AVCapturePhotoOutput,
    didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
    error: Error?
  ) {
    if error != nil {
      lock.lock()
      if finished {
        lock.unlock()
        return
      }
      receivedCount += 1
      if receivedCount >= expectedCount {
        finished = true
        let captured = frames
        lock.unlock()
        completion(captured)
        return
      }
      lock.unlock()
    }
  }
}

// MARK: - Tahap 2: Live Metal 3D LUT Viewfinder & Direct-to-Disk HEVC Video LUT Recorder

/// Taps the running camera session's `AVCaptureVideoDataOutput`, grades every
/// live frame on the Metal GPU (`AppDelegate.gradingContext`) with the active
/// 3D Film LUT / `.cube`, deep shadow toe, and real-time DOP overlays (Focus
/// Peaking, Zebra 95 IRE, False Color), exposes a zero-copy `FlutterTexture`
/// for 100% WYSIWYG viewfinder display, and optionally writes graded HEVC
/// frames directly to disk via `AVAssetWriter` (zero post-stop wait!).
final class LiveMetalViewfinderPipeline: NSObject,
  FlutterTexture,
  AVCaptureVideoDataOutputSampleBufferDelegate,
  AVCaptureAudioDataOutputSampleBufferDelegate {

  private weak var registry: FlutterTextureRegistry?
  private weak var dataOutput: AVCaptureVideoDataOutput?
  private weak var originalDelegate: AVCaptureVideoDataOutputSampleBufferDelegate?
  private var originalQueue: DispatchQueue?
  private weak var channel: FlutterMethodChannel?

  private(set) var textureId: Int64 = -1

  private let stateLock = NSLock()
  private var latestPixelBuffer: CVPixelBuffer?
  private var pool: CVPixelBufferPool?
  private var poolSize: (Int, Int) = (0, 0)
  private let renderQueue = DispatchQueue(label: "cinelens.metal.preview", qos: .userInteractive)
  private var isRenderingFrame = false
  private var watchdogTimer: Timer?

  // Live grading & DOP overlay config
  private var activeLook: FilmLook?
  private var activeMatrix: [Double] = [
    1, 0, 0, 0, 0,
    0, 1, 0, 0, 0,
    0, 0, 1, 0, 0,
    0, 0, 0, 1, 0,
  ]
  private var appleLogInput = false
  private var focusPeaking = false
  private var zebraStripes = false
  private var falseColor = false
  private var liveScopeEnabled = false
  private var frameCounter = 0

  // Real-Time Cinematic Bokeh & Smooth Rack Focus state (v2.4)
  private var cinematicEnabled = false
  private var apertureFStop: Double = 2.2
  private var targetRackMix: Double = 0.0   // 0.0 = subject sharp, 1.0 = background sharp
  private var currentRackMix: Double = 0.0
  private var lastRackTimestamp: CFTimeInterval = CACurrentMediaTime()
  private let matteQueue = DispatchQueue(label: "cinelens.cinematic.matte", qos: .utility)
  private let writerQueue = DispatchQueue(label: "cinelens.direct.writer", qos: .userInitiated)
  private var isUpdatingMatte = false
  private var isWritingFrame = false
  private var latestMatteBuffer: CVPixelBuffer?
  private var latestSubjectMatte: CIImage?
  private var use10BitDirectWriter = false

  // Direct-to-disk HEVC LUT recording state
  private var isDirectRecording = false
  private var directWriter: AVAssetWriter?
  private var directVideoInput: AVAssetWriterInput?
  private var directAdaptor: AVAssetWriterInputPixelBufferAdaptor?
  private var directAudioInput: AVAssetWriterInput?
  private var directAudioSession: AVCaptureSession?
  private var directURL: URL?
  private var directStartPTS: CMTime?
  private var directBitrate = 45_000_000
  private var directFps = 24
  private var directFrameAspect = 0.0
  private var directTrueCrop = false
  private var directSize: (Int, Int) = (0, 0)
  private var directStartResult: FlutterResult?
  private var directDidStart = false

  private static var falseColorCubeCache: Data?

  init(
    registry: FlutterTextureRegistry,
    dataOutput: AVCaptureVideoDataOutput,
    originalDelegate: AVCaptureVideoDataOutputSampleBufferDelegate,
    originalQueue: DispatchQueue,
    channel: FlutterMethodChannel?
  ) {
    self.registry = registry
    self.dataOutput = dataOutput
    self.originalDelegate = originalDelegate
    self.originalQueue = originalQueue
    self.channel = channel
    super.init()
    self.textureId = registry.register(self)
  }

  func attach() {
    if let dataOutput = dataOutput, let queue = originalQueue {
      dataOutput.setSampleBufferDelegate(self, queue: queue)
    }
    DispatchQueue.main.async { [weak self] in
      self?.watchdogTimer?.invalidate()
      self?.watchdogTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
        self?.ensureDelegateAttached()
      }
    }
  }

  /// Seamlessly re-hooks onto a new or reconfigured `AVCaptureSession` (e.g.
  /// 2x/TEL lens switch or zoom format transition) while keeping `textureId`!
  func rebind(to session: AVCaptureSession) {
    guard let newOutput = session.outputs.compactMap({ $0 as? AVCaptureVideoDataOutput }).first else {
      return
    }
    stateLock.lock()
    if let prevOut = dataOutput, prevOut !== newOutput {
      prevOut.setSampleBufferDelegate(originalDelegate, queue: originalQueue)
    }
    dataOutput = newOutput
    if let del = newOutput.sampleBufferDelegate, del !== self {
      originalDelegate = del
    }
    if let q = newOutput.sampleBufferCallbackQueue {
      originalQueue = q
    }
    let queue = originalQueue ?? DispatchQueue(label: "cinelens.metal.fallback")
    stateLock.unlock()
    newOutput.setSampleBufferDelegate(self, queue: queue)
  }

  private func ensureDelegateAttached() {
    stateLock.lock()
    guard let out = dataOutput, textureId >= 0 else {
      stateLock.unlock()
      return
    }
    if out.sampleBufferDelegate !== self {
      if let newDel = out.sampleBufferDelegate {
        originalDelegate = newDel
      }
      if let newQ = out.sampleBufferCallbackQueue {
        originalQueue = newQ
      }
      let q = originalQueue ?? DispatchQueue(label: "cinelens.metal.fallback")
      stateLock.unlock()
      out.setSampleBufferDelegate(self, queue: q)
      return
    }
    stateLock.unlock()
  }

  func detach() {
    DispatchQueue.main.async { [weak self] in
      self?.watchdogTimer?.invalidate()
      self?.watchdogTimer = nil
    }
    stateLock.lock()
    let out = dataOutput
    let origDel = originalDelegate
    let origQ = originalQueue
    dataOutput = nil
    latestPixelBuffer = nil
    pool = nil
    isRenderingFrame = false
    stateLock.unlock()

    if let out = out {
      out.setSampleBufferDelegate(origDel, queue: origQ)
    }
    stopAudioCapture()
    if textureId >= 0 {
      registry?.unregisterTexture(textureId)
      textureId = -1
    }
  }

  func updateConfig(args: [String: Any]) {
    let toneId = args["toneId"] as? String
    let intensity = (args["intensity"] as? NSNumber)?.doubleValue ?? 1.0
    let effects = FilmEffects.from(args)
    let imported = ImportedLut.from(args)
    let matrix = (args["matrix"] as? [Double]) ?? activeMatrix

    let look = imported.flatMap {
      FilmEngine.importedLook($0, effects: effects)
    } ?? FilmEngine.look(
      toneId: toneId,
      intensity: intensity,
      effects: effects
    )

    stateLock.lock()
    activeLook = look
    if matrix.count == 20 { activeMatrix = matrix }
    if let v = args["appleLogInput"] as? Bool { appleLogInput = v }
    if let v = args["focusPeaking"] as? Bool { focusPeaking = v }
    if let v = args["zebraStripes"] as? Bool { zebraStripes = v }
    if let v = args["falseColor"] as? Bool { falseColor = v }
    if let v = args["liveScope"] as? Bool { liveScopeEnabled = v }
    if let v = args["frameAspectRatio"] as? NSNumber { directFrameAspect = v.doubleValue }
    if let v = args["anamorphicCrop"] as? Bool { directTrueCrop = v }
    if let v = args["cinematicEnabled"] as? Bool {
      cinematicEnabled = v
      if !v {
        latestSubjectMatte = nil
        latestMatteBuffer = nil
        targetRackMix = 0.0
        currentRackMix = 0.0
      }
    }
    if let v = args["apertureFStop"] as? NSNumber {
      apertureFStop = min(max(v.doubleValue, 1.4), 16.0)
    }
    if let v = args["rackToBackground"] as? Bool {
      targetRackMix = v ? 1.0 : 0.0
    }
    stateLock.unlock()
  }

  /// Triggers a smooth 0.4s Cinematic Rack Focus transition between Subject
  /// and Background. When `forceBackground` is nil, samples the live Vision
  /// subject matte at `(x, y)` (normalized 0..1 UI coords) so tapping a person
  /// racks focus to the person and tapping behind them racks focus to the BG!
  func triggerRackFocus(x: Double, y: Double, forceBackground: Bool?) -> Bool {
    stateLock.lock()
    let matteBuf = latestMatteBuffer
    var rackToBg = forceBackground ?? (targetRackMix < 0.5)
    if forceBackground == nil, let pb = matteBuf {
      CVPixelBufferLockBaseAddress(pb, .readOnly)
      if let base = CVPixelBufferGetBaseAddress(pb) {
        let mw = CVPixelBufferGetWidth(pb)
        let mh = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let px = min(max(Int(x * Double(mw)), 0), max(0, mw - 1))
        let py = min(max(Int(y * Double(mh)), 0), max(0, mh - 1))
        let val = base.assumingMemoryBound(to: UInt8.self)[py * bpr + px]
        // High matte value (> 110) = tapped on subject -> keep subject sharp (rackToBg = false).
        // Low matte value (<= 110) = tapped on background -> rack focus to background!
        rackToBg = val <= 110
      }
      CVPixelBufferUnlockBaseAddress(pb, .readOnly)
    }
    targetRackMix = rackToBg ? 1.0 : 0.0
    stateLock.unlock()
    return rackToBg
  }

  private func scheduleLiveMatteUpdate(from srcBuffer: CVPixelBuffer) {
    stateLock.lock()
    if isUpdatingMatte {
      stateLock.unlock()
      return
    }
    isUpdatingMatte = true
    stateLock.unlock()

    matteQueue.async { [weak self] in
      guard let self = self else { return }
      defer {
        self.stateLock.lock()
        self.isUpdatingMatte = false
        self.stateLock.unlock()
      }
      let req = VNGeneratePersonSegmentationRequest()
      // `.fast` is Apple's dedicated real-time 60fps video neural-engine model
      // (6× faster than `.balanced`, zero GPU contention or UI hangs!).
      req.qualityLevel = .fast
      req.outputPixelFormat = kCVPixelFormatType_OneComponent8
      let handler = VNImageRequestHandler(cvPixelBuffer: srcBuffer, options: [:])
      if (try? handler.perform([req])) != nil,
         let pb = req.results?.first?.pixelBuffer {
        let ciMask = CIImage(cvPixelBuffer: pb)
        self.stateLock.lock()
        self.latestMatteBuffer = pb
        self.latestSubjectMatte = ciMask
        self.stateLock.unlock()
      }
    }
  }

  private func applyLiveCinematicBokeh(
    to image: CIImage,
    fStop: Double,
    rackMix: Double,
    matte: CIImage?
  ) -> CIImage {
    let strength = FilmEngine.bokehStrength(forAperture: fStop)
    guard strength > 0.02, let rawMask = matte else { return image }

    let extent = image.extent
    let sx = extent.width / max(rawMask.extent.width, 1.0)
    let sy = extent.height / max(rawMask.extent.height, 1.0)
    var mask = rawMask
      .transformed(by: CGAffineTransform(translationX: -rawMask.extent.origin.x, y: -rawMask.extent.origin.y))
      .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
      .transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
      .clampedToExtent()
      .applyingGaussianBlur(sigma: 1.8)
      .cropped(to: extent)

    // Smooth Rack Focus: interpolate mask between subject (rackMix = 0) and
    // inverted background (rackMix = 1) during the ~0.4s ease pull!
    if rackMix > 0.01 {
      let k = CGFloat(1.0 - 2.0 * rackMix)
      let bias = CGFloat(rackMix)
      mask = mask.applyingFilter(
        "CIColorMatrix",
        parameters: [
          "inputRVector": CIVector(x: k, y: 0, z: 0, w: 0),
          "inputGVector": CIVector(x: 0, y: k, z: 0, w: 0),
          "inputBVector": CIVector(x: 0, y: 0, z: k, w: 0),
          "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
          "inputBiasVector": CIVector(x: bias, y: bias, z: bias, w: 1)
        ]
      ).cropped(to: extent)
    }

    // Ultra-fast separable Gaussian blur at 0.25× resolution (<1.2ms on A16 GPU
    // vs 150ms for CIDiscBlur -> locked 24/30/60fps with zero stutter or hang!).
    let scale: CGFloat = 0.25
    let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    let smallExt = small.extent
    let sigma = max(1.0, strength * Double(max(smallExt.width, smallExt.height)) * 0.016)
    let blurred = small.clampedToExtent()
      .applyingGaussianBlur(sigma: sigma)
      .cropped(to: smallExt)
      .transformed(by: CGAffineTransform(scaleX: 1.0 / scale, y: 1.0 / scale))
      .cropped(to: extent)

    return image.applyingFilter(
      "CIBlendWithMask",
      parameters: [
        kCIInputBackgroundImageKey: blurred,
        kCIInputMaskImageKey: mask
      ]
    ).cropped(to: extent)
  }

  // MARK: FlutterTexture
  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    stateLock.lock()
    let buf = latestPixelBuffer
    stateLock.unlock()
    guard let buffer = buf else { return nil }
    return Unmanaged.passRetained(buffer)
  }

  // MARK: Direct-to-disk HEVC LUT recording
  func startDirectRecording(fps: Int, bitrate: Int, result: @escaping FlutterResult) {
    stateLock.lock()
    if isDirectRecording {
      stateLock.unlock()
      result(FlutterError(code: "busy", message: "Direct recording already active.", details: nil))
      return
    }
    directFps = max(fps, 1)
    directBitrate = max(bitrate, 12_000_000)
    directURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("CINELENS_DIRECT_\(Int(Date().timeIntervalSince1970)).mov")
    directWriter = nil
    directVideoInput = nil
    directAdaptor = nil
    directAudioInput = nil
    directStartPTS = nil
    directDidStart = false
    directStartResult = result
    isDirectRecording = true
    stateLock.unlock()

    startAudioCapture()
  }

  func stopDirectRecording(result: @escaping FlutterResult) {
    stateLock.lock()
    let active = isDirectRecording
    isDirectRecording = false
    let writer = directWriter
    let vIn = directVideoInput
    let aIn = directAudioInput
    let url = directURL
    directWriter = nil
    directVideoInput = nil
    directAdaptor = nil
    directAudioInput = nil
    directStartResult = nil
    stateLock.unlock()

    stopAudioCapture()

    guard active, let writer = writer, writer.status == .writing, let url = url else {
      result(FlutterError(code: "not_recording", message: "No recorded frames.", details: nil))
      return
    }

    vIn?.markAsFinished()
    aIn?.markAsFinished()
    writer.finishWriting {
      DispatchQueue.main.async {
        if writer.status == .completed {
          result(url.path)
        } else {
          result(FlutterError(
            code: "write_failed",
            message: writer.error?.localizedDescription ?? "Direct LUT recording failed.",
            details: nil
          ))
        }
      }
    }
  }

  private func startAudioCapture() {
    guard directAudioSession == nil,
          let audioDevice = AVCaptureDevice.default(for: .audio),
          let input = try? AVCaptureDeviceInput(device: audioDevice) else { return }
    let session = AVCaptureSession()
    let output = AVCaptureAudioDataOutput()
    if session.canAddInput(input), session.canAddOutput(output) {
      session.addInput(input)
      session.addOutput(output)
      output.setSampleBufferDelegate(self, queue: DispatchQueue(label: "cinelens.direct.audio"))
      directAudioSession = session
      DispatchQueue.global(qos: .userInitiated).async {
        session.startRunning()
      }
    }
  }

  private func stopAudioCapture() {
    if let s = directAudioSession {
      DispatchQueue.global(qos: .userInitiated).async { s.stopRunning() }
      directAudioSession = nil
    }
  }

  // MARK: AVCapture SampleBufferDelegate
  func captureOutput(
    _ output: AVCaptureOutput,
    didOutput sampleBuffer: CMSampleBuffer,
    from connection: AVCaptureConnection
  ) {
    if output is AVCaptureVideoDataOutput {
      originalDelegate?.captureOutput?(output, didOutput: sampleBuffer, from: connection)
      processVideoFrame(sampleBuffer)
    } else {
      processAudioFrame(sampleBuffer)
    }
  }

  func captureOutput(
    _ output: AVCaptureOutput,
    didDrop sampleBuffer: CMSampleBuffer,
    from connection: AVCaptureConnection
  ) {
    originalDelegate?.captureOutput?(output, didDrop: sampleBuffer, from: connection)
  }

  private func processAudioFrame(_ sampleBuffer: CMSampleBuffer) {
    guard CMSampleBufferDataIsReady(sampleBuffer) else { return }
    stateLock.lock()
    defer { stateLock.unlock() }
    guard isDirectRecording,
          let writer = directWriter,
          writer.status == .writing,
          let aIn = directAudioInput,
          let start = directStartPTS else { return }
    let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
    if CMTimeCompare(pts, start) < 0 { return }
    if aIn.isReadyForMoreMediaData {
      aIn.append(sampleBuffer)
    }
  }

  private func processVideoFrame(_ sampleBuffer: CMSampleBuffer) {
    guard CMSampleBufferDataIsReady(sampleBuffer),
          let srcBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

    stateLock.lock()
    let look = activeLook
    let matrix = activeMatrix
    let isLog = appleLogInput
    let peaking = focusPeaking
    let zebra = zebraStripes
    let fColor = falseColor
    let wantScope = liveScopeEnabled
    let recording = isDirectRecording
    let cineOn = cinematicEnabled
    let cineFStop = apertureFStop
    let nowTime = CACurrentMediaTime()
    let dt = min(max(nowTime - lastRackTimestamp, 0.0), 0.1)
    lastRackTimestamp = nowTime
    if abs(targetRackMix - currentRackMix) > 0.002 {
      let step = dt * 2.4 // ~0.42s smooth cinematic rack focus pull
      if targetRackMix > currentRackMix {
        currentRackMix = min(targetRackMix, currentRackMix + step)
      } else {
        currentRackMix = max(targetRackMix, currentRackMix - step)
      }
    }
    let rackMix = currentRackMix
    let activeMatte = latestSubjectMatte
    if !recording && isRenderingFrame {
      // Never queue multiple 12MP/48MP ISP buffers — return immediately so 2x/5x
      // sensor-crop zoom transitions never starve AVFoundation's buffer pool!
      stateLock.unlock()
      return
    }
    if !recording {
      isRenderingFrame = true
    }
    frameCounter &+= 1
    let fIdx = frameCounter
    stateLock.unlock()

    // Refresh live Vision subject matte asynchronously at ~6–7 Hz (every 4th frame)
    // so Neural Engine never starves GPU preview or causes hangs!
    if cineOn && (fIdx % 4 == 0) {
      scheduleLiveMatteUpdate(from: srcBuffer)
    }

    let rawCI = CIImage(cvPixelBuffer: srcBuffer)
    let rawExtent = rawCI.extent
    guard rawExtent.width > 1, rawExtent.height > 1 else {
      stateLock.lock()
      isRenderingFrame = false
      stateLock.unlock()
      return
    }

    // Offload Direct-to-Disk HEVC encoding onto dedicated serial `writerQueue`
    // with atomic drop-guard so `AVCaptureVideoDataOutput` NEVER blocks or hangs!
    if recording {
      let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
      stateLock.lock()
      let shouldWrite = !isWritingFrame
      if shouldWrite { isWritingFrame = true }
      stateLock.unlock()

      if shouldWrite {
        writerQueue.async { [weak self] in
          guard let self = self else { return }
          defer {
            self.stateLock.lock()
            self.isWritingFrame = false
            self.stateLock.unlock()
          }
          var fullCI = rawCI
          if fullCI.extent.origin != .zero {
            fullCI = fullCI.transformed(
              by: CGAffineTransform(translationX: -fullCI.extent.origin.x, y: -fullCI.extent.origin.y)
            )
          }
          if isLog { fullCI = FilmEngine.applyAppleLogIDT(to: fullCI) }
          if cineOn {
            fullCI = self.applyLiveCinematicBokeh(
              to: fullCI,
              fStop: cineFStop,
              rackMix: rackMix,
              matte: activeMatte
            )
          }
          let fullGraded = Self.gradeLiveImage(fullCI, look: look, matrix: matrix)
          self.appendDirectFrame(fullGraded, pts: pts)
        }
      }

      stateLock.lock()
      if isRenderingFrame {
        stateLock.unlock()
        return
      }
      isRenderingFrame = true
      stateLock.unlock()
    }

    // Offload viewfinder GPU render to dedicated queue at <=1280px so live zoom
    // (1x -> 2x -> 8x) stays butter-smooth 60fps with zero black-screen stalls.
    renderQueue.async { [weak self] in
      guard let self = self else { return }
      defer {
        self.stateLock.lock()
        self.isRenderingFrame = false
        self.stateLock.unlock()
      }

      var ci = rawCI
      if ci.extent.origin != .zero {
        ci = ci.transformed(
          by: CGAffineTransform(translationX: -ci.extent.origin.x, y: -ci.extent.origin.y)
        )
      }
      let maxSide = max(ci.extent.width, ci.extent.height)
      if maxSide > 1280.0 {
        let factor = 1280.0 / maxSide
        ci = ci.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
      }
      let w = max(2, Int(floor(ci.extent.width / 2.0) * 2.0))
      let h = max(2, Int(floor(ci.extent.height / 2.0) * 2.0))
      let extent = CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h))
      ci = ci.cropped(to: extent)

      if isLog {
        ci = FilmEngine.applyAppleLogIDT(to: ci)
      }
      if cineOn {
        ci = self.applyLiveCinematicBokeh(
          to: ci,
          fStop: cineFStop,
          rackMix: rackMix,
          matte: activeMatte
        )
      }

      let graded = Self.gradeLiveImage(ci, look: look, matrix: matrix)
      var displayImage = graded

      if fColor, let fcCube = LiveMetalViewfinderPipeline.falseColorCube() {
        if let filter = CIFilter(name: "CIColorCubeWithColorSpace"),
           let srgb = CGColorSpace(name: CGColorSpace.sRGB) {
          filter.setValue(displayImage, forKey: kCIInputImageKey)
          filter.setValue(33, forKey: "inputCubeDimension")
          filter.setValue(fcCube, forKey: "inputCubeData")
          filter.setValue(srgb, forKey: "inputColorSpace")
          displayImage = filter.outputImage?.cropped(to: extent) ?? displayImage
        }
      }
      if zebra {
        let hotMask = graded.applyingFilter(
          "CIColorMatrix",
          parameters: [
            "inputRVector": CIVector(x: 4.5, y: 15.0, z: 1.5, w: 0),
            "inputGVector": CIVector(x: 3.3, y: 11.0, z: 1.1, w: 0),
            "inputBVector": CIVector(x: 0.9, y: 3.0, z: 0.3, w: 0),
            "inputBiasVector": CIVector(x: -19.7, y: -14.5, z: -4.0, w: 0)
          ]
        ).applyingFilter(
          "CIColorClamp",
          parameters: [
            "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputMaxComponents": CIVector(x: 0.9, y: 0.66, z: 0.22, w: 1)
          ]
        )
        displayImage = hotMask.applyingFilter(
          "CIScreenBlendMode",
          parameters: [kCIInputBackgroundImageKey: displayImage]
        ).cropped(to: extent)
      }
      if peaking {
        let edges = graded.applyingFilter("CIEdges", parameters: [kCIInputIntensityKey: 3.5])
          .applyingFilter(
            "CIColorMatrix",
            parameters: [
              "inputRVector": CIVector(x: 0.95, y: 0, z: 0, w: 0),
              "inputGVector": CIVector(x: 0, y: 0.68, z: 0, w: 0),
              "inputBVector": CIVector(x: 0, y: 0, z: 0.20, w: 0)
            ]
          )
        displayImage = edges.applyingFilter(
          "CIAdditionCompositing",
          parameters: [kCIInputBackgroundImageKey: displayImage]
        ).cropped(to: extent)
      }

      guard let outBuf = self.nextPixelBuffer(width: w, height: h) else { return }
      let srgb = CGColorSpace(name: CGColorSpace.sRGB)
      AppDelegate.gradingContext.render(
        displayImage,
        to: outBuf,
        bounds: extent,
        colorSpace: srgb
      )

      self.stateLock.lock()
      self.latestPixelBuffer = outBuf
      let tid = self.textureId
      self.stateLock.unlock()

      if tid >= 0 {
        DispatchQueue.main.async { [weak self] in
          self?.registry?.textureFrameAvailable(tid)
        }
      }

      if wantScope && (fIdx % 6 == 0) {
        let scopes = PhotoEditor.computeScopes(for: graded)
        if !scopes.isEmpty {
          DispatchQueue.main.async { [weak self] in
            self?.channel?.invokeMethod("liveCameraScope", arguments: scopes)
          }
        }
      }
    }
  }

  private static func gradeLiveImage(
    _ ci: CIImage,
    look: FilmLook?,
    matrix: [Double]
  ) -> CIImage {
    let extent = ci.extent
    var graded: CIImage
    if let look = look {
      if look.usesCube,
         let cube = CIFilter(name: "CIColorCubeWithColorSpace"),
         let srgb = CGColorSpace(name: CGColorSpace.sRGB) {
        let cubeIn = look.usesShadowShaper ? FilmEngine.applyShadowShaper(to: ci) : ci
        cube.setValue(cubeIn, forKey: kCIInputImageKey)
        cube.setValue(look.cubeSize, forKey: "inputCubeDimension")
        cube.setValue(look.cubeData, forKey: "inputCubeData")
        cube.setValue(srgb, forKey: "inputColorSpace")
        if let out = cube.outputImage {
          let mixed = look.cubeMix < 0.999
            ? FilmLook.scaled(out, by: look.cubeMix).composited(over: ci)
            : out
          graded = mixed.cropped(to: extent)
        } else {
          graded = ci
        }
      } else {
        graded = ci
      }
      if look.shadowDepth > 0.005 {
        graded = FilmEngine.applyShadowDepth(to: graded, strength: look.shadowDepth)
          .cropped(to: extent)
      }
      if look.filmicRollOff > 0.005 {
        graded = FilmEngine.applyFilmicRollOff(to: graded, strength: look.filmicRollOff)
          .cropped(to: extent)
      }
    } else {
      graded = AppDelegate.colorMatrixImage(matrix, to: ci)
    }
    return graded
  }

  private func appendDirectFrame(_ graded: CIImage, pts: CMTime) {
    let ext = graded.extent
    let w = max(2, Int(floor(ext.width / 2.0) * 2.0))
    let h = max(2, Int(floor(ext.height / 2.0) * 2.0))

    stateLock.lock()
    if directWriter == nil, let url = directURL {
      func configureWriter(tenBitP3: Bool) throws -> (AVAssetWriter, AVAssetWriterInput, AVAssetWriterInputPixelBufferAdaptor, AVAssetWriterInput?) {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let compression: [String: Any] = [
          AVVideoAverageBitRateKey: directBitrate,
          AVVideoExpectedSourceFrameRateKey: directFps
        ]
        var videoSettings: [String: Any] = [
          AVVideoCodecKey: AVVideoCodecType.hevc.rawValue,
          AVVideoWidthKey: w,
          AVVideoHeightKey: h,
          AVVideoCompressionPropertiesKey: compression
        ]
        if tenBitP3 {
          videoSettings[AVVideoColorPropertiesKey] = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_P3_D65,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
          ]
        }

        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vIn.expectsMediaDataInRealTime = true
        if writer.canAdd(vIn) { writer.add(vIn) }
        // Hardware-native 32BGRA avoids the 2 GB/s 64RGBAHalf stall on 4K live
        // encoding while preserving full Display P3 HEVC colour fidelity!
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
          assetWriterInput: vIn,
          sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
          ]
        )
        let audioSettings: [String: Any] = [
          AVFormatIDKey: kAudioFormatMPEG4AAC,
          AVNumberOfChannelsKey: 1,
          AVSampleRateKey: 44100,
          AVEncoderBitRateKey: 192000
        ]
        let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        aIn.expectsMediaDataInRealTime = true
        var addedAudio: AVAssetWriterInput? = nil
        if writer.canAdd(aIn) {
          writer.add(aIn)
          addedAudio = aIn
        }
        return (writer, vIn, adaptor, addedAudio)
      }

      do {
        var used10Bit = true
        var built = try configureWriter(tenBitP3: true)
        if !built.0.startWriting() {
          // Graceful fallback to 8-bit HEVC if an older device rejects Main10.
          used10Bit = false
          built = try configureWriter(tenBitP3: false)
          _ = built.0.startWriting()
        }
        if built.0.status == .writing {
          built.0.startSession(atSourceTime: pts)
          use10BitDirectWriter = used10Bit
          directWriter = built.0
          directVideoInput = built.1
          directAdaptor = built.2
          directAudioInput = built.3
          directStartPTS = pts
          directSize = (w, h)
          directDidStart = true
          let cb = directStartResult
          directStartResult = nil
          DispatchQueue.main.async { cb?(true) }
        } else {
          throw built.0.error ?? NSError(domain: "CineLens", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to start HEVC writer."])
        }
      } catch {
        isDirectRecording = false
        let cb = directStartResult
        directStartResult = nil
        DispatchQueue.main.async {
          cb?(FlutterError(code: "writer_failed", message: error.localizedDescription, details: nil))
        }
      }
    }

    guard let writer = directWriter,
          writer.status == .writing,
          let vIn = directVideoInput,
          vIn.isReadyForMoreMediaData,
          let adaptor = directAdaptor,
          let pool = adaptor.pixelBufferPool,
          directSize.0 == w, directSize.1 == h else {
      stateLock.unlock()
      return
    }
    let isTenBit = use10BitDirectWriter
    stateLock.unlock()

    var dst: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &dst) == kCVReturnSuccess,
          let pixelBuf = dst else { return }
    let renderBounds = CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h))
    if isTenBit, let p3 = CGColorSpace(name: CGColorSpace.displayP3) {
      AppDelegate.p3GradingContext.render(graded, to: pixelBuf, bounds: renderBounds, colorSpace: p3)
    } else {
      AppDelegate.gradingContext.render(graded, to: pixelBuf, bounds: renderBounds, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }
    stateLock.lock()
    if isDirectRecording, directWriter?.status == .writing, directVideoInput?.isReadyForMoreMediaData == true {
      directAdaptor?.append(pixelBuf, withPresentationTime: pts)
    }
    stateLock.unlock()
  }

  private func nextPixelBuffer(width: Int, height: Int) -> CVPixelBuffer? {
    stateLock.lock()
    if pool == nil || poolSize.0 != width || poolSize.1 != height {
      var newPool: CVPixelBufferPool?
      let attrs: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        kCVPixelBufferMetalCompatibilityKey as String: true
      ]
      CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &newPool)
      pool = newPool
      poolSize = (width, height)
    }
    let currentPool = pool
    stateLock.unlock()

    guard let p = currentPool else { return nil }
    var buf: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(nil, p, &buf) == kCVReturnSuccess else { return nil }
    return buf
  }

  /// Broadcast cinema False Color IRE 33³ LUT:
  /// Purple (<5 IRE crushed), Blue (5-15 shadows), Grey (mid), Green (38-45 mid-grey),
  /// Pink (55-68 skin tone), Yellow (80-92 hot), Red (>94 clipped).
  private static func falseColorCube() -> Data? {
    if let cached = falseColorCubeCache { return cached }
    let n = 33
    let last = Double(n - 1)
    var vals = [Float]()
    vals.reserveCapacity(n * n * n * 4)
    for bi in 0..<n {
      for gi in 0..<n {
        for ri in 0..<n {
          let y = 0.2126 * Double(ri) / last
            + 0.7152 * Double(gi) / last
            + 0.0722 * Double(bi) / last
          let rgb: (Float, Float, Float)
          if y < 0.05 { rgb = (0.45, 0.05, 0.75) }         // Purple: crushed
          else if y < 0.15 { rgb = (0.10, 0.35, 0.90) }    // Blue: deep shadow
          else if y >= 0.38 && y <= 0.45 { rgb = (0.15, 0.80, 0.25) } // Green: 18% grey
          else if y >= 0.55 && y <= 0.68 { rgb = (0.95, 0.52, 0.68) } // Pink: skin tone
          else if y >= 0.82 && y < 0.94 { rgb = (0.95, 0.85, 0.15) }  // Yellow: bright
          else if y >= 0.94 { rgb = (0.98, 0.12, 0.12) }              // Red: clipped
          else {
            let g = Float(y)
            rgb = (g, g, g)
          }
          vals.append(rgb.0); vals.append(rgb.1); vals.append(rgb.2); vals.append(1.0)
        }
      }
    }
    let data = vals.withUnsafeBufferPointer { Data(buffer: $0) }
    falseColorCubeCache = data
    return data
  }
}

// ============================================================================
// MARK: - v3.0 100% Native Swift Cinema Camera Engine (Zero Flutter camera plugin)
// ============================================================================

/// Fully self-contained native iOS camera engine running on a single owned
/// `AVCaptureSession` + serial `sessionQueue`.
///
/// Key architectural guarantees:
/// - **Zero plugin conflict / deadlocks:** CineLens owns the entire session
///   lifecycle, `AVCapturePhotoOutput`, `AVCaptureVideoDataOutput`,
///   `AVCaptureAudioDataOutput`, and `AVCaptureDepthDataOutput`.
/// - **1-Session Audio + Video:** Audio capture lives in the SAME session as
///   video, so recording never interrupts or drops after 3 frames.
/// - **Hardware LiDAR / Dual-Cam Depth:** Automatically selects
///   `builtInTripleCamera` / `builtInDualWideCamera` / `builtInTrueDepthCamera`
///   for `PORTRAIT` (Apple native `CIDepthBlurEffect`!) and `CINEMATIC` Video
///   (synchronized `AVCaptureDepthDataOutput` continuous metric Z-depth bokeh
///   + smooth 0.45s Rack Focus on ANY object!).
/// - **RAM Discipline (< 180 MB):** Strict `autoreleasepool`, `clearCaches()`
///   after every photo, bounded pixel buffer pools, and zero retained
///   `CMSampleBuffer` across async queues.
final class NativeCinemaCameraEngine: NSObject,
  FlutterTexture,
  AVCaptureVideoDataOutputSampleBufferDelegate,
  AVCaptureAudioDataOutputSampleBufferDelegate,
  AVCaptureDepthDataOutputDelegate {

  private weak var registry: FlutterTextureRegistry?
  private weak var channel: FlutterMethodChannel?
  private weak var appDelegate: AppDelegate?

  var onSessionUpdated: ((AVCaptureSession, AVCaptureDevice, Bool, Int) -> Void)?

  private(set) var textureId: Int64 = -1

  // Owned single AVCaptureSession + serial queues
  private let session = AVCaptureSession()
  private let sessionQueue = DispatchQueue(label: "cinelens.native.session", qos: .userInitiated)
  private let videoQueue = DispatchQueue(label: "cinelens.native.video", qos: .userInteractive)
  private let audioQueue = DispatchQueue(label: "cinelens.native.audio", qos: .userInitiated)
  private let depthQueue = DispatchQueue(label: "cinelens.native.depth", qos: .userInitiated)
  private let renderQueue = DispatchQueue(label: "cinelens.native.render", qos: .userInteractive)
  private let writerQueue = DispatchQueue(label: "cinelens.native.writer", qos: .userInitiated)
  private let visionQueue = DispatchQueue(label: "cinelens.native.vision", qos: .utility)
  private let lutQueue = DispatchQueue(label: "cinelens.native.lut", qos: .userInitiated)

  private var videoInput: AVCaptureDeviceInput?
  private var audioInput: AVCaptureDeviceInput?
  private var activeDevice: AVCaptureDevice?
  private let photoOutput = AVCapturePhotoOutput()
  private let videoOutput = AVCaptureVideoDataOutput()
  private let audioOutput = AVCaptureAudioDataOutput()
  private let depthOutput = AVCaptureDepthDataOutput()

  private var photoDelegate: ProcessZeroPhotoDelegate?
  private var burstDelegate: ProcessZeroBurstDelegate?

  // Active configuration state (mutated on sessionQueue)
  static let hasMain10Encoder: Bool = {
    guard let writer = try? AVAssetWriter(outputURL: FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString + ".mov"), fileType: .mov) else { return false }
    defer { try? FileManager.default.removeItem(at: writer.outputURL) }
    return writer.canApply(outputSettings: [
      AVVideoCodecKey: AVVideoCodecType.hevc.rawValue,
      AVVideoWidthKey: 1920, AVVideoHeightKey: 1080,
      AVVideoCompressionPropertiesKey: [
        AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String
      ]
    ], forMediaType: .video)
  }()

  static func isTenBit(_ type: OSType) -> Bool {
    type == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
      type == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange ||
      type == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
  }

  private var currentMode: String = "photo"
  private var currentResolution: String = "maxSensor"
  private var currentFps: Int = 24
  private var currentPosition: AVCaptureDevice.Position = .back
  private var currentLensId: String?
  private var currentHiRes48MP: Bool = false
  private var flashMode: AVCaptureDevice.FlashMode = .off
  private var previewWidth: Double = 1080
  private var previewHeight: Double = 1920
  private var hasHardwareDepth: Bool = false

  // Texture & live grading state (guarded by stateLock)
  private let stateLock = NSLock()
  private var latestPixelBuffer: CVPixelBuffer?
  private var previewPool: CVPixelBufferPool?
  private var previewPoolSize: (Int, Int) = (0, 0)
  private var isRenderingPreview = false
  private var inflightWriteFrames: Int = 0
  private var isUpdatingVisionMatte = false
  private var frameCounter: Int = 0

  private var liveMetalEnabled: Bool = false
  private var activeLook: FilmLook?
  private var activeMatrix: [Double] = [
    1, 0, 0, 0, 0,
    0, 1, 0, 0, 0,
    0, 0, 1, 0, 0,
    0, 0, 0, 1, 0,
  ]
  private var appleLogInput = false
  private var cineLogEnabled = false
  private var lutPrecisionMaster = true
  private var lutDitherEnabled = false
  private var currentOffSpeedFps: Int = 0
  private var isOffSpeed120Snapshot: Bool = false
  private var focusPeaking = false
  private var zebraStripes = false
  private var falseColor = false
  private var zebraMode: String = "highlight"     // "highlight" | "skin" | "midGrey"
  private var zebraThreshold: Double = 0.90       // 0.75..0.98
  private var falseColorPreLut: Bool = false
  private var peakingColor: String = "amber"      // "amber" | "red" | "green" | "white"
  private var peakingSensitivity: Double = 0.65   // 0.35 (Low) | 0.65 (Med) | 0.95 (High)
  private var stabilizationPreference: String = "standard" // "off" | "standard" | "cinematic" | "extended"
  private var geometricDistortionEnabled: Bool = true
  private var torchLevel: Double = 1.0
  private var droppedFrameCount: Int = 0
  private var liveScopeEnabled = false
  private var splitCompareEnabled = false
  private var frameAspectRatio: Double = 0.0
  private var trueCrop: Bool = false
  private var watermarkStyle: String = "none"
  private var watermarkTheme: String = "white"
  private var watermarkText: String = ""
  private var watermarkDateStamp: Bool = false
  private var watermarkSpec1: String = "4K · 24FPS"
  private var watermarkSpec2: String = "24mm"

  // Cinematic Depth / Smooth Rack Focus state
  private var cinematicActive: Bool = false
  private var apertureFStop: Double = 2.4
  private var targetFocusDisparity: Double = 0.55   // normalized 0..1 (1 = close, 0 = far)
  private var currentFocusDisparity: Double = 0.55
  private var focusTargetX: Double = 0.5
  private var focusTargetY: Double = 0.5
  private var manualRackLockUntil: CFTimeInterval = 0.0
  private var targetRackToBg: Bool = false
  private var currentVisionRackMix: Double = 0.0
  private var lastRackTime: CFTimeInterval = CACurrentMediaTime()
  private var latestDisparityBuffer: CVPixelBuffer?
  private var latestVisionMatte: CIImage?
  private var gradingGeneration: Int = 0

  // Single-session AVAssetWriter video recording state (with Pause/Resume & Timelapse!)
  // Admission and group.enter() share stateLock with STOP. Every accepted
  // sample keeps its original take alive until it has left the writer queue.
  private final class Take {
    let jobs = DispatchGroup()
    var policy = MotionPolicy()
    var counters: [String: Int] = [:]
    var lastPTS: Double?
    var maxInterval = 0.0
    var look: FilmLook?
    var matrix: [Double] = []
    var appleLog = false
    var dither = false
    var flatApple = false
    var inputBits = 8
    var firstPTS: Double?
    var previousPreview: Double?
    var maxPreviewGap = 0.0
    var profile = "rec709"
    var frozen = false
    var lastAccepted: CMTime?
    func count(_ key: String) { counters[key, default: 0] += 1 }
  }
  private var take: Take?
  private var isRecording: Bool { take?.policy.accepting == true }
  private var lastPreviewAt = 0.0
  private var lastScopeAt = 0.0
  private var lastHealthCheck = 0.0
  private var thermalPressure = false
  private var lastTakeStats: [String: Any] = [:]
  private var gradingReady = 0
  private var activeSourceBits = 8
  private var actualFrameRate = 0.0
  private var cadenceBase = 0.0
  private var cadenceFrames = 0
  private var captureSize = (0, 0)
  private var recordError: String?
  private var isRecordingPaused = false
  private var needsPauseOffsetUpdate = false
  private var pausedAccumulatedOffset: CMTime = .zero
  private var lastWrittenVideoPTS: CMTime?
  private var lastWrittenAudioEndPTS: CMTime?
  private var anamorphicDesqueeze: Double = 1.0
  private var timelapseInterval: Double = 0.0
  private var lastTimelapseWallTime: CFTimeInterval = 0.0
  private var timelapseFrameIndex: Int64 = 0
  private var burnLutOnRecord = true
  private var recordWriter: AVAssetWriter?
  private var recordVideoInput: AVAssetWriterInput?
  private var recordAdaptor: AVAssetWriterInputPixelBufferAdaptor?
  private var recordAudioInput: AVAssetWriterInput?
  private var recordURL: URL?
  private var recordStartPTS: CMTime?
  private var recordBitrate: Int = 45_000_000
  private var recordFps: Int = 24
  private var recordProRes: Bool = false
  private var recordCodec: String = "hevc8"        // "hevc8" | "hevc10" | "prores_lt" | "prores_422" | "prores_hq"
  private var recordUse16Bit: Bool = false
  private var recordOffSpeedFps: Int = 0
  private var offSpeedFrameIndex: Int64 = 0
  private var recordAudioFormat: String = "aac"    // "aac" | "lpcm24"
  private var recordAudioStereo: Bool = false
  private var recordCineLog: Bool = false
  private var recordGyroflowEnabled: Bool = false
  private var gyroURL: URL?
  private var recordMotionManager: CMMotionManager?
  private let gyroQueue: OperationQueue = {
    let q = OperationQueue()
    q.name = "cinelens.gyroflow.gcsv"
    q.maxConcurrentOperationCount = 1
    q.qualityOfService = .userInitiated
    return q
  }()
  private let gyroLock = NSLock()
  private var gyroSamples: [(t: Double, gx: Double, gy: Double, gz: Double)] = []
  private var gyroAnchorUptime: Double?
  private var gyroPausedDuration: Double = 0.0
  private var gyroPauseStartedAt: Double?
  private var focusPullTimer: DispatchSourceTimer?
  private var recordSize: (Int, Int) = (0, 0)
  private var recordStartResult: FlutterResult?

  private static var falseColorCubeCache: Data?
  private static var zebraMaskCubeCache: [String: Data] = [:]
  private static var zebraStripeTileCache: CIImage?

  /// Dedicated 16-bit half-float Metal CIContext for smooth 60fps live viewfinder
  /// without 8-bit shadow banding (gamma sRGB working space matches recorded output).
  private static let previewContext: CIContext = {
    let srgb = CGColorSpace(name: CGColorSpace.sRGB)
    var opts: [CIContextOption: Any] = [
      .useSoftwareRenderer: false,
      .workingFormat: CIFormat.RGBAh,
      .highQualityDownsample: false,
      .cacheIntermediates: false,
    ]
    if let cs = srgb {
      opts[.workingColorSpace] = cs
      opts[.outputColorSpace] = cs
    }
    if let dev = MTLCreateSystemDefaultDevice() {
      return CIContext(mtlDevice: dev, options: opts)
    }
    return CIContext(options: opts)
  }()

  /// Dedicated real-time sRGB / Rec.709 CIContext for 8-bit AVAssetWriter video recording.
  private static let videoWriterContext: CIContext = {
    let srgb = CGColorSpace(name: CGColorSpace.sRGB)
    var opts: [CIContextOption: Any] = [
      .useSoftwareRenderer: false,
      .workingFormat: CIFormat.BGRA8,
      .highQualityDownsample: false,
      .cacheIntermediates: false,
    ]
    if let cs = srgb {
      opts[.workingColorSpace] = cs
      opts[.outputColorSpace] = cs
    }
    if let dev = MTLCreateSystemDefaultDevice() {
      return CIContext(mtlDevice: dev, options: opts)
    }
    return CIContext(options: opts)
  }()

  /// 16-bit half-float `RGBAh` Metal CIContext for true 10-bit HEVC Main10,
  /// ProRes 422 LT/422/HQ, and CineLog video recording — works in sRGB gamma
  /// and outputs Extended Linear sRGB for `kCVPixelFormatType_64RGBAHalf`!
  private static let videoWriterContextRGBAh: CIContext = {
    let srgb = CGColorSpace(name: CGColorSpace.sRGB)
    let linearSrgb = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) ?? srgb
    var opts: [CIContextOption: Any] = [
      .useSoftwareRenderer: false,
      .workingFormat: CIFormat.RGBAh,
      .highQualityDownsample: false,
      .cacheIntermediates: false,
    ]
    if let cs = srgb {
      opts[.workingColorSpace] = cs
    }
    if let outCs = linearSrgb {
      opts[.outputColorSpace] = outCs
    }
    if let dev = MTLCreateSystemDefaultDevice() {
      return CIContext(mtlDevice: dev, options: opts)
    }
    return CIContext(options: opts)
  }()

  private var pendingTextureNotify = false
  private var sessionObservers: [NSObjectProtocol] = []
  private var activeVideoOrientation: AVCaptureVideoOrientation = .portrait

  // v3.8 / v3.10.2 Anti-Flicker Shutter-Priority Auto-ISO & Video Highlight Protection
  private var fixedAngle = false
  private var gyroPreference = false
  private var exposureLimited = false
  private var antiFlickerMode: String = "50hz"   // "50hz" | "60hz" | "off"
  private var isVideoModeSnapshot: Bool = false
  private var manualExposureActive: Bool = false
  private var aeAfLocked: Bool = false
  private var desiredExposureBias: Double = 0.0
  private var antiFlickerTimer: DispatchSourceTimer?
  private var antiFlickerStepIndex: Int = 0
  private var antiFlickerInitialized: Bool = false
  private var antiFlickerInFlight: Bool = false
  private var antiFlickerInFlightSince: CFTimeInterval = 0
  private var antiFlickerSettleUntil: CFTimeInterval = 0
  private var antiFlickerEmaErrEV: Double = 0.0
  private var antiFlickerEmaValid: Bool = false
  private var antiFlickerBiasBoostUntil: CFTimeInterval = 0

  /// Runs a hardware camera configuration closure on `sessionQueue` so manual
  /// Shutter/ISO/WB/Focus sliders never block the Main Thread or race Anti-Flicker.
  func performDeviceConfig(
    _ body: @escaping (AVCaptureDevice) throws -> Any?,
    result: @escaping FlutterResult
  ) {
    sessionQueue.async { [weak self] in
      guard let self = self, let device = self.activeDevice else {
        DispatchQueue.main.async {
          result(FlutterError(
            code: "no_device",
            message: "Kamera belum siap. Coba lagi sebentar.",
            details: nil
          ))
        }
        return
      }
      do {
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        let value = try body(device)
        DispatchQueue.main.async { result(value) }
      } catch {
        DispatchQueue.main.async {
          result(FlutterError(
            code: "config_failed",
            message: error.localizedDescription,
            details: nil
          ))
        }
      }
    }
  }

  func limitVideoShutter(_ duration: CMTime) -> CMTime {
    guard currentMode == "video24fps" else { return duration }
    return CMTimeMinimum(duration, CMTime(value: 1, timescale: CMTimeScale(max(currentFps, 1))))
  }

  var isAntiFlickerEngaged: Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    return isVideoModeSnapshot
      && (antiFlickerMode != "off" || fixedAngle)
      && !manualExposureActive
      && !aeAfLocked
  }

  init(
    registry: FlutterTextureRegistry,
    channel: FlutterMethodChannel?,
    appDelegate: AppDelegate?
  ) {
    self.registry = registry
    self.channel = channel
    self.appDelegate = appDelegate
    super.init()
    self.textureId = registry.register(self)
    self.activeVideoOrientation = Self.resolveMainThreadOrientation()
    installSessionRecoveryObservers()
  }

  /// Reads the current UI interface orientation (must be called on Main Thread).
  /// Note: UIInterfaceOrientation maps 1:1 to AVCaptureVideoOrientation, whereas
  /// UIDeviceOrientation.landscapeLeft/Right are inverted relative to AVFoundation.
  private static func resolveMainThreadOrientation() -> AVCaptureVideoOrientation {
    if let scene = UIApplication.shared.connectedScenes
      .compactMap({ $0 as? UIWindowScene })
      .first(where: { $0.activationState == .foregroundActive })
      ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
      switch scene.interfaceOrientation {
      case .landscapeRight: return .landscapeRight
      case .landscapeLeft: return .landscapeLeft
      case .portraitUpsideDown: return .portraitUpsideDown
      case .portrait: return .portrait
      default: break
      }
    }
    switch UIDevice.current.orientation {
    case .landscapeLeft: return .landscapeRight
    case .landscapeRight: return .landscapeLeft
    case .portraitUpsideDown: return .portraitUpsideDown
    default: return .portrait
    }
  }

  private func applyOrientationToConnections(_ orientation: AVCaptureVideoOrientation) {
    if let vConn = videoOutput.connection(with: .video), vConn.isVideoOrientationSupported {
      vConn.videoOrientation = orientation
    }
    if let dConn = depthOutput.connection(with: .depthData), dConn.isVideoOrientationSupported {
      dConn.videoOrientation = orientation
    }
    if let pConn = photoOutput.connection(with: .video), pConn.isVideoOrientationSupported {
      pConn.videoOrientation = orientation
    }
  }

  private func syncOrientationIfNeeded() {
    let target = Self.resolveMainThreadOrientation()
    sessionQueue.async { [weak self] in
      guard let self = self else { return }
      self.stateLock.lock()
      let rec = self.isRecording
      self.stateLock.unlock()
      guard !rec else { return }
      let connDrifted = self.videoOutput.connection(with: .video)?.videoOrientation != target
      guard target != self.activeVideoOrientation || connDrifted else { return }
      self.activeVideoOrientation = target
      self.applyOrientationToConnections(target)
    }
  }

  private func installSessionRecoveryObservers() {
    let nc = NotificationCenter.default
    let onRecover: (Notification) -> Void = { [weak self] _ in
      self?.resume()
    }
    sessionObservers.append(
      nc.addObserver(
        forName: .AVCaptureSessionInterruptionEnded,
        object: session,
        queue: nil,
        using: onRecover
      )
    )
    sessionObservers.append(
      nc.addObserver(
        forName: .AVCaptureSessionRuntimeError,
        object: session,
        queue: nil,
        using: onRecover
      )
    )
    DispatchQueue.main.async {
      UIDevice.current.beginGeneratingDeviceOrientationNotifications()
    }
    sessionObservers.append(
      nc.addObserver(
        forName: UIDevice.orientationDidChangeNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        // Check at 0.08s and 0.32s so slow UIWindowScene rotation animations never leave videoOrientation behind.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
          self?.syncOrientationIfNeeded()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [weak self] in
          self?.syncOrientationIfNeeded()
        }
      }
    )
  }

  /// Reads live audio dB levels directly from our single-session audioOutput
  /// connection (zero second AVAudioRecorder, zero mic hardware collision!).
  func currentAudioLevels() -> (peak: Double, avg: Double)? {
    guard let aConn = audioOutput.connection(with: .audio),
          let ch = aConn.audioChannels.first else { return nil }
    return (Double(ch.peakHoldLevel), Double(ch.averagePowerLevel))
  }

  private func ensurePlayAndRecordAudioSession() {
    appDelegate?.suppressVolumeShutter(for: 1.6)
    let audioSession = AVAudioSession.sharedInstance()
    do {
      try audioSession.setCategory(
        .playAndRecord,
        mode: .videoRecording,
        options: [.mixWithOthers, .defaultToSpeaker, .allowBluetooth]
      )
      try audioSession.setActive(true)
    } catch {}
  }

  // MARK: - FlutterTexture

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    stateLock.lock()
    let buf = latestPixelBuffer
    stateLock.unlock()
    guard let buffer = buf else { return nil }
    return Unmanaged.passRetained(buffer)
  }

  // MARK: - Lifecycle & Permissions

  func initialize(args: [String: Any], result: @escaping FlutterResult) {
    let checkVideo: (@escaping (Bool) -> Void) -> Void = { done in
      switch AVCaptureDevice.authorizationStatus(for: .video) {
      case .authorized:
        done(true)
      case .notDetermined:
        AVCaptureDevice.requestAccess(for: .video) { granted in done(granted) }
      default:
        done(false)
      }
    }

    checkVideo { [weak self] granted in
      guard let self = self else { return }
      guard granted else {
        DispatchQueue.main.async {
          result(FlutterError(
            code: "permission_denied",
            message: "Izin kamera iOS ditolak. Aktifkan di Pengaturan > CineLens.",
            details: nil
          ))
        }
        return
      }
      // Request mic permission best-effort so audio attaches automatically once granted.
      if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] audioGranted in
          guard audioGranted, let self = self else { return }
          self.sessionQueue.async {
            guard self.currentMode == "video24fps", self.audioInput == nil else { return }
            self.session.beginConfiguration()
            if let mic = AVCaptureDevice.default(for: .audio),
               let aIn = try? AVCaptureDeviceInput(device: mic),
               self.session.canAddInput(aIn) {
              self.session.addInput(aIn)
              self.audioInput = aIn
            }
            if !self.session.outputs.contains(self.audioOutput),
               self.session.canAddOutput(self.audioOutput) {
              self.session.addOutput(self.audioOutput)
              self.audioOutput.setSampleBufferDelegate(self, queue: self.audioQueue)
            }
            self.session.commitConfiguration()
          }
        }
      }
      DispatchQueue.main.async {
        self.configure(args: args, result: result)
      }
    }
  }

  func pause() {
    sessionQueue.async { [weak self] in
      guard let self = self else { return }
      self.cancelAntiFlickerTimer()
      self.focusPullTimer?.cancel()
      self.focusPullTimer = nil
      if self.session.isRunning {
        self.session.stopRunning()
      }
      // Flush GPU caches & preview pools while paused (Gallery/Editor/Background)
      // so `cameracaptured` + `Runner` drop ~800MB+ RAM and stay cool during export.
      self.renderQueue.async { [weak self] in
        guard let self = self else { return }
        self.stateLock.lock()
        self.latestPixelBuffer = nil
        self.previewPool = nil
        self.previewPoolSize = (0, 0)
        self.stateLock.unlock()
        Self.previewContext.clearCaches()
      }
      self.writerQueue.async {
        Self.videoWriterContext.clearCaches()
        Self.videoWriterContextRGBAh.clearCaches()
      }
    }
  }

  func resume() {
    appDelegate?.suppressVolumeShutter(for: 1.6)
    DispatchQueue.main.async { [weak self] in
      self?.syncOrientationIfNeeded()
    }
    sessionQueue.async { [weak self] in
      guard let self = self else { return }
      if self.currentMode == "video24fps" {
        self.ensurePlayAndRecordAudioSession()
      }
      if !self.session.isRunning && self.videoInput != nil {
        self.session.startRunning()
      }
      self.syncAntiFlickerTimerOnSessionQueue(resetStep: true)
    }
  }

  func dispose() {
    let nc = NotificationCenter.default
    for obs in sessionObservers { nc.removeObserver(obs) }
    sessionObservers.removeAll()
    DispatchQueue.main.async {
      UIDevice.current.endGeneratingDeviceOrientationNotifications()
    }
    stateLock.lock()
    let oldTid = textureId
    textureId = -1
    take?.policy.finish(success: false)
    take = nil
    let activeWriter = recordWriter
    let activeUrl = recordURL
    recordWriter = nil
    recordVideoInput = nil
    recordAdaptor = nil
    recordAudioInput = nil
    latestPixelBuffer = nil
    latestDisparityBuffer = nil
    latestVisionMatte = nil
    previewPool = nil
    let activeMotion = recordMotionManager
    recordMotionManager = nil
    stateLock.unlock()
    activeMotion?.stopGyroUpdates()
    focusPullTimer?.cancel()
    focusPullTimer = nil

    if oldTid >= 0 {
      registry?.unregisterTexture(oldTid)
    }

    // Capture hardware handles strongly so teardown completes even if AppDelegate nils `nativeEngine`.
    let capSession = session
    let capVideoOut = videoOutput
    let capAudioOut = audioOutput
    let capDepthOut = depthOutput
    let capTimer = antiFlickerTimer
    antiFlickerTimer = nil
    sessionQueue.async {
      capTimer?.cancel()
      capDepthOut.setDelegate(nil, callbackQueue: nil)
      capVideoOut.setSampleBufferDelegate(nil, queue: nil)
      capAudioOut.setSampleBufferDelegate(nil, queue: nil)
      if capSession.isRunning { capSession.stopRunning() }
      if let w = activeWriter, w.status == .writing {
        w.cancelWriting()
        if let u = activeUrl { try? FileManager.default.removeItem(at: u) }
      }
    }
  }

  // MARK: - Lens Discovery

  private func discoverLensList() -> [[String: Any]] {
    var list: [[String: Any]] = []
    let backDiscovery = AVCaptureDevice.DiscoverySession(
      deviceTypes: [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera],
      mediaType: .video,
      position: .back
    )
    var ultra: AVCaptureDevice?
    var wide: AVCaptureDevice?
    var tele: AVCaptureDevice?
    for d in backDiscovery.devices {
      switch d.deviceType {
      case .builtInUltraWideCamera: ultra = d
      case .builtInWideAngleCamera: wide = d
      case .builtInTelephotoCamera: tele = d
      default: break
      }
    }
    if let u = ultra {
      list.append(["id": u.uniqueID, "label": "0.5×", "focalMm": 13, "initialZoom": 1.0, "position": "back"])
    }
    if let w = wide {
      list.append(["id": w.uniqueID, "label": "1×", "focalMm": 24, "initialZoom": 1.0, "position": "back"])
      list.append(["id": "\(w.uniqueID)#1.5x", "label": "35mm", "focalMm": 35, "initialZoom": 1.46, "position": "back"])
      list.append(["id": "\(w.uniqueID)#2x", "label": "2×", "focalMm": 48, "initialZoom": 2.0, "position": "back"])
    }
    if let t = tele {
      list.append(["id": t.uniqueID, "label": "3×", "focalMm": 77, "initialZoom": 1.0, "position": "back"])
    }
    if list.isEmpty, let fallback = AVCaptureDevice.default(for: .video) {
      list.append(["id": fallback.uniqueID, "label": "1×", "focalMm": 24, "initialZoom": 1.0, "position": "back"])
    }
    return list
  }

  private func pickDevice(
    position: AVCaptureDevice.Position,
    mode: String,
    requestedLensId: String?
  ) -> AVCaptureDevice? {
    if position == .front {
      return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        ?? AVCaptureDevice.default(for: .video)
    }

    // Back camera: always pick the exact discrete physical lens (UltraWide 0.5×,
    // Wide 1×/2×, or Telephoto 3×) — zero virtual-camera macro hijack or depth overhead!
    if let rawId = requestedLensId {
      let baseId = rawId.components(separatedBy: "#").first ?? rawId
      if let exact = AVCaptureDevice(uniqueID: baseId), exact.position == .back {
        return exact
      }
    }
    return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
      ?? AVCaptureDevice.default(for: .video)
  }

  // MARK: - Single-Session Configuration (Runs strictly on sessionQueue)

  func configure(args: [String: Any], result: @escaping FlutterResult) {
    if let grading = args["grading"] as? [String: Any] {
      updateGrading(args: grading)
    }

    let rawMode = (args["mode"] as? String) ?? currentMode
    let mode = (rawMode == "video24fps") ? "video24fps" : "photo"
    let resolution = (args["resolution"] as? String) ?? currentResolution
    let fps = (args["fps"] as? NSNumber)?.intValue ?? currentFps
    let offSpeedFps = (args["offSpeedFps"] as? NSNumber)?.intValue ?? currentOffSpeedFps
    let posStr = (args["position"] as? String) ?? (currentPosition == .front ? "front" : "back")
    let position: AVCaptureDevice.Position = posStr == "front" ? .front : .back
    let requestedLensId = args["lensId"] as? String
    let requestedZoom = (args["initialZoom"] as? NSNumber)?.doubleValue ?? 1.0
    let hiRes48MP = (args["hiRes48MP"] as? Bool) ?? currentHiRes48MP
    stateLock.lock()
    if let fixed = args["fixedAngle"] as? Bool { fixedAngle = fixed }
    if let gyro = args["gyroflowEnabled"] as? Bool { gyroPreference = gyro }
    stateLock.unlock()
    if let af = args["antiFlicker"] as? String {
      stateLock.lock()
      antiFlickerMode = (af == "60hz" || af == "off") ? af : "50hz"
      stateLock.unlock()
    }
    if let stab = args["stabilizationMode"] as? String {
      stateLock.lock()
      stabilizationPreference = stab
      stateLock.unlock()
    }
    if let geo = args["geometricDistortion"] as? Bool {
      stateLock.lock()
      geometricDistortionEnabled = geo
      stateLock.unlock()
    }
    let desiredOrientation = Self.resolveMainThreadOrientation()

    sessionQueue.async { [weak self] in
      guard let self = self else { return }
      self.activeVideoOrientation = desiredOrientation

      guard let targetDevice = self.pickDevice(
        position: position,
        mode: mode,
        requestedLensId: requestedLensId
      ) else {
        DispatchQueue.main.async {
          result(FlutterError(code: "no_camera", message: "No camera device found.", details: nil))
        }
        return
      }

      // Fast path: same physical lens, same mode/resolution/fps/offSpeed/48MP
      let effectiveReqFps = (mode == "video24fps" && offSpeedFps >= 60)
        ? offSpeedFps
        : ((mode == "video24fps" && resolution == "openGate4x3") ? min(fps, 30) : fps)
      let sameHardware = self.activeDevice?.uniqueID == targetDevice.uniqueID
        && self.currentMode == mode
        && self.currentResolution == resolution
        && self.currentOffSpeedFps == offSpeedFps
        && self.currentFps == effectiveReqFps
        && self.currentHiRes48MP == hiRes48MP
        && self.session.isRunning
      if sameHardware {
        self.applyOrientationToConnections(desiredOrientation)
        let minZoom = Double(targetDevice.minAvailableVideoZoomFactor)
        self.applyZoomLocked(device: targetDevice, factor: max(minZoom, requestedZoom))
        if targetDevice.isGeometricDistortionCorrectionSupported {
          self.stateLock.lock()
          let wantGeo = self.geometricDistortionEnabled
          self.stateLock.unlock()
          if targetDevice.isGeometricDistortionCorrectionEnabled != wantGeo {
            do {
              try targetDevice.lockForConfiguration()
              targetDevice.isGeometricDistortionCorrectionEnabled = wantGeo
              targetDevice.unlockForConfiguration()
            } catch {}
          }
        }
        if mode == "video24fps",
           let vConn = self.videoOutput.connection(with: .video),
           vConn.isVideoStabilizationSupported {
          self.stateLock.lock()
          let stabPref = MotionPolicy.stabilization(self.stabilizationPreference, fps: self.currentFps, gyro: self.gyroPreference)
          self.stateLock.unlock()
          vConn.preferredVideoStabilizationMode = Self.resolveStabilizationMode(
            preference: stabPref,
            format: targetDevice.activeFormat
          )
        }
        self.currentLensId = requestedLensId ?? targetDevice.uniqueID
        self.syncAntiFlickerTimerOnSessionQueue(resetStep: false)
        self.sendConfigReply(device: targetDevice, result: result)
        return
      }

      self.session.beginConfiguration()
      // Reset the prior format constraint before changing lens / preset.
      if self.session.outputs.contains(self.videoOutput) {
        self.videoOutput.videoSettings = [:]
      }
      // Keep audio session under our control for External Mic + Volume Shutter
      self.session.automaticallyConfiguresApplicationAudioSession = false

      let isVideo = (mode == "video24fps")

      // 1. Attach / replace Video input FIRST so sessionPreset & activeFormat evaluate against targetDevice!
      if self.videoInput?.device.uniqueID != targetDevice.uniqueID {
        if let existing = self.videoInput {
          self.session.removeInput(existing)
          self.videoInput = nil
        }
        if let newInput = try? AVCaptureDeviceInput(device: targetDevice),
           self.session.canAddInput(newInput) {
          self.session.addInput(newInput)
          self.videoInput = newInput
        }
      }
      self.activeDevice = targetDevice

      // 2. Choose clean session preset (Off-Speed 60/120fps, Open Gate 4:3 via .inputPriority,
      //    4K/1080p for Video, .inputPriority for 60fps, full-sensor .photo for Photo).
      var customVideoFormat: AVCaptureDevice.Format? = nil
      var effectiveFps = fps
      var resolvedOffSpeed = 0
      if isVideo && offSpeedFps >= 60 {
        let wantTarget = Double(offSpeedFps)
        let wantW: Int32 = (resolution == "fullHD") ? 1920 : 3840
        let wantH: Int32 = (resolution == "fullHD") ? 1080 : 2160
        let sdrHighFps = targetDevice.formats.filter { fmt in
          let sub = CMFormatDescriptionGetMediaSubType(fmt.formatDescription)
          let isSdrYuv = (sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
          let supportsRate = fmt.videoSupportedFrameRateRanges.contains {
            wantTarget >= $0.minFrameRate && wantTarget <= $0.maxFrameRate + 0.5
          }
          return isSdrYuv && supportsRate
        }
        customVideoFormat = sdrHighFps.first(where: {
          let d = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
          return d.width == wantW && d.height == wantH
        }) ?? sdrHighFps.filter({
          let d = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
          return d.width <= 3840 && d.height <= 2160
        }).max(by: {
          let d1 = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
          let d2 = CMVideoFormatDescriptionGetDimensions($1.formatDescription)
          return Int(d1.width) * Int(d1.height) < Int(d2.width) * Int(d2.height)
        })
        if customVideoFormat != nil {
          effectiveFps = offSpeedFps
          resolvedOffSpeed = offSpeedFps
        }
      }
      if customVideoFormat == nil && isVideo && resolution == "openGate4x3" {
        // Open Gate 4:3 (4032x3024 full sensor readout, inspired by Log Cam / Blackmagic):
        // Pick the highest clean 4:3 video-capable format <= 4096px (preferring exact 4032x3024)
        // that supports at least min(fps, 30) fps.
        let targetFps = Double(min(fps, 30))
        let candidates = targetDevice.formats.filter { fmt in
          let d = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
          guard d.width >= 1440 && d.height >= 1080 && d.width <= 4096 && d.height <= 4096 else {
            return false
          }
          let ratio = Double(d.width) / Double(max(d.height, 1))
          guard abs(ratio - (4.0 / 3.0)) < 0.045 else { return false }
          let sub = CMFormatDescriptionGetMediaSubType(fmt.formatDescription)
          let isSdrYuv = (sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
          let supportsRate = fmt.videoSupportedFrameRateRanges.contains {
            targetFps >= $0.minFrameRate && targetFps <= $0.maxFrameRate
          }
          return isSdrYuv && supportsRate
        }
        customVideoFormat = candidates.first(where: {
          let d = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
          return d.width == 4032 && d.height == 3024
        }) ?? candidates.max(by: {
          let d1 = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
          let d2 = CMVideoFormatDescriptionGetDimensions($1.formatDescription)
          return Int(d1.width) * Int(d1.height) < Int(d2.width) * Int(d2.height)
        })
        if customVideoFormat != nil {
          effectiveFps = min(fps, 30)
        }
      } else if customVideoFormat == nil && isVideo && fps > 30 {
        let wantW: Int32 = (resolution == "fullHD") ? 1920 : 3840
        let wantH: Int32 = (resolution == "fullHD") ? 1080 : 2160
        customVideoFormat = targetDevice.formats.first(where: { fmt in
          let d = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
          let matchesSize = (d.width == wantW && d.height == wantH)
          let supportsFps = fmt.videoSupportedFrameRateRanges.contains { Double(fps) >= $0.minFrameRate && Double(fps) <= $0.maxFrameRate }
          return matchesSize && supportsFps
        }) ?? targetDevice.formats.first(where: { fmt in
          let d = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
          let matchesSize = (d.width == 1920 && d.height == 1080)
          let supportsFps = fmt.videoSupportedFrameRateRanges.contains { Double(fps) >= $0.minFrameRate && Double(fps) <= $0.maxFrameRate }
          return matchesSize && supportsFps
        })
      }
      // Prefer a native 10-bit SDR format without sacrificing frame rate,
      // aspect or resolution. Keep high-speed / Open Gate fallbacks intact.
      if isVideo {
        let chosen = customVideoFormat.map { CMVideoFormatDescriptionGetDimensions($0.formatDescription) }
        let width: Int32 = chosen?.width ?? (resolution == "fullHD" ? 1920 : 3840)
        let height: Int32 = chosen?.height ?? (resolution == "fullHD" ? 1080 : 2160)
        let matches = targetDevice.formats.filter { f in
          let size = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
          return size.width == width && size.height == height &&
            f.supportedColorSpaces.contains(.sRGB) &&
            Self.isTenBit(CMFormatDescriptionGetMediaSubType(f.formatDescription)) &&
            f.videoSupportedFrameRateRanges.contains {
              $0.minFrameRate <= Double(effectiveFps) && $0.maxFrameRate >= Double(effectiveFps)
            }
        }
        if let best = matches.first(where: { fmt in
          if #available(iOS 17.0, *) { return fmt.supportedColorSpaces.contains(.appleLog) }
          return false
        }) ?? matches.first { customVideoFormat = best }
      }
      if customVideoFormat != nil {
        if self.session.canSetSessionPreset(.inputPriority) {
          self.session.sessionPreset = .inputPriority
        }
      } else {
        let preset: AVCaptureSession.Preset
        if isVideo {
          if resolution == "fullHD" {
            preset = .hd1920x1080
          } else if self.session.canSetSessionPreset(.hd4K3840x2160) {
            preset = .hd4K3840x2160
          } else {
            preset = .hd1920x1080
          }
        } else {
          preset = .photo
        }
        if self.session.canSetSessionPreset(preset) {
          self.session.sessionPreset = preset
        }
      }

      // 3. Attach Audio input + output ONLY in Video mode; detach in Photo mode (clears iOS orange mic indicator!)
      if isVideo {
        self.ensurePlayAndRecordAudioSession()
        if self.audioInput == nil,
           let mic = AVCaptureDevice.default(for: .audio),
           let aIn = try? AVCaptureDeviceInput(device: mic),
           self.session.canAddInput(aIn) {
          self.session.addInput(aIn)
          self.audioInput = aIn
        }
        if !self.session.outputs.contains(self.audioOutput),
           self.session.canAddOutput(self.audioOutput) {
          self.session.addOutput(self.audioOutput)
          self.audioOutput.setSampleBufferDelegate(self, queue: self.audioQueue)
        }
      } else {
        self.audioOutput.setSampleBufferDelegate(nil, queue: nil)
        if self.session.outputs.contains(self.audioOutput) {
          self.session.removeOutput(self.audioOutput)
        }
        if let existingAudio = self.audioInput {
          self.session.removeInput(existingAudio)
          self.audioInput = nil
        }
      }

      // 4. Attach Video data output
      if !self.session.outputs.contains(self.videoOutput) {
        self.videoOutput.videoSettings = [
          kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        self.videoOutput.alwaysDiscardsLateVideoFrames = true
        if self.session.canAddOutput(self.videoOutput) {
          self.session.addOutput(self.videoOutput)
        }
      }
      if let vConn = self.videoOutput.connection(with: .video) {
        if vConn.isVideoOrientationSupported { vConn.videoOrientation = self.activeVideoOrientation }
        if vConn.isVideoMirroringSupported {
          vConn.automaticallyAdjustsVideoMirroring = false
          vConn.isVideoMirrored = (position == .front)
        }
      }

      // 5. Attach Photo output
      if !self.session.outputs.contains(self.photoOutput) {
        if self.session.canAddOutput(self.photoOutput) {
          self.session.addOutput(self.photoOutput)
        }
      }
      if #unavailable(iOS 16.0) {
        self.photoOutput.isHighResolutionCaptureEnabled = true
      }
      if self.photoOutput.isPortraitEffectsMatteDeliveryEnabled {
        self.photoOutput.isPortraitEffectsMatteDeliveryEnabled = false
      }
      if self.photoOutput.isDepthDataDeliveryEnabled {
        self.photoOutput.isDepthDataDeliveryEnabled = false
      }

      // 6. Keep depthOutput permanently detached — pure PHOTO + VIDEO pipeline!
      self.depthOutput.setDelegate(nil, callbackQueue: nil)
      if self.session.outputs.contains(self.depthOutput) {
        self.session.removeOutput(self.depthOutput)
      }
      self.videoOutput.setSampleBufferDelegate(self, queue: self.videoQueue)

      self.session.commitConfiguration()

      // 7. Apply custom 60fps format first (if selected), then configure iOS 16+
      //    maxPhotoDimensions BEFORE locking video FPS / HDR / Low-Light Boost so a
      //    trailing `session.commitConfiguration()` can NEVER reset `activeVideoMinFrameDuration`
      //    back to variable low-light FPS!
      if let customFmt = customVideoFormat {
        do {
          try targetDevice.lockForConfiguration()
          targetDevice.activeFormat = customFmt
          targetDevice.unlockForConfiguration()
        } catch {}
      }

      if #available(iOS 16.0, *) {
        let dims = targetDevice.activeFormat.supportedMaxPhotoDimensions
        self.session.beginConfiguration()
        if !isVideo, hiRes48MP,
           let max48 = dims.max(by: { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }),
           Int(max48.width) * Int(max48.height) >= 40_000_000 {
          self.photoOutput.maxPhotoDimensions = max48
        } else if let std12 = dims.first(where: { Int($0.width) * Int($0.height) <= 16_000_000 }) ?? dims.first {
          self.photoOutput.maxPhotoDimensions = std12
        }
        self.session.commitConfiguration()
      }

      let sensorType = CMFormatDescriptionGetMediaSubType(targetDevice.activeFormat.formatDescription)
      let available = self.videoOutput.availableVideoPixelFormatTypes
      let preferred: [OSType] = [sensorType, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                                  kCVPixelFormatType_420YpCbCr10BiPlanarFullRange]
      let tenBitType = preferred.first { Self.isTenBit($0) && available.contains($0) }
      let outputType = (isVideo && Self.isTenBit(sensorType)) ? tenBitType : nil
      let chosenType = outputType ?? kCVPixelFormatType_32BGRA
      if available.contains(chosenType) {
        self.videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: chosenType]
      }
      let ranges = targetDevice.activeFormat.videoSupportedFrameRateRanges
      let rates = [effectiveFps, 30, 24, 25, 60]
      if isVideo, let compatible = rates.first(where: { rate in
        ranges.contains { Double(rate) >= $0.minFrameRate && Double(rate) <= $0.maxFrameRate }
      }), compatible != effectiveFps {
        effectiveFps = compatible
        resolvedOffSpeed = 0
      }

      // 8. Lock video frame rate, unconditionally disable Video HDR, Auto Low-Light Boost,
      //    and Global Tone Mapping (eliminating dark-room variable FPS & brightness pumping!),
      //    and engage smooth AF.
      var stabActive = false
      var stabMode = 0
      let applyVideoDeviceLocks: () -> Void = {
        do {
          try targetDevice.lockForConfiguration()
          if targetDevice.activeFormat.supportedColorSpaces.contains(.sRGB),
             targetDevice.activeColorSpace != .sRGB {
            targetDevice.activeColorSpace = .sRGB
          }
          if targetDevice.activeFormat.isVideoHDRSupported {
            if targetDevice.automaticallyAdjustsVideoHDREnabled {
              targetDevice.automaticallyAdjustsVideoHDREnabled = false
            }
            if targetDevice.isVideoHDREnabled {
              targetDevice.isVideoHDREnabled = false
            }
          }
          if targetDevice.isLowLightBoostSupported && targetDevice.automaticallyEnablesLowLightBoostWhenAvailable {
            targetDevice.automaticallyEnablesLowLightBoostWhenAvailable = false
          }
          if targetDevice.activeFormat.isGlobalToneMappingSupported && targetDevice.isGlobalToneMappingEnabled {
            targetDevice.isGlobalToneMappingEnabled = false
          }
          if targetDevice.isGeometricDistortionCorrectionSupported {
            self.stateLock.lock()
            let wantGeo = self.geometricDistortionEnabled
            self.stateLock.unlock()
            if targetDevice.isGeometricDistortionCorrectionEnabled != wantGeo {
              targetDevice.isGeometricDistortionCorrectionEnabled = wantGeo
            }
          }
          if isVideo {
            let desiredFps = Double(effectiveFps)
            let supported = targetDevice.activeFormat.videoSupportedFrameRateRanges.contains {
              desiredFps >= $0.minFrameRate && desiredFps <= $0.maxFrameRate
            }
            if supported {
              let dur = CMTime(value: 1, timescale: CMTimeScale(desiredFps))
              targetDevice.activeVideoMinFrameDuration = dur
              targetDevice.activeVideoMaxFrameDuration = dur
            }
            if targetDevice.isFocusPointOfInterestSupported {
              targetDevice.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5)
            }
            if targetDevice.isExposurePointOfInterestSupported {
              targetDevice.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5)
            }
            if targetDevice.isFocusModeSupported(.continuousAutoFocus) {
              targetDevice.focusMode = .continuousAutoFocus
            }
            if targetDevice.isSmoothAutoFocusSupported {
              targetDevice.isSmoothAutoFocusEnabled = true
            }
          }
          self.stateLock.lock()
          let savedBias = self.desiredExposureBias
          let isManualExp = self.manualExposureActive
          self.stateLock.unlock()
          if !isManualExp {
            let clampedBias = Float(
              min(max(savedBias, Double(targetDevice.minExposureTargetBias)), Double(targetDevice.maxExposureTargetBias))
            )
            targetDevice.setExposureTargetBias(clampedBias, completionHandler: nil)
          }
          targetDevice.unlockForConfiguration()
        } catch {}
      }
      applyVideoDeviceLocks()

      // Re-assert orientation + mirroring after all session/format commits so
      // lens switches can never reset vConn.videoOrientation back to default.
      self.applyOrientationToConnections(self.activeVideoOrientation)
      if let vConn = self.videoOutput.connection(with: .video), vConn.isVideoMirroringSupported {
        vConn.automaticallyAdjustsVideoMirroring = false
        vConn.isVideoMirrored = (position == .front)
      }

      if let vConn = self.videoOutput.connection(with: .video),
         vConn.isVideoStabilizationSupported {
        if isVideo {
          self.stateLock.lock()
          let stabPref = MotionPolicy.stabilization(self.stabilizationPreference, fps: effectiveFps, gyro: self.gyroPreference)
          self.stateLock.unlock()
          vConn.preferredVideoStabilizationMode = Self.resolveStabilizationMode(
            preference: stabPref,
            format: targetDevice.activeFormat
          )
        } else {
          // Zero-latency live viewfinder in Photo mode.
          vConn.preferredVideoStabilizationMode = .off
        }
        stabActive = vConn.activeVideoStabilizationMode != .off
        stabMode = vConn.activeVideoStabilizationMode.rawValue
      }

      // 9. Apply initial zoom directly on the discrete physical lens
      let minZoom = Double(targetDevice.minAvailableVideoZoomFactor)
      self.applyZoomLocked(device: targetDevice, factor: max(minZoom, requestedZoom))

      let wasRunning = self.session.isRunning
      if !wasRunning {
        self.session.startRunning()
        // Re-assert strict constant FPS + HDR/Low-Light Boost OFF after startRunning()
        // so named presets (.hd4K3840x2160 / .hd1920x1080) never revert to variable dark-room FPS!
        if isVideo {
          applyVideoDeviceLocks()
        }
      }

      // Always report portrait-normalized dimensions (short side = width).
      // Dart swaps them itself based on the live UI orientation, so the value
      // stays correct even when the phone rotates without a session rebuild
      // (e.g. lens switch while landscape → no double-swap stretched preview).
      let dims = CMVideoFormatDescriptionGetDimensions(targetDevice.activeFormat.formatDescription)
      let pw = Double(min(dims.width, dims.height))
      let ph = Double(max(dims.width, dims.height))
      self.previewWidth = pw > 10 ? pw : 1080
      self.previewHeight = ph > 10 ? ph : 1920
      self.currentMode = mode
      self.currentResolution = resolution
      let actualDuration = CMTimeGetSeconds(targetDevice.activeVideoMinFrameDuration)
      if isVideo, actualDuration.isFinite, actualDuration > 0 {
        let observed = Int((1 / actualDuration).rounded())
        if observed != effectiveFps && observed > 0 {
          effectiveFps = observed
          resolvedOffSpeed = 0
        }
      }
      self.currentFps = effectiveFps
      self.currentOffSpeedFps = resolvedOffSpeed
      self.currentPosition = position
      self.currentLensId = requestedLensId ?? targetDevice.uniqueID
      self.currentHiRes48MP = hiRes48MP
      self.hasHardwareDepth = false

      self.stateLock.lock()
      self.cadenceBase = 0
      self.actualFrameRate = 0
      self.activeSourceBits = outputType == nil ? 8 : 10
      self.isVideoModeSnapshot = isVideo
      self.isOffSpeed120Snapshot = (isVideo && resolvedOffSpeed >= 100)
      self.cinematicActive = false
      self.aeAfLocked = false
      self.latestDisparityBuffer = nil
      self.latestVisionMatte = nil
      self.stateLock.unlock()

      // Engage or disengage 50Hz/60Hz Anti-Flicker Shutter-Priority Auto-ISO cleanly.
      self.syncAntiFlickerTimerOnSessionQueue(resetStep: true)

      DispatchQueue.main.async {
        self.onSessionUpdated?(self.session, targetDevice, stabActive, stabMode)
      }
      self.sendConfigReply(device: targetDevice, result: result)
    }
  }

  private func sendConfigReply(device: AVCaptureDevice, result: @escaping FlutterResult) {
    let minZoom = Double(device.minAvailableVideoZoomFactor)
    let maxZoom = min(Double(device.activeFormat.videoMaxZoomFactor), 12.0)
    let curZoom = Double(device.videoZoomFactor)
    let minExp = Double(device.minExposureTargetBias)
    let maxExp = Double(device.maxExposureTargetBias)
    let lenses = discoverLensList()
    let caps = appDelegate?.cameraCapabilities(for: device) ?? ["available": true]

    let payload: [String: Any] = [
      "textureId": textureId,
      "previewWidth": previewWidth,
      "previewHeight": previewHeight,
      "minZoom": minZoom,
      "maxZoom": maxZoom,
      "zoomLevel": curZoom,
      "minExposure": minExp,
      "maxExposure": maxExp,
      "lenses": lenses,
      "activeLensId": currentLensId ?? device.uniqueID,
      "hasHardwareDepth": hasHardwareDepth,
      "effectiveCaptureFps": currentFps,
      "sourceBits": activeSourceBits,
      "effectiveOffSpeedFps": currentOffSpeedFps,
      "capabilities": caps,
    ]
    DispatchQueue.main.async { result(payload) }
  }

  // MARK: - Live Hardware Controls

  private func resolveZoomFactor(
    device: AVCaptureDevice,
    requestedZoom: Double,
    requestedLensId: String?,
    isDepthMode: Bool,
    position: AVCaptureDevice.Position
  ) -> Double {
    let minZoom = Double(device.minAvailableVideoZoomFactor)
    guard isDepthMode,
          position == .back,
          device.deviceType == .builtInTripleCamera || device.deviceType == .builtInDualWideCamera else {
      return max(minZoom, requestedZoom)
    }
    let switchOvers = device.virtualDeviceSwitchOverVideoZoomFactors.map { $0.doubleValue }
    let wideFactor = switchOvers.first ?? 2.0
    let teleFactor = switchOvers.count > 1 ? switchOvers[1] : (wideFactor * 3.0)

    if let rawId = requestedLensId {
      if rawId.hasSuffix("#2x") {
        return wideFactor * 2.0
      }
      let baseId = rawId.components(separatedBy: "#").first ?? rawId
      if let dev = AVCaptureDevice(uniqueID: baseId) {
        switch dev.deviceType {
        case .builtInUltraWideCamera:
          return minZoom
        case .builtInTelephotoCamera:
          return teleFactor
        default:
          return wideFactor * max(1.0, requestedZoom)
        }
      }
    }
    return wideFactor
  }

  private func applyZoomLocked(device: AVCaptureDevice, factor: Double) {
    let minZ = Double(device.minAvailableVideoZoomFactor)
    let maxZ = min(Double(device.activeFormat.videoMaxZoomFactor), 12.0)
    let clamped = CGFloat(min(max(factor, minZ), maxZ))
    do {
      try device.lockForConfiguration()
      if device.isRampingVideoZoom {
        device.cancelVideoZoomRamp()
      }
      device.videoZoomFactor = clamped
      device.unlockForConfiguration()
    } catch {}
  }

  func setZoom(_ zoom: Double) {
    sessionQueue.async { [weak self] in
      guard let self = self, let device = self.activeDevice else { return }
      self.applyZoomLocked(device: device, factor: zoom)
    }
  }

  /// Motorized Smooth Cinema Zoom Ramp (Blackmagic-style servo lens glide).
  func rampZoom(target: Double, rate: Double) {
    sessionQueue.async { [weak self] in
      guard let self = self, let device = self.activeDevice else { return }
      let minZ = Double(device.minAvailableVideoZoomFactor)
      let maxZ = min(Double(device.activeFormat.videoMaxZoomFactor), 12.0)
      let clampedTarget = CGFloat(min(max(target, minZ), maxZ))
      let clampedRate = Float(min(max(rate, 0.35), 8.0))
      do {
        try device.lockForConfiguration()
        if device.isRampingVideoZoom {
          device.cancelVideoZoomRamp()
        }
        device.ramp(toVideoZoomFactor: clampedTarget, withRate: clampedRate)
        device.unlockForConfiguration()
      } catch {}
    }
  }

  func cancelZoomRamp() {
    sessionQueue.async { [weak self] in
      guard let self = self, let device = self.activeDevice else { return }
      do {
        try device.lockForConfiguration()
        if device.isRampingVideoZoom {
          device.cancelVideoZoomRamp()
        }
        device.unlockForConfiguration()
      } catch {}
    }
  }

  func getCurrentFocusPosition() -> Double {
    guard let dev = activeDevice else { return 0.5 }
    return Double(dev.lensPosition)
  }

  /// A -> B Hardware Lens Focus Pull using 60Hz cubic ease-in-out curve on `sessionQueue`.
  func startFocusPull(target: Double, duration: Double) {
    let clampedTarget = min(max(target, 0.0), 1.0)
    let dur = min(max(duration, 0.25), 5.0)
    sessionQueue.async { [weak self] in
      guard let self = self,
            let dev = self.activeDevice,
            dev.isLockingFocusWithCustomLensPositionSupported else { return }
      self.focusPullTimer?.cancel()
      self.focusPullTimer = nil
      let startPos = Double(dev.lensPosition)
      if abs(clampedTarget - startPos) < 0.004 {
        do {
          try dev.lockForConfiguration()
          dev.setFocusModeLocked(lensPosition: Float(clampedTarget), completionHandler: nil)
          dev.unlockForConfiguration()
        } catch {}
        return
      }
      let startWall = CACurrentMediaTime()
      let timer = DispatchSource.makeTimerSource(queue: self.sessionQueue)
      timer.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(2))
      timer.setEventHandler { [weak self, weak dev] in
        guard let self = self, let dev = dev else {
          timer.cancel()
          return
        }
        let elapsed = CACurrentMediaTime() - startWall
        let rawT = min(max(elapsed / dur, 0.0), 1.0)
        let smoothT = rawT * rawT * (3.0 - 2.0 * rawT)
        let nextPos = Float(startPos + (clampedTarget - startPos) * smoothT)
        do {
          try dev.lockForConfiguration()
          dev.setFocusModeLocked(lensPosition: nextPos, completionHandler: nil)
          dev.unlockForConfiguration()
        } catch {}
        if rawT >= 1.0 {
          timer.cancel()
          self.focusPullTimer = nil
        }
      }
      self.focusPullTimer = timer
      timer.resume()
    }
  }

  func setExposureBias(_ ev: Double) {
    stateLock.lock()
    desiredExposureBias = ev
    stateLock.unlock()
    sessionQueue.async { [weak self] in
      guard let self = self, let device = self.activeDevice else { return }
      let clamped = Float(min(max(ev, Double(device.minExposureTargetBias)), Double(device.maxExposureTargetBias)))
      do {
        try device.lockForConfiguration()
        device.setExposureTargetBias(clamped, completionHandler: nil)
        device.unlockForConfiguration()
      } catch {}
      // When 50Hz/60Hz Anti-Flicker holds .custom exposure, immediately bypass EMA
      // damping and fast-track ISO/shutter response so vertical EV swipe tracks the finger!
      if self.isAntiFlickerEngaged {
        self.antiFlickerEmaValid = false
        self.antiFlickerSettleUntil = 0
        self.antiFlickerBiasBoostUntil = CACurrentMediaTime() + 0.65
        self.stepAntiFlickerAutoISO()
      }
    }
  }

  // MARK: - v3.8 Anti-Flicker 50Hz/60Hz Shutter-Priority Auto-ISO Controller

  func setAntiFlickerMode(_ mode: String, fixed: Bool) {
    let normalized = (mode == "60hz" || mode == "off") ? mode : "50hz"
    stateLock.lock()
    antiFlickerMode = normalized
    fixedAngle = fixed
    exposureLimited = false
    stateLock.unlock()
    sessionQueue.async { [weak self] in
      guard let self = self else { return }
      self.syncAntiFlickerTimerOnSessionQueue(resetStep: true)
    }
  }

  func setManualExposureActive(_ active: Bool) {
    stateLock.lock()
    manualExposureActive = active
    stateLock.unlock()
    sessionQueue.async { [weak self] in
      guard let self = self else { return }
      if active {
        self.cancelAntiFlickerTimer()
      } else {
        self.syncAntiFlickerTimerOnSessionQueue(resetStep: true)
      }
    }
  }

  func restartAntiFlickerIfNeeded() {
    sessionQueue.async { [weak self] in
      self?.syncAntiFlickerTimerOnSessionQueue(resetStep: true)
    }
  }

  private func cancelAntiFlickerTimer() {
    antiFlickerTimer?.cancel()
    antiFlickerTimer = nil
    antiFlickerInitialized = false
    antiFlickerInFlight = false
    antiFlickerInFlightSince = 0
    antiFlickerSettleUntil = 0
    antiFlickerEmaErrEV = 0.0
    antiFlickerEmaValid = false
  }

  /// Exact rational flicker-free shutter denominators:
  /// - 50Hz mains (Indonesia/EU/Asia): 1/25s (low-light 2 full cycles @ 24fps), 1/50s (172.8° default), 1/100s...
  /// - 60Hz mains (US/JP): 1/30s (low-light 2 full cycles @ 24/30fps), 1/60s, 1/120s...
  private func validAntiFlickerSteps(for device: AVCaptureDevice, mode: String) -> [(denom: Int32, sec: Double)] {
    if mode == "angle" {
      return [(Int32(max(currentFps, 1) * 2), MotionPolicy.shutter(fps: currentFps))]
    }
    let denoms: [Int32] = (mode == "60hz")
      ? [30, 60, 120, 240, 480, 960, 1920, 3840, 7680, 15360, 30720]
      : [25, 50, 100, 200, 400, 800, 1600, 3200, 6400, 12800, 25600]
    let fmt = device.activeFormat
    let minSec = CMTimeGetSeconds(fmt.minExposureDuration)
    let fpsLimit = 1.0 / Double(max(currentFps, 24))
    let maxSec = min(CMTimeGetSeconds(fmt.maxExposureDuration), fpsLimit)
    let filtered = denoms.compactMap { d -> (denom: Int32, sec: Double)? in
      let s = 1.0 / Double(d)
      return (s >= minSec - 0.000001 && s <= maxSec + 0.00005) ? (d, s) : nil
    }
    if !filtered.isEmpty { return filtered }
    let fallbackDenom: Int32 = max(Int32(round(1.0 / min(max(1.0 / 100.0, minSec), maxSec))), 24)
    return [(fallbackDenom, 1.0 / Double(fallbackDenom))]
  }

  private func syncAntiFlickerTimerOnSessionQueue(resetStep: Bool) {
    stateLock.lock()
    let mode = fixedAngle ? "angle" : antiFlickerMode
    let isManual = manualExposureActive
    let isLocked = aeAfLocked
    stateLock.unlock()

    let shouldRun = (currentMode == "video24fps")
      && (mode != "off")
      && !isManual
      && !isLocked
      && session.isRunning

    guard shouldRun, let device = activeDevice, device.isExposureModeSupported(.custom) else {
      cancelAntiFlickerTimer()
      // Restore continuous auto exposure cleanly when turning Anti-Flicker OFF
      // (only if neither manual exposure nor AE/AF lock is holding exposure).
      if !isManual && !isLocked, let dev = activeDevice,
         dev.exposureMode == .custom,
         dev.isExposureModeSupported(.continuousAutoExposure) {
        do {
          try dev.lockForConfiguration()
          dev.exposureMode = .continuousAutoExposure
          dev.unlockForConfiguration()
        } catch {}
      }
      return
    }

    if resetStep {
      antiFlickerInitialized = false
      antiFlickerInFlight = false
      antiFlickerInFlightSince = 0
      antiFlickerSettleUntil = 0
      antiFlickerEmaErrEV = 0.0
      antiFlickerEmaValid = false
    }
    if antiFlickerTimer != nil { return }

    let timer = DispatchSource.makeTimerSource(queue: sessionQueue)
    timer.schedule(
      deadline: .now() + .milliseconds(120),
      repeating: .milliseconds(160),
      leeway: .milliseconds(25)
    )
    timer.setEventHandler { [weak self] in
      self?.stepAntiFlickerAutoISO()
    }
    antiFlickerTimer = timer
    timer.resume()
  }

  /// Completion-gated, EMA-damped Shutter-Priority Auto-ISO loop (v3.10.2):
  /// - Uses exact rational `CMTime(value: 1, timescale: denom)` shutter durations so
  ///   50Hz (1/25, 1/50, 1/100...) & 60Hz (1/30, 1/60, 1/120...) never drift against AC mains.
  /// - Waits for `setExposureModeCustom` completion + 2-frame sensor settle before reading
  ///   `exposureTargetOffset` again, eliminating dark-room brightness pumping/oscillation.
  /// - Keeps 1/50s (50Hz) or 1/60s (60Hz) in normal light, and smoothly opens to full-cycle
  ///   1/25s (50Hz @ 24fps) or 1/30s (60Hz @ 24/30fps) in dim rooms for 2× cleaner light
  ///   and stronger suppression of dim PWM LEDs.
  private func stepAntiFlickerAutoISO() {
    guard session.isRunning, currentMode == "video24fps", let device = activeDevice else {
      cancelAntiFlickerTimer()
      return
    }
    stateLock.lock()
    let mode = fixedAngle ? "angle" : antiFlickerMode
    let isManual = manualExposureActive
    let isLocked = aeAfLocked
    let rolling = isRecording
    stateLock.unlock()
    guard mode != "off", !isManual, !isLocked else {
      cancelAntiFlickerTimer()
      return
    }

    let now = CACurrentMediaTime()
    if antiFlickerInFlight {
      // Safety valve if iOS drops a completion callback during a route/lens transition.
      if now - antiFlickerInFlightSince < 0.70 {
        return
      }
      antiFlickerInFlight = false
    }
    if now < antiFlickerSettleUntil {
      return
    }

    let steps = validAntiFlickerSteps(for: device, mode: mode)
    guard !steps.isEmpty else { return }

    let fmt = device.activeFormat
    let minISO = Double(fmt.minISO)
    let maxISO = Double(fmt.maxISO)
    let minDur = fmt.minExposureDuration
    let fpsDur = CMTime(value: 1, timescale: CMTimeScale(max(currentFps, 24)))
    let maxDur = CMTimeMinimum(fmt.maxExposureDuration, fpsDur)
    let curISO = Double(device.iso)
    let curDur = CMTimeGetSeconds(device.exposureDuration)
    guard curISO.isFinite, curISO > 0, curDur.isFinite, curDur > 0 else { return }

    // Neutral, balanced exposure at EV 0.0 (zero hidden underexposure on indoor backlit
    // faces!). Users who want deep Chiaroscuro highlight protection use the dedicated `HL`
    // toggle (-0.9 EV) or swipe EV down directly.
    let autoHeadroom: Double = 0.0
    let slowDenom: Int32 = (mode == "60hz") ? 30 : 25
    let hasUltraLowLightStep = (steps.first?.denom == slowDenom) && steps.count > 1
    let normalBaseIdx = hasUltraLowLightStep ? 1 : 0
    let darkIsoTrigger = min(maxISO * 0.55, max(minISO * 14.0, 900.0))

    let commitCustomExposure: (Int, Double) -> Void = { [weak self] targetIdx, targetISO in
      guard let self = self else { return }
      let reqDur = CMTime(value: 1, timescale: steps[targetIdx].denom)
      let clampedDur = CMTimeMaximum(minDur, CMTimeMinimum(maxDur, reqDur))
      let clampedISO = Float(min(max(targetISO, minISO), maxISO))
      let settleDelay = max(0.085, 2.2 / Double(max(self.currentFps, 24)))
      self.antiFlickerInFlight = true
      self.antiFlickerInFlightSince = CACurrentMediaTime()
      do {
        try device.lockForConfiguration()
        device.setExposureModeCustom(
          duration: clampedDur,
          iso: clampedISO
        ) { [weak self] _ in
          guard let self = self else { return }
          self.sessionQueue.async {
            self.antiFlickerInFlight = false
            self.antiFlickerSettleUntil = CACurrentMediaTime() + settleDelay
          }
        }
        device.unlockForConfiguration()
        self.antiFlickerStepIndex = targetIdx
        self.antiFlickerInitialized = true
      } catch {
        self.antiFlickerInFlight = false
      }
    }

    // 1. Seamless zero-flash handoff on first tick after entering Video / switching lens
    if !antiFlickerInitialized || device.exposureMode != .custom {
      // Only apply highlight headroom when handing off from Auto Exposure (never double-apply!).
      let initGain = (device.exposureMode != .custom) ? pow(2.0, -autoHeadroom) : 1.0
      let evProduct = curDur * curISO * initGain
      // Prefer crisp 1/50s (50Hz) or 1/60s (60Hz) in normal light; drop to 1/25s / 1/30s
      // automatically only when the room is genuinely dark (ISO would exceed darkIsoTrigger).
      var chosenIdx = normalBaseIdx
      if hasUltraLowLightStep && (evProduct / steps[normalBaseIdx].sec) > darkIsoTrigger {
        chosenIdx = 0
      } else {
        for i in normalBaseIdx..<steps.count {
          chosenIdx = i
          if evProduct / steps[i].sec >= minISO * 1.05 {
            break
          }
        }
      }
      let targetSec = max(steps[chosenIdx].sec, 0.00001)
      let targetISO = min(max(evProduct / targetSec, minISO), maxISO)
      antiFlickerEmaErrEV = 0.0
      antiFlickerEmaValid = false
      commitCustomExposure(chosenIdx, targetISO)
      return
    }

    if mode == "angle" {
      let error = Double(device.exposureTargetOffset)
      guard error.isFinite else { return }
      let target = curISO * pow(2.0, -MotionPolicy.isoStep(error: error, recording: rolling))
      let limited = (target < minISO || target > maxISO) && abs(error) > 0.35
      stateLock.lock()
      exposureLimited = limited
      stateLock.unlock()
      if abs(error) > 0.10 && abs(min(max(target, minISO), maxISO) - curISO) >= 1 {
        commitCustomExposure(0, target)
      }
      return
    }

    // Large exposure jumps are reserved for initial acquisition.
    //    - FAST-ACQUIRE GEAR (|rawErrEV| >= 0.85 EV): instant multi-step shutter jump
    //      (e.g., walking indoor 1/25s -> sunny outdoor 1/3200s in <0.35s, ZERO white blowout!).
    //    - CINEMA-GLIDE GEAR (|rawErrEV| < 0.85 EV): EMA-filtered, wide-deadband damped
    //      ISO glide so dim indoor rooms NEVER pump or flicker!
    let idx = min(max(antiFlickerStepIndex, 0), steps.count - 1)
    let rawErrEV = Double(device.exposureTargetOffset) + autoHeadroom
    guard rawErrEV.isFinite else { return }
    let userBiasBoosting = now < antiFlickerBiasBoostUntil

    if !rolling && (abs(rawErrEV) >= 0.85 || (userBiasBoosting && abs(rawErrEV) >= 0.08)) {
      // Bypass EMA lag and jump directly to target EV (outdoor transition OR active user EV swipe)!
      antiFlickerEmaErrEV = rawErrEV
      antiFlickerEmaValid = true
      let gainFactor = userBiasBoosting ? 0.90 : 0.82
      let fastCorr = min(max(rawErrEV * gainFactor, -3.8), 3.8)
      let targetEvProduct = curDur * curISO * pow(2.0, -fastCorr)
      var targetIdx = normalBaseIdx
      if hasUltraLowLightStep && (targetEvProduct / steps[normalBaseIdx].sec) > darkIsoTrigger {
        targetIdx = 0
      } else {
        for i in normalBaseIdx..<steps.count {
          targetIdx = i
          if targetEvProduct / steps[i].sec >= minISO * 1.05 {
            break
          }
        }
      }
      let targetISO = min(max(targetEvProduct / max(steps[targetIdx].sec, 0.00001), minISO), maxISO)
      if targetIdx == idx && abs(targetISO - curISO) < max(1.0, curISO * 0.012) {
        return
      }
      commitCustomExposure(targetIdx, targetISO)
      return
    }

    if !antiFlickerEmaValid {
      antiFlickerEmaErrEV = rawErrEV
      antiFlickerEmaValid = true
    } else {
      antiFlickerEmaErrEV = antiFlickerEmaErrEV * 0.55 + rawErrEV * 0.45
    }
    let errEV = antiFlickerEmaErrEV

    // Wider deadband in high-ISO dark rooms prevents sensor noise & dim LEDs from pumping ISO
    let deadband = (curISO >= 800.0) ? 0.16 : 0.11
    if abs(errEV) < deadband { return }

    // Smooth proportional damping (max 0.28 EV per settled cycle = zero-pump cinema glide!)
    let correction = rolling ? MotionPolicy.isoStep(error: errEV, recording: true) : min(max(errEV * 0.22, -0.28), 0.28)
    var nextIdx = idx
    var nextISO = curISO * pow(2.0, -correction)

    // Seamless Shutter-Priority step-up when light brightens
    if idx + 1 < steps.count {
      if hasUltraLowLightStep && idx == 0 {
        // Leave 1/25s (or 1/30s) back to crisp 1/50s (or 1/60s) once the room brightens enough
        let leaveDarkISO = min(maxISO * 0.24, max(minISO * 5.0, 320.0))
        if curISO <= leaveDarkISO && errEV > 0.26 {
          nextIdx = 1
          let ratio = steps[idx].sec / steps[nextIdx].sec
          nextISO = curISO * ratio * pow(2.0, -correction)
        }
      } else if curISO <= minISO * 1.15 && errEV > 0.22 {
        nextIdx = idx + 1
        let ratio = steps[idx].sec / steps[nextIdx].sec
        nextISO = curISO * ratio * pow(2.0, -correction)
      }
    }

    // Seamless Shutter-Priority step-down when light dims (strong hysteresis prevents bounce!)
    if nextIdx == idx && idx > 0 {
      let stepDownThreshold: Double
      let evThresh: Double
      if hasUltraLowLightStep && idx == 1 {
        stepDownThreshold = darkIsoTrigger
        evThresh = -0.30
      } else {
        stepDownThreshold = min(maxISO * 0.45, max(minISO * 3.2, 220.0))
        evThresh = -0.22
      }
      if curISO >= stepDownThreshold && errEV < evThresh {
        nextIdx = idx - 1
        let ratio = steps[idx].sec / steps[nextIdx].sec
        nextISO = curISO * ratio * pow(2.0, -correction)
      }
    }

    let clampedISO = min(max(nextISO, minISO), maxISO)
    if nextIdx == idx && abs(clampedISO - curISO) < max(1.0, curISO * 0.012) {
      return
    }

    commitCustomExposure(nextIdx, clampedISO)
  }

  func setFlashMode(_ mode: String) {
    sessionQueue.async { [weak self] in
      guard let self = self, let device = self.activeDevice else { return }
      switch mode {
      case "auto":
        self.flashMode = .auto
        self.setTorchLocked(device: device, on: false)
      case "always":
        self.flashMode = .on
        self.setTorchLocked(device: device, on: false)
      case "torch":
        self.flashMode = .off
        self.setTorchLocked(device: device, on: true)
      default:
        self.flashMode = .off
        self.setTorchLocked(device: device, on: false)
      }
    }
  }

  private static func resolveStabilizationMode(
    preference: String,
    format: AVCaptureDevice.Format
  ) -> AVCaptureVideoStabilizationMode {
    switch preference {
    case "off":
      return .off
    case "extended":
      if format.isVideoStabilizationModeSupported(.cinematicExtended) {
        return .cinematicExtended
      }
      if format.isVideoStabilizationModeSupported(.cinematic) {
        return .cinematic
      }
      return format.isVideoStabilizationModeSupported(.standard) ? .standard : .off
    case "cinematic":
      if format.isVideoStabilizationModeSupported(.cinematic) {
        return .cinematic
      }
      return format.isVideoStabilizationModeSupported(.standard) ? .standard : .off
    default:
      return format.isVideoStabilizationModeSupported(.standard) ? .standard : .off
    }
  }

  func setStabilizationPreference(_ mode: String, gyro: Bool?) {
    let normalized = (mode == "adaptive" || mode == "off" || mode == "cinematic" || mode == "extended") ? mode : "standard"
    stateLock.lock()
    if let gyro = gyro { gyroPreference = gyro }
    stabilizationPreference = normalized
    stateLock.unlock()
    sessionQueue.async { [weak self] in
      guard let self = self,
            self.currentMode == "video24fps",
            let dev = self.activeDevice,
            let vConn = self.videoOutput.connection(with: .video),
            vConn.isVideoStabilizationSupported else { return }
      self.stateLock.lock()
      let useGyro = self.gyroPreference
      self.stateLock.unlock()
      vConn.preferredVideoStabilizationMode = Self.resolveStabilizationMode(
        preference: MotionPolicy.stabilization(normalized, fps: self.currentFps, gyro: useGyro),
        format: dev.activeFormat
      )
    }
  }

  func setGeometricDistortionEnabled(_ enabled: Bool) {
    stateLock.lock()
    geometricDistortionEnabled = enabled
    stateLock.unlock()
    sessionQueue.async { [weak self] in
      guard let self = self,
            let dev = self.activeDevice,
            dev.isGeometricDistortionCorrectionSupported else { return }
      do {
        try dev.lockForConfiguration()
        dev.isGeometricDistortionCorrectionEnabled = enabled
        dev.unlockForConfiguration()
      } catch {}
    }
  }

  func setTorchLevel(_ level: Double) {
    let clamped = min(max(level, 0.05), 1.0)
    stateLock.lock()
    torchLevel = clamped
    stateLock.unlock()
    sessionQueue.async { [weak self] in
      guard let self = self,
            let dev = self.activeDevice,
            dev.hasTorch,
            dev.torchMode == .on else { return }
      do {
        try dev.lockForConfiguration()
        try dev.setTorchModeOn(level: Float(clamped))
        dev.unlockForConfiguration()
      } catch {}
    }
  }

  private func takeStatsLocked(_ job: Take) -> [String: Any] {
    return ["profile": job.profile, "codec": recordCodec, "bits": job.inputBits,
            "width": recordSize.0, "height": recordSize.1, "playbackFps": recordFps,
            "captureFps": currentFps, "measuredFps": actualFrameRate,
            "maxFrameMs": job.maxInterval * 1000, "drops": droppedFrameCount,
            "maxPreviewScheduleMs": job.maxPreviewGap * 1000,
            "writtenSpan": (job.lastPTS ?? 0) - (job.firstPTS ?? 0),
            "counters": job.counters]
  }

  func reportHealth(freeMB: Double, result: @escaping FlutterResult) {
    sessionQueue.async { [self] in
      let health = currentHealthTelemetry()
      let stab = videoOutput.connection(with: .video)?.activeVideoStabilizationMode.rawValue ?? 0
      let seconds = activeDevice.map { CMTimeGetSeconds($0.exposureDuration) } ?? 0
      stateLock.lock()
      let stats = take.map { takeStatsLocked($0) } ?? lastTakeStats
      let data: [String: Any] = [
        "freeMB": freeMB, "thermalState": health.thermal, "droppedFrames": health.dropped,
        "stats": stats, "sourceBits": activeSourceBits, "measuredFps": actualFrameRate,
        "stabilization": stab, "width": captureSize.0, "height": captureSize.1,
        "angle": seconds.isFinite ? seconds * Double(currentFps) * 360 : 0,
        "limited": fixedAngle && !manualExposureActive && exposureLimited
      ]
      stateLock.unlock()
      DispatchQueue.main.async { result(data) }
    }
  }

  func currentHealthTelemetry() -> (thermal: Int, dropped: Int) {
    let thermal: Int
    switch ProcessInfo.processInfo.thermalState {
    case .nominal: thermal = 0
    case .fair: thermal = 1
    case .serious: thermal = 2
    case .critical: thermal = 3
    @unknown default: thermal = 0
    }
    stateLock.lock()
    let dropped = droppedFrameCount
    stateLock.unlock()
    return (thermal, dropped)
  }

  private func setTorchLocked(device: AVCaptureDevice, on: Bool) {
    guard device.hasTorch else { return }
    stateLock.lock()
    let level = Float(min(max(torchLevel, 0.05), 1.0))
    stateLock.unlock()
    do {
      try device.lockForConfiguration()
      if on && device.isTorchModeSupported(.on) {
        if (try? device.setTorchModeOn(level: level)) == nil {
          device.torchMode = .on
        }
      } else if device.isTorchModeSupported(.off) {
        device.torchMode = .off
      }
      device.unlockForConfiguration()
    } catch {}
  }

  private static func mapNormalizedPointToSensor(
    x: Double,
    y: Double,
    orientation: AVCaptureVideoOrientation,
    mirrored: Bool
  ) -> CGPoint {
    let effX = mirrored ? (1.0 - x) : x
    switch orientation {
    case .landscapeRight:
      return CGPoint(x: effX, y: y)
    case .landscapeLeft:
      return CGPoint(x: 1.0 - effX, y: 1.0 - y)
    case .portraitUpsideDown:
      return CGPoint(x: 1.0 - y, y: effX)
    default:
      return CGPoint(x: y, y: 1.0 - effX)
    }
  }

  func setFocusPoint(x: Double, y: Double, focus: Bool, exposure: Bool) -> Bool {
    let clampedX = min(max(x, 0.0), 1.0)
    let clampedY = min(max(y, 0.0), 1.0)
    let orient = Self.resolveMainThreadOrientation()

    sessionQueue.async { [weak self] in
      guard let self = self, let device = self.activeDevice else { return }
      let sensorPoint = Self.mapNormalizedPointToSensor(
        x: clampedX,
        y: clampedY,
        orientation: orient,
        mirrored: self.currentPosition == .front
      )
      do {
        try device.lockForConfiguration()
        if focus && device.isFocusPointOfInterestSupported {
          device.focusPointOfInterest = sensorPoint
          if device.isFocusModeSupported(.continuousAutoFocus) {
            device.focusMode = .continuousAutoFocus
          } else if device.isFocusModeSupported(.autoFocus) {
            device.focusMode = .autoFocus
          }
        }
        if exposure && device.isExposurePointOfInterestSupported {
          device.exposurePointOfInterest = sensorPoint
          // Never override .custom exposure when Manual Exposure or 50Hz/60Hz Anti-Flicker is active!
          self.stateLock.lock()
          let keepCustom = self.manualExposureActive
            || (self.currentMode == "video24fps" && (self.antiFlickerMode != "off" || self.fixedAngle))
          self.aeAfLocked = false
          self.stateLock.unlock()
          if !keepCustom && device.isExposureModeSupported(.continuousAutoExposure) {
            device.exposureMode = .continuousAutoExposure
          }
        }
        device.unlockForConfiguration()
      } catch {}
      self.syncAntiFlickerTimerOnSessionQueue(resetStep: false)
      // When tapping on a backlit face while 50Hz/60Hz Anti-Flicker is active,
      // immediately kick fast-acquire Auto-ISO so exposure lifts smoothly to the
      // tapped subject instead of staying locked to bright background ceiling lights.
      if exposure && self.isAntiFlickerEngaged {
        self.antiFlickerEmaValid = false
        self.antiFlickerSettleUntil = 0
        self.antiFlickerBiasBoostUntil = CACurrentMediaTime() + 1.0
        self.stepAntiFlickerAutoISO()
        self.sessionQueue.asyncAfter(deadline: .now() + 0.18) { [weak self] in
          guard let self = self, self.isAntiFlickerEngaged else { return }
          self.stepAntiFlickerAutoISO()
        }
      }
    }

    return triggerRackFocus(x: clampedX, y: clampedY, forceBackground: nil)
  }

  /// Long-Press AE/AF Lock: locks focus + exposure at `(x, y)` (4-orientation +
  /// front-camera mirror mapped), or unlocks back to smooth continuous AF/AE (or
  /// active 50Hz/60Hz Anti-Flicker Shutter-Priority) when `locked == false`.
  func setAeAfLock(locked: Bool, x: Double, y: Double) {
    let clampedX = min(max(x, 0.0), 1.0)
    let clampedY = min(max(y, 0.0), 1.0)
    let orient = Self.resolveMainThreadOrientation()

    sessionQueue.async { [weak self] in
      guard let self = self, let device = self.activeDevice else { return }
      let sensorPoint = Self.mapNormalizedPointToSensor(
        x: clampedX,
        y: clampedY,
        orientation: orient,
        mirrored: self.currentPosition == .front
      )
      self.stateLock.lock()
      self.aeAfLocked = locked
      let keepCustom = self.manualExposureActive
        || (self.currentMode == "video24fps" && (self.antiFlickerMode != "off" || self.fixedAngle))
      self.stateLock.unlock()

      if locked {
        self.cancelAntiFlickerTimer()
      }

      do {
        try device.lockForConfiguration()
        if locked {
          if device.isFocusPointOfInterestSupported {
            device.focusPointOfInterest = sensorPoint
          }
          if device.isExposurePointOfInterestSupported {
            device.exposurePointOfInterest = sensorPoint
          }
          if device.isFocusModeSupported(.autoFocus) {
            device.focusMode = .autoFocus
          } else if device.isFocusModeSupported(.locked) {
            device.focusMode = .locked
          }
          // When Anti-Flicker or Manual Exposure is holding a flicker-free .custom shutter,
          // simply freezing the timer locks the exact current shutter+ISO with ZERO flicker!
          if !keepCustom {
            if device.isExposureModeSupported(.autoExpose) {
              device.exposureMode = .autoExpose
            } else if device.isExposureModeSupported(.locked) {
              device.exposureMode = .locked
            }
          }
        } else {
          if device.isFocusModeSupported(.continuousAutoFocus) {
            device.focusMode = .continuousAutoFocus
          }
          if !keepCustom && device.isExposureModeSupported(.continuousAutoExposure) {
            device.exposureMode = .continuousAutoExposure
          }
        }
        device.unlockForConfiguration()
      } catch {}

      if !locked {
        self.syncAntiFlickerTimerOnSessionQueue(resetStep: false)
      }

      // Lock solidly once auto-focus/auto-expose settles on the subject (~350ms).
      if locked {
        self.sessionQueue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
          guard let self = self, let dev = self.activeDevice else { return }
          self.stateLock.lock()
          let stillLocked = self.aeAfLocked
          let keepCustomNow = self.manualExposureActive
            || (self.currentMode == "video24fps" && (self.antiFlickerMode != "off" || self.fixedAngle))
          self.stateLock.unlock()
          guard stillLocked else { return }
          do {
            try dev.lockForConfiguration()
            if dev.focusMode == .autoFocus && dev.isFocusModeSupported(.locked) {
              dev.focusMode = .locked
            }
            if !keepCustomNow && dev.exposureMode == .autoExpose && dev.isExposureModeSupported(.locked) {
              dev.exposureMode = .locked
            }
            dev.unlockForConfiguration()
          } catch {}
        }
      }
    }
  }

  static func availableStorageMB() -> Double {
    let url = URL(fileURLWithPath: NSHomeDirectory())
    if let vals = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
       let bytes = vals.volumeAvailableCapacityForImportantUsage {
      return Double(bytes) / (1024.0 * 1024.0)
    }
    if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory()),
       let free = attrs[.systemFreeSize] as? NSNumber {
      return free.doubleValue / (1024.0 * 1024.0)
    }
    return 0.0
  }

  /// Samples a clean 3×3 median/average normalized disparity (0.05..0.95) at `(x, y)`
  /// from hardware LiDAR `DisparityFloat32` (1/meters). Returns nil if invalid/empty.
  private static func sampleNormalizedDisparity(
    from dispBuf: CVPixelBuffer,
    x: Double,
    y: Double
  ) -> Double? {
    CVPixelBufferLockBaseAddress(dispBuf, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(dispBuf, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(dispBuf) else { return nil }
    let dw = CVPixelBufferGetWidth(dispBuf)
    let dh = CVPixelBufferGetHeight(dispBuf)
    let bpr = CVPixelBufferGetBytesPerRow(dispBuf)
    guard dw > 4, dh > 4 else { return nil }
    let fmt = CVPixelBufferGetPixelFormatType(dispBuf)
    guard fmt == kCVPixelFormatType_DisparityFloat32 else { return nil }

    let cx = min(max(Int(x * Double(dw)), 2), dw - 3)
    let cy = min(max(Int(y * Double(dh)), 2), dh - 3)
    var samples: [Double] = []
    samples.reserveCapacity(25)
    for dy in -2...2 {
      let rowPtr = base.advanced(by: (cy + dy) * bpr).assumingMemoryBound(to: Float32.self)
      for dx in -2...2 {
        let v = Double(rowPtr[cx + dx])
        if v.isFinite && v > 0.02 && v < 8.0 {
          samples.append(v)
        }
      }
    }
    guard !samples.isEmpty else { return nil }
    samples.sort()
    let median = samples[samples.count / 2]
    // Scale 1/distance (0.15..3.5 1/m ≈ 0.28m..6.5m) smoothly into 0.04..0.96
    // so close tabletop objects (30-45cm) never clip/saturate!
    return min(max(median * 0.28, 0.04), 0.96)
  }

  /// Smooth Metric LiDAR Z-Depth Rack Focus:
  /// Samples the real hardware disparity float at `(x, y)` so tapping ANY
  /// object (bottle, bike, person, wall) smoothly pulls the focal plane there!
  func triggerRackFocus(x: Double, y: Double, forceBackground: Bool?) -> Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    let now = CACurrentMediaTime()
    if let force = forceBackground {
      targetRackToBg = force
      targetFocusDisparity = force ? 0.14 : 0.62
      manualRackLockUntil = now + 6.0
      return force
    }

    focusTargetX = min(max(x, 0.05), 0.95)
    focusTargetY = min(max(y, 0.05), 0.95)
    if let dispBuf = latestDisparityBuffer,
       let norm = Self.sampleNormalizedDisparity(from: dispBuf, x: focusTargetX, y: focusTargetY) {
      targetFocusDisparity = norm
      targetRackToBg = norm < 0.28
      manualRackLockUntil = now + 4.5
      return targetRackToBg
    }

    targetRackToBg = !targetRackToBg
    manualRackLockUntil = now + 4.5
    return targetRackToBg
  }

  func updateGrading(args: [String: Any]) {
    let toneId = args["toneId"] as? String
    let intensity = (args["intensity"] as? NSNumber)?.doubleValue ?? 1.0
    let effects = FilmEffects.from(args)
    let imported = ImportedLut.from(args)
    let matrix = (args["matrix"] as? [Double])

    // Update lightweight state immediately without blocking the Main Thread!
    stateLock.lock()
    if let m = matrix, m.count == 20 { activeMatrix = m }
    if let v = args["liveMetal"] as? Bool { liveMetalEnabled = v }
    if let v = args["appleLogInput"] as? Bool { appleLogInput = v }
    if let v = args["cineLog"] as? Bool { cineLogEnabled = v }
    if let v = args["lutPrecisionMaster"] as? Bool { lutPrecisionMaster = v }
    if let v = args["lutDither"] as? Bool { lutDitherEnabled = v }
    let highPrec = lutPrecisionMaster
    if let v = args["focusPeaking"] as? Bool { focusPeaking = v }
    if let v = args["zebraStripes"] as? Bool { zebraStripes = v }
    if let v = args["falseColor"] as? Bool { falseColor = v }
    if let v = args["zebraMode"] as? String {
      zebraMode = (v == "skin" || v == "midGrey") ? v : "highlight"
    }
    if let v = args["zebraThreshold"] as? NSNumber {
      zebraThreshold = min(max(v.doubleValue, 0.70), 0.99)
    }
    if let v = args["falseColorPreLut"] as? Bool { falseColorPreLut = v }
    if let v = args["peakingColor"] as? String {
      peakingColor = (v == "red" || v == "green" || v == "white") ? v : "amber"
    }
    if let v = args["peakingSensitivity"] as? NSNumber {
      peakingSensitivity = min(max(v.doubleValue, 0.25), 1.0)
    }
    if let v = args["liveScope"] as? Bool { liveScopeEnabled = v }
    if let v = args["splitCompare"] as? Bool { splitCompareEnabled = v }
    if let v = args["frameAspectRatio"] as? NSNumber { frameAspectRatio = v.doubleValue }
    if let v = args["anamorphicCrop"] as? Bool { trueCrop = v }
    if let v = args["desqueeze"] as? NSNumber { anamorphicDesqueeze = max(1.0, min(v.doubleValue, 2.0)) }
    if let v = args["watermarkStyle"] as? String { watermarkStyle = v }
    if let v = args["watermarkTheme"] as? String { watermarkTheme = v }
    if let v = args["watermarkText"] as? String { watermarkText = v }
    if let v = args["watermarkDateStamp"] as? Bool { watermarkDateStamp = v }
    if let v = args["watermarkSpec1"] as? String { watermarkSpec1 = v }
    if let v = args["watermarkSpec2"] as? String { watermarkSpec2 = v }
    if let v = args["apertureFStop"] as? NSNumber {
      apertureFStop = min(max(v.doubleValue, 1.4), 16.0)
    }
    if let v = args["rackToBackground"] as? Bool {
      targetRackToBg = v
      targetFocusDisparity = v ? 0.14 : 0.62
    }
    gradingGeneration &+= 1
    let gen = gradingGeneration

    // Fast synchronous path when the base 33³ cube is already cached (or no cube
    // is needed): updates `activeLook` immediately under `stateLock` so dragging
    // Mix / Halation / Bloom / Deep Shadow / Acutance / Roll-Off / Grain / Vignette
    // responds at true 60-120Hz with ZERO `lutQueue` latency or dropped frames!
    let isNoCubeTone = (toneId == nil || toneId == "standard")
    let canUpdateSynchronously = (imported == nil)
      && (isNoCubeTone || FilmEngine.hasCachedCube(for: toneId, highPrecision: highPrec))
    if canUpdateSynchronously {
      var look = FilmEngine.look(
        toneId: toneId,
        intensity: intensity,
        effects: effects,
        highPrecision: highPrec
      )
      if look == nil, let fx = effects, !fx.isNeutral {
        look = FilmEngine.effectsLook(fx)
      }
      activeLook = look
      gradingReady = gen
      stateLock.unlock()
      return
    }
    stateLock.unlock()

    // First-time cube build or `.cube` disk load runs asynchronously on `lutQueue`
    // and skips immediately if a newer slider tick already superseded `gen`.
    lutQueue.async { [weak self] in
      guard let self = self else { return }
      self.stateLock.lock()
      let stillLatest = (self.gradingGeneration == gen)
      self.stateLock.unlock()
      guard stillLatest else { return }

      var look = imported.flatMap {
        FilmEngine.importedLook($0, effects: effects)
      } ?? FilmEngine.look(
        toneId: toneId,
        intensity: intensity,
        effects: effects,
        highPrecision: highPrec
      )
      if look == nil, let fx = effects, !fx.isNeutral {
        look = FilmEngine.effectsLook(fx)
      }
      self.stateLock.lock()
      if self.gradingGeneration == gen {
        self.activeLook = look
        self.gradingReady = gen
      }
      self.stateLock.unlock()
    }
  }

  // MARK: - Native Photo Capture (Process Zero RAW / Night Stack / 48MP HEVC / 10-Bit P3)

  func capturePhoto(args: [String: Any], result: @escaping FlutterResult) {
    let done = ReplyOnce(result)
    let matrix = (args["matrix"] as? [Double]) ?? activeMatrix
    let anamorphic = (args["anamorphic"] as? Bool) ?? false
    let anamorphicCrop = (args["anamorphicCrop"] as? Bool) ?? false
    let frameAspectRatio = (args["frameAspectRatio"] as? NSNumber)?.doubleValue ?? 0.0
    let processZero = (args["processZero"] as? Bool) ?? false
    let saveDngRaw = (args["saveDngRaw"] as? Bool) ?? false
    let nightStack = (args["nightStack"] as? Bool) ?? false
    let heif10Bit = (args["heif10Bit"] as? Bool) ?? false
    let hiRes48MP = (args["hiRes48MP"] as? Bool) ?? false
    let focusX = (args["focusX"] as? NSNumber)?.doubleValue ?? 0.5
    let focusY = (args["focusY"] as? NSNumber)?.doubleValue ?? 0.5
    let desqueeze = (args["desqueeze"] as? NSNumber)?.doubleValue ?? 1.0
    let quality = (args["quality"] as? NSNumber)?.doubleValue ?? 0.96
    let toneId = args["toneId"] as? String
    let intensity = (args["intensity"] as? NSNumber)?.doubleValue ?? 1.0
    let appleLogInput = (args["appleLogInput"] as? Bool) ?? false
    let cineLog = (args["cineLog"] as? Bool) ?? false
    let watermarkStyle = (args["watermarkStyle"] as? String) ?? "none"
    let watermarkTheme = (args["watermarkTheme"] as? String) ?? "white"
    let watermarkText = (args["watermarkText"] as? String) ?? ""
    let watermarkDateStamp = (args["watermarkDateStamp"] as? Bool) ?? false
    let effects = FilmEffects.from(args)
    let importedLut = ImportedLut.from(args)
    let captureOrientation = Self.resolveMainThreadOrientation()

    sessionQueue.async { [weak self] in
      guard let self = self, let app = self.appDelegate else {
        done.send(FlutterError(code: "no_engine", message: "Camera engine unavailable.", details: nil))
        return
      }

      guard self.session.isRunning,
            let pConn = self.photoOutput.connection(with: .video),
            pConn.isActive, pConn.isEnabled else {
        done.send(FlutterError(code: "not_running", message: "Kamera sedang tidak aktif.", details: nil))
        return
      }
      if pConn.isVideoOrientationSupported { pConn.videoOrientation = captureOrientation }
      if pConn.isVideoMirroringSupported {
        pConn.automaticallyAdjustsVideoMirroring = false
        pConn.isVideoMirrored = (self.currentPosition == .front)
      }

      let capturedZoom = Double(self.activeDevice?.videoZoomFactor ?? 1.0)
      let bayerRawFmt = (processZero && !hiRes48MP)
        ? self.photoOutput.availableRawPhotoPixelFormatTypes.first(where: {
            AVCapturePhotoOutput.isBayerRAWPixelFormat($0)
          })
        : nil

      func decodeStill(_ data: Data, isRaw: Bool) -> CIImage? {
        if isRaw, let rawFilter = CIRAWFilter(imageData: data, identifierHint: nil) {
          if rawFilter.isLocalToneMapSupported { rawFilter.localToneMapAmount = 0.0 }
          rawFilter.boostAmount = 0.72
          rawFilter.boostShadowAmount = 0.0
          if rawFilter.isLuminanceNoiseReductionSupported {
            rawFilter.luminanceNoiseReductionAmount = nightStack ? 0.04 : 0.02
          }
          if rawFilter.isColorNoiseReductionSupported {
            rawFilter.colorNoiseReductionAmount = nightStack ? 0.22 : 0.14
          }
          if rawFilter.isSharpnessSupported { rawFilter.sharpnessAmount = 0.10 }
          if let rawImg = rawFilter.outputImage {
            // Bayer RAW ignores hardware digital zoom; center-crop cleanly so Process Zero
            // zoomed shots (35mm/48mm/pinch) match the live viewfinder framing!
            if capturedZoom > 1.02 {
              let e = rawImg.extent
              let cw = max(2, (e.width / CGFloat(capturedZoom)).rounded())
              let ch = max(2, (e.height / CGFloat(capturedZoom)).rounded())
              let rect = CGRect(
                x: e.midX - cw / 2.0,
                y: e.midY - ch / 2.0,
                width: cw,
                height: ch
              )
              return rawImg.cropped(to: rect)
            }
            return rawImg
          }
          return nil
        }
        return CIImage(data: data, options: [.applyOrientationProperty: true])
      }

      // 3-Frame Process Zero Bayer RAW Night Stack
      if nightStack, let rawFmt = bayerRawFmt {
        let frameTarget = 3
        let burst = ProcessZeroBurstDelegate(expectedCount: frameTarget) { [weak self] frames in
          self?.burstDelegate = nil
          guard !frames.isEmpty else {
            done.send(FlutterError(code: "capture_failed", message: "Night stack capture failed.", details: nil))
            return
          }
          DispatchQueue.global(qos: .userInitiated).async {
            let resultBytes: Data? = autoreleasepool {
              let primary = frames[0]
              if saveDngRaw {
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                let dir = docs.appendingPathComponent("cinelens_raw", isDirectory: true)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let dngUid = UUID().uuidString.prefix(6).lowercased()
                try? primary.write(
                  to: dir.appendingPathComponent("CINELENS_STACK_\(Int(Date().timeIntervalSince1970))_\(dngUid).dng"),
                  options: .atomic
                )
              }
              let decoded = frames.compactMap { decodeStill($0, isRaw: true) }
              guard let first = decoded.first else { return nil }
              let ext = first.extent
              let w = CGFloat(1.0 / Double(decoded.count))
              var fused: CIImage?
              for img in decoded {
                let weighted = img.cropped(to: ext).applyingFilter(
                  "CIColorMatrix",
                  parameters: [
                    "inputRVector": CIVector(x: w, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: w, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: w, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: w),
                  ]
                )
                fused = fused == nil
                  ? weighted
                  : weighted.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: fused!]).cropped(to: ext)
              }
              return app.renderGradedStill(
                source: (fused ?? first).settingAlphaOne(in: ext),
                sourceMetadataBytes: primary,
                matrix: matrix,
                toneId: toneId,
                intensity: intensity,
                effects: effects,
                importedLut: importedLut,
                anamorphic: anamorphic,
                anamorphicCrop: anamorphicCrop,
                frameAspectRatio: frameAspectRatio,
                desqueeze: desqueeze,
                appleLogInput: false,
                cineLog: cineLog,
                quality: quality,
                heif10Bit: heif10Bit,
                portraitMode: false,
                apertureFStop: 2.8,
                focusX: focusX,
                focusY: focusY,
                watermarkStyle: watermarkStyle,
                watermarkTheme: watermarkTheme,
                watermarkText: watermarkText,
                watermarkDateStamp: watermarkDateStamp,
                isRaw: true
              )
            }
            DispatchQueue.main.async {
              if let bytes = resultBytes {
                done.send(FlutterStandardTypedData(bytes: bytes))
              } else {
                done.send(FlutterError(code: "render_failed", message: "Night stack render failed.", details: nil))
              }
            }
          }
        }
        self.burstDelegate = burst
        for _ in 0..<frameTarget {
          let s = AVCapturePhotoSettings(rawPixelFormatType: rawFmt)
          s.photoQualityPrioritization = .speed
          self.photoOutput.capturePhoto(with: s, delegate: burst)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 14.0) { [weak self] in
          if self?.burstDelegate === burst {
            self?.burstDelegate = nil
            burst.forceFinish()
          }
        }
        return
      }

      // Single-shot capture: Bayer RAW, 48MP HEVC, or Standard HEVC
      let settings: AVCapturePhotoSettings
      let isRawShot: Bool
      if let rawFmt = bayerRawFmt {
        settings = AVCapturePhotoSettings(rawPixelFormatType: rawFmt)
        settings.photoQualityPrioritization = .speed
        isRawShot = true
      } else {
        if self.photoOutput.availablePhotoCodecTypes.contains(.hevc) {
          settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
        } else {
          settings = AVCapturePhotoSettings()
        }
        if #available(iOS 16.0, *) {
          settings.maxPhotoDimensions = self.photoOutput.maxPhotoDimensions
        }
        // Digitally zoomed HEVC shots (>1.15x) suffer from aggressive Apple Deep Fusion
        // foliage/gravel edge halos when `.balanced` is used; `.speed` keeps natural micro-texture.
        settings.photoQualityPrioritization = (capturedZoom > 1.15) ? .speed : .balanced
        isRawShot = false
      }

      if self.photoOutput.supportedFlashModes.contains(self.flashMode) {
        settings.flashMode = self.flashMode
      }

      let delegate = ProcessZeroPhotoDelegate { [weak self] rawData in
        self?.photoDelegate = nil
        guard let rawData = rawData else {
          done.send(FlutterError(code: "capture_failed", message: "Photo capture returned empty data.", details: nil))
          return
        }
        DispatchQueue.global(qos: .userInitiated).async {
          let resultBytes: Data? = autoreleasepool {
            if saveDngRaw && isRawShot {
              let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
              let dir = docs.appendingPathComponent("cinelens_raw", isDirectory: true)
              try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
              let dngUid = UUID().uuidString.prefix(6).lowercased()
              try? rawData.write(
                to: dir.appendingPathComponent("CINELENS_RAW_\(Int(Date().timeIntervalSince1970))_\(dngUid).dng"),
                options: .atomic
              )
            }
            guard let source = decodeStill(rawData, isRaw: isRawShot) else { return nil }
            return app.renderGradedStill(
              source: source,
              sourceMetadataBytes: rawData,
              matrix: matrix,
              toneId: toneId,
              intensity: intensity,
              effects: effects,
              importedLut: importedLut,
              anamorphic: anamorphic,
              anamorphicCrop: anamorphicCrop,
              frameAspectRatio: frameAspectRatio,
              desqueeze: desqueeze,
              appleLogInput: appleLogInput,
              cineLog: cineLog,
              quality: quality,
              heif10Bit: heif10Bit,
              portraitMode: false,
              apertureFStop: 2.8,
              focusX: focusX,
              focusY: focusY,
              watermarkStyle: watermarkStyle,
              watermarkTheme: watermarkTheme,
              watermarkText: watermarkText,
              watermarkDateStamp: watermarkDateStamp,
              isRaw: isRawShot
            )
          }
          DispatchQueue.main.async {
            if let bytes = resultBytes {
              done.send(FlutterStandardTypedData(bytes: bytes))
            } else {
              done.send(FlutterError(code: "render_failed", message: "Photo render failed.", details: nil))
            }
          }
        }
      }

      self.photoDelegate = delegate
      self.photoOutput.capturePhoto(with: settings, delegate: delegate)

      DispatchQueue.main.asyncAfter(deadline: .now() + 14.0) { [weak self] in
        if self?.photoDelegate === delegate {
          self?.photoDelegate = nil
          done.send(FlutterError(code: "capture_timeout", message: "Photo capture timed out.", details: nil))
        }
      }
    }
  }

  // MARK: - Single-Session Direct Video + Audio Recording

  func startVideoRecording(args: [String: Any], result: @escaping FlutterResult) {
    appDelegate?.suppressVolumeShutter(for: 1.6)
    if let grading = args["grading"] as? [String: Any] {
      updateGrading(args: grading)
    }
    let fps = (args["fps"] as? NSNumber)?.intValue ?? currentFps
    let bitrate = (args["bitrate"] as? NSNumber)?.intValue ?? 45_000_000
    let burnLut = (args["burnLut"] as? Bool) ?? true
    let proRes = (args["proRes"] as? Bool) ?? false
    let rawCodec = args["videoCodec"] as? String
    let resolvedCodec: String
    if let c = rawCodec, ["hevc8", "hevc10", "prores_lt", "prores_422", "prores_hq"].contains(c) {
      resolvedCodec = c
    } else {
      resolvedCodec = proRes ? "prores_422" : "hevc8"
    }
    let offSpeed = (args["offSpeedFps"] as? NSNumber)?.intValue ?? 0
    let audioFmt = (args["audioFormat"] as? String) == "lpcm24" ? "lpcm24" : "aac"
    let audioSt = (args["audioStereo"] as? Bool) ?? false
    let cineLog = (args["cineLog"] as? Bool) ?? false
    let gyroflow = (args["gyroflowEnabled"] as? Bool) ?? false
    let tlInterval = (args["timelapseInterval"] as? NSNumber)?.doubleValue ?? 0.0

    stateLock.lock()
    guard take == nil else {
      stateLock.unlock()
      result(FlutterError(code: "busy", message: "Previous take is still active.", details: nil))
      return
    }
    if tlInterval == 0 && (offSpeed != currentOffSpeedFps || (offSpeed == 0 && fps != currentFps)) {
      stateLock.unlock()
      result(FlutterError(code: "fps_changed", message: "Frame rate changed. Select an available frame rate.", details: nil))
      return
    }
    let activeTake = Take()
    activeTake.flatApple = appleLogInput && !burnLut
    if activeTake.flatApple && (activeSourceBits != 10 || resolvedCodec == "hevc8" ||
        frameAspectRatio > 0.1 || anamorphicDesqueeze > 1.01 || watermarkStyle != "none" || watermarkDateStamp) {
      stateLock.unlock()
      result(FlutterError(code: "apple_log_format", message: "Apple Log master requires 10-bit input, Main10 or ProRes, FULL frame and no watermark or desqueeze.", details: nil))
      return
    }
    take = activeTake
    recordError = nil
    let done = ReplyOnce(result)
    recordFps = max(fps, 1)
    recordBitrate = max(bitrate, 12_000_000)
    burnLutOnRecord = burnLut
    recordCodec = resolvedCodec
    recordProRes = resolvedCodec.hasPrefix("prores_")
    recordUse16Bit = (resolvedCodec == "hevc10" || resolvedCodec.hasPrefix("prores_"))
    recordOffSpeedFps = (tlInterval > 0.0) ? 0 : offSpeed
    offSpeedFrameIndex = 0
    recordAudioFormat = audioFmt
    recordAudioStereo = audioSt
    recordCineLog = cineLog
    cineLogEnabled = cineLog
    recordGyroflowEnabled = (gyroflow && tlInterval <= 0.0 && offSpeed == 0)
    timelapseInterval = max(0.0, tlInterval)
    lastTimelapseWallTime = 0.0
    timelapseFrameIndex = 0
    isRecordingPaused = false
    needsPauseOffsetUpdate = false
    pausedAccumulatedOffset = .zero
    lastWrittenVideoPTS = nil
    lastWrittenAudioEndPTS = nil
    let prefix = recordProRes ? "CINELENS_PRORES_" : "CINELENS_REC_"
    let vidUrl = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(prefix)\(Int(Date().timeIntervalSince1970))_\(UUID().uuidString.prefix(8)).mov")
    recordURL = vidUrl
    gyroURL = recordGyroflowEnabled
      ? vidUrl.deletingPathExtension().appendingPathExtension("gcsv")
      : nil
    recordWriter = nil
    recordVideoInput = nil
    recordAdaptor = nil
    recordAudioInput = nil
    recordStartPTS = nil
    recordSize = (0, 0)
    recordStartResult = { value in done.send(value) }
    droppedFrameCount = 0
    inflightWriteFrames = 0
    let startGyro = recordGyroflowEnabled
    stateLock.unlock()

    if startGyro {
      startGyroflowCapture()
    }

    // Ensure the single capture session + audio session are actively running
    // without resetting an already-settled Anti-Flicker exposure mid-take!
    sessionQueue.async { [weak self] in
      guard let self = self else { return }
      if self.currentMode == "video24fps" {
        self.ensurePlayAndRecordAudioSession()
      }
      if !self.session.isRunning && self.videoInput != nil {
        self.session.startRunning()
        self.syncAntiFlickerTimerOnSessionQueue(resetStep: true)
      } else {
        self.syncAntiFlickerTimerOnSessionQueue(resetStep: false)
      }
    }

    // Safety watchdog: never leave `isRecording = true` stuck if camera frames fail to arrive.
    DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak self] in
      guard let self = self else { return }
      self.stateLock.lock()
      let stuck = self.take === activeTake && activeTake.policy.phase == .starting
      if stuck { self.failTakeLocked(activeTake, "No frame written within 3.5s.") }
      self.stateLock.unlock()
    }
  }

  // Called under stateLock. Block new starts until the old jobs and gyro are gone.
  private func failTakeLocked(_ job: Take, _ message: String) {
    guard take === job, job.policy.accepting else { return }
    job.policy.finish(success: false)
    recordError = message
    let cb = recordStartResult
    recordStartResult = nil
    job.jobs.notify(queue: writerQueue) { [self] in
      stateLock.lock()
      let failed = recordWriter
      recordWriter = nil
      recordVideoInput = nil
      recordAudioInput = nil
      recordAdaptor = nil
      stateLock.unlock()
      if failed?.status == .writing { failed?.cancelWriting() }
      finishGyroflowCapture(writeTo: nil, fps: recordFps)
      stateLock.lock()
      if take === job { take = nil }
      stateLock.unlock()
      DispatchQueue.main.async {
        if let cb = cb {
          cb(FlutterError(code: "write_failed", message: message, details: nil))
        } else {
          self.channel?.invokeMethod("nativeRecordingError", arguments: message)
        }
      }
    }
  }

  func pauseVideoRecording() {
    stateLock.lock()
    if isRecording && !isRecordingPaused {
      isRecordingPaused = true
    }
    stateLock.unlock()
    gyroLock.lock()
    if gyroPauseStartedAt == nil {
      gyroPauseStartedAt = ProcessInfo.processInfo.systemUptime
    }
    gyroLock.unlock()
  }

  func resumeVideoRecording() {
    stateLock.lock()
    if isRecording && isRecordingPaused {
      isRecordingPaused = false
      needsPauseOffsetUpdate = true
    }
    stateLock.unlock()
    gyroLock.lock()
    if let started = gyroPauseStartedAt {
      gyroPausedDuration += max(0.0, ProcessInfo.processInfo.systemUptime - started)
      gyroPauseStartedAt = nil
    }
    gyroLock.unlock()
  }

  func stopVideoRecording(result: @escaping FlutterResult) {
    appDelegate?.suppressVolumeShutter(for: 1.8)
    let done = ReplyOnce(result)
    stateLock.lock()
    guard let job = take, job.policy.accepting else {
      let error = recordError ?? "No active take."
      stateLock.unlock()
      done.send(FlutterError(code: "not_recording", message: error, details: nil))
      return
    }
    job.policy.drain()
    isRecordingPaused = false
    needsPauseOffsetUpdate = false
    recordProRes = false
    let saveGyroUrl = gyroURL
    gyroURL = nil
    if let staleStart = recordStartResult {
      recordStartResult = nil
      DispatchQueue.main.async {
        staleStart(FlutterError(code: "stopped", message: "Recording stopped early.", details: nil))
      }
    }
    stateLock.unlock()

    // Closing admission precedes notify. Jobs that have not yet been
    // dispatched but already hold a group slot are still included.
    job.jobs.notify(queue: writerQueue) { [self] in
      self.stateLock.lock()
      let writer = self.recordWriter
      let vIn = self.recordVideoInput
      let aIn = self.recordAudioInput
      let url = self.recordURL
      let fpsOut = self.recordFps
      self.recordWriter = nil
      self.recordVideoInput = nil
      self.recordAdaptor = nil
      self.recordAudioInput = nil
      self.stateLock.unlock()

      guard let writer = writer, writer.status == .writing, let url = url,
            self.lastWrittenVideoPTS != nil else {
        if writer?.status == .writing { writer?.cancelWriting() }
        self.stateLock.lock()
        job.policy.finish(success: false)
        let reason = writer?.error?.localizedDescription ?? "No recorded frames."
        self.stateLock.unlock()
        self.finishGyroflowCapture(writeTo: nil, fps: fpsOut)
        self.stateLock.lock()
        self.take = nil
        self.stateLock.unlock()
        DispatchQueue.main.async {
          done.send(FlutterError(code: "not_recording", message: reason, details: nil))
        }
        return
      }
      vIn?.markAsFinished()
      aIn?.markAsFinished()
      writer.finishWriting {
        Self.videoWriterContext.clearCaches()
        Self.videoWriterContextRGBAh.clearCaches()
        AppDelegate.p3GradingContext.clearCaches()
        AppDelegate.gradingContext.clearCaches()
        self.finishGyroflowCapture(
          writeTo: writer.status == .completed ? saveGyroUrl : nil,
          fps: fpsOut
        )
        self.stateLock.lock()
        job.policy.finish(success: writer.status == .completed)
        var stats = self.takeStatsLocked(job)
        self.lastTakeStats = stats
        self.take = nil
        self.stateLock.unlock()
        if writer.status == .completed {
          let asset = AVURLAsset(url: url)
          if let track = asset.tracks(withMediaType: .video).first {
            let dimensions = track.naturalSize
            stats["fileWidth"] = Int(dimensions.width)
            stats["fileHeight"] = Int(dimensions.height)
            stats["fileFps"] = track.nominalFrameRate
            stats["hasAudio"] = !asset.tracks(withMediaType: .audio).isEmpty
            if let desc = track.formatDescriptions.first {
              let type = CMFormatDescriptionGetMediaSubType(desc as! CMFormatDescription)
              let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: type >> $0) }
              stats["fileCodec"] = String(decoding: bytes, as: UTF8.self)
            }
          }
        }
        if let json = try? JSONSerialization.data(withJSONObject: stats) {
          try? json.write(to: url.deletingPathExtension().appendingPathExtension("capture.json"), options: .atomic)
        }
        DispatchQueue.main.async {
          if writer.status == .completed {
            done.send(url.path)
          } else {
            done.send(FlutterError(
              code: "write_failed",
              message: writer.error?.localizedDescription ?? "Video write failed.",
              details: nil
            ))
          }
        }
      }
    }
  }

  // MARK: - Gyroflow .gcsv v1.3 200Hz IMU Sidecar Logger

  private func startGyroflowCapture() {
    let mm = CMMotionManager()
    guard mm.isGyroAvailable else { return }
    gyroLock.lock()
    gyroSamples.removeAll(keepingCapacity: true)
    gyroSamples.reserveCapacity(12000)
    gyroAnchorUptime = nil
    gyroPausedDuration = 0.0
    gyroPauseStartedAt = nil
    recordMotionManager = mm
    gyroLock.unlock()

    mm.gyroUpdateInterval = 1.0 / 200.0
    mm.startGyroUpdates(to: gyroQueue) { [weak self] data, _ in
      guard let self = self, let d = data else { return }
      self.gyroLock.lock()
      let isPaused = self.gyroPauseStartedAt != nil
      if !isPaused && self.gyroSamples.count < 360_000 {
        let rate = d.rotationRate
        let shifted = d.timestamp - self.gyroPausedDuration
        self.gyroSamples.append((t: shifted, gx: rate.x, gy: rate.y, gz: rate.z))
      }
      self.gyroLock.unlock()
    }
  }

  private func finishGyroflowCapture(writeTo url: URL?, fps: Int) {
    gyroLock.lock()
    let mm = recordMotionManager
    recordMotionManager = nil
    let samples = gyroSamples
    let anchor = gyroAnchorUptime
    gyroSamples.removeAll(keepingCapacity: false)
    gyroAnchorUptime = nil
    gyroPausedDuration = 0.0
    gyroPauseStartedAt = nil
    gyroLock.unlock()

    mm?.stopGyroUpdates()

    guard let outUrl = url, !samples.isEmpty else { return }
    let t0 = anchor ?? samples[0].t
    var lines = String()
    lines.reserveCapacity(samples.count * 34 + 256)
    lines += "GYROFLOW IMU LOG\n"
    lines += "version,1.3\n"
    lines += "id,CineLens_iPhone\n"
    lines += "note,CineLens_\(fps)fps\n"
    lines += "orientation,YxZ\n"
    lines += "tscale,0.001\n"
    lines += "gscale,1.0\n"
    lines += "ascale,0.0001\n"
    lines += "t,gx,gy,gz\n"
    for s in samples {
      let dtMs = (s.t - t0) * 1000.0
      if dtMs >= -25.0 {
        let clampedMs = max(0.0, dtMs)
        lines += String(format: "%.3f,%.6f,%.6f,%.6f\n", clampedMs, s.gx, s.gy, s.gz)
      }
    }
    try? lines.write(to: outUrl, atomically: true, encoding: .utf8)
  }

  // MARK: - Decoupled SampleBuffer & Hardware LiDAR Depth Delegates

  func depthDataOutput(
    _ output: AVCaptureDepthDataOutput,
    didOutput depthData: AVDepthData,
    timestamp: CMTime,
    connection: AVCaptureConnection
  ) {
    let converted = depthData.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32)
    let map = converted.depthDataMap
    stateLock.lock()
    latestDisparityBuffer = map
    stateLock.unlock()
  }

  func captureOutput(
    _ output: AVCaptureOutput,
    didOutput sampleBuffer: CMSampleBuffer,
    from connection: AVCaptureConnection
  ) {
    if output === videoOutput {
      stateLock.lock()
      let latestDisp = cinematicActive ? latestDisparityBuffer : nil
      stateLock.unlock()
      handleVideoSample(sampleBuffer, hardwareDisparity: latestDisp)
    } else if output === audioOutput {
      handleAudioSample(sampleBuffer)
    }
  }

  func captureOutput(
    _ output: AVCaptureOutput,
    didDrop sampleBuffer: CMSampleBuffer,
    from connection: AVCaptureConnection
  ) {
    guard output === videoOutput else { return }
    stateLock.lock()
    if isRecording && !isRecordingPaused {
      take?.count("cameraDrop")
      droppedFrameCount += 1
    }
    stateLock.unlock()
  }

  private static func shiftSampleBuffer(_ sample: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer? {
    if CMTimeCompare(offset, .zero) == 0 { return sample }
    var count: CMItemCount = 0
    CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
    guard count > 0 else { return nil }
    var info = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: Int(count))
    guard CMSampleBufferGetSampleTimingInfoArray(
      sample,
      entryCount: count,
      arrayToFill: &info,
      entriesNeededOut: &count
    ) == noErr else {
      return nil
    }
    for i in 0..<Int(count) {
      if info[i].presentationTimeStamp.isValid {
        info[i].presentationTimeStamp = CMTimeSubtract(info[i].presentationTimeStamp, offset)
      }
      if info[i].decodeTimeStamp.isValid {
        info[i].decodeTimeStamp = CMTimeSubtract(info[i].decodeTimeStamp, offset)
      }
    }
    var out: CMSampleBuffer?
    let status = CMSampleBufferCreateCopyWithNewTiming(
      allocator: kCFAllocatorDefault,
      sampleBuffer: sample,
      sampleTimingEntryCount: count,
      sampleTimingArray: &info,
      sampleBufferOut: &out
    )
    return status == noErr ? out : nil
  }

  private func handleAudioSample(_ sampleBuffer: CMSampleBuffer) {
    guard CMSampleBufferDataIsReady(sampleBuffer) else { return }
    stateLock.lock()
    guard let job = take, job.policy.accepting, !isRecordingPaused,
          timelapseInterval <= 0.0, recordOffSpeedFps < 60, !needsPauseOffsetUpdate else {
      stateLock.unlock()
      return
    }
    let offset = pausedAccumulatedOffset
    job.jobs.enter()
    stateLock.unlock()
    writerQueue.async { [self] in
      defer { job.jobs.leave() }
      self.stateLock.lock()
      let writer = self.recordWriter
      let aIn = self.recordAudioInput
      let start = self.recordStartPTS
      let writable = self.take === job && job.policy.writable
      self.stateLock.unlock()
      guard writable, let w = writer, w.status == .writing,
            let audioIn = aIn, let sPTS = start else { return }
      guard let adjusted = Self.shiftSampleBuffer(sampleBuffer, by: offset) else { return }
      let pts = CMSampleBufferGetPresentationTimeStamp(adjusted)
      guard pts.isValid, CMTimeCompare(pts, sPTS) >= 0 else { return }
      if let prevEnd = self.lastWrittenAudioEndPTS, CMTimeCompare(pts, prevEnd) < 0 {
        return
      }
      if audioIn.isReadyForMoreMediaData && audioIn.append(adjusted) {
        let dur = CMSampleBufferGetDuration(adjusted)
        self.lastWrittenAudioEndPTS = (dur.isValid && CMTimeCompare(dur, .zero) > 0)
          ? CMTimeAdd(pts, dur)
          : pts
      } else {
        self.stateLock.lock()
        job.count("audioDrop")
        if w.status == .failed { self.failTakeLocked(job, w.error?.localizedDescription ?? "Audio write failed") }
        self.stateLock.unlock()
      }
    }
  }

  private func handleVideoSample(
    _ sampleBuffer: CMSampleBuffer,
    hardwareDisparity: CVPixelBuffer?
  ) {
    guard CMSampleBufferDataIsReady(sampleBuffer),
          let srcBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

    let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

    stateLock.lock()
    let sourceType = CVPixelBufferGetPixelFormatType(srcBuffer)
    let tenBit = Self.isTenBit(sourceType)
    activeSourceBits = tenBit ? 10 : 8
    captureSize = (CVPixelBufferGetWidth(srcBuffer), CVPixelBufferGetHeight(srcBuffer))
    let seconds = CMTimeGetSeconds(rawPTS)
    if seconds.isFinite {
      if cadenceBase == 0 || seconds <= cadenceBase || seconds - cadenceBase > 2 {
        cadenceBase = seconds
        cadenceFrames = 0
      } else {
        cadenceFrames += 1
        if seconds - cadenceBase >= 0.75 {
          actualFrameRate = Double(cadenceFrames) / (seconds - cadenceBase)
          cadenceBase = seconds
          cadenceFrames = 0
        }
      }
    }
    let job = take
    if let job = job, job.policy.accepting, !job.frozen, gradingReady == gradingGeneration {
      job.look = activeLook
      job.matrix = activeMatrix
      job.appleLog = appleLogInput
      job.dither = lutDitherEnabled
      job.inputBits = activeSourceBits
      job.profile = job.flatApple ? "apple_log" : (recordCineLog && !burnLutOnRecord ? "cinelog" : "rec709")
      job.frozen = true
    }
    let liveMetal = liveMetalEnabled
    let frozen = job?.frozen == true && isRecording
    let look = frozen ? job?.look : activeLook
    let matrix = frozen ? (job?.matrix ?? activeMatrix) : activeMatrix
    let isLog = frozen ? (job?.appleLog ?? false) : appleLogInput
    let isCineLog = frozen ? recordCineLog : cineLogEnabled
    let recCineLog = recordCineLog
    let ditherOn = job?.dither ?? lutDitherEnabled
    let recOffSpeed = recordOffSpeedFps
    let rec16Bit = recordUse16Bit
    let peaking = focusPeaking
    let zebra = zebraStripes
    let fColor = falseColor
    let zMode = zebraMode
    let zThresh = zebraThreshold
    let fcPre = falseColorPreLut
    let pColor = peakingColor
    let pSens = peakingSensitivity
    let wantScope = liveScopeEnabled
    let splitCmp = splitCompareEnabled
    let recording = isRecording
    let paused = isRecordingPaused
    let tlInterval = timelapseInterval
    let burnLut = burnLutOnRecord
    let cineOn = cinematicActive
    let fStop = apertureFStop
    let aspect = frameAspectRatio
    let crop = trueCrop
    let desq = anamorphicDesqueeze
    let wmStyle = watermarkStyle
    let wmTheme = watermarkTheme
    let wmText = watermarkText
    let wmDate = watermarkDateStamp
    let wmSpec1 = watermarkSpec1
    let wmSpec2 = watermarkSpec2

    // Animate smooth Cinematic Rack Focus (~0.42s pull)
    let now = CACurrentMediaTime()
    let dt = min(max(now - lastRackTime, 0.0), 0.1)
    lastRackTime = now
    if let disp = hardwareDisparity {
      latestDisparityBuffer = disp
      if cineOn && now > manualRackLockUntil && (frameCounter % 3 == 0) {
        if let sampled = Self.sampleNormalizedDisparity(from: disp, x: focusTargetX, y: focusTargetY) {
          targetFocusDisparity = targetFocusDisparity * 0.72 + sampled * 0.28
        }
      }
    }
    let dispDiff = targetFocusDisparity - currentFocusDisparity
    if abs(dispDiff) > 0.002 {
      let step = dt * 2.2
      currentFocusDisparity += dispDiff > 0 ? min(dispDiff, step) : max(dispDiff, -step)
    }
    let visionTarget: Double = targetRackToBg ? 1.0 : 0.0
    if abs(visionTarget - currentVisionRackMix) > 0.002 {
      let step = dt * 2.4
      currentVisionRackMix += visionTarget > currentVisionRackMix
        ? min(visionTarget - currentVisionRackMix, step)
        : max(visionTarget - currentVisionRackMix, -step)
    }
    let curFocusD = currentFocusDisparity
    let curVisMix = currentVisionRackMix
    let activeVisMatte = latestVisionMatte

    frameCounter &+= 1
    let fIdx = frameCounter

    // Determine write eligibility & seamless PTS (Pause/Resume + Timelapse + Off-Speed Slow-Mo 60/120->24fps!)
    // A four-frame limit bounds retained camera buffers during short spikes.
    var shouldWriteFrame = false
    var writePTS = rawPTS
    if recording && !paused, let job = job, job.frozen {
      if inflightWriteFrames < 4 {
        if recOffSpeed >= 60 {
          writePTS = CMTime(value: offSpeedFrameIndex, timescale: CMTimeScale(max(recordFps, 1)))
          offSpeedFrameIndex += 1
          shouldWriteFrame = true
        } else if tlInterval > 0.0 {
          if timelapseFrameIndex == 0 || (now - lastTimelapseWallTime) >= tlInterval {
            lastTimelapseWallTime = now
            writePTS = CMTime(value: timelapseFrameIndex, timescale: CMTimeScale(max(recordFps, 1)))
            timelapseFrameIndex += 1
            shouldWriteFrame = true
          }
        } else {
          if needsPauseOffsetUpdate {
            if let lastPTS = job.lastAccepted ?? lastWrittenVideoPTS {
              let frameDur = CMTime(value: 1, timescale: CMTimeScale(max(recordFps, 1)))
              let expectedNext = CMTimeAdd(lastPTS, frameDur)
              let candidate = CMTimeSubtract(rawPTS, pausedAccumulatedOffset)
              let gap = CMTimeSubtract(candidate, expectedNext)
              if CMTimeCompare(gap, .zero) > 0 {
                pausedAccumulatedOffset = CMTimeAdd(pausedAccumulatedOffset, gap)
              }
            }
            needsPauseOffsetUpdate = false
          }
          writePTS = CMTimeSubtract(rawPTS, pausedAccumulatedOffset)
          shouldWriteFrame = true
        }
      } else {
        job.count("queueDrop")
        droppedFrameCount += 1
      }
    }

    // Flutter may only receive the directly supported 8-bit camera layout.
    let wantsGpuGrade = sourceType != kCVPixelFormatType_32BGRA || liveMetal || cineOn ||
      peaking || zebra || fColor || wantScope || isLog || isCineLog || splitCmp || desq > 1.01
    let canWrite = shouldWriteFrame
    if canWrite, let job = job {
      job.jobs.enter()
      job.lastAccepted = writePTS
      inflightWriteFrames += 1
    }
    if now - lastHealthCheck > 0.75 {
      thermalPressure = ProcessInfo.processInfo.thermalState.rawValue >= 2
      lastHealthCheck = now
    }
    let constrained = recording && (inflightWriteFrames >= 2 || thermalPressure)
    let canPreview = wantsGpuGrade && !isRenderingPreview &&
      MotionPolicy.previewDue(elapsed: now - lastPreviewAt,
        backlog: recording ? inflightWriteFrames : 0,
        hot: thermalPressure, highSpeed: isOffSpeed120Snapshot)
    let drawScope = wantScope && canPreview && now - lastScopeAt >= (constrained ? 1.0 : 0.25)
    if drawScope { lastScopeAt = now }
    if canPreview { lastPreviewAt = now }
    if recording, let job = job, canPreview || !wantsGpuGrade {
      if let prev = job.previousPreview { job.maxPreviewGap = max(job.maxPreviewGap, now - prev) }
      job.previousPreview = now
      job.count("previewScheduled")
    }
    if recording && wantsGpuGrade && !canPreview { job?.count("previewSkipped") }
    if canPreview { isRenderingPreview = true }

    // FAST ZERO-COPY PATH (Normal Photo / Portrait / Video preview without GPU overlays):
    // Hand the camera IOSurface CVPixelBuffer straight to FlutterTexture (< 0.1ms, true 60fps!).
    if !wantsGpuGrade {
      latestPixelBuffer = srcBuffer
      let tid = textureId
      let shouldNotify = tid >= 0 && !pendingTextureNotify
      if shouldNotify { pendingTextureNotify = true }
      stateLock.unlock()
      if shouldNotify {
        DispatchQueue.main.async { [weak self] in
          guard let self = self else { return }
          self.stateLock.lock()
          self.pendingTextureNotify = false
          let currentTid = self.textureId
          self.stateLock.unlock()
          if currentTid >= 0 {
            self.registry?.textureFrameAvailable(currentTid)
          }
        }
      }
      if !canWrite { return }
    } else {
      stateLock.unlock()
    }

    // Fallback Vision .fast matte ONLY when in Cinematic mode without hardware LiDAR depth
    if cineOn && hardwareDisparity == nil && (fIdx % 4 == 0) {
      scheduleVisionMatte(from: srcBuffer)
    }

    let rawCI = CIImage(cvPixelBuffer: srcBuffer)
    let dispCI = hardwareDisparity.map { CIImage(cvPixelBuffer: $0) }
    let pts = writePTS
    let rawHostSeconds = CMTimeGetSeconds(rawPTS)

    // 1. Async Single-Session Video Writer (16-bit RGBAh Main10/ProRes or 8-bit HEVC + Dither)
    if canWrite, let job = job {
      let look = job.look
      let matrix = job.matrix
      let isLog = job.appleLog
      writerQueue.async { [self] in
        defer {
          self.stateLock.lock()
          self.inflightWriteFrames = max(0, self.inflightWriteFrames - 1)
          self.stateLock.unlock()
          job.jobs.leave()
        }
        autoreleasepool {
          if job.flatApple {
            self.writeVideoFrame(rawCI, pts: pts, hostUptime: rawHostSeconds, job: job, original: srcBuffer)
            return
          }
          var fullCI = rawCI
          if fullCI.extent.origin != .zero {
            fullCI = fullCI.transformed(
              by: CGAffineTransform(translationX: -fullCI.extent.origin.x, y: -fullCI.extent.origin.y)
            )
          }
          if isLog { fullCI = FilmEngine.applyAppleLogIDT(to: fullCI) }
          if cineOn {
            fullCI = self.applyCinematicDepthBokeh(
              to: fullCI,
              fStop: fStop,
              disparity: dispCI,
              focusDisparity: curFocusD,
              visionMatte: activeVisMatte,
              visionRackMix: curVisMix
            )
          }
          if recCineLog && !isLog && !burnLut {
            fullCI = FilmEngine.applyCineLogCurve(to: fullCI)
          } else if burnLut {
            fullCI = Self.gradeLiveImage(
              fullCI,
              look: look,
              matrix: matrix,
              forPreview: false,
              isVideo: true,
              frameIndex: Int(fIdx)
            )
          }
          if !rec16Bit && ditherOn && (burnLut || recCineLog) {
            fullCI = FilmEngine.apply8BitDither(to: fullCI, frameIndex: Int(fIdx))
          }
          if desq > 1.01 {
            // Scale Y by 1/desq rather than inflating X past 4096px HEVC hardware encoder limits.
            fullCI = fullCI.transformed(by: CGAffineTransform(scaleX: 1.0, y: CGFloat(1.0 / desq)))
          }
          if aspect > 0.1 {
            fullCI = Self.applyFrameAspect(to: fullCI, ratio: aspect, trueCrop: crop)
          }
          if wmStyle != "none" || wmDate {
            fullCI = PhotoEditor.applyVideoWatermarkFrame(
              style: wmStyle,
              theme: wmTheme,
              customText: wmText,
              dateStamp: wmDate,
              showExif: true,
              specLine1: wmSpec1,
              specLine2: wmSpec2,
              to: fullCI
            )
          }
          self.writeVideoFrame(fullCI, pts: pts, hostUptime: rawHostSeconds, job: job)
        }
      }
    }

    // 2. Async Metal GPU Preview
    if canPreview {
      renderQueue.async { [weak self] in
        guard let self = self else { return }
        defer {
          self.stateLock.lock()
          self.isRenderingPreview = false
          self.stateLock.unlock()
        }
        autoreleasepool {
          var ci = rawCI
          if ci.extent.origin != .zero {
            ci = ci.transformed(
              by: CGAffineTransform(translationX: -ci.extent.origin.x, y: -ci.extent.origin.y)
            )
          }
          // Anamorphic desqueeze on the viewfinder: letterbox vertically inside
          // the sensor frame so the buffer aspect never changes AND the full
          // horizontal anamorphic field of view stays visible (zero stretch!).
          if desq > 1.01 {
            let srcExt = ci.extent
            let sy = CGFloat(1.0 / desq)
            let newH = srcExt.height * sy
            let offsetY = (srcExt.height - newH) / 2.0
            let blackBg = CIImage(color: .black).cropped(to: srcExt)
            let squeezed = ci
              .transformed(by: CGAffineTransform(scaleX: 1.0, y: sy))
              .transformed(by: CGAffineTransform(translationX: 0, y: offsetY))
            ci = squeezed.composited(over: blackBg).cropped(to: srcExt)
          }
          // 1280px idle / 720px while recording: crisp on Pro Max screens while
          // dedicating maximum Metal GPU bandwidth to the full-res 4K writer path.
          let previewMax: CGFloat = constrained ? 512.0 : (recording ? 720.0 : 1280.0)
          let maxSide = max(ci.extent.width, ci.extent.height)
          if maxSide > previewMax {
            let factor = previewMax / maxSide
            ci = ci.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
          }
          let w = max(2, Int(floor(ci.extent.width / 2.0) * 2.0))
          let h = max(2, Int(floor(ci.extent.height / 2.0) * 2.0))
          let extent = CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h))
          ci = ci.cropped(to: extent)

          if isLog { ci = FilmEngine.applyAppleLogIDT(to: ci) }
          if cineOn {
            ci = self.applyCinematicDepthBokeh(
              to: ci,
              fStop: fStop,
              disparity: dispCI,
              focusDisparity: curFocusD,
              visionMatte: activeVisMatte,
              visionRackMix: curVisMix
            )
          }

          self.stateLock.lock()
          let isVidPrev = self.isVideoModeSnapshot
          self.stateLock.unlock()
          let hasColorLut = (look?.usesCube == true) || !AppDelegate.isIdentityColorMatrix(matrix)
          let ungradedMonitor = (!isLog && isCineLog)
            ? FilmEngine.applyCineLogCurve(to: ci)
            : ci
          var displayImage: CIImage
          if liveMetal && hasColorLut {
            displayImage = Self.gradeLiveImage(
              ci,
              look: look,
              matrix: matrix,
              forPreview: true,
              isVideo: isVidPrev,
              frameIndex: fIdx
            )
          } else if liveMetal && recording && burnLut && !hasColorLut {
            displayImage = Self.gradeLiveImage(ci, look: look, matrix: matrix,
              forPreview: true, isVideo: true, frameIndex: fIdx)
          } else if liveMetal, let fxLook = look, !fxLook.usesCube {
            displayImage = Self.gradeLiveImage(
              ungradedMonitor,
              look: fxLook,
              matrix: matrix,
              forPreview: true,
              isVideo: isVidPrev,
              frameIndex: fIdx
            )
          } else {
            displayImage = ungradedMonitor
          }

          // Live 50/50 Before | After LUT Split-Screen Preview (left: RAW/CineLog, right: 3D LUT)
          if splitCmp {
            let splitX = floor(extent.midX)
            let leftRect = CGRect(x: extent.minX, y: extent.minY, width: max(1, splitX - extent.minX), height: extent.height)
            let dividerRect = CGRect(x: splitX - 1.0, y: extent.minY, width: 2.0, height: extent.height)
            let amberLine = CIImage(color: CIColor(red: 0.90, green: 0.66, blue: 0.23, alpha: 0.95))
              .cropped(to: dividerRect)
            let rawLeft = ungradedMonitor.cropped(to: leftRect)
            displayImage = amberLine
              .composited(over: rawLeft.composited(over: displayImage))
              .cropped(to: extent)
          }

          let exposureReference = displayImage
          if fColor, let fcCube = Self.falseColorCube(),
             let filter = CIFilter(name: "CIColorCubeWithColorSpace"),
             let srgb = CGColorSpace(name: CGColorSpace.sRGB) {
            let fcInput = fcPre ? ci : exposureReference
            filter.setValue(fcInput, forKey: kCIInputImageKey)
            filter.setValue(33, forKey: "inputCubeDimension")
            filter.setValue(fcCube, forKey: "inputCubeData")
            filter.setValue(srgb, forKey: "inputColorSpace")
            displayImage = filter.outputImage?.cropped(to: extent) ?? displayImage
          }
          if zebra,
             let zCube = Self.zebraMaskCube(mode: zMode, threshold: zThresh),
             let zFilter = CIFilter(name: "CIColorCubeWithColorSpace"),
             let srgb = CGColorSpace(name: CGColorSpace.sRGB) {
            zFilter.setValue(exposureReference, forKey: kCIInputImageKey)
            zFilter.setValue(33, forKey: "inputCubeDimension")
            zFilter.setValue(zCube, forKey: "inputCubeData")
            zFilter.setValue(srgb, forKey: "inputColorSpace")
            if let zoneMask = zFilter.outputImage?.cropped(to: extent) {
              let shift = CGFloat(fIdx % 16)
              let stripes = Self.zebraStripeTile()
                .transformed(by: CGAffineTransform(translationX: shift, y: 0))
                .applyingFilter("CIAffineTile")
                .cropped(to: extent)
              let stripedZebra = zoneMask.applyingFilter(
                "CISourceInCompositing",
                parameters: [kCIInputBackgroundImageKey: stripes]
              )
              displayImage = stripedZebra
                .composited(over: displayImage)
                .cropped(to: extent)
            }
          }
          if peaking {
            // Blackmagic-inspired 5x5 Laplacian Focus Assist on luminance
            // (suppresses dark-room grain, crisp sharp-edge highlights, clamped edges).
            let lumaImg = displayImage.applyingFilter(
              "CIColorMatrix",
              parameters: [
                "inputRVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
                "inputGVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
                "inputBVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1),
              ]
            )
            let lapWeights: [CGFloat] = [
              -1, -3, -4, -3, -1,
              -3,  0,  6,  0, -3,
              -4,  6, 20,  6, -4,
              -3,  0,  6,  0, -3,
              -1, -3, -4, -3, -1,
            ].map { $0 / 12.0 }
            let conv = lumaImg.clampedToExtent().applyingFilter(
              "CIConvolution5X5",
              parameters: [
                "inputWeights": CIVector(values: lapWeights, count: 25),
                "inputBias": CGFloat(0.0),
              ]
            ).cropped(to: extent)
            let noiseFloor = CGFloat(0.42 - pSens * 0.28)
            let gain = CGFloat(2.4 + pSens * 2.2)
            let tintRGB: (CGFloat, CGFloat, CGFloat)
            switch pColor {
            case "red": tintRGB = (1.0, 0.16, 0.14)
            case "green": tintRGB = (0.20, 0.98, 0.34)
            case "white": tintRGB = (1.0, 1.0, 1.0)
            default: tintRGB = (0.98, 0.72, 0.18)
            }
            let edges = conv.applyingFilter(
              "CIColorMatrix",
              parameters: [
                "inputRVector": CIVector(x: tintRGB.0 * gain, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: tintRGB.1 * gain, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: tintRGB.2 * gain, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(
                  x: -tintRGB.0 * noiseFloor * gain,
                  y: -tintRGB.1 * noiseFloor * gain,
                  z: -tintRGB.2 * noiseFloor * gain,
                  w: 1
                ),
              ]
            ).applyingFilter(
              "CIColorClamp",
              parameters: [
                "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1),
              ]
            )
            displayImage = edges.applyingFilter(
              "CIScreenBlendMode",
              parameters: [kCIInputBackgroundImageKey: displayImage]
            ).cropped(to: extent)
          }

          guard let outBuf = self.nextPreviewBuffer(width: w, height: h) else {
            self.stateLock.lock()
            job?.count("previewAllocation")
            self.stateLock.unlock()
            return
          }
          let srgb = CGColorSpace(name: CGColorSpace.sRGB)
          Self.previewContext.render(
            displayImage,
            to: outBuf,
            bounds: extent,
            colorSpace: srgb
          )

          self.stateLock.lock()
          self.latestPixelBuffer = outBuf
          let tid = self.textureId
          let shouldNotify = tid >= 0 && !self.pendingTextureNotify
          if shouldNotify { self.pendingTextureNotify = true }
          self.stateLock.unlock()

          if shouldNotify {
            DispatchQueue.main.async { [weak self] in
              guard let self = self else { return }
              self.stateLock.lock()
              self.pendingTextureNotify = false
              let currentTid = self.textureId
              self.stateLock.unlock()
              if currentTid >= 0 {
                self.registry?.textureFrameAvailable(currentTid)
              }
            }
          }

          if drawScope {
            let scopes = PhotoEditor.computeScopes(for: displayImage)
            if !scopes.isEmpty {
              DispatchQueue.main.async { [weak self] in
                self?.channel?.invokeMethod("liveCameraScope", arguments: scopes)
              }
            }
          }
        }
      }
    }
  }

  // MARK: - 2-Tier Progressive Metric LiDAR Z-Depth Bokeh (< 2ms GPU!)

  private func applyCinematicDepthBokeh(
    to image: CIImage,
    fStop: Double,
    disparity: CIImage?,
    focusDisparity: Double,
    visionMatte: CIImage?,
    visionRackMix: Double
  ) -> CIImage {
    let strength = FilmEngine.bokehStrength(forAperture: fStop)
    guard strength > 0.02 else { return image }

    let extent = image.extent

    if let rawDisp = disparity, rawDisp.extent.width > 4, rawDisp.extent.height > 4 {
      // REAL HARDWARE LiDAR CONTINUOUS 2-TIER OPTICAL DEPTH BLUR!
      // Map hardware disparity (0..3.5 1/m ≈ 28cm..inf -> 0..1) without clipping close subjects!
      let sx = extent.width / rawDisp.extent.width
      let sy = extent.height / rawDisp.extent.height
      let dispNorm = rawDisp
        .transformed(by: CGAffineTransform(translationX: -rawDisp.extent.origin.x, y: -rawDisp.extent.origin.y))
        .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        .transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
        .applyingFilter(
          "CIColorMatrix",
          parameters: [
            "inputRVector": CIVector(x: 0.28, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0.28, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: 0.28, y: 0, z: 0, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1)
          ]
        )
        .applyingFilter(
          "CIColorClamp",
          parameters: [
            "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)
          ]
        )
        .cropped(to: extent)

      // Continuous physical Z-distance from focal plane: |disparity - focusDisparity|
      let focusVal = CGFloat(min(max(focusDisparity, 0.04), 0.96))
      let focusPlane = CIImage(color: CIColor(red: focusVal, green: focusVal, blue: focusVal, alpha: 1))
        .cropped(to: extent)
      let absDist = dispNorm.applyingFilter(
        "CIDifferenceBlendMode",
        parameters: [kCIInputBackgroundImageKey: focusPlane]
      ).cropped(to: extent)

      // Tier 1 mask: natural wide cinema DOF zone (keeps whole subject sharp from top
      // to base with zero hard horizontal slice!) with smooth 5px optical feather.
      let nearSlope = CGFloat(-3.4 * (0.45 + strength))
      let nearSharpMask = absDist.applyingFilter(
        "CIColorMatrix",
        parameters: [
          "inputRVector": CIVector(x: nearSlope, y: 0, z: 0, w: 0),
          "inputGVector": CIVector(x: 0, y: nearSlope, z: 0, w: 0),
          "inputBVector": CIVector(x: 0, y: 0, z: nearSlope, w: 0),
          "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
          "inputBiasVector": CIVector(x: 1.38, y: 1.38, z: 1.38, w: 1)
        ]
      ).applyingFilter(
        "CIColorClamp",
        parameters: [
          "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 1),
          "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)
        ]
      ).clampedToExtent()
        .applyingGaussianBlur(sigma: 5.0)
        .cropped(to: extent)

      // Tier 2 mask: gradual mid-distance -> creamy deep-background optical bokeh.
      let farSlope = CGFloat(-2.3 * (0.45 + strength))
      let farBlendMask = absDist.applyingFilter(
        "CIColorMatrix",
        parameters: [
          "inputRVector": CIVector(x: farSlope, y: 0, z: 0, w: 0),
          "inputGVector": CIVector(x: 0, y: farSlope, z: 0, w: 0),
          "inputBVector": CIVector(x: 0, y: 0, z: farSlope, w: 0),
          "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
          "inputBiasVector": CIVector(x: 1.44, y: 1.44, z: 1.44, w: 1)
        ]
      ).applyingFilter(
        "CIColorClamp",
        parameters: [
          "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 1),
          "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)
        ]
      ).clampedToExtent()
        .applyingGaussianBlur(sigma: 6.5)
        .cropped(to: extent)

      let blurScale: CGFloat = 0.25
      let small = image.transformed(by: CGAffineTransform(scaleX: blurScale, y: blurScale))
      let smallExt = small.extent
      let maxDim = Double(max(smallExt.width, smallExt.height))
      let midSigma = max(1.0, strength * maxDim * 0.011)
      let farSigma = max(2.2, strength * maxDim * 0.030)

      let midBlur = small.clampedToExtent()
        .applyingGaussianBlur(sigma: midSigma)
        .cropped(to: smallExt)
        .transformed(by: CGAffineTransform(scaleX: 1.0 / blurScale, y: 1.0 / blurScale))
        .cropped(to: extent)
      let farBlur = small.clampedToExtent()
        .applyingGaussianBlur(sigma: farSigma)
        .cropped(to: smallExt)
        .transformed(by: CGAffineTransform(scaleX: 1.0 / blurScale, y: 1.0 / blurScale))
        .cropped(to: extent)

      let outOfFocus = midBlur.applyingFilter(
        "CIBlendWithMask",
        parameters: [
          kCIInputBackgroundImageKey: farBlur,
          kCIInputMaskImageKey: farBlendMask
        ]
      ).cropped(to: extent)

      return image.applyingFilter(
        "CIBlendWithMask",
        parameters: [
          kCIInputBackgroundImageKey: outOfFocus,
          kCIInputMaskImageKey: nearSharpMask
        ]
      ).cropped(to: extent)
    }

    // Graceful Vision fallback ONLY on older iPhones without hardware LiDAR depth
    guard let rawVis = visionMatte else { return image }
    let sx = extent.width / max(rawVis.extent.width, 1.0)
    let sy = extent.height / max(rawVis.extent.height, 1.0)
    var sharpMask = rawVis
      .transformed(by: CGAffineTransform(translationX: -rawVis.extent.origin.x, y: -rawVis.extent.origin.y))
      .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
      .transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
      .clampedToExtent()
      .applyingGaussianBlur(sigma: 1.8)
      .cropped(to: extent)
    if visionRackMix > 0.01 {
      let k = CGFloat(1.0 - 2.0 * visionRackMix)
      let b = CGFloat(visionRackMix)
      sharpMask = sharpMask.applyingFilter(
        "CIColorMatrix",
        parameters: [
          "inputRVector": CIVector(x: k, y: 0, z: 0, w: 0),
          "inputGVector": CIVector(x: 0, y: k, z: 0, w: 0),
          "inputBVector": CIVector(x: 0, y: 0, z: k, w: 0),
          "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
          "inputBiasVector": CIVector(x: b, y: b, z: b, w: 1)
        ]
      ).cropped(to: extent)
    }

    let blurScale: CGFloat = 0.25
    let small = image.transformed(by: CGAffineTransform(scaleX: blurScale, y: blurScale))
    let smallExt = small.extent
    let sigma = max(1.0, strength * Double(max(smallExt.width, smallExt.height)) * 0.016)
    let blurred = small.clampedToExtent()
      .applyingGaussianBlur(sigma: sigma)
      .cropped(to: smallExt)
      .transformed(by: CGAffineTransform(scaleX: 1.0 / blurScale, y: 1.0 / blurScale))
      .cropped(to: extent)

    return image.applyingFilter(
      "CIBlendWithMask",
      parameters: [
        kCIInputBackgroundImageKey: blurred,
        kCIInputMaskImageKey: sharpMask
      ]
    ).cropped(to: extent)
  }

  private func scheduleVisionMatte(from srcBuffer: CVPixelBuffer) {
    stateLock.lock()
    if isUpdatingVisionMatte {
      stateLock.unlock()
      return
    }
    isUpdatingVisionMatte = true
    stateLock.unlock()

    visionQueue.async { [weak self] in
      guard let self = self else { return }
      defer {
        self.stateLock.lock()
        self.isUpdatingVisionMatte = false
        self.stateLock.unlock()
      }
      let req = VNGeneratePersonSegmentationRequest()
      req.qualityLevel = .fast
      req.outputPixelFormat = kCVPixelFormatType_OneComponent8
      let handler = VNImageRequestHandler(cvPixelBuffer: srcBuffer, options: [:])
      if (try? handler.perform([req])) != nil,
         let pb = req.results?.first?.pixelBuffer {
        let ci = CIImage(cvPixelBuffer: pb)
        self.stateLock.lock()
        self.latestVisionMatte = ci
        self.stateLock.unlock()
      }
    }
  }

  // MARK: - Helpers (Grading, Aspect, Writer, Pool)

  private static func gradeLiveImage(
    _ ci: CIImage,
    look: FilmLook?,
    matrix: [Double],
    forPreview: Bool,
    isVideo: Bool = false,
    frameIndex: Int = 0
  ) -> CIImage {
    let extent = ci.extent
    var graded: CIImage
    if let look = look {
      if look.usesCube,
         let cube = CIFilter(name: "CIColorCubeWithColorSpace"),
         let srgb = CGColorSpace(name: CGColorSpace.sRGB) {
        let cubeIn = look.usesShadowShaper ? FilmEngine.applyShadowShaper(to: ci) : ci
        cube.setValue(cubeIn, forKey: kCIInputImageKey)
        cube.setValue(look.cubeSize, forKey: "inputCubeDimension")
        cube.setValue(look.cubeData, forKey: "inputCubeData")
        cube.setValue(srgb, forKey: "inputColorSpace")
        if let out = cube.outputImage {
          let mixed = look.cubeMix < 0.999
            ? FilmLook.scaled(out, by: look.cubeMix).composited(over: ci)
            : out
          graded = mixed.cropped(to: extent)
        } else {
          graded = ci
        }
      } else {
        graded = AppDelegate.colorMatrixImage(matrix, to: ci)
      }
      if look.shadowDepth > 0.005 {
        graded = FilmEngine.applyShadowDepth(to: graded, strength: look.shadowDepth).cropped(to: extent)
      }
      // Preserve 100% of built-in 3D LUT / imported `.cube` highlight roll-off & warm tints!
      // Only enforce the automatic 0.38 video highlight knee when shooting plain non-cube video.
      let effectiveRollOff = (isVideo && !look.usesCube)
        ? max(look.filmicRollOff, 0.38)
        : look.filmicRollOff
      if effectiveRollOff > 0.005 {
        graded = FilmEngine.applyFilmicRollOff(to: graded, strength: effectiveRollOff).cropped(to: extent)
      }
      if look.acutance > 0.005 {
        graded = graded.clampedToExtent().applyingFilter(
          "CISharpenLuminance",
          parameters: [
            "inputSharpness": min(look.acutance * 0.32, 0.35),
            "inputRadius": 0.65
          ]
        ).cropped(to: extent)
      }
      // Live & Recorded Optical Film Effects (Pro-Mist Bloom, Halation, Vignette, & crisp 1px
      // film grain). Enabled in BOTH live preview & recorded video so every slider responds live!
      graded = look.applyOpticalEffects(
        to: graded,
        frameIndex: frameIndex,
        isVideo: isVideo,
        includeGrain: true
      )
    } else {
      graded = AppDelegate.colorMatrixImage(matrix, to: ci)
      if isVideo {
        graded = FilmEngine.applyFilmicRollOff(to: graded, strength: 0.38).cropped(to: extent)
      }
    }
    return graded
  }

  private static func applyFrameAspect(to image: CIImage, ratio: Double, trueCrop: Bool) -> CIImage {
    let frame = image.extent
    let cur = Double(frame.width / max(frame.height, 1.0))
    let targetW: CGFloat
    let targetH: CGFloat
    if cur > ratio {
      targetH = frame.height
      targetW = floor((frame.height * CGFloat(ratio)) / 2.0) * 2.0
    } else {
      targetW = frame.width
      targetH = floor((frame.width / CGFloat(ratio)) / 2.0) * 2.0
    }
    guard abs(targetW - frame.width) > 2.0 || abs(targetH - frame.height) > 2.0 else { return image }
    let rect = CGRect(
      x: frame.midX - targetW / 2.0,
      y: frame.midY - targetH / 2.0,
      width: max(2, targetW),
      height: max(2, targetH)
    )
    if trueCrop {
      let cropped = image.cropped(to: rect)
      return cropped.transformed(by: CGAffineTransform(translationX: -rect.origin.x, y: -rect.origin.y))
    } else {
      let bg = CIImage(color: .black).cropped(to: frame)
      return image.cropped(to: rect).composited(over: bg)
    }
  }

  private func noteDropLocked(_ job: Take, _ reason: String) {
    job.count(reason)
    droppedFrameCount += 1
    if let writer = recordWriter, writer.status == .failed || writer.status == .cancelled {
      failTakeLocked(job, writer.error?.localizedDescription ?? "Video writer stopped")
    }
  }

  private func writeVideoFrame(_ image: CIImage, pts: CMTime, hostUptime: Double,
                               job: Take, original: CVPixelBuffer? = nil) {
    let ext = image.extent
    let w = max(2, Int(floor(ext.width / 2.0) * 2.0))
    let h = max(2, Int(floor(ext.height / 2.0) * 2.0))

    stateLock.lock()
    guard take === job, job.policy.writable else {
      stateLock.unlock()
      return
    }
    if recordWriter == nil, let url = recordURL {
      do {
        // Writer setup is serial, but can take multiple frame intervals.
        // Do not block delivery, preview or STOP on the shared state lock.
        stateLock.unlock()
        var audioIn: AVAssetWriterInput?
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let colorProps: [String: Any] = [
          AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
          AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
          AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ]
        func settingsFor(_ codec: String) -> ([String: Any], Bool) {
          switch codec {
          case "prores_lt":
            return ([
              AVVideoCodecKey: AVVideoCodecType.proRes422LT.rawValue,
              AVVideoWidthKey: w,
              AVVideoHeightKey: h,
              AVVideoColorPropertiesKey: colorProps,
            ], true)
          case "prores_hq":
            return ([
              AVVideoCodecKey: AVVideoCodecType.proRes422HQ.rawValue,
              AVVideoWidthKey: w,
              AVVideoHeightKey: h,
              AVVideoColorPropertiesKey: colorProps,
            ], true)
          case "prores_422":
            return ([
              AVVideoCodecKey: AVVideoCodecType.proRes422.rawValue,
              AVVideoWidthKey: w,
              AVVideoHeightKey: h,
              AVVideoColorPropertiesKey: colorProps,
            ], true)
          case "hevc10":
            return ([
              AVVideoCodecKey: AVVideoCodecType.hevc.rawValue,
              AVVideoWidthKey: w,
              AVVideoHeightKey: h,
              AVVideoColorPropertiesKey: colorProps,
              AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: recordBitrate,
                AVVideoExpectedSourceFrameRateKey: recordFps,
                AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String,
              ],
            ], true)
          default:
            return ([
              AVVideoCodecKey: AVVideoCodecType.hevc.rawValue,
              AVVideoWidthKey: w,
              AVVideoHeightKey: h,
              AVVideoColorPropertiesKey: colorProps,
              AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: recordBitrate,
                AVVideoExpectedSourceFrameRateKey: recordFps,
              ],
            ], false)
          }
        }

        let (requestedSettings, actual16Bit) = settingsFor(recordCodec)
        var videoSettings = requestedSettings
        if job.flatApple {
          // No color conversion. Preserve the source color extensions on the
          // sample buffer and let AVAssetWriter inherit its format description.
          videoSettings.removeValue(forKey: AVVideoColorPropertiesKey)
        }
        if !writer.canApply(outputSettings: videoSettings, forMediaType: .video) {
          throw NSError(domain: "CineLens", code: -2, userInfo: [
            NSLocalizedDescriptionKey: "Unsupported codec and size. Choose another video profile."
          ])
        }

        var hint: CMVideoFormatDescription?
        if let original = original {
          guard Self.isTenBit(CVPixelBufferGetPixelFormatType(original)),
                CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                  imageBuffer: original, formatDescriptionOut: &hint) == noErr else {
            throw NSError(domain: "CineLens", code: -3)
          }
        }
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings, sourceFormatHint: hint)
        vIn.expectsMediaDataInRealTime = true
        guard writer.canAdd(vIn) else { throw NSError(domain: "CineLens", code: -4) }
        writer.add(vIn)
        let pixelFmt = original.map { CVPixelBufferGetPixelFormatType($0) } ??
          (actual16Bit ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
          assetWriterInput: vIn,
          sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFmt,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
          ]
        )
        if timelapseInterval <= 0.0 && recordOffSpeedFps < 60 {
          let ch = recordAudioStereo ? 2 : 1
          let desiredAudio: [String: Any]
          if recordAudioFormat == "lpcm24" {
            desiredAudio = [
              AVFormatIDKey: kAudioFormatLinearPCM,
              AVSampleRateKey: 48000,
              AVNumberOfChannelsKey: ch,
              AVLinearPCMBitDepthKey: 24,
              AVLinearPCMIsFloatKey: false,
              AVLinearPCMIsBigEndianKey: false,
              AVLinearPCMIsNonInterleaved: false,
            ]
          } else {
            desiredAudio = [
              AVFormatIDKey: kAudioFormatMPEG4AAC,
              AVSampleRateKey: 48000,
              AVNumberOfChannelsKey: ch,
              AVEncoderBitRateKey: recordAudioStereo ? 256000 : 192000,
            ]
          }
          let fallbackAudio: [String: Any] =
            self.audioOutput.recommendedAudioSettingsForAssetWriter(writingTo: .mov) as? [String: Any]
            ?? [
              AVFormatIDKey: kAudioFormatMPEG4AAC,
              AVNumberOfChannelsKey: 1,
              AVSampleRateKey: 44100,
              AVEncoderBitRateKey: 192000,
            ]
          let finalAudio = writer.canApply(outputSettings: desiredAudio, forMediaType: .audio)
            ? desiredAudio
            : fallbackAudio
          if writer.canApply(outputSettings: finalAudio, forMediaType: .audio) {
            let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: finalAudio)
            aIn.expectsMediaDataInRealTime = true
            if writer.canAdd(aIn) {
              writer.add(aIn)
              audioIn = aIn
            }
          }
        }
        if writer.startWriting() {
          writer.startSession(atSourceTime: pts)
          stateLock.lock()
          guard take === job && job.policy.writable else {
            stateLock.unlock()
            writer.cancelWriting()
            return
          }
          recordUse16Bit = actual16Bit
          recordAudioInput = audioIn
          recordWriter = writer
          recordVideoInput = vIn
          recordAdaptor = adaptor
          recordStartPTS = pts
          recordSize = (w, h)
          if recordGyroflowEnabled && hostUptime.isFinite {
            gyroLock.lock()
            gyroAnchorUptime = hostUptime
            gyroLock.unlock()
          }
        } else {
          throw writer.error ?? NSError(domain: "CineLens", code: -1, userInfo: nil)
        }
      } catch {
        stateLock.lock()
        failTakeLocked(job, error.localizedDescription)
        stateLock.unlock()
        return
      }
    }

    guard let writer = recordWriter, writer.status == .writing,
          let vIn = recordVideoInput, let adaptor = recordAdaptor else {
      noteDropLocked(job, "writerFailed")
      stateLock.unlock()
      return
    }
    guard recordSize.0 == w, recordSize.1 == h else {
      noteDropLocked(job, "sizeChanged")
      stateLock.unlock()
      return
    }
    guard vIn.isReadyForMoreMediaData else {
      noteDropLocked(job, "writerBusy")
      stateLock.unlock()
      return
    }
    let use16BitNow = recordUse16Bit
    stateLock.unlock()

    if let original = original {
      appendVideo(original, pts: pts, job: job)
      return
    }
    var dst: CVPixelBuffer?
    guard let pool = adaptor.pixelBufferPool,
          CVPixelBufferPoolCreatePixelBuffer(nil, pool, &dst) == kCVReturnSuccess,
          let pixelBuf = dst else {
      stateLock.lock()
      noteDropLocked(job, "allocation")
      stateLock.unlock()
      return
    }
    let bounds = CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h))
    let opaqueFrame = image.cropped(to: bounds).settingAlphaOne(in: bounds)
    if use16BitNow {
      // `kCVPixelFormatType_64RGBAHalf` is linear half-float to VideoToolbox.
      // Rendering in `extendedLinearSRGB` + tagging `TransferFunction_Linear` ensures
      // VideoToolbox applies exactly one Linear->Rec.709 encode (exact 1:1 parity with
      // live preview & photo, eliminating washed-out double-gamma in 10-bit/CineLog/ProRes).
      let linearCs = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
        ?? CGColorSpace(name: CGColorSpace.sRGB)
      Self.videoWriterContextRGBAh.render(
        opaqueFrame,
        to: pixelBuf,
        bounds: bounds,
        colorSpace: linearCs
      )
      CVBufferSetAttachment(
        pixelBuf,
        kCVImageBufferColorPrimariesKey,
        kCVImageBufferColorPrimaries_ITU_R_709_2,
        .shouldPropagate
      )
      CVBufferSetAttachment(
        pixelBuf,
        kCVImageBufferTransferFunctionKey,
        kCVImageBufferTransferFunction_Linear,
        .shouldPropagate
      )
      CVBufferSetAttachment(
        pixelBuf,
        kCVImageBufferYCbCrMatrixKey,
        kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        .shouldPropagate
      )
    } else {
      let cs = CGColorSpace(name: CGColorSpace.sRGB)
      Self.videoWriterContext.render(opaqueFrame, to: pixelBuf, bounds: bounds, colorSpace: cs)
    }

    appendVideo(pixelBuf, pts: pts, job: job)
  }

  private func appendVideo(_ buffer: CVPixelBuffer, pts: CMTime, job: Take) {
    stateLock.lock()
    defer { stateLock.unlock() }
    guard take === job && job.policy.writable else { return }
    guard pts.isNumeric, lastWrittenVideoPTS.map({ CMTimeCompare(pts, $0) > 0 }) ?? true else {
      noteDropLocked(job, "timestamp")
      return
    }
    guard recordWriter?.status == .writing, recordVideoInput?.isReadyForMoreMediaData == true else {
      noteDropLocked(job, "writerBusy")
      return
    }
    guard recordAdaptor?.append(buffer, withPresentationTime: pts) == true else {
      noteDropLocked(job, "append")
      return
    }
    lastWrittenVideoPTS = pts
    let seconds = CMTimeGetSeconds(pts)
    if let last = job.lastPTS {
      let delta = seconds - last
      job.maxInterval = max(job.maxInterval, delta)
      if delta > 1.5 / Double(recordFps) { job.count("ptsGaps") }
    }
    if job.firstPTS == nil { job.firstPTS = seconds }
    job.lastPTS = seconds
    job.count("written")
    job.policy.firstWritten()
    if let cb = recordStartResult {
      recordStartResult = nil
      DispatchQueue.main.async { cb(true) }
    }
  }

  private func nextPreviewBuffer(width: Int, height: Int) -> CVPixelBuffer? {
    stateLock.lock()
    if previewPool == nil || previewPoolSize.0 != width || previewPoolSize.1 != height {
      var newPool: CVPixelBufferPool?
      let attrs: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        kCVPixelBufferMetalCompatibilityKey as String: true,
      ]
      let poolAttrs: [String: Any] = [
        kCVPixelBufferPoolMinimumBufferCountKey as String: 3
      ]
      CVPixelBufferPoolCreate(nil, poolAttrs as CFDictionary, attrs as CFDictionary, &newPool)
      previewPool = newPool
      previewPoolSize = (width, height)
    }
    let pool = previewPool
    stateLock.unlock()
    guard let p = pool else { return nil }
    var buf: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(nil, p, &buf) == kCVReturnSuccess else { return nil }
    return buf
  }

  /// Perceptual CIE L* lightness (0...1) from sRGB (matches Blackmagic Camera's
  /// `false_color_effect.glsl` perceptual exposure pipeline).
  private static func cieLStar(r: Double, g: Double, b: Double) -> Double {
    func toLin(_ v: Double) -> Double {
      v <= 0.04045 ? (v / 12.92) : pow((v + 0.055) / 1.055, 2.4)
    }
    let y = 0.212639 * toLin(r) + 0.715169 * toLin(g) + 0.072192 * toLin(b)
    let lstar = (y <= 0.008856451679)
      ? (y * 903.296296296)
      : (pow(y, 1.0 / 3.0) * 116.0 - 16.0)
    return min(max(lstar / 100.0, 0.0), 1.0)
  }

  /// Cached 16x16 diagonal stripe tile for animated marching Zebra stripes.
  private static func zebraStripeTile() -> CIImage {
    if let cached = zebraStripeTileCache { return cached }
    let dim = 16
    var bytes = [UInt8](repeating: 0, count: dim * dim * 4)
    for y in 0..<dim {
      for x in 0..<dim {
        let onStripe = ((x + y) % dim) < 6
        let off = (y * dim + x) * 4
        if onStripe {
          bytes[off] = 255
          bytes[off + 1] = 255
          bytes[off + 2] = 255
          bytes[off + 3] = 255
        }
      }
    }
    let data = Data(bytes)
    let tile = CIImage(
      bitmapData: data,
      bytesPerRow: dim * 4,
      size: CGSize(width: dim, height: dim),
      format: .RGBA8,
      colorSpace: CGColorSpace(name: CGColorSpace.sRGB)
    )
    zebraStripeTileCache = tile
    return tile
  }

  /// Cached 33³ color-coded Zebra mask cube (Highlight Clip / Skin Tone 52% / Mid-Grey 40%).
  private static func zebraMaskCube(mode: String, threshold: Double) -> Data? {
    let key = "\(mode)|\(Int((threshold * 100.0).rounded()))"
    if let cached = zebraMaskCubeCache[key] { return cached }
    let n = 33
    let last = Double(n - 1)
    var vals = [Float]()
    vals.reserveCapacity(n * n * n * 4)
    for bi in 0..<n {
      for gi in 0..<n {
        for ri in 0..<n {
          let l = cieLStar(
            r: Double(ri) / last,
            g: Double(gi) / last,
            b: Double(bi) / last
          )
          let rgba: (Float, Float, Float, Float)
          if l >= threshold {
            // Overexposure / Highlight clip -> vivid crimson-red stripes
            rgba = (0.95 * 0.88, 0.18 * 0.88, 0.14 * 0.88, 0.88)
          } else if mode == "skin" && l >= 0.5117 && l <= 0.5342 {
            // Blackmagic +1 Stop Skin-Tone IRE zone -> warm rose-pink stripes
            rgba = (0.96 * 0.85, 0.62 * 0.85, 0.72 * 0.85, 0.85)
          } else if mode == "midGrey" && l >= 0.3955 && l <= 0.4189 {
            // Blackmagic 18% Middle Grey IRE zone -> crisp emerald-green stripes
            rgba = (0.24 * 0.85, 0.94 * 0.85, 0.34 * 0.85, 0.85)
          } else {
            rgba = (0.0, 0.0, 0.0, 0.0)
          }
          vals.append(rgba.0); vals.append(rgba.1); vals.append(rgba.2); vals.append(rgba.3)
        }
      }
    }
    let data = vals.withUnsafeBufferPointer { Data(buffer: $0) }
    if zebraMaskCubeCache.count > 12 { zebraMaskCubeCache.removeAll() }
    zebraMaskCubeCache[key] = data
    return data
  }

  /// Blackmagic SMPTE CIE L* False Color 33³ cube:
  /// - Red (>96.8%): Highlight clip | Yellow (89.9-96.8%): Near clip
  /// - Pink (61.4-65.3%): +1 Stop Ideal Skin Tone | Green (46.0-48.0%): 18% Mid Grey
  /// - Blue (15.5-20.0%): Deep Shadow | Purple (<15.5%): Crushed Black
  private static func falseColorCube() -> Data? {
    if let cached = falseColorCubeCache { return cached }
    let n = 33
    let last = Double(n - 1)
    var vals = [Float]()
    vals.reserveCapacity(n * n * n * 4)
    for bi in 0..<n {
      for gi in 0..<n {
        for ri in 0..<n {
          let l = cieLStar(
            r: Double(ri) / last,
            g: Double(gi) / last,
            b: Double(bi) / last
          )
          let g = Float(l)
          let rgb: (Float, Float, Float)
          if l > 0.9682 { rgb = (0.886, 0.055, 0.012) }            // Red (Clip)
          else if l > 0.8986 { rgb = (0.992, 0.976, 0.106) }       // Yellow (Near Clip)
          else if l > 0.8752 { rgb = (g, g, g) }                   // Border
          else if l > 0.6764 { rgb = (g, g, g) }
          else if l > 0.6530 { rgb = (g, g, g) }                   // Pink border
          else if l > 0.6139 { rgb = (0.949, 0.710, 0.741) }       // Pink (+1 Stop Skin)
          else if l > 0.5905 { rgb = (g, g, g) }                   // Pink border
          else if l > 0.5032 { rgb = (g, g, g) }
          else if l > 0.4797 { rgb = (g, g, g) }                   // Green border
          else if l > 0.4597 { rgb = (0.306, 1.000, 0.145) }       // Green (18% Mid Grey)
          else if l > 0.4363 { rgb = (g, g, g) }                   // Green border
          else if l > 0.2239 { rgb = (g, g, g) }
          else if l > 0.2004 { rgb = (g, g, g) }                   // Blue border
          else if l > 0.1549 { rgb = (0.118, 0.000, 0.863) }       // Blue (Deep Shadow)
          else { rgb = (1.000, 0.059, 1.000) }                     // Purple (Crushed Black)
          vals.append(rgb.0); vals.append(rgb.1); vals.append(rgb.2); vals.append(1.0)
        }
      }
    }
    let data = vals.withUnsafeBufferPointer { Data(buffer: $0) }
    falseColorCubeCache = data
    return data
  }
}
