import AppKit
import GhosttyKit
import XCTest
@testable import Ghostty

/// Integration tests using a real terminal surface. The monitor tests require
/// two connected screens with different backing scales and skip otherwise.
@MainActor
final class SurfaceViewDisplayChangeTests: XCTestCase {
    private var config: TemporaryConfig?
    private var app: Ghostty.App?
    private var window: NSWindow?
    private var view: Ghostty.SurfaceView?

    override func tearDown() async throws {
        window?.contentView = nil
        window?.close()
        window = nil
        view = nil

        // Surface sizing and screen changes enqueue main-thread work. Keep the
        // app alive until those callbacks and surface destruction have finished.
        await drainMainQueue()
        app = nil
        config = nil
        try await super.tearDown()
    }

    func testMovingBetweenDifferentScalesKeepsTerminalFillingView() async throws {
        let (retina, external) = try screensWithDifferentScales()
        let (window, view) = try makeTerminal(on: retina)
        try await waitForBackingSize(on: retina, window: window, view: view)
        let initialSize = ghostty_surface_size(try XCTUnwrap(view.surface))
        let cellWidth = CGFloat(initialSize.cell_width_px) / retina.backingScaleFactor
        let cellHeight = CGFloat(initialSize.cell_height_px) / retina.backingScaleFactor

        for screen in [external, retina, external, retina] {
            let logicalSize = view.bounds.size
            move(window, to: screen)
            try await waitForBackingSize(on: screen, window: window, view: view)

            // A screen change must update pixel dimensions even when AppKit
            // has not changed the view's size in points.
            XCTAssertEqual(view.bounds.size, logicalSize)
            let size = ghostty_surface_size(try XCTUnwrap(view.surface))
            XCTAssertEqual(CGFloat(size.cell_width_px) / screen.backingScaleFactor, cellWidth, accuracy: 1)
            XCTAssertEqual(CGFloat(size.cell_height_px) / screen.backingScaleFactor, cellHeight, accuracy: 1)
            XCTAssertGreaterThan(size.columns, 0)
            XCTAssertGreaterThan(size.rows, 0)
        }

        // Also cover a window becoming larger after it reaches the monitor.
        window.setContentSize(NSSize(width: 1100, height: 700))
        view.layoutSubtreeIfNeeded()
        view.sizeDidChange(view.bounds.size)
        try await waitForBackingSize(on: retina, window: window, view: view)
        let resized = ghostty_surface_size(try XCTUnwrap(view.surface))
        XCTAssertGreaterThan(resized.columns, initialSize.columns)
        XCTAssertGreaterThan(resized.rows, initialSize.rows)
    }

    func testRepeatedDisplayChangesWithVsyncKeepTerminalResponsive() async throws {
        let (retina, external) = try screensWithDifferentScales()
        let (window, view) = try makeTerminal(on: retina)

        for iteration in 0..<20 {
            let screen = iteration.isMultiple(of: 2) ? external : retina
            move(window, to: screen)
            try await waitForBackingSize(on: screen, window: window, view: view)
            XCTAssertTrue(view.healthy, "Renderer failed on display change \(iteration)")

            // /bin/cat writes this OSC title back through the PTY and parser.
            // Waiting for a fresh title checks that the terminal still handles
            // IO and main-thread callbacks, rather than merely staying alive.
            let marker = "display-change-\(iteration)"
            try XCTUnwrap(view.surfaceModel).sendText("\u{1B}]2;\(marker)\u{7}\n")
            try await waitUntil("Terminal stopped responding after display change \(iteration)") {
                view.title == marker
            }
        }
    }

    func testZeroWidthDuringBackingChangeDoesNotCrashAndRecovers() async throws {
        try await checkTransientFrame(NSSize(width: 0, height: 500))
    }

    func testZeroHeightDuringBackingChangeDoesNotCrashAndRecovers() async throws {
        try await checkTransientFrame(NSSize(width: 800, height: 0))
    }

    func testZeroFrameDuringBackingChangeDoesNotCrashAndRecovers() async throws {
        try await checkTransientFrame(.zero)
    }

    func testClosingSurfaceWithScreenChangeCallbackPendingDoesNotCrash() async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let (window, _) = try makeTerminal(on: screen)
        weak var releasedView = view

        // The observer queues a backing-properties update. Tear down the view
        // before that update runs, as can happen while windows are rearranged.
        NotificationCenter.default.post(name: NSWindow.didChangeScreenNotification, object: window)
        window.contentView = nil
        window.close()
        self.window = nil
        view = nil
        await drainMainQueue()
        XCTAssertNil(releasedView)
    }

    private func checkTransientFrame(_ transientSize: NSSize) async throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let (window, view) = try makeTerminal(on: screen)
        try await waitForBackingSize(on: screen, window: window, view: view)
        let validSize = view.frame.size

        // AppKit may temporarily supply an empty frame while rearranging views.
        // 0/0 must never reach libghostty as a NaN DPI. A trap is a test failure.
        view.setFrameSize(transientSize)
        view.viewDidChangeBackingProperties()

        view.setFrameSize(validSize)
        view.sizeDidChange(validSize)
        view.viewDidChangeBackingProperties()
        try await waitForBackingSize(on: screen, window: window, view: view)
        XCTAssertTrue(view.healthy)
    }

    private func makeTerminal(on screen: NSScreen) throws -> (NSWindow, Ghostty.SurfaceView) {
        let config = try TemporaryConfig("""
        command = /bin/cat
        shell-integration = none
        window-vsync = true
        window-padding-x = 0
        window-padding-y = 0
        confirm-close-surface = false
        """)
        self.config = config
        let app = Ghostty.App(configPath: config.temporaryFile.path)
        self.app = app
        XCTAssertTrue(app.config.errors.isEmpty, "\(app.config.errors)")
        let view = Ghostty.SurfaceView(try XCTUnwrap(app.app))
        self.view = view
        _ = try XCTUnwrap(view.surface, "Could not initialize the terminal surface")

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        self.window = window
        window.isReleasedWhenClosed = false
        window.contentView = view
        move(window, to: screen)
        window.orderFront(nil)
        view.layoutSubtreeIfNeeded()
        view.sizeDidChange(view.bounds.size)
        return (window, view)
    }

    private func screensWithDifferentScales() throws -> (NSScreen, NSScreen) {
        for retina in NSScreen.screens {
            if let external = NSScreen.screens.first(where: { $0.backingScaleFactor < retina.backingScaleFactor }) {
                return (retina, external)
            }
        }
        throw XCTSkip("Connect a Retina display and a display with a lower backing scale")
    }

    private func move(_ window: NSWindow, to screen: NSScreen) {
        window.setFrameOrigin(NSPoint(
            x: screen.visibleFrame.midX - window.frame.width / 2,
            y: screen.visibleFrame.midY - window.frame.height / 2
        ))
    }

    private func waitForBackingSize(
        on screen: NSScreen,
        window: NSWindow,
        view: Ghostty.SurfaceView
    ) async throws {
        try await waitUntil("Terminal backing size did not follow display \(screen.localizedName)") {
            guard window.screen == screen, let surface = view.surface else { return false }
            let scale = screen.backingScaleFactor
            let expected = NSSize(width: view.bounds.width * scale, height: view.bounds.height * scale)
            let actual = ghostty_surface_size(surface)
            return window.backingScaleFactor == scale
                && actual.width_px == UInt32(expected.width)
                && actual.height_px == UInt32(expected.height)
                && view.surfaceSize?.width_px == actual.width_px
                && view.surfaceSize?.height_px == actual.height_px
                && view.layer?.contentsScale == scale
                && view.layer?.bounds.size == view.bounds.size
        }
    }

    private func waitUntil(_ message: String, condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail(message)
                throw WaitError.timedOut
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private enum WaitError: Error {
        case timedOut
    }
}
