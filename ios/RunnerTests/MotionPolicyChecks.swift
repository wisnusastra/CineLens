import Foundation

@main
enum MotionPolicyChecks {
  static func main() {
    for i in 1...1000 {
      let x = Double(i) / 1000
      precondition(MotionPolicy.shoulder(x) > MotionPolicy.shoulder(x - 0.001))
      precondition(MotionPolicy.shoulder(x) <= x)
    }
    var take = MotionPolicy()
    precondition(take.accepting && take.writable)
    take.firstWritten()
    take.drain()
    take.firstWritten()
    precondition(!take.accepting && take.writable)
    take.finish(success: true)
    precondition(!take.writable)
    var aborted = MotionPolicy()
    aborted.finish(success: false)
    aborted.drain()
    precondition(!aborted.accepting && !aborted.writable)
    for fps in [24, 25, 30, 60, 120] {
      precondition(abs(MotionPolicy.shutter(fps: fps) * Double(fps) - 0.5) < 0.00001)
      for backlog in 1...4 {
        var last = 0.0
        for i in 1...(fps * 10) {
          let now = Double(i) / Double(fps)
          precondition(now - last <= 0.101)
          if MotionPolicy.previewDue(elapsed: now - last, backlog: backlog,
                                     hot: false, highSpeed: fps == 120) { last = now }
        }
      }
    }
    precondition(MotionPolicy.stabilization("adaptive", fps: 60, gyro: false) == "standard")
    precondition(MotionPolicy.stabilization("adaptive", fps: 24, gyro: true) == "off")
    precondition(MotionPolicy.stabilization("adaptive", fps: 25, gyro: false) == "cinematic")
    precondition(MotionPolicy.isoStep(error: -3, recording: true) == -0.18)
    print("MotionPolicy checks passed")
  }
}
