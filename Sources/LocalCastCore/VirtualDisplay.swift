import CoreGraphics
import Foundation
import ScreenCaptureKit
import VirtualDisplayShim

/// A second screen that exists only for as long as this object does: windows dragged onto it
/// show on the TV, and macOS moves them back when it goes away (including if LocalCast crashes).
public final class VirtualDisplay: @unchecked Sendable {
    public let displayID: CGDirectDisplayID
    public let width: Int
    public let height: Int
    private var handle: AnyObject?

    /// - Parameters:
    ///   - width/height: size in points.
    ///   - hiDPI: back each point with 2×2 pixels, like a Retina screen.
    @MainActor
    public init(name: String = "LocalCast TV", width: Int, height: Int, refreshRate: Double = 60,
                hiDPI: Bool = false, productID: UInt32 = 1, serialNumber: UInt32 = 1,
                millimetres: CGSize = CGSize(width: 885, height: 498),
                queue: DispatchQueue = .main, onTerminate: (() -> Void)? = nil) throws {
        var reason: NSString?
        guard let display = LCVirtualDisplayCreate(name, UInt32(width), UInt32(height), refreshRate, hiDPI,
                                                   productID, serialNumber, Double(millimetres.width),
                                                   Double(millimetres.height), queue, onTerminate, &reason) else {
            throw CastError.refused((reason as String?) ?? "Couldn't create the virtual display.")
        }
        handle = display as AnyObject
        displayID = LCVirtualDisplayID(display)
        self.width = width
        self.height = height
    }

    deinit { remove() }

    /// Removes the screen; macOS moves its windows back to the other screens.
    public func remove() {
        handle = nil
    }

    /// Whether macOS has added the screen to the arrangement.
    public var isOnline: Bool {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(32, &ids, &count)
        return ids.prefix(Int(count)).contains(displayID)
    }

    /// Runs the main run loop (where macOS delivers display changes) until the screen is
    /// online or `timeout` passes. Must be called on the main thread.
    @MainActor
    public func spinUntilOnline(timeout: TimeInterval = 8) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !isOnline && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        return isOnline
    }

    /// Where macOS put the screen, in the global coordinates of the screen arrangement.
    public var bounds: CGRect { CGDisplayBounds(displayID) }

    public enum Position: String, CaseIterable {
        case left, right, above, below
    }

    /// Puts the screen next to the main screen, for this login session.
    public func place(_ position: Position) {
        let main = CGDisplayBounds(CGMainDisplayID())
        let own = bounds
        let origin: CGPoint
        switch position {
        case .right: origin = CGPoint(x: main.maxX, y: main.minY)
        case .left: origin = CGPoint(x: main.minX - own.width, y: main.minY)
        case .above: origin = CGPoint(x: main.minX, y: main.minY - own.height)
        case .below: origin = CGPoint(x: main.minX, y: main.maxY)
        }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        CGConfigureDisplayOrigin(config, displayID, Int32(origin.x), Int32(origin.y))
        CGCompleteDisplayConfiguration(config, .forSession)
    }

    /// Creates the TV screen and waits for macOS to bring it online. On macOS 26 a screen can
    /// be created yet stay offline: if its declared physical size looks like a large TV (we
    /// declare a 27-inch monitor instead), or if its identity once failed to come online (macOS
    /// remembers and keeps refusing it). So a screen that isn't online within a few seconds is
    /// removed and made again with a new identity, and the identity that works is remembered.
    @MainActor
    public static func make(width: Int, height: Int, hiDPI: Bool, attempts: Int = 3,
                            onTerminate: (() -> Void)? = nil, log: (String) -> Void) async throws -> VirtualDisplay {
        let defaults = UserDefaults.standard
        let key = "virtualDisplaySerial"
        var serial = UInt32(max(1, defaults.integer(forKey: key)))
        let millimetres = CGSize(width: 600, height: (600 * Double(height) / Double(width)).rounded())
        for attempt in 1...attempts {
            let screen = try VirtualDisplay(width: width, height: height, hiDPI: hiDPI, productID: 2,
                                            serialNumber: serial, millimetres: millimetres, onTerminate: onTerminate)
            let deadline = Date().addingTimeInterval(4)
            while !screen.isOnline && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                await Task.yield()
            }
            if screen.isOnline {
                defaults.set(Int(serial), forKey: key)
                return screen
            }
            screen.remove()
            log("macOS kept the TV screen offline (identity \(serial)); trying a new identity"
                + (attempt < attempts ? "…" : "."))
            serial += 1
            defaults.set(Int(serial), forKey: key)
        }
        throw CastError.refused("macOS wouldn't bring the TV screen online after \(attempts) tries.")
    }

    /// Waits until ScreenCaptureKit can see the new screen, and returns it.
    public func waitUntilOnline(timeout: TimeInterval = 8) async -> ScreenSource.Display? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let display = try? await ScreenSource.displays().first(where: { $0.id == displayID }) {
                return display
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return nil
    }

    /// Where the screen sits next to the main display, in words.
    public var placement: String {
        let main = CGDisplayBounds(CGMainDisplayID())
        let own = bounds
        if own.minX >= main.maxX { return "to the right of your main screen" }
        if own.maxX <= main.minX { return "to the left of your main screen" }
        if own.maxY <= main.minY { return "above your main screen" }
        if own.minY >= main.maxY { return "below your main screen" }
        return "overlapping your main screen"
    }
}
