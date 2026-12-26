import Foundation

// No AVFoundation dependencies. Exercise these rules on the build host.
struct MotionPolicy {
  enum Phase { case starting, recording, draining, finished, failed }
  private(set) var phase: Phase = .starting
  var accepting: Bool { phase == .starting || phase == .recording }
  var writable: Bool { accepting || phase == .draining }
  mutating func firstWritten() { if phase == .starting { phase = .recording } }
  mutating func drain() { if accepting { phase = .draining } }
  mutating func finish(success: Bool) { phase = success ? .finished : .failed }

  static func previewDue(elapsed: Double, backlog: Int, hot: Bool, highSpeed: Bool) -> Bool {
    // Never require an empty writer queue. No preview work is queued behind a slow render.
    let limit = hot || backlog >= 3 ? 15.0 : (backlog >= 2 ? 24.0 : (highSpeed ? 60.0 : 120.0))
    return elapsed >= 0.96 / limit
  }

  static func shoulder(_ peak: Double) -> Double {
    let knee = 0.72
    guard peak > knee else { return peak }
    let d = peak - knee
    return knee + d / (1 + d * 1.15)
  }

  static func shutter(fps: Int) -> Double { 0.5 / Double(max(1, fps)) }

  static func isoStep(error: Double, recording: Bool) -> Double {
    let cap = recording ? 0.18 : 0.75
    return min(max(error * (recording ? 0.24 : 0.55), -cap), cap)
  }

  static func stabilization(_ preference: String, fps: Int, gyro: Bool) -> String {
    guard preference == "adaptive" else { return preference }
    return gyro ? "off" : (fps <= 30 ? "cinematic" : "standard")
  }
}
