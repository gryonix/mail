#if os(iOS) && DEBUG
import os
import QuartzCore
import UIKit

/// Counts the frames a screen drops while something moves, so a lag is a
/// number and not an impression. Used while working on the calendar; the line
/// goes to the log (`subsystem == "gm"`).
@MainActor
final class FrameMonitor: NSObject {
    private static let log = Logger(subsystem: "gm", category: "hitch")
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    private var gaps: [Double] = []
    /// How long the main thread was busy after each frame began, in ms: the real cost of a frame.
    private var busy: [Double] = []
    private var frameStart: CFTimeInterval = 0
    private var observer: CFRunLoopObserver?
    private var label = ""
    private static var current: FrameMonitor?

    /// The last movement ends in a moment: what comes after it is not counted.
    static func stop(after seconds: Double) {
        guard let m = current else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            if current === m { m.finish() }
        }
    }

    /// The farthest something was from where it was wanted, in points.
    static func astray(_ d: CGFloat) { if let m = current { m.astray = max(m.astray, abs(d)) } }
    private var astray: CGFloat = 0

    static func watch(_ label: String, seconds: Double = 1.0) {
        current?.finish()
        let m = FrameMonitor()
        m.label = label
        let link = CADisplayLink(target: m, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        m.link = link
        m.observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { [weak m] _, _ in
            guard let m, m.frameStart > 0 else { return }
            m.busy.append((CACurrentMediaTime() - m.frameStart) * 1000)
            m.frameStart = 0
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), m.observer, .commonModes)
        current = m
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            if current === m { m.finish() }
        }
    }

    @objc private func tick(_ l: CADisplayLink) {
        if last > 0 { gaps.append((l.timestamp - last) * 1000) }
        last = l.timestamp
        frameStart = CACurrentMediaTime()
    }

    private func finish() {
        link?.invalidate()
        link = nil
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        let busyAvg = busy.isEmpty ? 0 : busy.reduce(0, +) / Double(busy.count)
        let busyMax = busy.max() ?? 0
        let busyN = busy.filter { $0 > 8 }.count
        guard !gaps.isEmpty else { return }
        let worst = gaps.max() ?? 0
        let slow = gaps.filter { $0 > 20 }.count
        let avg = gaps.reduce(0, +) / Double(gaps.count)
        let when = gaps.enumerated().filter { $0.element > 20 }.map { "\($0.offset):\(Int($0.element))" }.joined(separator: " ")
        Self.log.notice("slow at \(when, privacy: .public)")
        Self.log.notice("hitch \(self.label, privacy: .public): frames \(self.gaps.count) slow(>20ms) \(slow) worst \(worst, format: .fixed(precision: 1))ms avg \(avg, format: .fixed(precision: 1))ms; main thread busy avg \(busyAvg, format: .fixed(precision: 1))ms max \(busyMax, format: .fixed(precision: 1))ms over 8ms \(busyN); astray \(Double(self.astray), format: .fixed(precision: 1))")
        Self.current = nil
    }
}
#endif
