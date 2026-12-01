// Pocket3Bar: menu bar controller for the DJI Osmo Pocket 3 in webcam mode.
//
// Talks to the bundled panel server (server.py on 127.0.0.1:8765) for every camera
// control, and runs face tracking natively (AVFoundation + Vision), so tracking keeps
// going while the menu is closed. Pops open when another app (a meeting) turns the
// camera on. `open pocket3bar://show` also pops the menu open.

import Accelerate
import AppKit
import AVFoundation
import CoreImage
import CoreML
import CryptoKit
import Carbon.HIToolbox
import SceneKit
import ServiceManagement
import SwiftUI
import Vision

let BASE = URL(string: "http://127.0.0.1:8765")!
/// The panel server ships inside the app (Contents/Resources/server); POCKET3_SERVER_DIR overrides it.
let SERVER_DIR = ProcessInfo.processInfo.environment["POCKET3_SERVER_DIR"]
    ?? (Bundle.main.resourcePath ?? ".") + "/server"
let LOG_DIR = NSHomeDirectory() + "/Library/Logs"

func debugLog(_ msg: String) {
    let line = "\(Date()) \(msg)\n"
    let path = LOG_DIR + "/Pocket3Bar.log"
    if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); h.closeFile() }
    else { FileManager.default.createFile(atPath: path, contents: line.data(using: .utf8)) }
}

// MARK: - Server API

struct Ranges: Decodable { let pan: [Double]; let tilt: [Double]; let zoom: [Double]; let roll: [Double] }
struct Preset: Decodable {
    let pan: Double, tilt: Double, zoom: Double, roll: Double
    let thumb: Int?   // version of the shot's picture, if it has one
}
struct CamState: Decodable {
    let pan: Double, tilt: Double, zoom: Double, roll: Double
    let hold: Bool
    let target: [Double]?   // where the gimbal is being held, if it is
    let moving: Bool?
    let slow: SlowMove?    // a cinematic move under way
    let facing: String
    let ranges: Ranges
    let warning: String?   // the camera differs from the one Pocket3Bar was tested with
    let presets: [String: Preset]
}
struct SlowMove: Decodable { let dur: Double; let left: Double }
struct APIError: Decodable { let error: String? }

enum API {
    static func call(_ path: String, _ body: [String: Any]? = nil) async throws -> Data {
        var req = URLRequest(url: BASE.appendingPathComponent(path))
        req.timeoutInterval = 4
        if let body {
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, rsp) = try await URLSession.shared.data(for: req)
        if let h = rsp as? HTTPURLResponse, h.statusCode != 200 {
            let msg = (try? JSONDecoder().decode(APIError.self, from: data))?.error ?? "HTTP \(h.statusCode)"
            throw NSError(domain: "Pocket3", code: h.statusCode, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        return data
    }

    /// Fire-and-forget POST used by the tracker (no state decode).
    static func send(_ path: String, _ body: [String: Any], done: (() -> Void)? = nil) {
        var req = URLRequest(url: BASE.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.timeoutInterval = 2
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        URLSession.shared.dataTask(with: req) { _, _, _ in done?() }.resume()
    }
}

// MARK: - Model

enum TrackMode { case off, on, paused }

/// The three framing modes in the menu. Follow me: the Mac's face tracking aims the
/// camera. Hold shot: the gimbal is held where it points. Free: the gimbal is released and
/// moves on its own (the Pocket's own tracking, or by hand).
enum Framing: Hashable { case follow, hold, free }

@MainActor
final class Model: ObservableObject {
    @Published var state: CamState?
    @Published var error: String?
    @Published var serverDown = false
    @Published var trackMode: TrackMode = .off { didSet { tracker.mode = trackMode; onIconChange?() } }
    @Published var trackStatus = ""
    /// How quickly Follow me catches up with you (1 gentle … 5 quick).
    @Published var pace = UserDefaults.standard.object(forKey: "pace") as? Double ?? 3 {
        didSet { tracker.pace = pace; UserDefaults.standard.set(pace, forKey: "pace") }
    }
    /// Where Follow me puts your eyes, from the top of the picture (0.33 high … 0.50 middle).
    @Published var eyeLine = UserDefaults.standard.object(forKey: "eyeLine") as? Double ?? 0.42 {
        didSet { tracker.eyeLine = eyeLine; UserDefaults.standard.set(eyeLine, forKey: "eyeLine") }
    }
    /// Joystick top speed, 1 slow … 10 fast.
    @Published var speed = UserDefaults.standard.object(forKey: "joySpeed") as? Double ?? 5 {
        didSet { UserDefaults.standard.set(speed, forKey: "joySpeed") }
    }
    /// The tile action that's under way ("flip" or "level"), for its animation.
    @Published var busy: String?
    private var busySince = 0.0
    @Published var face: CGRect?           // normalized, top-left origin
    @Published var thumbs: [Int: NSImage] = [:]   // pictures of the saved shots
    private var thumbVersions: [Int: Int] = [:]
    @Published var eyes: CGPoint?          // between the eyes, normalized, top-left origin
    var bodyTop: CGPoint?                  // top of an upper body when no face is seen (same space)
    @Published var groupBox: CGRect?       // Frame everyone: the box round everyone in the shot
    @Published var groupCount = 0
    /// Follow me frames everyone when two or more people are in view.
    @Published var frameEveryone = UserDefaults.standard.object(forKey: "frameEveryone") as? Bool ?? true {
        didSet { tracker.frameAll = frameEveryone; UserDefaults.standard.set(frameEveryone, forKey: "frameEveryone") }
    }
    @Published var zoomDraft: Double?      // while dragging the zoom slider
    @Published var rollDraft: Double?
    /// Tilt horizon snaps to 0 only on the way back: these remember where the drag was.
    var rollLast: Double?, rollSnapped = false
    /// After a slider is let go, keep showing its value until the camera reports it (or a
    /// moment passes), so it doesn't jump back to the old reading and then forward again.
    var zoomSettleBy: CFTimeInterval?, rollSettleBy: CFTimeInterval?
    func letGo(zoom: Bool) {
        if zoom { zoomSettleBy = CACurrentMediaTime() + 2.5 } else { rollSettleBy = CACurrentMediaTime() + 2.5 }
    }
    private func settleDrafts(_ s: CamState) {
        let now = CACurrentMediaTime()
        if let by = zoomSettleBy, let d = zoomDraft, abs(s.zoom - d) < 0.06 || now > by { zoomDraft = nil; zoomSettleBy = nil }
        if let by = rollSettleBy, let d = rollDraft, abs(s.roll - d) < 0.5 || now > by { rollDraft = nil; rollSettleBy = nil }
    }
    @Published var openAtLogin = SMAppService.mainApp.status == .enabled
    @Published var videoProblem: String?
    @Published var previewOn = UserDefaults.standard.object(forKey: "previewOn") as? Bool ?? true {
        didSet { UserDefaults.standard.set(previewOn, forKey: "previewOn"); updateCamera() }
    }

    var popoverOpen = false { didSet { if !popoverOpen { showSettings = false }; updateCamera() } }
    /// The menu shows its settings page in place of the controls.
    @Published var showSettings = false { didSet { updateCamera() } }

    /// Run the camera while the preview is visible or tracking is on.
    func updateCamera() {
        tracker.wantPreview = popoverOpen && previewOn && !showSettings
        tracker.wantTracking = trackMode != .off
        if tracker.wantPreview || tracker.wantTracking {
            tracker.start { [weak self] err in
                Task { @MainActor in if let err { self?.videoProblem = err } }
            }
        } else {
            tracker.stopIfUnused()
        }
    }
    var onIconChange: (() -> Void)?
    let tracker = Tracker()
    private var moveTimer: Timer?
    private var lastServerStart = 0.0
    private var server: Process?

    /// Stop the server we started, so it stops re-sending a held gimbal position.
    func stopServer() {
        if let server, server.isRunning { server.terminate() }
        server = nil
    }
    private var lastAutoOpen = 0.0
    private var cameraWasBusy = false
    var onMeetingStart: (() -> Void)?
    /// Raise an open hand and hold it still to switch Follow me on or off.
    @Published var gesturesOn = UserDefaults.standard.object(forKey: "gestures") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(gesturesOn, forKey: "gestures")
            tracker.gestures = gesturesOn
            tracker.watchCall(gesturesOn && cameraWasBusy)
        }
    }
    var onGesture: ((String) -> Void)?   // runs a link action, with its on-screen note
    /// Zoom with a finger or a fist, and point to turn the camera.
    @Published var gestureExtras = UserDefaults.standard.object(forKey: "gestureExtras") as? Bool ?? true {
        didSet { UserDefaults.standard.set(gestureExtras, forKey: "gestureExtras"); tracker.gestureExtras = gestureExtras }
    }
    private var pointDir = 0
    /// A hand sign from the camera.
    func handSign(_ sign: HandSign) {
        switch sign {
        case .open: onGesture?("toggle-follow")
        case .zoomIn: onGesture?("zoom/in")
        case .zoomOut: onGesture?("zoom/out")
        case .point(let d):
            // Turn that way while the finger points, at a steady pace (slower when zoomed in).
            // Renewed with every look; the server stops it if it isn't.
            if pointDir == 0 { forgetAway(); pauseTracking() }
            pointDir = d
            let v = Double(d) * tracker.panDirection * 18 / max(1, state?.zoom ?? 1)
            API.send("api/glide", ["pan": v, "tilt": 0])
        case .pointStop:
            pointDir = 0
            API.send("api/glide", ["pan": 0, "tilt": 0])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.refresh() }
        }
    }
    var onOpenDebug: ((DebugTab?) -> Void)?
    /// The Debug window's tab (Room is its room scan).
    @Published var debugTab: DebugTab = .follow
    @Published var levelling: String?
    @Published var levelResult: String?

    /// The horizon setting Find the horizon settled on; Re-centre goes back to it.
    @Published var levelRoll = UserDefaults.standard.integer(forKey: "levelRoll") {
        didSet { UserDefaults.standard.set(levelRoll, forKey: "levelRoll") }
    }

    /// Find the horizon and straighten it, from the room's vertical edges (door frames,
    /// furniture, corners): unlike horizontal lines they don't slant with perspective, so
    /// they show how far the picture is turned wherever the camera points. Zoom out and focus
    /// far to see the most of them, look ahead and a little either side with the camera
    /// level, take the tilt off the horizon setting, and look again until it's within half a
    /// degree. Then put everything back as it was.
    func findHorizon() {
        guard levelling == nil, let s0 = state else { return }
        let wasFollowing = trackMode == .on, wasHolding = s0.hold
        if wasFollowing { setTracking(.off) }
        let home = (s0.target?[0] ?? s0.pan, s0.target?[1] ?? s0.tilt), zoom0 = s0.zoom
        levelResult = nil
        Task { @MainActor in
            var roll = s0.roll
            var result = "Couldn't see enough vertical edges (door frames, furniture, corners) to tell. Try facing a part of the room with more of them."
            levelling = "Zooming out…"
            if zoom0 > 1.01 { await run("api/zoom", ["zoom": 1]) }
            // Autofocus stays on: a fixed "far" focus blurred the whole picture on the
            // Pocket 3 (its focus numbers aren't the plain distance they look like), and
            // with the camera turned off your face it focuses on the room anyway.
            await run("api/focus", ["auto": true])
            // How far the picture is turned at a pan offset, and how many edges say so
            // (two tries: the first can miss while the camera wakes).
            @MainActor func look(_ dp: Double) async -> (deg: Double, n: Int)? {
                await run("api/goto", ["pan": home.0 + dp, "tilt": 0])
                try? await Task.sleep(nanoseconds: 1_200_000_000)   // get there and settle
                for _ in 0..<2 {
                    let t = tracker
                    let r = await withCheckedContinuation { c in t.measureLevel(0.8) { c.resume(returning: $0) } }
                    let leans = r.compactMap(\.lean).sorted()
                    if leans.count >= 2 { return (leans[leans.count / 2], r.map(\.n).max() ?? 0) }
                }
                return nil
            }
            for round in 1...4 {
                levelling = "Looking around, round \(round) of 4…"
                var reads: [(deg: Double, n: Int)] = []
                for dp in [0.0, -15, 15] { if let r = await look(dp) { reads.append(r) } }
                guard !reads.isEmpty else { break }
                // Views with more edges to go by count more.
                let w = Double(reads.reduce(0) { $0 + $1.n })
                let tilt = reads.reduce(0) { $0 + $1.deg * Double($1.n) } / max(1, w)
                debugLog(String(format: "find horizon: round %d, %@ → tilt %+.2f° at setting %.0f°", round,
                                reads.map { String(format: "%+.2f (%d edges)", $0.deg, $0.n) }.joined(separator: ", "), tilt, roll))
                if abs(tilt) <= 0.5 {
                    result = String(format: "Level (within %.1f°). Horizon setting %d°.", abs(tilt), Int(roll)); break
                }
                // A negative horizon setting raises the right side (checked on the camera:
                // at -15° the room rises about 11° to the right), so add the lean to it.
                let next = max(-30, min(30, (roll + tilt).rounded()))
                if next == roll {
                    result = String(format: "Horizon setting %d°: %.1f° off, as close as whole degrees go.", Int(roll), abs(tilt)); break
                }
                roll = next
                rollDraft = roll; letGo(zoom: false)
                await run("api/roll", ["roll": Int(roll)])
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                result = "Horizon setting \(Int(roll))°."
            }
            levelRoll = Int(roll)
            await run("api/focus", ["auto": true])
            if zoom0 > 1.01 { await run("api/zoom", ["zoom": zoom0]) }
            await run("api/goto", ["pan": home.0, "tilt": home.1])
            if !wasHolding { await run("api/release") }
            if wasFollowing { setTracking(.on) }
            levelling = nil
            levelResult = result
            debugLog("find horizon: " + result)
        }
    }
    // MARK: Room view
    let room = Room()

    /// "Scan the room": one whole frame every 25° across the pan range, zoomed out and focused
    /// far, with the straight edges in each. Then everything goes back as it was.
    func scanRoom() {
        guard levelling == nil, !room.busy, !turnedAway, let s0 = state else { return }
        let wasFollowing = trackMode == .on, wasHolding = s0.hold
        if wasFollowing { setTracking(.off) }
        let home = (s0.target?[0] ?? s0.pan, s0.target?[1] ?? s0.tilt), zoom0 = s0.zoom
        let lo = s0.ranges.pan[0], hi = s0.ranges.pan[1]
        // A picture covers about 79° across and 50° up and down. Rings every 20° of pan, so each
        // bit of wall is in two or three pictures (that's what holds their sizes together):
        // level, 20° down (the floor), 30° up (the tops of the walls), and 60° up every 40°
        // (the ceiling). Each ring goes back the way the one before came.
        func ring(_ step: Double) -> [Double] {
            var r = Array(stride(from: lo, through: hi, by: step))
            if hi - r.last! > step / 3 { r.append(hi) }
            return r
        }
        var pans = ring(20), top = ring(40)
        if abs(home.0 - hi) < abs(home.0 - lo) { pans.reverse(); top.reverse() }   // start at the nearer end
        let stopsAt: [(Double, Double)] = pans.map { ($0, 0) } + pans.reversed().map { ($0, -20) }
            + pans.map { ($0, 30) } + top.reversed().map { ($0, 60) }
        // Kept, so a cancelled scan leaves the last one as it was.
        let oldStops = room.stops, oldCloud = room.cloud, oldShow = room.show3D
        room.busy = true; room.scanning = true; scanStop = nil; room.cloud = nil; room.show3D = false
        tracker.keepOpen(true)
        Task { @MainActor in
            room.status = "Zooming out…"
            if zoom0 > 1.01 { await run("api/zoom", ["zoom": 1]) }
            // Autofocus at every stop: the wall right behind the desk is near, the far side
            // of the room isn't, and one fixed focus left one of them blurred.
            await run("api/focus", ["auto": true])
            var got: [ScanStop] = []
            for (i, (p, tilt)) in stopsAt.enumerated() where scanStop == nil {
                room.status = "Looking round: \(i + 1) of \(stopsAt.count)…"
                // Wait until it's really there (the first move can be most of a turn; "moving"
                // can still say false just after the request), then let the picture settle.
                // Check again after settling: once a stop meant for 190° was taken at 208°, which
                // doubled everything at its joins. If it isn't there, send it again (twice at most).
                var at = (p, tilt)
                for attempt in 0..<3 where scanStop == nil {
                    await run("api/goto", ["pan": p, "tilt": tilt])
                    let t0 = CACurrentMediaTime()
                    repeat {
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        await run(nil)
                    } while ((state?.moving ?? false) || abs((state?.pan ?? p) - p) > 1.5 || abs((state?.tilt ?? tilt) - tilt) > 1.5)
                        && CACurrentMediaTime() - t0 < 10 && scanStop == nil
                    if scanStop != nil { break }
                    let waited = CACurrentMediaTime() - t0
                    try? await Task.sleep(nanoseconds: 1_600_000_000)   // picture and focus settle
                    await run(nil)
                    at = (state?.pan ?? p, state?.tilt ?? tilt)
                    if abs(at.0 - p) <= 2 && abs(at.1 - tilt) <= 2 { break }
                    debugLog(String(format: "room scan: asked for %.0f°, still at %.1f° after %.1f s (try %d)", p, at.0, waited + 1.6, attempt + 1))
                }
                if scanStop != nil { break }
                let t = tracker
                let (img, edges) = await withCheckedContinuation { c in t.grab { c.resume(returning: ($0, $1)) } }
                if let img {
                    got.append(ScanStop(pan: at.0, tilt: at.1, image: img, edges: edges, half: Lens.picture(portrait: tracker.portraitVideo).x))
                    room.stops = got.sorted { ($0.tilt < -8 ? 1 : 0, $0.pan) < ($1.tilt < -8 ? 1 : 0, $1.pan) }
                }
            }
            tracker.keepOpen(false)
            let stopped = scanStop
            scanStop = nil
            if zoom0 > 1.01 { await run("api/zoom", ["zoom": zoom0]) }
            if stopped == .manual {
                // Pointed somewhere by hand: it stays there.
            } else if stopped == .away {
                // Turned away during the scan: straight up from where it is, and the way back
                // is the shot from before the scan.
                turnAway(back: (home.0, home.1, zoom0, wasFollowing, wasHolding))
            } else {
                await run("api/goto", ["pan": home.0, "tilt": home.1])
                if !wasHolding { await run("api/release") }
                if wasFollowing { setTracking(.on) }
            }
            room.busy = false; room.scanning = false
            if stopped != nil {
                room.stops = oldStops; room.cloud = oldCloud; room.show3D = oldShow
                room.status = switch stopped! {
                case .away: "Scan stopped: turned away. The last scan is kept."
                case .manual: "Scan stopped: you pointed the camera. The last scan is kept."
                case .cancel: "Scan cancelled, the camera went back. The last scan is kept."
                }
                debugLog("room scan: stopped after \(got.count) views (\(stopped!))")
                return
            }
            debugLog("room scan: \(got.count) views, " + got.map { String(format: "%.0f°/%.0f° (%d edges)", $0.pan, $0.tilt, $0.edges.count) }.joined(separator: ", "))
            if got.isEmpty { room.status = "No pictures came from the camera."; return }
            room.status = "\(got.count) views, \(got.reduce(0) { $0 + $1.edges.count }) straight edges."
            if Depth.ready { buildRoom3D() }
        }
    }

    /// The 3D view of the last scan: a depth model guesses how far each pixel is, and the views
    /// are joined up where they overlap. The model is downloaded the first time (18 MB).
    func buildRoom3D() {
        guard !room.busy, !room.stops.isEmpty else { return }
        room.busy = true
        let stops = room.stops
        Task { @MainActor in
            do {
                try await Depth.install { [weak self] s in self?.room.status = s }
                room.status = "Working out the depth in \(stops.count) views…"
                let t0 = CACurrentMediaTime()
                let say: @Sendable (String) -> Void = { [weak self] s in
                    Task { @MainActor in
                        guard let self, self.room.busy else { return }
                        self.room.status = s + String(format: " %.0f s", CACurrentMediaTime() - t0)
                    }
                }
                let c = try await Task.detached(priority: .userInitiated) { try Depth.build(stops, progress: say) }.value
                room.cloud = c
                room.show3D = true
                room.status = "\(c.count / 1000)k points from \(stops.count) views. Drag to turn it, scroll to zoom."
                    + (c.box.isEmpty ? "" : " Yellow: the room's outline (dashed where the camera couldn't see).")
                    + (c.box.count == 4 ? String(format: " About %.1f × %.1f m", simd_distance(c.box[0], c.box[1]), simd_distance(c.box[1], c.box[2]))
                       + (c.floor > 0 ? String(format: ", the camera %.1f m above the floor", c.floor) : "") + " (roughly: ±15%)." : "")
                    + (c.notches.isEmpty ? "" : " \(c.notches.count) recess\(c.notches.count == 1 ? "" : "es") in the walls.")
                    + (c.roof.map { r in
                        let deg = r.planes.map { atan(abs($0.k)) * 180 / .pi }.max() ?? 0
                        return deg < 3 ? " Flat ceiling." : String(format: " The ceiling slopes about %.0f°%@.", deg, r.planes.count == 2 ? " both ways" : "")
                    } ?? "")
                debugLog(String(format: "room 3D: %d points, %d edge points, %.1f s; scales %@", c.count, c.edgeCount,
                                CACurrentMediaTime() - t0, c.note))
            } catch {
                room.status = "Couldn't build the 3D view: \(error.localizedDescription)"
                debugLog("room 3D failed: \(error)")
            }
            room.busy = false
        }
    }

    @Published var autoOpen = UserDefaults.standard.object(forKey: "autoOpen") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoOpen, forKey: "autoOpen") }
    }

    init() {
        tracker.model = self
        tracker.pace = pace
        tracker.eyeLine = eyeLine
        tracker.frameAll = frameEveryone
        tracker.gestures = gesturesOn
        tracker.gestureExtras = gestureExtras
        tracker.onHandSign = { [weak self] sign in Task { @MainActor in self?.handSign(sign) } }
        _ = tracker.previewLayer
        tracker.onProblem = { [weak self] p in Task { @MainActor in self?.videoProblem = p } }
        let t = Timer(timeInterval: 0.35, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkMeeting() }
        }
        refresh()
    }

    /// Meeting detection: another app (Zoom, Meet, FaceTime…) turned the Pocket 3 on.
    /// `isInUseByAnotherApplication` ignores this app's own preview and tracking.
    func checkMeeting() {
        let busy = Tracker.findPocket3()?.isInUseByAnotherApplication ?? false
        // During a call the camera is on anyway, so watching for a raised hand costs no
        // extra light or wake-up; outside calls it's only watched while Pocket3Bar uses it.
        if busy != cameraWasBusy { tracker.watchCall(gesturesOn && busy) }
        defer { cameraWasBusy = busy }
        let now = CACurrentMediaTime()
        if busy {
            meetingQuietSince = nil
            guard !inMeeting else { return }
            inMeeting = true
            debugLog("another app turned the camera on")
            if serverDown || state == nil { refresh() }
            if autoOpen, now - lastAutoOpen > 300 {   // at most once every 5 minutes
                lastAutoOpen = now
                onMeetingStart?()
            }
            meetingStarted()
        } else if inMeeting {
            // Apps let go of the camera for a moment when you switch cameras or rooms: only
            // count it as over once it's been off for 5 seconds.
            guard let q = meetingQuietSince else { meetingQuietSince = now; return }
            guard now - q >= 5 else { return }
            inMeeting = false; meetingQuietSince = nil
            debugLog("the other app let go of the camera: meeting over")
            meetingEnded()
        }
    }

    // MARK: Meeting actions
    private var inMeeting = false, meetingQuietSince: Double?
    private var beforeMeeting: (pan: Double, tilt: Double, zoom: Double, following: Bool, holding: Bool)?
    /// What to do when a meeting turns the camera on: "none", "follow", or "shot1"…"shot4".
    @Published var meetingStartAction = UserDefaults.standard.string(forKey: "meetingStart") ?? "none" {
        didSet { UserDefaults.standard.set(meetingStartAction, forKey: "meetingStart") }
    }
    /// And when it's over: "none", "stop-follow", "away", or "back" (to how it was before).
    @Published var meetingEndAction = UserDefaults.standard.string(forKey: "meetingEnd") ?? "none" {
        didSet { UserDefaults.standard.set(meetingEndAction, forKey: "meetingEnd") }
    }

    private func meetingStarted() {
        let act = meetingStartAction
        Task { @MainActor in
            if state == nil { await run(nil) }
            guard let s = state else { return }
            beforeMeeting = (s.target?[0] ?? s.pan, s.target?[1] ?? s.tilt, s.zoom, trackMode == .on, s.hold)
            guard act != "none" else { return }
            // Parked at the ceiling: you asked for a shot when calls start, so come back down.
            if turnedAway { forgetAway() }
            if act == "follow" {
                debugLog("meeting started: Follow me")
                if framing != .follow { setFraming(.follow) }
            } else if act.hasPrefix("shot"), let i = Int(act.dropFirst(4)) {
                guard s.presets[String(i)] != nil else { debugLog("meeting started: shot \(i) is empty, nothing to do"); return }
                debugLog("meeting started: shot \(i)")
                preset(i, save: false)
            }
        }
    }

    private func meetingEnded() {
        let act = meetingEndAction, before = beforeMeeting
        beforeMeeting = nil
        guard act != "none" else { return }
        debugLog("meeting over: \(act)")
        switch act {
        case "stop-follow":
            if trackMode == .on { setFraming(.hold) }
        case "away":
            if !turnedAway { privacy() }
        case "back":
            guard let b = before else { return }
            forgetAway()
            if trackMode == .on && !b.following { setTracking(.off) }
            Task { @MainActor in
                if b.following { setFraming(.follow); return }
                await run("api/goto", ["pan": b.pan, "tilt": b.tilt])
                if let z = state?.zoom, abs(z - b.zoom) > 0.05 { await run("api/zoom", ["zoom": b.zoom]) }
                if !b.holding { await run("api/release") }
            }
        default: break
        }
    }

    private var tickCount = 0
    func tick() {
        tickCount += 1
        // Poll fast during a tile action, every 0.7 s while the menu is open, slowly
        // otherwise (for the icon).
        if busy == nil && tickCount % 2 == 0 { return }
        if popoverOpen || tickCount % 5 == 0 || busy != nil { if moveTimer == nil { refresh() } }
    }

    func refresh() { Task { await run(nil) } }

    func run(_ path: String?, _ body: [String: Any] = [:]) async {
        do {
            let data = try await API.call(path ?? "api/state", path == nil ? nil : body)
            if let s = try? JSONDecoder().decode(CamState.self, from: data) {
                state = s
                settleDrafts(s)
                tracker.zoom = s.zoom
                loadThumbs(s)
                arrived()
                noteTiltLimit(s)
            }
            error = nil
            serverDown = false
        } catch let e as URLError where e.code == .cannotConnectToHost || e.code == .networkConnectionLost {
            serverDown = true
            error = "Panel server isn't running."
            startServer()
        } catch {
            self.error = error.localizedDescription
        }
        onIconChange?()
    }

    func post(_ path: String, _ body: [String: Any] = [:]) { Task { await run(path, body) } }

    static func findPython() -> String? {
        ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Start the bundled panel server (at most once every 30 s while it's unreachable).
    func startServer() {
        let now = CACurrentMediaTime()
        guard now - lastServerStart > 30 else { return }
        lastServerStart = now
        guard let python = Model.findPython() else {
            error = "Python 3 not found. Install it (e.g. `xcode-select --install`)."
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        // --parent: the server exits on its own if this app goes away, even after a crash.
        p.arguments = ["-B", SERVER_DIR + "/server.py",
                       "--parent", String(ProcessInfo.processInfo.processIdentifier)]
        p.currentDirectoryURL = URL(fileURLWithPath: SERVER_DIR)
        let logPath = LOG_DIR + "/Pocket3Bar-server.log"
        if !FileManager.default.fileExists(atPath: logPath) { FileManager.default.createFile(atPath: logPath, contents: nil) }
        debugLog("starting panel server with \(python)")
        if let log = FileHandle(forWritingAtPath: logPath) {
            log.seekToEndOfFile()
            p.standardOutput = log
            p.standardError = log
        }
        try? p.run()
        server = p
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.refresh() }
    }

    var framing: Framing {
        if trackMode == .on { return .follow }
        return state?.hold == true ? .hold : .free
    }

    /// Where the camera was, and its zoom, when Follow me was switched on: switching it off
    /// goes back there. Pointing the camera by hand meanwhile forgets it.
    private var beforeFollow: (pan: Double, tilt: Double, zoom: Double)?

    func setFraming(_ f: Framing) {
        debugLog("framing: \(f) (was \(framing))")
        forgetAway()
        let wasFollowing = framing == .follow
        switch f {
        case .follow:
            if !wasFollowing, let s = state {
                beforeFollow = (s.target?[0] ?? s.pan, s.target?[1] ?? s.tilt, s.zoom)
            }
            setTracking(.on)
        case .hold:
            let back = wasFollowing ? beforeFollow : nil
            beforeFollow = nil
            setTracking(.off)
            if let b = back {
                Task {
                    await run("api/zoom", ["zoom": b.zoom])
                    await run("api/goto", ["pan": b.pan, "tilt": b.tilt])
                }
            } else if let s = state { post("api/goto", ["pan": s.pan, "tilt": s.tilt]) }
        case .free:
            beforeFollow = nil
            setTracking(.off)
            post("api/release")
        }
    }

    // manual control
    /// Pointing the camera by hand ends Follow me; the camera then holds the new shot.
    func pauseTracking() { beforeFollow = nil; if trackMode != .off { setTracking(.off) } }

    /// Click to point: turn so the spot (x, y) of the 16:9 picture (0–1, top-left origin)
    /// ends up in the middle.
    func point(at x: Double, _ y: Double) {
        guard let s = state else { return }
        let t = Lens.picture(portrait: tracker.portraitVideo), z = max(1, s.zoom)
        let dp = atan((x - 0.5) * 2 * t.x / z) * 180 / .pi * tracker.panDirection
        let dt = atan((y - 0.5) * 2 * t.y / z) * 180 / .pi
        let from = (s.target?[0] ?? s.pan, s.target?[1] ?? s.tilt)
        debugLog(String(format: "click to point at %.2f, %.2f: pan %+.1f°, tilt %+.1f°", x, y, dp, -dt))
        lookAt(pan: from.0 + dp, tilt: from.1 - dt)
    }
    /// Point the camera at (pan, tilt), degrees, and hold it there.
    func lookAt(pan: Double, tilt: Double) {
        guard let r = state?.ranges else { return }
        forgetAway()
        pauseTracking()
        start("point")
        post("api/goto", ["pan": min(r.pan[1], max(r.pan[0], pan)), "tilt": min(r.tilt[1], max(r.tilt[0], tilt))])
    }

    /// Turn away: the camera looks at the ceiling (a quick break on a call); again to come
    /// back to the same shot, zoom and Follow me.
    @Published var turnedAway = false { didSet { onIconChange?() } }
    private var beforeAway: (pan: Double, tilt: Double, zoom: Double, following: Bool, holding: Bool)?
    func privacy() {
        guard let s = state else { return }
        if let b = beforeAway {
            beforeAway = nil; turnedAway = false
            Task { @MainActor in
                await run("api/goto", ["pan": b.pan, "tilt": b.tilt])
                if abs(b.zoom - s.zoom) > 0.05 { await run("api/zoom", ["zoom": b.zoom]) }
                if b.following { setTracking(.on) } else if !b.holding { await run("api/release") }
            }
            debugLog("turned back")
        } else if room.scanning {
            scanStop = .away   // the scan stops at once and turns away itself
        } else {
            turnAway(back: (s.target?[0] ?? s.pan, s.target?[1] ?? s.tilt, s.zoom, trackMode == .on, s.hold))
        }
    }
    private func turnAway(back: (pan: Double, tilt: Double, zoom: Double, following: Bool, holding: Bool)) {
        guard let s = state else { return }
        beforeAway = back
        turnedAway = true
        pauseTracking()
        start("point")
        // Straight up at the ceiling, then (once it's there, so the zoom doesn't sweep the
        // room on the way) zoomed all the way in.
        let up = min(90, s.ranges.tilt[1])
        Task { @MainActor in
            await run("api/goto", ["pan": s.target?[0] ?? s.pan, "tilt": up])
            for _ in 0..<20 {
                guard turnedAway else { return }
                if let t = state?.tilt, t > up - 5 { break }
                try? await Task.sleep(nanoseconds: 150_000_000)
                await run(nil)
            }
            guard turnedAway else { return }
            await run("api/zoom", ["zoom": s.ranges.zoom[1]])
        }
        debugLog("turned away")
    }

    /// Where you are in the room, live, while its 3D view is open. Your face's size gives
    /// the distance (a face is about 15 cm across), the gimbal and the face's spot in the
    /// picture the direction. Rough: ±20%.
    private var locateTimer: Timer?
    func locating(_ on: Bool) {
        guard on != (locateTimer != nil) else { return }
        tracker.locate(on)
        if on {
            let t = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in Task { @MainActor in await self?.locateTick() } }
            RunLoop.main.add(t, forMode: .common)
            locateTimer = t
        } else {
            locateTimer?.invalidate(); locateTimer = nil
            room.aim = nil; room.person = nil; room.personNote = nil; room.personLost = false
        }
    }
    private var locateLog = 0.0, lastDist: Float?, lastPersonAt = 0.0
    private func locateTick() async {
        guard let c = room.cloud, !room.scanning else { room.aim = nil; room.person = nil; return }
        await run(nil)   // where the gimbal is now
        guard let s = state, room.cloud?.id == c.id else { return }
        let T = Lens.picture(portrait: tracker.portraitVideo).x, sign = tracker.panDirection
        let ahead = c.direction(pan: s.pan, tilt: s.tilt, zoom: s.zoom, half: T)
        room.aim = ahead * c.reach(ahead)
        let now = CACurrentMediaTime()
        let f = face.flatMap { $0.width > 0.01 ? $0 : nil }
        // Face turned away: the top of their upper body, a head's half-height lower, at the
        // distance their face was last.
        let spot = f.map { CGPoint(x: $0.midX, y: $0.midY) } ?? bodyTop.map { CGPoint(x: $0.x, y: $0.y + 0.05) }
        guard let u = spot else {
            // Out of sight: keep the last spot, faded.
            if room.person == nil { room.personNote = nil; return }
            room.personLost = true
            let ago = Int(now - lastPersonAt)
            room.personNote = ago < 60 ? "Out of sight: last seen here \(ago) s ago." : "Out of sight: last seen here \(ago / 60) min ago."
            return
        }
        let d = c.direction(pan: s.pan, tilt: s.tilt, zoom: s.zoom, half: T, u: u.x, v: u.y, sign: sign)
        // The face's width as an angle (its tangent): 2T across the picture at 1×.
        let dist = f.map { Float(0.15 / ($0.width * 2 * T / max(1, s.zoom))) } ?? lastDist ?? 1.2
        if f != nil { lastDist = dist }
        lastPersonAt = now
        room.personLost = false
        let r = min(dist, c.reach(d) - 0.15)
        let p = d * r
        // Gently: a face box breathes a little from look to look.
        room.person = room.person.map { $0 + (p - $0) * 0.5 } ?? p
        let floorY = c.bottom < 0 ? c.bottom : -1.2
        let high = (room.person!.y - floorY)
        room.personNote = String(format: "You%@: about %.1f m from the camera, your face %.1f m above the floor%@.",
                                 f == nil ? " (face turned away, from your body)" : "",
                                 simd_length(room.person!), high, high > 1.45 ? " (standing)" : high > 0.9 ? " (sitting)" : "")
        if now - locateLog > 5 {
            locateLog = now
            debugLog(String(format: "room 3D: you at (%.2f, %.2f, %.2f), %.2f m away (%@, wall at %.2f m), camera at pan %.0f° tilt %.0f°",
                            p.x, p.y, p.z, r, f.map { String(format: "face %.3f wide", $0.width) } ?? "from your body",
                            c.reach(d), s.pan, s.tilt))
        }
    }

    /// Why a room scan stopped early: the Cancel button, Turn away, or pointing the camera.
    enum ScanStopReason { case cancel, away, manual }
    var scanStop: ScanStopReason?
    func cancelScan() { if room.scanning, scanStop == nil { scanStop = .cancel; room.status = "Cancelling…" } }
    /// Pointing the camera some other way while turned away: forget the way back.
    /// Also stops a room scan: the camera stays where it was pointed.
    func forgetAway() {
        if beforeAway != nil { beforeAway = nil; turnedAway = false }
        if room.scanning, scanStop == nil { scanStop = .manual }
    }


    /// Joystick: (x, y) in -1...1, right and up positive. Sends a pan/tilt speed, renewed
    /// while the stick is held (the server eases it and stops it if it isn't renewed).
    private var joy: (x: Double, y: Double)?
    func joystick(_ x: Double, _ y: Double) {
        if joy == nil {
            debugLog(String(format: "joystick: %+.2f, %+.2f from pan %.0f° tilt %.0f°%@", x, y, state?.pan ?? 0, state?.tilt ?? 0,
                            trackMode == .on ? " (Follow me off)" : ""))
            forgetAway()
            pauseTracking()
            // .common: a default-mode timer doesn't fire while the mouse button is down.
            let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in Task { @MainActor in self?.sendJoy() } }
            RunLoop.main.add(t, forMode: .common)
            moveTimer = t
        }
        joy = (x, y)
        sendJoy()
    }
    private var lastJoySend = 0.0
    private func sendJoy() {
        guard let j = joy else { return }
        let now = CACurrentMediaTime()
        guard now - lastJoySend > 0.08 else { return }
        lastJoySend = now
        // Gentle near the centre for fine framing, faster at the edge; slower when zoomed in.
        let top = (8 + speed * 6) / max(1, state?.zoom ?? 1)
        let curve = { (v: Double) in (v < 0 ? -1 : 1) * pow(abs(v), 1.7) * top }
        API.send("api/glide", ["pan": curve(j.x), "tilt": curve(j.y)])
    }
    func joystickEnd() {
        joy = nil
        moveTimer?.invalidate(); moveTimer = nil
        API.send("api/glide", ["pan": 0, "tilt": 0])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.refresh() }
    }

    /// Arrow-key movement from the global shortcuts: the keys push the joystick; it stops
    /// as soon as no arrow is physically held (checked, because a release can go unseen
    /// when ⌃ or ⌥ is let go first).
    private var arrows = Set<UInt16>(), arrowTimer: Timer?
    func arrowDown(_ code: UInt16) {
        arrows.insert(code)
        arrowMove()
        guard arrowTimer == nil else { return }
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in Task { @MainActor in self?.arrowMove() } }
        RunLoop.main.add(t, forMode: .common)
        arrowTimer = t
    }
    private func arrowMove() {
        arrows = arrows.filter { CGEventSource.keyState(.combinedSessionState, key: CGKeyCode($0)) }
        var x = 0.0, y = 0.0
        for a in arrows {
            switch Int(a) {
            case kVK_LeftArrow: x -= 1
            case kVK_RightArrow: x += 1
            case kVK_UpArrow: y += 1
            case kVK_DownArrow: y -= 1
            default: break
            }
        }
        if x == 0 && y == 0 {
            arrowTimer?.invalidate(); arrowTimer = nil
            if joy != nil { joystickEnd() }
            return
        }
        let d = hypot(x, y) / 0.8    // 80% of a full push: quick, but still easy to stop on a shot
        joystick(x / d, y / d)
    }

    /// Zoom in or out a step from the shortcuts or a link; returns the new zoom.
    private var zoomAsked: (z: Double, at: Double)?
    @discardableResult func zoomStep(_ by: Double) -> Double? {
        guard let s = state else { return nil }
        let now = CACurrentMediaTime()
        let from = zoomAsked.flatMap { now - $0.at < 2 ? $0.z : nil } ?? s.zoom
        let z = min(s.ranges.zoom[1], max(s.ranges.zoom[0], ((from + by) * 10).rounded() / 10))
        zoomAsked = (z, now)
        post("api/zoom", ["zoom": z])
        return z
    }

    /// Global keyboard shortcuts (⌃⌥ …), on unless turned off in Settings.
    @Published var hotkeysOn = UserDefaults.standard.object(forKey: "hotkeys") as? Bool ?? true {
        didSet { UserDefaults.standard.set(hotkeysOn, forKey: "hotkeys"); onHotkeysChange?() }
    }
    @Published var hotkeysTaken: [String] = []    // shortcuts another app already uses
    var onHotkeysChange: (() -> Void)?

    /// Straight ahead, camera level, horizon at the setting Find the horizon found.
    /// Your eye says a different setting is straight (the measurement is good to about a
    /// degree, and a room's own lines aren't always true): keep it as level from now on.
    func useAsLevel(_ r: Int) {
        debugLog("level set by hand: \(r)° (was \(levelRoll)°)")
        levelRoll = r
        rollDraft = Double(r); letGo(zoom: false); post("api/roll", ["roll": r])
    }
    func recentre() { debugLog("level: straight ahead, horizon \(levelRoll)°"); forgetAway(); start("level"); pauseTracking(); post("api/recentre", ["roll": levelRoll]) }
    /// Double-click on the joystick, like on the Pocket itself. Waits a moment so the
    /// joystick's last glide reaches the server before the move.
    func joystickDoubleTap() {
        start("level")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.recentre() }
    }
    func flip() { debugLog("turn round from pan \(state.map { String(format: "%.0f°", $0.pan) } ?? "?")"); forgetAway(); start("flip"); pauseTracking(); post("api/flip") }

    /// Mark a tile action as under way; `arrived` clears it once the camera gets there.
    private func start(_ action: String) { busy = action; busySince = CACurrentMediaTime() }
    /// If Follow me can't get your eyes to the eye line because the gimbal can't tilt any
    /// further, say so in the log (at most every 30 s).
    private var lastLimitNote = 0.0
    private func noteTiltLimit(_ s: CamState) {
        guard trackMode == .on, CACurrentMediaTime() - lastLimitNote > 30 else { return }
        let r = s.ranges.tilt
        guard s.tilt <= r[0] + 1 || s.tilt >= r[1] - 1 else { return }
        lastLimitNote = CACurrentMediaTime()
        debugLog(String(format: "follow me: tilt at its limit (%.1f°, range %.0f…%.0f°), eyes at %@ (aim %.2f)",
                        s.tilt, r[0], r[1], eyes.map { String(format: "%.2f", $0.y) } ?? "–", eyeLine))
    }

    private func arrived() {
        guard busy != nil, let s = state else { return }
        let t = CACurrentMediaTime() - busySince
        let there = s.target.map { abs(s.pan - $0[0]) < 4 && abs(s.tilt - $0[1]) < 4 } ?? true
        if (t > 0.8 && there) || t > 6 { busy = nil }
    }
    func preset(_ i: Int, save: Bool) {
        if save { saveShot(i) }
        else if state?.presets[String(i)] != nil { forgetAway(); pauseTracking(); post("api/preset/recall", ["slot": i]) }
    }
    func deletePreset(_ i: Int) { post("api/preset/delete", ["slot": i]) }

    // MARK: Cinematic moves
    /// How long a slow move takes, and what the Slow move card last had picked.
    static let slowDurations: [(Double, String)] = [(10, "10 s"), (30, "30 s"), (60, "1 min"), (120, "2 min"),
                                                    (300, "5 min"), (600, "10 min"), (1800, "30 min")]
    @Published var slowFrom = UserDefaults.standard.integer(forKey: "slowFrom") {   // 0: from where it is now
        didSet { UserDefaults.standard.set(slowFrom, forKey: "slowFrom") }
    }
    @Published var slowTo = UserDefaults.standard.object(forKey: "slowTo") as? Int ?? 1 {   // 1–4 a shot, -1 zoom in, -2 zoom out
        didSet { UserDefaults.standard.set(slowTo, forKey: "slowTo") }
    }
    @Published var slowDur = UserDefaults.standard.object(forKey: "slowDur") as? Double ?? 30 {
        didSet { UserDefaults.standard.set(slowDur, forKey: "slowDur") }
    }
    @Published var showSlowMove = false
    static func durationText(_ secs: Double) -> String {
        let s = Int(secs.rounded())
        return s < 60 ? "\(s) s" : s % 60 == 0 ? "\(s / 60) min" : String(format: "%d:%02d", s / 60, s % 60)
    }

    /// A slow, eased move to saved shot `to` over `dur` seconds, for B-roll or a timelapse
    /// recorded in any app. With `from`, the camera goes to that shot first (at the usual
    /// pace), waits a second, then sets off.
    func slowMove(to: Int, from: Int? = nil, dur: Double) {
        guard state?.presets[String(to)] != nil else { return }
        if let from, state?.presets[String(from)] == nil { return }
        debugLog("cinematic move: \(from.map { "shot \($0) → " } ?? "")shot \(to) over \(Int(dur)) s")
        forgetAway(); pauseTracking()
        var body: [String: Any] = ["slot": to, "dur": dur]
        if let from { body["from"] = from }
        post("api/preset/recall", body)
    }
    /// A slow push in (all the way in) or pull out (all the way out), keeping the aim.
    func slowZoom(in zoomIn: Bool, dur: Double) {
        guard let r = state?.ranges else { return }
        debugLog("cinematic move: slow zoom \(zoomIn ? "in" : "out") over \(Int(dur)) s")
        forgetAway(); pauseTracking()
        post("api/move", ["zoom": zoomIn ? r.zoom[1] : r.zoom[0], "dur": dur])
    }
    /// The Slow move card's Start button.
    func startSlowMove() {
        switch slowTo {
        case -1, -2: slowZoom(in: slowTo == -1, dur: slowDur)
        default: slowMove(to: slowTo, from: slowFrom == 0 || slowFrom == slowTo ? nil : slowFrom, dur: slowDur)
        }
    }
    func stopMove() { debugLog("cinematic move stopped"); post("api/stop") }

    /// Save the shot, then a small picture of it (the camera turns on for a moment if it's off).
    func saveShot(_ i: Int) {
        Task {
            await run("api/preset/save", ["slot": i])
            guard state?.presets[String(i)] != nil else { return }
            tracker.snapshot { jpeg in
                guard let jpeg else { return }
                Task { @MainActor in
                    await self.run("api/preset/thumb", ["slot": i, "jpeg": jpeg.base64EncodedString()])
                }
            }
        }
    }

    /// Fetch a shot's picture when it's new or changed (only then: they're cached here).
    private func loadThumbs(_ s: CamState) {
        for i in 1...4 {
            let v = s.presets[String(i)]?.thumb
            guard v != thumbVersions[i] else { continue }
            thumbVersions[i] = v
            guard let v else { thumbs[i] = nil; continue }
            Task {
                let img = (try? await API.call("shots/\(i).jpg")).flatMap { NSImage(data: $0) }
                if thumbVersions[i] == v { thumbs[i] = img }
            }
        }
    }

    func setTracking(_ m: TrackMode) {
        switch m {
        case .on:
            trackStatus = "Starting camera…"
            tracker.wantTracking = true
            tracker.start { [weak self] err in
                Task { @MainActor in
                    guard let self else { return }
                    if let err { self.trackMode = .off; self.trackStatus = err; self.updateCamera() }
                    else { self.trackMode = .on; self.trackStatus = "Looking for a face…" }
                }
            }
        case .off:
            trackMode = .off
            face = nil
            eyes = nil
            trackStatus = ""
            updateCamera()
        case .paused:
            trackMode = .paused
        }
    }
    func toggleTracking() { setTracking(trackMode == .on ? .off : .on) }

    func setOpenAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch { self.error = "Open at login: " + error.localizedDescription }
        openAtLogin = SMAppService.mainApp.status == .enabled
    }

}

// MARK: - Face tracking (native)

/// What Follow me saw in one look, for the debug window. Boxes and points are in the picture
/// people see (0–1, top-left origin); things outside it fall outside 0–1.
struct TrackDebug {
    var image: CGImage?
    var frameSize = CGSize(width: 16, height: 9), pictureSize = CGSize(width: 16, height: 9)
    var faces: [(CGRect, Float)] = []
    var face: CGRect?, eyes: CGPoint?
    var bodies: [CGRect] = [], body: CGPoint?
    var group: CGRect?, groupCount = 0   // Frame everyone: the box round everyone it's framing
    var hands: [(joints: [CGPoint?], note: String, ok: Bool)] = []
    var palmHeld = 0.0, palmNeeded = 1.0, gestures = false
    var aim = CGPoint(x: 0.5, y: 0.38), dead = CGRect.zero
    var ex: Double?, ey: Double?, vpan = 0.0, vtilt = 0.0
    var yourPan = 0.0, yourTilt = 0.0   // how fast you move across the room and up/down, °/s like pan and tilt
    var state = "", following = false, mirrored = false, span = ""
    var looks = 0.0, faceMs = 0.0, bodyMs: Double?, handMs: Double?
    var horizon: Double?   // degrees, Vision's guess; positive = rises to the right
    var edges: [Edge] = [], lean: Double?, leanCount = 0, edgeMs: Double?   // from vertical edges
}

final class DebugFeed: ObservableObject {
    @Published var d = TrackDebug()
}

/// A straight edge in the picture (0–1, top-left origin).
struct Edge { var a: CGPoint, b: CGPoint, vertical: Bool }

/// Is the picture level? Measured from the room's vertical edges: door frames, furniture,
/// corners. Horizontal lines slant with perspective (a wall seen at an angle), so they lean
/// one way on the left and the other on the right; vertical ones stay vertical wherever the
/// camera points, as long as it isn't tilted up or down.
enum Level {
    /// Vision's outlines of everything in the picture, simplified into straight pieces; keeps
    /// the ones at least 6% of the picture's height long. 10–40 ms, so only on demand.
    static func edges(_ pic: CIImage, dim: Int = 384) -> [Edge] {
        let req = VNDetectContoursRequest()
        req.maximumImageDimension = dim
        req.contrastAdjustment = 1.5
        try? VNImageRequestHandler(ciImage: pic, options: [:]).perform([req])
        guard let obs = req.results?.first else { return [] }
        let asp = pic.extent.width / max(1, pic.extent.height)
        var out: [Edge] = []
        for i in 0..<min(obs.contourCount, 4000) {
            guard let c = try? obs.contour(at: i), c.pointCount >= 8,
                  let p = try? c.polygonApproximation(epsilon: 0.003).normalizedPoints, p.count >= 2 else { continue }
            for j in 1..<p.count {
                let a = CGPoint(x: CGFloat(p[j - 1].x), y: 1 - CGFloat(p[j - 1].y))
                let b = CGPoint(x: CGFloat(p[j].x), y: 1 - CGFloat(p[j].y))
                let dx = abs(b.x - a.x) * asp, dy = abs(b.y - a.y)
                guard hypot(dx, dy) > 0.06 else { continue }
                // The picture's own border isn't an edge in the room.
                let m = 0.015
                if (a.x < m && b.x < m) || (a.x > 1 - m && b.x > 1 - m) || (a.y < m && b.y < m) || (a.y > 1 - m && b.y > 1 - m) { continue }
                out.append(Edge(a: a, b: b, vertical: atan2(dx, dy) < 25 * .pi / 180))
            }
        }
        return out
    }

    /// How far the picture is turned, in degrees (positive = rises to the right, like
    /// Vision's horizon), and how many vertical edges agree. Nil with fewer than 3.
    static func tilt(_ edges: [Edge], aspect: Double) -> (deg: Double, n: Int)? {
        // Each vertical edge's lean: its top to the left means the picture rises to the right.
        let items: [(ang: Double, x: Double, w: Double)] = edges.filter(\.vertical).map { e in
            let (top, bot) = e.a.y < e.b.y ? (e.a, e.b) : (e.b, e.a)
            let dx = Double(top.x - bot.x) * aspect, up = Double(bot.y - top.y)
            return (atan2(-dx, up) * 180 / .pi, (Double(top.x + bot.x) / 2 - 0.5) * aspect, hypot(dx, up))
        }
        guard items.count >= 3 else { return nil }
        // Longer edges count more; anything far from the bulk (a slanted chair back) doesn't.
        let sorted = items.sorted { $0.ang < $1.ang }
        let half = sorted.reduce(0) { $0 + $1.w } / 2
        var acc = 0.0, median = sorted[0].ang
        for i in sorted { acc += i.w; if acc >= half { median = i.ang; break } }
        let inl = items.filter { abs($0.ang - median) < 4 }
        guard inl.count >= 3 else { return nil }
        let W = inl.reduce(0) { $0 + $1.w }
        let ma = inl.reduce(0) { $0 + $1.ang * $1.w } / W
        // When the camera points up or down, vertical edges converge: they lean more the
        // further they are from the middle. With edges on both sides, fit that and take the
        // lean in the middle.
        let mx = inl.reduce(0) { $0 + $1.x * $1.w } / W
        let sxx = inl.reduce(0) { $0 + $1.w * ($1.x - mx) * ($1.x - mx) }
        let sxy = inl.reduce(0) { $0 + $1.w * ($1.x - mx) * ($1.ang - ma) }
        let bothSides = inl.contains { $0.x < -0.2 } && inl.contains { $0.x > 0.2 }
        let deg = bothSides && sxx > 0 ? ma - (sxy / sxx) * mx : ma
        return (deg, inl.count)
    }
}

/// A hand sign the camera answers to.
enum HandSign: Equatable {
    case open, zoomIn, zoomOut, point(Int), pointStop   // point: +1 towards the picture's right, -1 left
    var hold: Double { switch self { case .open: return 1.5; case .zoomIn, .zoomOut: return 1; case .point: return 0.6; case .pointStop: return 0 } }
    var name: String {
        switch self {
        case .open: return "open hand"
        case .zoomIn: return "index finger up (zoom in)"
        case .zoomOut: return "raised fist (zoom out)"
        case .point(let d): return d > 0 ? "pointing right" : "pointing left"
        case .pointStop: return "hand down"
        }
    }
}
struct HandRead { var sign: HandSign?; var at: CGPoint?; var note: String; var joints: [CGPoint?] }

final class Tracker: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    weak var model: Model?
    let session = AVCaptureSession()
    /// One preview layer for the app's lifetime. Creating/destroying layers attached to
    /// the session while it starts on the capture queue crashes AVFoundation, so the
    /// view only borrows this one.
    lazy var previewLayer: AVCaptureVideoPreviewLayer = {
        let l = AVCaptureVideoPreviewLayer(session: session)
        l.videoGravity = .resizeAspectFill
        return l
    }()
    private let queue = DispatchQueue(label: "pocket3.tracker")
    private var input: AVCaptureDeviceInput?
    private var outputAdded = false
    private var lastReattach = 0.0
    private var frames = 0, startedAt = 0.0
    var wantPreview = false, wantTracking = false
    private var wantSnapshot = false
    // Hand gestures: an open hand, fingers up, held still for a moment.
    var gestures = false
    /// Zoom with a finger or a fist, and point to turn (on top of the open hand).
    var gestureExtras = true
    var onHandSign: ((HandSign) -> Void)?
    private var heldSign: HandSign?, pointing: HandSign?
    private var inCall = false
    private var lastHandLook = 0.0, palmSince: Double?, palmAt: CGPoint?, palmMiss = 0
    private var palmArmed = true, lastPalm = 0.0
    // Lost at the edge of the picture: keep turning that way for a moment to find them.
    private var search: (vpan: Double, vtilt: Double, until: Double)?
    // Lost for good (no face, no body, the edge search over): once, turn back to where they
    // were last seen (the server keeps that spot, from `api/seen` once a second).
    private var lostAt: Double?, refindAt = 0.0, lastSeenSent = 0.0
    // Where you're heading: how fast you move across the room (°/s, the same way round as a
    // pan speed), from where you are in the picture plus how the camera turned meanwhile.
    // Followed with, and kept going with for a moment when you're lost.
    private var yourPan = 0.0, yourTilt = 0.0
    private var lastSpot: (off: Double, offY: Double, at: Double, cam: Double, camY: Double, face: Bool)?
    private var heading = false   // the current search follows where you were heading
    private var lastAim = CGPoint(x: 0.5, y: 0.38), lastVpan = 0.0, sent = (pan: 0.0, tilt: 0.0)
    // Frame everyone (Settings): with two or more people about as near as you, aim at the
    // middle of the group and zoom out until everyone's in, then back in once you're alone.
    var frameAll = true
    private var groupSince: Double?, groupSeen = 0.0, groupOn = false
    private var groupAim: CGPoint?, groupBox: CGRect?, groupCount = 0
    private var groupBase: Double?, groupTarget: Double?, lastGroupZoom = 0.0
    private let EASE = 0.12   // s: how quickly the gimbal changes speed for the tracker
    // Debug window: everything it found, about 12 times a second. Costs nothing when closed.
    var debugOn = false
    var onDebug: ((TrackDebug) -> Void)?
    private var dbg = TrackDebug(), lastDebugLog = 0.0, lastHorizon = 0.0
    // Measuring the horizon for "Find the horizon": readings over a second or so.
    struct LevelRead {
        var lean: Double?
        var n: Int
        var horizon: Double?
    }
    private var horizonReads: [LevelRead] = [], horizonFor = 0.0, horizonUntil = 0.0, lastHorizonRead = 0.0
    private var horizonDone: (([LevelRead]) -> Void)?, horizonToken = 0, lastEdges = 0.0
    // Where the face was last seen, for a while after: a hand in front of it hides it.
    private var lastFaceBox: CGRect?, lastFaceAt = 0.0
    private var crop = (left: 0.0, top: 0.0, wv: 1.0, hv: 1.0)

    private var snap: ((Data?) -> Void)?, snapSkip = 0
    private lazy var ci = CIContext(options: [.cacheIntermediates: false])
    var onProblem: ((String?) -> Void)?    // nil = video is flowing

    // shared with the capture queue
    var mode: TrackMode = .off {
        didSet { if mode != .on { queue.async { if self.groupOn || self.groupSince != nil { self.endGroup(zoomBack: false) } } } }
    }
    /// Portrait video from the Pocket 3 (its screen turned vertical), for click to point.
    private(set) var portraitVideo = true
    /// +1 if pan+ moves the picture's content left (turns right), -1 if it turned out flipped.
    var panDirection: Double { panSign }
    var pace: Double = 3
    var zoom: Double = 1

    // Aim the point between the eyes this far from the top (Settings: Eye line). The classic
    // portrait eye line is 0.38, but that's hard to stay at on a call; 0.42 by default.
    var eyeLine = 0.42
    private var EYE_Y: Double { eyeLine }
    private var face: CGRect?
    private var eyes: CGPoint?
    // Degrees across the visible (16:9) picture, horizontally and vertically, at 1x zoom.
    private var spanX = 95.0, spanY = 53.0
    private var lastShape = ""    // smoothed midpoint between the pupils (normalized, top-left origin)
    private var lastSeen = 0.0, lastStep = 0.0, lastUI = 0.0, lastLook = 0.0
    // When the face is turned away, the upper body keeps the pan going.
    private var body: CGPoint?, bodySeen = 0.0, lastBodyLook = 0.0
    private var busy = false, gliding = false, movingX = false, movingY = false
    private var panSign = 1.0, badPan = 0
    private var pending: (ex: Double, t: Double)?

    override init() {
        super.init()
        observeDevices()
    }

    /// Start the camera (if not already running) for preview and/or tracking.
    /// `reattach` rebuilds the camera input even if one is attached (used after a stall or wake).
    func start(reattach: Bool = false, _ done: @escaping (String?) -> Void) {
        AVCaptureDevice.requestAccess(for: .video) { ok in
            guard ok else { return done("Camera access is off for Pocket3Bar. Turn it on in System Settings › Privacy & Security › Camera.") }
            self.queue.async {
                if let err = self.ensureInput(force: reattach) { return done(err) }
                if !self.session.isRunning {
                    self.frames = 0
                    self.startedAt = CACurrentMediaTime()
                    // A hand already in view when the camera starts (on the mouse, resting) must not
                    // count as a raised hand: the gesture arms only after no hand has been seen.
                    self.palmArmed = false; self.palmSince = nil; self.palmAt = nil; self.palmMiss = 0
                    self.session.startRunning()
                    debugLog("session started, running=\(self.session.isRunning)")
                    self.queue.asyncAfter(deadline: .now() + 3) { self.checkFlowing() }
                }
                done(nil)
            }
        }
    }

    private func checkFlowing() {
        guard session.isRunning else { return }
        debugLog("frames after 3s: \(frames)")
        guard frames == 0 else { return }
        // Running but silent usually means the input points at a camera that went away
        // (powered off, or asleep with the Mac): rebuild it, at most every 10 s.
        let now = CACurrentMediaTime()
        if now - lastReattach > 10 {
            lastReattach = now
            debugLog("no frames; re-attaching the camera")
            session.stopRunning()
            start(reattach: true) { [weak self] err in if let err { self?.onProblem?(err) } }
            return
        }
        onProblem?("No video from the Pocket 3 yet. Is it on, and in webcam mode?")
        queue.asyncAfter(deadline: .now() + 3) { self.checkFlowing() }
    }

    /// Restart the camera if the preview or tracking still wants it.
    private func restartIfWanted(reattach: Bool, why: String) {
        guard wantPreview || wantTracking || inCall || debugOn || horizonDone != nil || keepOpen || locateOn else { return }
        debugLog("restarting camera: \(why)")
        start(reattach: reattach) { [weak self] err in self?.onProblem?(err) }
    }

    private func observeDevices() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: nil) { [weak self] n in
            guard let self, let dev = n.object as? AVCaptureDevice else { return }
            self.queue.async {
                guard dev.uniqueID == self.input?.device.uniqueID else { return }
                debugLog("camera disconnected: \(dev.localizedName)")
                if self.session.isRunning { self.session.stopRunning() }
                self.detachInput()
                self.glideStop(); self.face = nil; self.eyes = nil
                self.onProblem?("The Pocket 3 disconnected. It will reconnect when it comes back.")
            }
        }
        nc.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: nil) { [weak self] n in
            guard let self, let dev = n.object as? AVCaptureDevice,
                  dev.localizedName.range(of: "osmo|pocket|dji", options: [.regularExpression, .caseInsensitive]) != nil else { return }
            debugLog("camera connected: \(dev.localizedName)")
            // give the camera a moment to finish coming up before opening it
            self.queue.asyncAfter(deadline: .now() + 1.5) { self.restartIfWanted(reattach: true, why: "camera connected") }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
            debugLog("Mac woke from sleep")
            self?.queue.asyncAfter(deadline: .now() + 3) { self?.restartIfWanted(reattach: true, why: "wake") }
        }
        nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] n in
            let e = (n.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription ?? "unknown"
            debugLog("runtime error: \(e)")
            self?.onProblem?("Camera error: " + e)
        }
    }

    /// Stop the camera once neither the preview nor tracking needs it.
    func stopIfUnused() {
        queue.async {
            if !self.wantTracking { self.glideStop(); self.face = nil; self.eyes = nil }
            if !self.wantPreview && !self.wantTracking && !self.wantSnapshot && !self.inCall && !self.debugOn
                && self.horizonDone == nil && !self.keepOpen && !self.locateOn && self.grabDone == nil && self.session.isRunning {
                self.session.stopRunning()
                debugLog("session stopped")
            }
        }
    }

    /// Keep the camera open while another app (a call) has it on, to watch for a raised hand.
    /// Readings of how far the picture is turned (from vertical edges, and Vision's horizon
    /// guess; degrees, positive = rises to the right) for about `secs` seconds of picture,
    /// turning the camera on if it's off.
    func measureLevel(_ secs: Double, _ done: @escaping ([LevelRead]) -> Void) {
        queue.async {
            self.horizonToken += 1
            let token = self.horizonToken
            self.horizonReads = []; self.horizonFor = secs; self.horizonUntil = 0
            self.horizonDone = done
            self.start { _ in }
            // No pictures at all (camera gone): give up rather than wait forever.
            self.queue.asyncAfter(deadline: .now() + secs + 5) {
                if self.horizonToken == token { self.finishHorizon() }
            }
        }
    }

    // "Scan the room": the camera stays on between looks, and each look takes one whole frame.
    private var keepOpen = false, grabDone: ((CGImage?, [Edge]) -> Void)?, grabToken = 0
    /// The room's 3D view is open: look for a face a few times a second (no following), so
    /// the view can show where you are.
    private var locateOn = false
    func locate(_ on: Bool) {
        queue.async {
            guard self.locateOn != on else { return }
            self.locateOn = on
            if on { self.start { _ in } } else { self.stopIfUnused() }
        }
    }
    func keepOpen(_ on: Bool) {
        queue.async {
            self.keepOpen = on
            if on { self.start { _ in } } else { self.stopIfUnused() }
        }
    }
    /// The next whole frame (not just the 16:9 middle), at most 960 px, and its straight edges.
    func grab(_ done: @escaping (CGImage?, [Edge]) -> Void) {
        queue.async {
            self.grabToken += 1
            let token = self.grabToken
            self.grabDone = done
            self.start { _ in }
            self.queue.asyncAfter(deadline: .now() + 4) {
                guard self.grabToken == token, let g = self.grabDone else { return }
                self.grabDone = nil
                g(nil, [])
            }
        }
    }

    private func finishHorizon() {
        guard let done = horizonDone else { return }
        horizonDone = nil
        debugLog("level readings (vertical edges / horizon): " + horizonReads.map {
            String(format: "%@ (%d) / %@", $0.lean.map { String(format: "%+.1f", $0) } ?? "–", $0.n,
                   $0.horizon.map { String(format: "%+.1f", $0) } ?? "–")
        }.joined(separator: ", "))
        done(horizonReads)
        stopIfUnused()
    }

    /// The debug window keeps the camera on and looks for everything, even with Follow me off.
    func setDebug(_ on: Bool, _ feed: ((TrackDebug) -> Void)?) {
        queue.async {
            self.debugOn = on
            self.onDebug = feed
            self.dbg = TrackDebug()
            debugLog(on ? "debug window open" : "debug window closed")
            if on { self.start { _ in } } else { self.stopIfUnused() }
        }
    }

    func watchCall(_ on: Bool) {
        queue.async {
            guard on != self.inCall else { return }
            self.inCall = on
            debugLog(on ? "watching for hand gestures during the call" : "stopped watching for gestures")
            if on { self.start { _ in } } else { self.stopIfUnused() }
        }
    }

    /// A small JPEG of the picture people see (the centred 16:9 crop). If the camera is off,
    /// it's turned on for about a second and off again.
    func snapshot(_ done: @escaping (Data?) -> Void) {
        queue.async {
            self.snap?(nil)
            let running = self.session.isRunning
            self.snap = done
            self.snapSkip = running ? 1 : 15    // fresh start: let the exposure settle first
            self.wantSnapshot = true
            if !running {
                self.start { err in if err != nil { self.queue.async { self.finishSnapshot(nil) } } }
            }
            self.queue.asyncAfter(deadline: .now() + 4) { if self.snap != nil { self.finishSnapshot(nil) } }
        }
    }

    private func finishSnapshot(_ jpeg: Data?) {
        let done = snap
        snap = nil
        wantSnapshot = false
        stopIfUnused()
        done?(jpeg)
    }

    private func jpeg(_ px: CVPixelBuffer) -> Data? {
        let img = CIImage(cvPixelBuffer: px), e = img.extent
        let w = min(e.width, e.height * 16 / 9), h = w * 9 / 16
        let crop = img.cropped(to: CGRect(x: e.midX - w / 2, y: e.midY - h / 2, width: w, height: h))
        let small = crop.transformed(by: CGAffineTransform(translationX: -crop.extent.minX, y: -crop.extent.minY))
            .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: 320 / w, kCIInputAspectRatioKey: 1])
        return ci.jpegRepresentation(of: small, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                     options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.7])
    }

    static func findPocket3() -> AVCaptureDevice? {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified).devices
            .first { $0.localizedName.range(of: "osmo|pocket|dji", options: [.regularExpression, .caseInsensitive]) != nil }
    }

    /// Make sure the session's input is the Pocket 3 that's connected right now. When the
    /// camera powers off or the Mac sleeps, macOS can hand back a new device object, and an
    /// input built on the old one runs without ever delivering frames. Runs on `queue`.
    private func ensureInput(force: Bool) -> String? {
        guard let dev = Tracker.findPocket3() else {
            detachInput()
            return "Pocket 3 isn't connected as a webcam."
        }
        if !force, let i = input, i.device.uniqueID == dev.uniqueID, i.device.isConnected,
           session.inputs.contains(i) { return nil }
        debugLog("attaching \(dev.localizedName) format: \(dev.activeFormat.formatDescription)")
        if session.isRunning { session.stopRunning() }
        session.beginConfiguration()
        session.inputs.forEach { session.removeInput($0) }
        input = nil
        // Use the camera's own current format (forcing a preset it doesn't offer
        // can leave the session running with no frames).
        guard let newInput = try? AVCaptureDeviceInput(device: dev), session.canAddInput(newInput) else {
            session.commitConfiguration(); return "Couldn't open the Pocket 3 camera."
        }
        session.addInput(newInput)
        input = newInput
        if !outputAdded {
            let out = AVCaptureVideoDataOutput()
            out.alwaysDiscardsLateVideoFrames = true
            out.setSampleBufferDelegate(self, queue: queue)
            if session.canAddOutput(out) { session.addOutput(out); outputAdded = true }
        }
        session.commitConfiguration()
        return nil
    }

    private func detachInput() {
        guard !session.inputs.isEmpty else { input = nil; return }
        session.beginConfiguration()
        session.inputs.forEach { session.removeInput($0) }
        session.commitConfiguration()
        input = nil
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from conn: AVCaptureConnection) {
        frames += 1
        if frames == 1 {
            debugLog("first frame after \(String(format: "%.2f", CACurrentMediaTime() - startedAt))s")
            DispatchQueue.main.async { self.onProblem?(nil) }
        }
        if snap != nil, let px = CMSampleBufferGetImageBuffer(sb) {
            if snapSkip > 0 { snapSkip -= 1 } else { finishSnapshot(jpeg(px)) }
        }
        guard let px = CMSampleBufferGetImageBuffer(sb) else { return }
        let now = CACurrentMediaTime()
        // The picture people see (this preview, and most meeting apps) is a centred 16:9
        // crop. When the Pocket 3 sends portrait video (screen turned vertical) that crop is
        // only the middle strip, so work in the crop's coordinates, not the full frame's.
        let bw = Double(CVPixelBufferGetWidth(px)), bh = Double(CVPixelBufferGetHeight(px))
        let aspect = bw / bh, wide = 16.0 / 9.0
        let hv = aspect < wide ? aspect / wide : 1, wv = aspect > wide ? wide / aspect : 1
        let top = (1 - hv) / 2, left = (1 - wv) / 2
        let portrait = bh > bw
        portraitVideo = portrait
        spanX = (portrait ? 53.0 : 95.0) * wv
        spanY = (portrait ? 95.0 : 53.0) * hv
        let shape = "\(Int(bw))x\(Int(bh))"
        if shape != lastShape { lastShape = shape; debugLog("video \(shape): tracking in the centred 16:9 crop (\(Int(spanX))° × \(Int(spanY))°)") }
        crop = (left, top, wv, hv)
        // Vision only gets that picture (in portrait video the rest is black bars, and
        // leaving them in makes people small in what it analyses), so its answers are
        // already in the picture's coordinates. Cropping is free until Vision reads it.
        let vis = CGRect(x: left * bw, y: (1 - top - hv) * bh, width: wv * bw, height: hv * bh)
        let pic = CIImage(cvPixelBuffer: px).cropped(to: vis)
            .transformed(by: CGAffineTransform(translationX: -vis.minX, y: -vis.minY))
        // A room-scan picture: only the picture itself (in portrait video the black bars
        // around it would read as surfaces to the depth model).
        if let g = grabDone {
            grabDone = nil
            let k = min(1, 960 / max(pic.extent.width, pic.extent.height))
            let small = pic.transformed(by: CGAffineTransform(scaleX: k, y: k))
            // Bright lamps and LEDs wash out what's next to them: also look for edges in a copy
            // with the highlights pulled down, and keep the ones not already found.
            let dim = pic.applyingFilter("CIHighlightShadowAdjust", parameters: ["inputHighlightAmount": 0.2, "inputRadius": 8])
                .applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: -1])
            var edges = Level.edges(pic, dim: 640)
            let more = Level.edges(dim, dim: 640).filter { e in
                !edges.contains { f in
                    (hypot(e.a.x - f.a.x, e.a.y - f.a.y) < 0.01 && hypot(e.b.x - f.b.x, e.b.y - f.b.y) < 0.01) ||
                    (hypot(e.a.x - f.b.x, e.a.y - f.b.y) < 0.01 && hypot(e.b.x - f.a.x, e.b.y - f.a.y) < 0.01)
                }
            }
            edges += more
            debugLog("room scan: \(edges.count - more.count) edges, \(more.count) more with the highlights down")
            g(ci.createCGImage(small, from: small.extent), edges)
        }

        if horizonDone != nil {
            if horizonUntil == 0 { horizonUntil = now + horizonFor }
            if now - lastHorizonRead >= 0.2 {
                lastHorizonRead = now
                let h = VNDetectHorizonRequest()
                try? VNImageRequestHandler(ciImage: pic, options: [:]).perform([h])
                let edges = Level.edges(pic)
                let t = Level.tilt(edges, aspect: pic.extent.width / max(1, pic.extent.height))
                horizonReads.append(LevelRead(lean: t?.deg, n: t?.n ?? 0,
                                              horizon: h.results?.first.map { -Double($0.angle) * 180 / .pi }))
                if debugOn { dbg.edges = edges }
            }
            if now >= horizonUntil { finishHorizon() }
        }

        if gestures || debugOn { lookForPalm(pic, now) }
        guard wantTracking || debugOn || locateOn else { return }

        // Vision is the costly part. About 12 looks a second is plenty: the gimbal eases
        // between speeds anyway, and it leaves the Mac (and its fans) alone. Only showing
        // where you are in the room: 4 a second.
        let dt = now - lastLook
        guard dt >= (wantTracking || debugOn ? 0.08 : 0.25) else { return }
        lastLook = now

        let t0 = CACurrentMediaTime()
        let req = VNDetectFaceLandmarksRequest()
        try? VNImageRequestHandler(ciImage: pic, options: [:]).perform([req])
        if debugOn {
            dbg.faceMs = (CACurrentMediaTime() - t0) * 1000
            dbg.looks = dbg.looks == 0 ? 1 / dt : dbg.looks * 0.8 + 0.2 / dt
            dbg.faces = (req.results ?? []).map { o in
                let b = o.boundingBox
                return (CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height), o.confidence)
            }
        }
        let found = (req.results ?? []).map { o -> (CGRect, CGPoint) in
            let b = o.boundingBox  // normalized to the picture, bottom-left origin
            let rect = CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)
            return (rect, Tracker.eyePoint(o) ?? CGPoint(x: rect.midX, y: rect.minY + rect.height * 0.38))
        }
        let seen = pick(found, now)
        if let (f, e) = seen {
            let a = 1 - pow(0.65, min(dt, 0.5) * 30)   // same smoothing at any look rate
            if let p = face {
                face = CGRect(x: p.minX + (f.minX - p.minX) * a, y: p.minY + (f.minY - p.minY) * a,
                              width: p.width + (f.width - p.width) * a, height: p.height + (f.height - p.height) * a)
            } else { face = f }
            if let pe = eyes { eyes = CGPoint(x: pe.x + (e.x - pe.x) * a, y: pe.y + (e.y - pe.y) * a) } else { eyes = e }
            lastSeen = now
            lastFaceBox = f; lastFaceAt = now
            lostAt = nil
            noteMotion(e, face: true, now)
            if mode == .on, now - lastSeenSent >= 1 { lastSeenSent = now; tellSeen(e) }
        } else if now - lastSeen > 0.8, eyes != nil {
            if mode == .on { lostAt = now; lookOn(now) }
            face = nil; eyes = nil
        }

        let groupFresh = updateGroup(found, now)

        // No face for a moment (looking away, or in profile): look for an upper body instead,
        // a few times a second, and pan with it. Tilt stays put: a body says little about
        // where the eyes are.
        if seen == nil && (mode == .on || debugOn || locateOn) && now - lastSeen > 0.3 && now - lastBodyLook >= 0.2 {
            lastBodyLook = now
            let t1 = CACurrentMediaTime()
            let b = VNDetectHumanRectanglesRequest()
            b.upperBodyOnly = true
            try? VNImageRequestHandler(ciImage: pic, options: [:]).perform([b])
            if debugOn {
                dbg.bodyMs = (CACurrentMediaTime() - t1) * 1000
                dbg.bodies = (b.results ?? []).map { o in
                    CGRect(x: o.boundingBox.minX, y: 1 - o.boundingBox.maxY, width: o.boundingBox.width, height: o.boundingBox.height)
                }
            }
            let ref = body?.x ?? eyes?.x ?? 0.5
            if let o = (b.results ?? []).min(by: { abs($0.boundingBox.midX - ref) < abs($1.boundingBox.midX - ref) }) {
                let p = CGPoint(x: o.boundingBox.midX, y: 1 - o.boundingBox.maxY)
                body = body.map { CGPoint(x: $0.x + (p.x - $0.x) * 0.5, y: p.y) } ?? p
                bodySeen = now
                noteMotion(body!, face: false, now)
            }
        }
        if seen != nil || now - bodySeen > 0.6 {
            // Their body went out of sight too: keep on the way they were heading.
            if seen == nil, body != nil, mode == .on { lookOn(now) }
            body = nil
        }
        if seen != nil { dbg.bodies = []; dbg.bodyMs = nil }

        var state: String
        if mode == .on {
            groupZoom(now)
            if groupOn, let g = groupAim {
                search = nil
                step(now, aim: g, face: true, fresh: groupFresh)
                state = groupFresh ? "Framing everyone (\(groupCount) people)" : "Framing everyone: someone looked away, holding"
            } else if let e = eyes {
                search = nil
                checkDirection(now); step(now, aim: e, face: true, fresh: seen != nil)
                state = seen != nil ? "Following your face" : "Face missed for a moment: keeping on"
            } else if let b = body {
                search = nil
                step(now, aim: b, face: false, fresh: bodySeen == now)
                state = "Face turned away: following your body"
            } else if let s = search, now < s.until {
                searchStep(now, s.vpan, s.vtilt)
                let side = s.vpan == 0 ? nil : (s.vpan > 0) == (panSign > 0) ? "right" : "left"
                let way = [s.vtilt == 0 ? nil : s.vtilt > 0 ? "up" : "down", side].compactMap { $0 }.joined(separator: " and ")
                state = heading ? "Lost: going on \(way), the way you were heading" : "Lost at the edge: looking " + way
            } else {
                search = nil
                glideStop()
                // After going on the way you were heading, wait there a while first: you're
                // more likely further that way than back where you were.
                if let l = lostAt, now - l > (heading ? 6.5 : 2) {
                    lostAt = nil; refindAt = now
                    debugLog("Follow me: lost you, back to where you were last seen")
                    API.send("api/refind", [:])
                }
                state = now - refindAt < 3 ? "Lost: back to where you were last seen" : "No one in view: holding still"
            }
        } else {
            glideStop()
            lostAt = nil
            state = mode == .paused ? "Paused while you point the camera" : "Follow me is off: only watching"
        }
        if debugOn {
            // Is the picture level? Vision guesses from the lines in the room, once a second.
            if now - lastHorizon >= 1 {
                lastHorizon = now
                let h = VNDetectHorizonRequest()
                try? VNImageRequestHandler(ciImage: pic, options: [:]).perform([h])
                if let a = h.results?.first?.angle {
                    // Vision's angle has the opposite sign to "rises to the right" here.
                    let deg = -Double(a) * 180 / .pi
                    dbg.horizon = dbg.horizon.map { $0 * 0.5 + deg * 0.5 } ?? deg
                } else { dbg.horizon = nil }
            }
            // The straight edges, twice a second (Find the horizon draws its own).
            if horizonDone == nil && now - lastEdges >= 0.5 {
                lastEdges = now
                let t0 = CACurrentMediaTime()
                dbg.edges = Level.edges(pic)
                dbg.edgeMs = (CACurrentMediaTime() - t0) * 1000
                if let t = Level.tilt(dbg.edges, aspect: pic.extent.width / max(1, pic.extent.height)) {
                    dbg.lean = dbg.lean.map { $0 * 0.5 + t.deg * 0.5 } ?? t.deg
                    dbg.leanCount = t.n
                } else { dbg.lean = nil; dbg.leanCount = 0 }
            }
            publishDebug(px, now, state, seen != nil)
        }

        if now - lastUI > 0.1 {
            lastUI = now
            let f = face, e = eyes, m = mode, bt = body, b = bt != nil
            let gb = groupOn ? groupBox : nil, gn = groupOn ? groupCount : 0
            DispatchQueue.main.async {
                guard let model = self.model else { return }
                model.face = f
                model.eyes = e
                model.bodyTop = bt
                if model.groupBox != gb { model.groupBox = gb }
                if model.groupCount != gn { model.groupCount = gn }
                if m == .on {
                    model.trackStatus = gn > 0 ? "Framing everyone (\(gn) people)." : f != nil ? "Following your eyes."
                        : b ? "Following you (face turned away)." : "No one in view. Holding position."
                }
            }
        }
    }

    private func center(_ r: CGRect) -> CGPoint { CGPoint(x: r.midX, y: r.midY) }

    /// Frame everyone: are two or more people in view, about as near as the nearest (a face
    /// less than half as wide is someone across the room, or a photo on the wall)? Seen for a
    /// second before the camera frames them all; gone for 4 s before it goes back to you.
    /// Returns whether this look saw the group.
    private func updateGroup(_ found: [(CGRect, CGPoint)], _ now: Double) -> Bool {
        guard frameAll, mode == .on else {
            if groupOn || groupSince != nil { endGroup(zoomBack: false) }
            return false
        }
        let big = found.map { $0.0.width }.max() ?? 0
        let near = found.filter { $0.0.width >= big * 0.5 && $0.0.width > 0.025 }
        if near.count >= 2 {
            groupSeen = now
            let since = groupSince ?? now
            groupSince = since
            if !groupOn, now - since >= 1 {
                groupOn = true
                if groupBase == nil { groupBase = zoom }
                debugLog(String(format: "Follow me: %d people in view, framing everyone (zoom %.1f×)", near.count, zoom))
            }
            if groupOn {
                let box = near.dropFirst().reduce(near[0].0) { $0.union($1.0) }
                let eyeY = near.reduce(0.0) { $0 + Double($1.1.y) } / Double(near.count)
                groupBox = box
                groupAim = CGPoint(x: Double(box.midX), y: eyeY)
                groupCount = near.count
                // Too wide, or someone at the edge: zoom out until the group is a bit over
                // half the picture. Narrow again (someone left): back in, no further than
                // where you had it.
                let w = Double(box.width), margin = min(Double(box.minX), 1 - Double(box.maxX))
                let fit = zoom * 0.55 / max(w, 0.05)
                if groupTarget == nil {
                    if w > 0.72 || margin < 0.05 { groupTarget = max(1, fit) }
                    else if w < 0.4, let base = groupBase, zoom < base - 0.05 { groupTarget = min(base, fit) }
                }
            }
            return groupOn
        }
        if groupSince != nil, now - groupSeen > (groupOn ? 4 : 1.5) {
            if groupOn { debugLog("Follow me: back to just you") }
            endGroup(zoomBack: true)
        }
        return false
    }

    private func endGroup(zoomBack: Bool) {
        groupSince = nil; groupOn = false
        groupAim = nil; groupBox = nil; groupCount = 0
        // Back to the zoom you had before, gently (groupZoom), or leave it be.
        groupTarget = zoomBack ? groupBase : nil
        if !zoomBack { groupBase = nil }
    }

    /// Ease the zoom towards where Frame everyone wants it: 0.05× every 0.15 s (about 0.3×
    /// a second), smooth enough not to be noticed on a call.
    private func groupZoom(_ now: Double) {
        guard let t = groupTarget, now - lastGroupZoom >= 0.15 else { return }
        let d = t - zoom
        if abs(d) < 0.015 {
            groupTarget = nil
            if !groupOn { groupBase = nil }
            return
        }
        lastGroupZoom = now
        let next = ((zoom + max(-0.05, min(0.05, d))) * 100).rounded() / 100
        zoom = next
        API.send("api/zoom", ["zoom": next, "light": true])
    }

    /// Four looks a second (each takes 5–30 ms) for a hand sign, clear of the face, held
    /// still: an open hand (1.5 s: Follow me on or off), the index finger up (1 s: zoom in,
    /// again every 0.8 s while held), a raised fist (zoom out, the same), or pointing
    /// sideways (0.6 s: the camera turns that way until the hand comes down). A wave moves,
    /// so saying hello on a call doesn't count; the hand has to come down before an open
    /// hand counts again.
    private func lookForPalm(_ pic: CIImage, _ now: Double) {
        guard now - lastHandLook >= 0.25 else { return }
        lastHandLook = now
        let t0 = CACurrentMediaTime()
        let req = VNDetectHumanHandPoseRequest()
        req.maximumHandCount = 2
        try? VNImageRequestHandler(ciImage: pic, options: [:]).perform([req])
        // A hand on, in front of or next to the face (chin on your palm, scratching your head)
        // doesn't count: it has to be raised clear of it, about a third of a face width away.
        // A hand in front of the face hides it, so use where it was in the last few seconds.
        let ref = face ?? (now - lastFaceAt < 5 ? lastFaceBox : nil)
        let near = ref.map { $0.insetBy(dx: -$0.width * 0.3, dy: -$0.height * 0.25) }
        let aspect = Double(pic.extent.width / max(1, pic.extent.height))
        // Vision sometimes finds the same hand twice: of two that overlap, keep the surer one.
        var hands: [(VNHumanHandPoseObservation, CGRect)] = []
        for h in (req.results ?? []).sorted(by: { $0.confidence > $1.confidence }) {
            let b = Tracker.handBox(h)
            if hands.contains(where: { Tracker.overlap($0.1, b) > 0.3 }) { continue }
            hands.append((h, b))
        }
        let checks = hands.map { h, _ -> HandRead in
            var c = Tracker.handSign(h, faceX: ref.map { Double($0.midX) }, aspect: aspect, extras: gestureExtras)
            // The gesture is for the person facing the camera: with no face found, a hand on
            // your neck or a hand-like shape in the room can't be told apart, so it doesn't count.
            if c.sign != nil && ref == nil { c.sign = nil; c.note = "no face in view" }
            let pts = c.joints.compactMap { $0 }
            if c.sign != nil, let near, let x0 = pts.map(\.x).min(), let x1 = pts.map(\.x).max(),
               let y0 = pts.map(\.y).min(), let y1 = pts.map(\.y).max(),
               CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0).intersects(near) {
                c.sign = nil; c.note = "too close to your face"
            }
            return c
        }
        if debugOn {
            dbg.handMs = (CACurrentMediaTime() - t0) * 1000
            dbg.hands = checks.map { ($0.joints, $0.note, $0.sign != nil) }
        }
        guard let hit = checks.first(where: { $0.sign != nil }), let sign = hit.sign, let at = hit.at else {
            palmMiss += 1
            if palmMiss >= 2 {
                palmSince = nil; palmAt = nil; palmArmed = true; dbg.palmHeld = 0; heldSign = nil
                if pointing != nil { pointing = nil; onHandSign?(.pointStop) }
            }
            return
        }
        palmMiss = 0
        let need = sign.hold
        dbg.palmNeeded = need
        // Pointing: once the camera is turning it follows the finger, not a still hand (the
        // hand moves in the picture as the camera turns).
        if let p = pointing {
            if sign == p { onHandSign?(sign); return }
            pointing = nil; onHandSign?(.pointStop)
        }
        if sign == heldSign, let p = palmAt, hypot(at.x - p.x, at.y - p.y) < 0.08, let since = palmSince {
            dbg.palmHeld = palmArmed ? min(need, now - since) : need
            guard gestures, palmArmed, now - since >= need else { return }
            switch sign {
            case .open:
                guard now - lastPalm > 3 else { return }
                palmArmed = false   // down and up again for the next one
                lastPalm = now
                debugLog(String(format: "open hand: switching Follow me (wrist %.2f,%.2f, %d hand(s), %.1fs after start)",
                                at.x, at.y, checks.count, now - startedAt))
                onHandSign?(.open)
            case .zoomIn, .zoomOut:
                // Again every 0.8 s while it's held.
                guard now - lastPalm > 0.8 else { return }
                lastPalm = now
                debugLog("hand sign: \(sign.name)")
                onHandSign?(sign)
            case .point:
                pointing = sign
                debugLog("hand sign: \(sign.name), turning that way")
                onHandSign?(sign)
            case .pointStop: break
            }
        } else {
            heldSign = sign
            palmSince = now   // new, moved, or a different sign: start counting again
            palmAt = at
            dbg.palmHeld = 0
        }
    }

    static let handJoints: [VNHumanHandPoseObservation.JointName] = [
        .wrist, .thumbCMC, .thumbMP, .thumbIP, .thumbTip, .indexMCP, .indexPIP, .indexDIP, .indexTip,
        .middleMCP, .middlePIP, .middleDIP, .middleTip, .ringMCP, .ringPIP, .ringDIP, .ringTip,
        .littleMCP, .littlePIP, .littleDIP, .littleTip]

    /// Is this an open hand: four fingers straight and pointing up, close enough? (The thumb
    /// is left out: Vision often places its joints badly when it's spread sideways.) Returns
    /// the wrist if so, a note saying why not, and the joints for the debug window (all in
    /// the picture's top-left coordinates).
    /// The box around a hand's joints (picture coordinates, top-left origin).
    static func handBox(_ h: VNHumanHandPoseObservation) -> CGRect {
        let pts = ((try? h.recognizedPoints(.all)) ?? [:]).values.filter { $0.confidence > 0.2 }
        guard let x0 = pts.map(\.location.x).min(), let x1 = pts.map(\.location.x).max(),
              let y0 = pts.map(\.location.y).min(), let y1 = pts.map(\.location.y).max() else { return .zero }
        return CGRect(x: x0, y: 1 - y1, width: x1 - x0, height: y1 - y0)
    }
    /// How much two boxes overlap: shared area over combined area.
    static func overlap(_ a: CGRect, _ b: CGRect) -> Double {
        let i = a.intersection(b)
        guard !i.isNull, i.width > 0, i.height > 0 else { return 0 }
        let ia = Double(i.width * i.height)
        return ia / (Double(a.width * a.height + b.width * b.height) - ia)
    }

    static func handSign(_ h: VNHumanHandPoseObservation, faceX: Double? = nil, aspect: Double = 16.0 / 9,
                         extras: Bool = true) -> HandRead {
        let pts = (try? h.recognizedPoints(.all)) ?? [:]
        let joints: [CGPoint?] = handJoints.map { j in
            pts[j].flatMap { $0.confidence > 0.2 ? CGPoint(x: $0.location.x, y: 1 - $0.location.y) : nil }
        }
        func pt(_ j: VNHumanHandPoseObservation.JointName) -> CGPoint? {
            guard let p = pts[j], p.confidence > 0.2 else { return nil }
            return CGPoint(x: p.location.x, y: 1 - p.location.y)
        }
        // Distances in the picture's proportions (x is wider than y).
        func dist(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(Double(a.x - b.x) * aspect, Double(a.y - b.y)) }
        func no(_ why: String) -> HandRead { HandRead(sign: nil, at: nil, note: why, joints: joints) }
        guard let wrist = pt(.wrist) else { return no("can't see the wrist") }
        let fingers: [(String, VNHumanHandPoseObservation.JointName, VNHumanHandPoseObservation.JointName, VNHumanHandPoseObservation.JointName)] =
            [("index", .indexTip, .indexPIP, .indexMCP), ("middle", .middleTip, .middlePIP, .middleMCP),
             ("ring", .ringTip, .ringPIP, .ringMCP), ("little", .littleTip, .littlePIP, .littleMCP)]
        // Each finger: straight (the tip well beyond the middle joint, seen from the wrist),
        // curled (the tip no further out than the middle joint), or in between.
        var straight: [Bool] = [], curled: [Bool] = []
        for (name, tip, pip, _) in fingers {
            guard let t = pt(tip), let m = pt(pip) else { return no("can't see the \(name) finger") }
            straight.append(dist(t, wrist) > dist(m, wrist) * 1.15)
            curled.append(dist(t, wrist) < dist(m, wrist) * 1.02)
        }
        // The hand's size: wrist to the middle finger's knuckle.
        guard let mm = pt(.middleMCP), let im = pt(.indexMCP) else { return no("can't see the knuckles") }
        let size = dist(mm, wrist)
        guard size > 0.04 else { return no(String(format: "too far away (size %.2f, needs 0.04)", size)) }

        if straight.allSatisfy({ $0 }) {
            for (_, tip, _, _) in fingers {
                guard let t = pt(tip), t.y < wrist.y - 0.02 else { return no("fingers not pointing up") }
            }
            // Palm or back? With the hand raised beside the face, a palm turned to the camera has
            // its thumb side (the index knuckle) towards the face: true for either hand, and with
            // the picture mirrored or not. Without a face to go by, don't judge.
            if let fx = faceX, abs(fx - Double(wrist.x)) > 0.03,
               let l = pt(.littleMCP), abs(Double(im.x - l.x)) > size * 0.24,
               (im.x > l.x) != (fx > Double(wrist.x)) {
                return no("back of the hand: turn your palm to the camera")
            }
            return HandRead(sign: .open, at: wrist, note: "open hand", joints: joints)
        }
        guard extras else { return no("not an open hand") }
        // The thumb: thumbs up and down are macOS's video reactions (fireworks, rain), so a
        // fist with the thumb sticking out up or down isn't a sign here.
        let thumbOut: Bool = {
            guard let tt = pt(.thumbTip) else { return false }
            return Double(tt.y) < Double(im.y) - size * 0.35 || Double(tt.y) > Double(wrist.y) + size * 0.1
        }()
        if straight[0] && curled[1] && curled[2] && curled[3], let it = pt(.indexTip) {
            let dx = Double(it.x - im.x) * aspect, dy = Double(it.y - im.y)
            if -dy > abs(dx) * 1.5 {
                return HandRead(sign: .zoomIn, at: wrist, note: "index finger up: zoom in", joints: joints)
            }
            if abs(dx) > abs(dy) * 1.5 {
                let dir = dx > 0 ? 1 : -1
                return HandRead(sign: .point(dir), at: wrist, note: "pointing \(dir > 0 ? "right" : "left") (in the picture): turn that way", joints: joints)
            }
            return no("index finger out, but neither up nor sideways")
        }
        if curled.allSatisfy({ $0 }) {
            guard !thumbOut else { return no("thumb up or down: that's a macOS reaction, not a sign here") }
            // Raised: the knuckles above the wrist, not a hand resting on the desk.
            guard Double(im.y) < Double(wrist.y) - size * 0.4 else { return no("fist not raised") }
            return HandRead(sign: .zoomOut, at: wrist, note: "raised fist: zoom out", joints: joints)
        }
        return no("no sign")
    }

    /// Midpoint between the pupils (or eye outlines), in normalized top-left coordinates.
    static func eyePoint(_ o: VNFaceObservation) -> CGPoint? {
        guard let lm = o.landmarks else { return nil }
        let regions = [lm.leftPupil, lm.rightPupil].compactMap { $0 }.filter { $0.pointCount > 0 }
        let use = regions.count == 2 ? regions : [lm.leftEye, lm.rightEye].compactMap { $0 }.filter { $0.pointCount > 0 }
        let pts = use.flatMap { $0.normalizedPoints }   // relative to the face box, bottom-left origin
        guard !pts.isEmpty else { return nil }
        let mx = pts.map { Double($0.x) }.reduce(0, +) / Double(pts.count)
        let my = pts.map { Double($0.y) }.reduce(0, +) / Double(pts.count)
        let b = o.boundingBox
        return CGPoint(x: Double(b.minX) + mx * Double(b.width), y: 1 - (Double(b.minY) + my * Double(b.height)))
    }

    private func pick(_ faces: [(CGRect, CGPoint)], _ now: Double) -> (CGRect, CGPoint)? {
        guard !faces.isEmpty else { return nil }
        if let f = face, now - lastSeen < 1.5 {
            let c = center(f)
            return faces.min { hypot(center($0.0).x - c.x, center($0.0).y - c.y) < hypot(center($1.0).x - c.x, center($1.0).y - c.y) }
        }
        return faces.max { $0.0.width * $0.0.height < $1.0.width * $1.0.height }
    }

    // Glide: speed proportional to how far the face is off-centre; the server eases it.
    // `fresh` is false when this look missed: then keep going only if they were heading
    // out of the picture, otherwise let the last speed run out (the server eases it off).
    /// With `face` false the aim is the top of an upper body: pan only.
    private func step(_ now: Double, aim e: CGPoint, face: Bool, fresh: Bool) {
        guard !busy, now - lastStep >= 0.1 else { return }
        let ex = Double(e.x) - 0.5, ey = Double(e.y) - EYE_Y
        if !fresh && abs(ex) < 0.3 && abs(ey) < 0.3 { return }
        let START = 0.05, STOP = 0.02
        movingX = abs(ex) > (movingX ? STOP : START)
        movingY = face && abs(ey) > (movingY ? STOP : START * 1.3)
        lastAim = e
        let gain = 1.0 + pace * 0.55, vmax = 15 + pace * 12   // pace 3: 2.65/s, up to 51 deg/s
        // Near the edge, hurry (up to 1.6x) so nobody walks out of the picture.
        let boost = { (d: Double) in 1 + max(0, abs(d) - 0.25) * 3 }
        let lim = { (x: Double, k: Double) in max(-vmax * k, min(vmax * k, x)) }
        let bx = boost(ex), by = boost(ey)
        // Plus part of how fast you're moving, so it keeps pace instead of always catching up.
        let ahead = abs(yourPan) > 6 ? yourPan * 0.5 : 0, aheadY = face && abs(yourTilt) > 6 ? yourTilt * 0.5 : 0
        let vpan = movingX ? lim(panSign * ex * (spanX / zoom) * gain * bx + ahead, bx) : 0
        // A body whose top is cut off by the picture's top edge (stood up, face out of the
        // picture): tilt up until the head is back in. Otherwise a body says nothing about height.
        let bodyUp = !face && Double(e.y) < 0.08 ? min(vmax, 20 + max(0, yourTilt)) : 0
        let vtilt = movingY ? lim(-ey * (spanY / zoom) * gain * by + aheadY, by) : bodyUp
        if vpan == 0 && vtilt == 0 && !gliding { return }
        gliding = vpan != 0 || vtilt != 0
        lastStep = now
        busy = true
        if face && vpan != 0 && pending == nil { pending = (ex, now) }
        if vpan != 0 { lastVpan = vpan }
        sent = (vpan, vtilt)
        API.send("api/glide", ["pan": vpan, "tilt": vtilt, "ease": EASE]) { [weak self] in self?.queue.async { self?.busy = false } }
    }

    /// How fast you move across the room: your spot's angle off the middle changed by d in
    /// dt while the camera turned at about `cam`, so you moved cam + d/dt. Smoothed over
    /// about a third of a second; a new sighting after a gap starts again from still.
    private func noteMotion(_ p: CGPoint, face: Bool, _ now: Double) {
        let t = Lens.picture(portrait: portraitVideo), z = max(1, zoom)
        let off = atan((Double(p.x) - 0.5) * 2 * t.x / z) * 180 / .pi * panSign
        let offY = -atan((Double(p.y) - 0.5) * 2 * t.y / z) * 180 / .pi   // up is +, like tilt
        if let l = lastSpot, l.face == face, now - l.at > 0.03, now - l.at < 0.5 {
            let dt = now - l.at, k = min(1, dt / 0.25)
            let r = (l.cam + sent.pan) / 2 + (off - l.off) / dt
            yourPan = max(-90, min(90, yourPan + (r - yourPan) * k))
            // Up and down only from the face: the top of a body box jumps about.
            if face {
                let rY = (l.camY + sent.tilt) / 2 + (offY - l.offY) / dt
                yourTilt = max(-60, min(60, yourTilt + (rY - yourTilt) * k))
            }
        } else if lastSpot.map({ now - $0.at >= 0.5 }) ?? true {
            yourPan = 0; yourTilt = 0
        }
        lastSpot = (off, offY, now, sent.pan, sent.tilt, face)
        if debugOn { dbg.yourPan = yourPan; dbg.yourTilt = yourTilt }
    }

    /// Lost: if you were moving across the room, keep turning the way you were heading at
    /// your speed for a moment; if you left at the side, keep turning that way (at least
    /// 15°/s). After that, `lostAt` turns back to where you were last seen.
    private func lookOn(_ now: Double) {
        // Already looking (the face went, then the body): don't start over.
        if let s = search, now < s.until { return }
        heading = false
        let vmax = 15 + pace * 12
        let on = { (v: Double, least: Double, more: Double) in abs(v) > 8 ? (v < 0 ? -1 : 1) * min(vmax, max(abs(v) * more, least)) : 0 }
        // Up and down: a bit faster than measured (the smoothing lags a quick stand-up), and
        // straight up or down if the face left at the top or bottom edge.
        let vp = on(yourPan, 15, 1)
        var vt = on(yourTilt, 20, 1.2)
        if vt == 0, lastAim.y < 0.15 || lastAim.y > 0.85 { vt = (lastAim.y < 0.5 ? 1 : -1) * 20 }
        if vp != 0 || vt != 0 {
            heading = true
            search = (vp, vt, now + 1.5)
            debugLog(String(format: "Follow me: lost you while you moved %.0f°/s across, %.0f°/s up (last at %.2f, %.2f): going on %.0f°/s across, %.0f°/s up",
                            yourPan, yourTilt, lastAim.x, lastAim.y, vp, vt))
        } else if abs(lastAim.x - 0.5) > 0.25, lastVpan != 0 {
            heading = false
            search = ((lastVpan < 0 ? -1 : 1) * max(abs(lastVpan), 15), 0, now + 1.5)
        }
    }

    /// Tell the server how far off the middle the person is (degrees), so it knows where they
    /// are while the camera moves: the spot that puts their eyes on the eye line.
    private func tellSeen(_ e: CGPoint) {
        let t = Lens.picture(portrait: portraitVideo), z = max(1, zoom)
        let ang = { (d: Double, half: Double) in atan(d * 2 * half / z) * 180 / .pi }
        API.send("api/seen", ["pan": ang(Double(e.x) - 0.5, t.x) * panSign,
                              "tilt": -(ang(Double(e.y) - 0.5, t.y) - ang(EYE_Y - 0.5, t.y))])
    }

    private func searchStep(_ now: Double, _ vpan: Double, _ vtilt: Double) {
        guard !busy, now - lastStep >= 0.1 else { return }
        lastStep = now
        busy = true
        gliding = true
        sent = (vpan, vtilt)
        API.send("api/glide", ["pan": vpan, "tilt": vtilt, "ease": EASE]) { [weak self] in self?.queue.async { self?.busy = false } }
    }

    private func glideStop() {
        guard gliding else { return }
        gliding = false; movingX = false; movingY = false
        sent = (0, 0)
        API.send("api/glide", ["pan": 0, "tilt": 0, "ease": EASE])
    }

    /// Hand the debug window a picture of the whole frame and what was found in it.
    private func publishDebug(_ px: CVPixelBuffer, _ now: Double, _ state: String, _ fresh: Bool) {
        // Only the part people see: in the Pocket's portrait format the rest is black bars.
        let img = CIImage(cvPixelBuffer: px), e = img.extent
        let vis = CGRect(x: crop.left * e.width, y: (1 - crop.top - crop.hv) * e.height,
                         width: crop.wv * e.width, height: crop.hv * e.height)
        let k = 640 / max(vis.width, vis.height)
        dbg.image = ci.createCGImage(img.transformed(by: CGAffineTransform(scaleX: k, y: k)),
                                     from: CGRect(x: vis.minX * k, y: vis.minY * k, width: vis.width * k, height: vis.height * k))
        dbg.frameSize = e.size
        dbg.pictureSize = vis.size
        dbg.face = face
        dbg.eyes = eyes
        dbg.body = body
        dbg.group = groupOn ? groupBox : nil
        dbg.groupCount = groupOn ? groupCount : 0
        dbg.aim = CGPoint(x: 0.5, y: EYE_Y)
        dbg.dead = CGRect(x: 0.45, y: EYE_Y - 0.065, width: 0.1, height: 0.13)
        let aim = eyes ?? body
        dbg.ex = aim.map { Double($0.x) - 0.5 }
        dbg.ey = eyes.map { Double($0.y) - EYE_Y }
        dbg.vpan = sent.pan; dbg.vtilt = sent.tilt
        dbg.state = state
        dbg.following = mode == .on
        dbg.mirrored = panSign < 0
        dbg.gestures = gestures
        dbg.span = String(format: "%.0f° × %.0f°", spanX / zoom, spanY / zoom)
        let d = dbg
        DispatchQueue.main.async { self.onDebug?(d) }
        if now - lastDebugLog > 1 {
            lastDebugLog = now
            debugLog(String(format: "debug: %@ | tilt from verticals %@ (%d edges, %@ ms) | horizon %@ | faces %d (%@) | box %@ | ex %@ | speed %.1f/%.1f | %.0f looks/s, face %.0f ms | hands: %@",
                            state, d.lean.map { String(format: "%+.1f°", $0) } ?? "-", d.leanCount,
                            d.edgeMs.map { String(format: "%.0f", $0) } ?? "-",
                            d.horizon.map { String(format: "%+.1f°", $0) } ?? "-",
                            d.faces.count, fresh ? "seen" : "not seen",
                            d.face.map { String(format: "x %.2f y %.2f w %.2f h %.2f", $0.minX, $0.minY, $0.width, $0.height) } ?? "-",
                            d.ex.map { String(format: "%+.2f", $0) } ?? "-", d.vpan, d.vtilt, d.looks, d.faceMs,
                            d.hands.isEmpty ? "none" : d.hands.map { $0.note }.joined(separator: "; ")))
        }
    }

    // If panning keeps pushing the face further off-centre, the image is mirrored.
    private func checkDirection(_ now: Double) {
        guard let p = pending, now - p.t >= 0.6, let e = eyes else { return }
        let ex = Double(e.x) - 0.5
        if abs(p.ex) > 0.1 && (ex > 0) == (p.ex > 0) && abs(ex) > abs(p.ex) + 0.03 { badPan += 1 } else { badPan = 0 }
        pending = nil
        if badPan >= 4 { panSign = -panSign; badPan = 0 }
    }
}

// MARK: - UI

final class PreviewNSView: NSView {
    let preview: AVCaptureVideoPreviewLayer
    init(layer shared: AVCaptureVideoPreviewLayer) {
        preview = shared
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        preview.removeFromSuperlayer()
        layer?.addSublayer(preview)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        preview.frame = bounds
        CATransaction.commit()
        if let c = preview.connection, c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = false   // keep it unmirrored so the face box lines up
        }
    }
}

struct Preview: NSViewRepresentable {
    let layer: AVCaptureVideoPreviewLayer
    func makeNSView(context: Context) -> PreviewNSView { PreviewNSView(layer: layer) }
    func updateNSView(_ v: PreviewNSView, context: Context) { v.needsLayout = true }
}

/// Tile background in the Control Center style: light, translucent, hairline edge.
let tileFill = Color(nsColor: NSColor(name: nil) { a in
    a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.10) : NSColor(white: 1, alpha: 0.78)
})

struct Tile: ViewModifier {
    var radius: CGFloat = 12
    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(tileFill))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
    }
}
extension View { func tile(_ radius: CGFloat = 12) -> some View { modifier(Tile(radius: radius)) } }

/// Round joystick like the one in DJI's app: drag the knob (or press anywhere on the pad)
/// and the camera turns that way, faster the further out you go; let go and it stops.
struct Joystick: View {
    @ObservedObject var m: Model
    @State private var knob: CGSize = .zero
    @State private var active = false
    @State private var pressedAt: Date?
    @State private var lastTap: Date?
    let size: CGFloat = 120, knobSize: CGFloat = 40
    var reach: CGFloat { (size - knobSize) / 2 - 4 }

    var body: some View {
        ZStack {
            Circle().fill(Color.primary.opacity(active ? 0.09 : 0.06))
            Circle().strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
            ForEach(0..<4) { i in
                Image(systemName: "chevron.up")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color.primary.opacity(0.35))
                    .offset(y: -size / 2 + 13)
                    .rotationEffect(.degrees(Double(i) * 90))
            }
            Circle()
                .fill(Color(nsColor: .controlColor))
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))
                .overlay(Circle().fill(Color.accentColor.opacity(active ? 0.9 : 0)).padding(13))
                .shadow(color: .black.opacity(0.22), radius: active ? 4 : 2, y: 1)
                .frame(width: knobSize, height: knobSize)
                .offset(knob)
        }
        .frame(width: size, height: size)
        .contentShape(Circle())
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { g in
                if pressedAt == nil { pressedAt = Date() }
                // Pressing on the pad moves the knob there; dragging moves it with the pointer.
                var v = CGSize(width: g.location.x - size / 2, height: g.location.y - size / 2)
                let d = hypot(v.width, v.height)
                if d > reach { v = CGSize(width: v.width * reach / d, height: v.height * reach / d) }
                active = true
                withAnimation(.interactiveSpring(response: 0.15)) { knob = v }
                m.joystick(Double(v.width / reach), Double(-v.height / reach))
            }
            .onEnded { g in
                active = false
                withAnimation(.spring(response: 0.3, dampingFraction: 0.6)) { knob = .zero }
                m.joystickEnd()
                // Two quick clicks straighten the camera, like double-tapping the Pocket's joystick.
                let tap = Date().timeIntervalSince(pressedAt ?? .distantPast) < 0.3
                    && hypot(g.translation.width, g.translation.height) < 6
                pressedAt = nil
                if tap, let l = lastTap, Date().timeIntervalSince(l) < 0.45 { lastTap = nil; m.joystickDoubleTap() }
                else { lastTap = tap ? Date() : nil }
            })
        .help("Drag to point the camera. The further you drag, the faster it turns. Double-click to straighten it.")
    }
}

/// Big two-line button with a round icon, like a Control Center module.
struct ActionTile: View {
    let title: String, subtitle: String, symbol: String
    var working = false        // the camera is on its way: spin the icon
    var workingText = ""
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                TimelineView(.animation(paused: !working)) { t in
                    Image(systemName: symbol)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(working ? Color.white : Color.primary)
                        .rotationEffect(.degrees(working ? t.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.1) / 1.1 * 360 : 0))
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(working ? Color.accentColor : Color.primary.opacity(0.08)))
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    Text(working ? workingText : subtitle).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 52)
            .contentShape(Rectangle())
            .tile()
            .scaleEffect(working ? 0.97 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: working)
        }
        .buttonStyle(.plain)
        .disabled(working)
    }
}

struct PanelView: View {
    @ObservedObject var m: Model

    var body: some View {
        Group {
            if m.showSettings {
                SettingsPage(m: m).transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
                controlsPage.transition(.move(edge: .leading).combined(with: .opacity))
            }
        }
        .padding(12)
        .frame(width: 320)
        .clipped()
    }

    var controlsPage: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if let s = m.state {
                if m.previewOn || m.trackMode != .off { preview }
                framing
                tiles(s)
                awayRow
                controls(s)
                savedShots(s)
            } else {
                Text(m.serverDown ? "Starting the panel server…" : (m.error ?? "Connecting…"))
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 60)
            }
            if let e = m.error, m.state != nil {
                Text(e).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            if let w = m.state?.warning {
                Label(w, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider().padding(.horizontal, 4)
            footer
        }
    }

    var connected: Bool { m.state != nil && m.error == nil }

    var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Pocket 3").font(.system(size: 13, weight: .semibold))
                HStack(spacing: 5) {
                    Circle().fill(connected ? Color.green : Color.orange).frame(width: 6, height: 6)
                    Text(statusLine).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 4).padding(.top, 2)
    }

    var statusLine: String {
        guard let s = m.state else { return m.serverDown ? "Starting…" : "Not connected" }
        if m.error != nil { return "Not responding" }
        return "Connected · " + (s.pan > 90 ? "selfie side" : "front")
    }

    var preview: some View {
        ZStack(alignment: .bottomLeading) {
            Color.black
            Preview(layer: m.tracker.previewLayer)
            GeometryReader { g in
                if m.trackMode == .on, let gb = m.groupBox {
                    RoundedRectangle(cornerRadius: 8).stroke(Color.mint.opacity(0.8), style: StrokeStyle(lineWidth: 1.5, dash: [6, 3]))
                        .frame(width: gb.width * g.size.width + 12, height: gb.height * g.size.height + 12)
                        .offset(x: gb.minX * g.size.width - 6, y: gb.minY * g.size.height - 6)
                } else if m.trackMode == .on {
                    if let f = m.face {
                        RoundedRectangle(cornerRadius: 6).stroke(Color.green.opacity(0.75), lineWidth: 1.5)
                            .frame(width: f.width * g.size.width, height: f.height * g.size.height)
                            .offset(x: f.minX * g.size.width, y: f.minY * g.size.height)
                    }
                }
            }
            if let p = m.videoProblem {
                Text(p).font(.caption).foregroundStyle(.white).multilineTextAlignment(.center).padding(10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack(spacing: 5) {
                Circle().fill(chipColor).frame(width: 6, height: 6)
                Text(chipText).font(.system(size: 11, weight: .medium)).foregroundStyle(.white)
            }
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(Color.black.opacity(0.45)))
            .padding(8)
        }
        .frame(width: 296, height: 166)   // 16:9; the menu gives flexible views no height
        .contentShape(Rectangle())
        .onTapGesture(coordinateSpace: .local) { p in m.point(at: p.x / 296, p.y / 166) }
        .help("Click to point the camera there")
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    var chipText: String {
        switch m.framing {
        case .follow: return m.groupCount > 0 ? "Framing \(m.groupCount) people" : m.face != nil ? "Following you" : "Looking for you"
        case .hold: return "Holding the shot"
        case .free: return "Moving freely"
        }
    }
    var chipColor: Color {
        switch m.framing {
        case .follow: return m.face != nil ? .green : .yellow
        case .hold: return .blue
        case .free: return .gray
        }
    }

    var framing: some View {
        VStack(alignment: .leading, spacing: 6) {
            Segmented(selection: m.framing, options: [(.follow, "Follow me"), (.hold, "Hold shot"), (.free, "Free")]) {
                m.setFraming($0)
            }
            Text(framingCaption).font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
        }
    }

    var framingCaption: String {
        switch m.framing {
        case .follow:
            return m.trackStatus.isEmpty || m.trackStatus == "Following your eyes."
                ? "Your Mac watches the picture and turns the camera to keep your face centred." : m.trackStatus
        case .hold: return "The camera stays still where you left it. Point it with the joystick."
        case .free: return "Pocket3Bar lets go of the camera, so it moves by itself: its own ActiveTrack, or it follows how you hold it."
        }
    }

    func tiles(_ s: CamState) -> some View {
        HStack(spacing: 8) {
            ActionTile(title: s.pan > 90 ? "Turn to front" : "Turn to selfie",
                       subtitle: s.pan > 90 ? "Facing selfie" : "Facing front",
                       symbol: "arrow.triangle.2.circlepath",
                       working: m.busy == "flip", workingText: "Turning round…") { m.flip() }
            ActionTile(title: "Level", subtitle: "Straight ahead",
                       symbol: "scope",
                       working: m.busy == "level", workingText: "Straightening…") { m.recentre() }
        }
    }

    /// Turn away for a moment (the camera looks at the ceiling), and back.
    var awayRow: some View {
        Button { m.privacy() } label: {
            HStack(spacing: 8) {
                Image(systemName: m.turnedAway ? "eye" : "eye.slash").font(.system(size: 11, weight: .semibold)).frame(width: 16)
                Text(m.turnedAway ? "Turned away · click to turn back" : "Turn away for a moment")
                    .font(.system(size: 12, weight: m.turnedAway ? .semibold : .regular))
                Spacer(minLength: 0)
                Text("⌃⌥H").font(.system(size: 11)).foregroundStyle(m.turnedAway ? Color.white.opacity(0.8) : Color.secondary)
            }
            .foregroundStyle(m.turnedAway ? Color.white : Color.primary)
            .padding(.horizontal, 10).frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(m.turnedAway ? Color.accentColor : Color.primary.opacity(0.06)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    func controls(_ s: CamState) -> some View {
        HStack(spacing: 12) {
            Joystick(m: m)
            VStack(alignment: .leading, spacing: 12) {
                slider("Zoom", value: String(format: "%.1f×", m.zoomDraft ?? s.zoom), reset: "Click to go back to 1×",
                       onReset: { m.zoomDraft = 1; m.letGo(zoom: true); m.post("api/zoom", ["zoom": 1]) }) {
                    Slider(value: Binding(get: { m.zoomDraft ?? s.zoom },
                                          set: { let z = ($0 * 10).rounded() / 10
                                                  if z != m.zoomDraft { m.zoomDraft = z; m.post("api/zoom", ["zoom": z]) } }),
                           in: s.ranges.zoom[0]...max(s.ranges.zoom[1], s.ranges.zoom[0] + 0.1),
                           onEditingChanged: { if $0 { m.zoomSettleBy = nil } else { m.letGo(zoom: true) } })
                }
                // Level isn't always 0°: Find the horizon measures what this camera needs (often 1°).
                let r = Int(m.rollDraft ?? s.roll)
                // Shown from level, so level reads 0° whatever this camera needs underneath.
                let off = r - m.levelRoll
                slider("Tilt horizon", value: off == 0 ? "0° · level" : String(format: "%+d°", off),
                       reset: m.levelRoll == 0 ? "Click to level the horizon"
                           : "Click to level the horizon (the camera itself is set to \(m.levelRoll)° then: what Find the horizon measured)",
                       onReset: { m.rollDraft = Double(m.levelRoll); m.letGo(zoom: false); m.post("api/roll", ["roll": m.levelRoll]) }) {
                    Slider(value: Binding(get: { m.rollDraft ?? s.roll },
                                          set: { raw in
                                                  // Coming back towards level (the measured setting, often 1°,
                                                  // else 0), ±1° snaps onto it (with a tick), so it's easy to
                                                  // land on. Every other value, moving out from level, can be set.
                                                  let L = Double(m.levelRoll)
                                                  let pos = raw.rounded()
                                                  let last = m.rollLast ?? (m.rollDraft ?? s.roll)
                                                  m.rollLast = pos
                                                  if abs(pos - L) <= 1 { if abs(last - L) > 1 { m.rollSnapped = true } }
                                                  else { m.rollSnapped = false }
                                                  let r = m.rollSnapped ? L : pos
                                                  let was = m.rollDraft ?? s.roll
                                                  if r != was {
                                                      if r == L { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
                                                      m.rollDraft = r; m.post("api/roll", ["roll": Int(r)])
                                                  } }),
                           in: s.ranges.roll[0]...max(s.ranges.roll[1], s.ranges.roll[0] + 1),
                           onEditingChanged: { editing in
                               if editing { m.rollSettleBy = nil }
                               else {
                                   debugLog("tilt horizon: \(Int(m.rollDraft ?? s.roll) - m.levelRoll)° from level (camera \(Int(m.rollDraft ?? s.roll))°)")
                                   m.letGo(zoom: false); m.rollLast = nil; m.rollSnapped = false } })
                }
                .contextMenu {
                    Button("Use this as level") { m.useAsLevel(r) }.disabled(off == 0)
                    if m.levelRoll != 0 { Button("Level is 0° on the camera") { m.useAsLevel(0) } }
                }
            }
            .padding(.trailing, 8)
        }
        .padding(4)
        .tile()
    }

    func slider<S: View>(_ title: String, value: String, reset: String, onReset: @escaping () -> Void,
                         @ViewBuilder _ control: () -> S) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Button(action: onReset) {
                HStack {
                    Text(title).font(.system(size: 11, weight: .semibold))
                    Spacer()
                    Text(value).font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(reset)
            control().controlSize(.small)
        }
    }

    func savedShots(_ s: CamState) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Saved shots").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                if !s.presets.isEmpty && s.slow == nil {
                    Button { withAnimation(.easeInOut(duration: 0.15)) { m.showSlowMove.toggle() } } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "film").font(.system(size: 10))
                            Text("Slow move").font(.system(size: 11))
                            Image(systemName: m.showSlowMove ? "chevron.up" : "chevron.down").font(.system(size: 8, weight: .semibold))
                        }
                        .foregroundStyle(m.showSlowMove ? Color.accentColor : Color.secondary)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("A slow, smooth move to a saved shot, or a slow zoom, for B-roll and timelapses")
                }
            }
            .padding(.horizontal, 4)
            HStack(spacing: 6) {
                ForEach(1...4, id: \.self) { i in ShotSlot(m: m, i: i, p: s.presets[String(i)]) }
            }
            if let slow = s.slow {
                slowProgress(slow)
            } else if m.showSlowMove && !s.presets.isEmpty {
                SlowMoveCard(m: m, presets: s.presets)
            }
            if s.presets.isEmpty {
                Text("A shot remembers where the camera points, its zoom and horizon. Click + to save the one you have now; click it later and the camera goes back there.")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
    }

    /// A cinematic move under way: how far along, and Stop.
    func slowProgress(_ slow: SlowMove) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "film").font(.system(size: 11)).foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text("Slow move").font(.system(size: 11, weight: .semibold))
                    Spacer()
                    Text(Model.durationText(slow.left) + " left").font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                }
                ProgressView(value: max(0, min(1, 1 - slow.left / max(1, slow.dur)))).controlSize(.small)
            }
            Button("Stop") { m.stopMove() }.controlSize(.small)
        }
        .padding(10)
        .tile(10)
    }

    var footer: some View {
        VStack(spacing: 0) {
            MenuRow(title: "Settings", shortcut: "⌘,") { withAnimation(.easeInOut(duration: 0.2)) { m.showSettings = true } }
                .keyboardShortcut(",", modifiers: .command)
            MenuRow(title: "Quit Pocket3Bar", shortcut: "⌘Q") { NSApp.terminate(nil) }
                .keyboardShortcut("q", modifiers: .command)
        }
        .padding(.horizontal, -6).padding(.bottom, -4)
    }
}

/// Full-width segmented control in the Control Center style.
struct Segmented<T: Hashable>: View {
    let selection: T
    let options: [(T, String)]
    let onSelect: (T) -> Void
    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.0) { value, label in
                let on = value == selection
                Button(action: { if !on { onSelect(value) } }) {
                    Text(label)
                        .font(.system(size: 12, weight: on ? .semibold : .regular))
                        .frame(maxWidth: .infinity, minHeight: 28)
                        .contentShape(Rectangle())
                        .background {
                            if on {
                                RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color(nsColor: .controlColor))
                                    .shadow(color: .black.opacity(0.15), radius: 1, y: 1)
                            }
                        }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.07)))
        .animation(.easeOut(duration: 0.15), value: selection)
    }
}

/// A row like a native menu item: full width, highlighted under the pointer.
struct MenuRow: View {
    let title: String, shortcut: String
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack {
                Text(title).font(.system(size: 13))
                Spacer()
                Text(shortcut).font(.system(size: 12)).foregroundStyle(hover ? Color.white.opacity(0.8) : Color.secondary)
            }
            .foregroundStyle(hover ? Color.white : Color.primary)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(hover ? Color.accentColor : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

/// One saved-shot button. Click goes there (or saves into an empty slot), ⌥-click replaces it,
/// the × that appears on hover deletes it, and right-click offers all three.
struct ShotSlot: View {
    @ObservedObject var m: Model
    let i: Int, p: Preset?
    @State private var hover = false

    var body: some View {
        Button(action: { m.preset(i, save: p == nil || NSEvent.modifierFlags.contains(.option)) }) {
            Color.clear
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay {
                    if p != nil, let img = m.thumbs[i] {
                        Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
                            .overlay(alignment: .bottomLeading) {
                                Text("\(i)").font(.system(size: 10, weight: .semibold)).foregroundStyle(.white)
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(Capsule().fill(.black.opacity(0.45)))
                                    .padding(3)
                            }
                    } else if p != nil {
                        Text("\(i)").font(.system(size: 12, weight: .medium))
                    } else {
                        Image(systemName: "plus").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
                .modifier(ShotBackground(filled: p != nil))
        }
        .buttonStyle(.plain)
        .help(p.map { "Go to shot \(i): pan \(Int($0.pan))°, tilt \(Int($0.tilt))°, \(String(format: "%.1f", $0.zoom))×. ⌥-click to replace it, × to delete it." }
              ?? "Save the current shot here")
        .overlay(alignment: .topTrailing) {
            if p != nil && hover {
                Button { withAnimation(.easeOut(duration: 0.15)) { m.deletePreset(i) } } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color(nsColor: .systemGray))
                        .background(Circle().fill(.white).padding(2))
                }
                .buttonStyle(.plain)
                .offset(x: 5, y: -5)
                .help("Delete shot \(i)")
                .transition(.opacity)
            }
        }
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
        .contextMenu {
            if p != nil {
                Button("Go to shot \(i)") { m.preset(i, save: false) }
                Menu("Glide here slowly") {
                    ForEach(Model.slowDurations, id: \.0) { d, label in
                        Button("Over \(label)") { m.slowMove(to: i, dur: d) }
                    }
                }
                Button("Replace with the current shot") { m.preset(i, save: true) }
                Divider()
                Button("Delete shot \(i)") { m.deletePreset(i) }
            } else {
                Button("Save the current shot as \(i)") { m.preset(i, save: true) }
            }
        }
    }
}

/// Set up a cinematic move: from a saved shot (or where the camera is), to another or a
/// slow zoom, over a set time.
struct SlowMoveCard: View {
    @ObservedObject var m: Model
    let presets: [String: Preset]

    var saved: [Int] { (1...4).filter { presets[String($0)] != nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                GridRow {
                    label("From")
                    Picker("", selection: $m.slowFrom) {
                        Text("Where it points now").tag(0)
                        ForEach(saved, id: \.self) { Text("Shot \($0)").tag($0) }
                    }
                }
                GridRow {
                    label("To")
                    Picker("", selection: $m.slowTo) {
                        ForEach(saved, id: \.self) { Text("Shot \($0)").tag($0) }
                        Divider()
                        Text("Zoom all the way in").tag(-1)
                        Text("Zoom all the way out").tag(-2)
                    }
                }
                GridRow {
                    label("Over")
                    Picker("", selection: $m.slowDur) {
                        ForEach(Model.slowDurations, id: \.0) { Text($0.1).tag($0.0) }
                    }
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
            HStack(alignment: .top, spacing: 8) {
                Text(note).font(.system(size: 10)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Start") { m.startSlowMove() }.controlSize(.small).keyboardShortcut(.defaultAction)
                    .disabled(m.slowTo > 0 && presets[String(m.slowTo)] == nil)
            }
        }
        .padding(10)
        .tile(10)
        .onAppear {
            // Pick saved shots if what was picked last time has gone.
            if m.slowTo > 0, presets[String(m.slowTo)] == nil { m.slowTo = saved.last ?? -1 }
            if m.slowFrom > 0, presets[String(m.slowFrom)] == nil { m.slowFrom = 0 }
        }
    }

    var note: String {
        m.slowTo < 0 ? "Keeps the aim and zooms slowly. Start recording first; the joystick stops it."
            : "Eases in and out. Start recording first; the joystick stops it."
    }

    func label(_ t: String) -> some View {
        Text(t).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).frame(width: 34, alignment: .leading)
    }
}

struct ShotBackground: ViewModifier {
    let filled: Bool
    func body(content: Content) -> some View {
        if filled { content.tile(8) }
        else { content.background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.05))) }
    }
}

/// The settings page inside the menu: Back returns to the controls.
struct SettingsPage: View {
    @ObservedObject var m: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button(action: back) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left").font(.system(size: 12, weight: .semibold))
                    Text("Settings").font(.system(size: 13, weight: .semibold))
                    Spacer()
                }
                .frame(height: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .padding(.horizontal, 4)

            card {
                ends("Joystick speed", $m.speed, 1...10, "Slow", "Fast",
                     "How fast the camera turns with the knob pushed all the way out.")
            }
            card {
                VStack(alignment: .leading, spacing: 8) {
                    ends("Follow me pace", $m.pace, 1...5, "Gentle", "Quick",
                         "How fast the camera catches up when you move. Gentle is calmer; Quick keeps up with fast moves but can look jumpy.")
                    ends("Eye line", $m.eyeLine, 0.33...0.50, "Higher", "Middle",
                         "Where Follow me keeps your eyes in the picture. Higher is the classic portrait look; towards the middle is easier to stay in.",
                         step: 0.01)
                    Divider()
                    toggle("Frame everyone", $m.frameEveryone)
                    Text("With two or more people in view, Follow me aims at the middle of the group and zooms out until everyone's in; back to just you once they've gone.")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            card {
                VStack(spacing: 10) {
                    toggle("Live preview in the menu", $m.previewOn)
                    Divider()
                    toggle("Open when a meeting starts", $m.autoOpen)
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("When a meeting starts").font(.system(size: 12))
                            Spacer()
                            Picker("", selection: $m.meetingStartAction) {
                                Text("Do nothing").tag("none")
                                Text("Follow me").tag("follow")
                                ForEach(1...4, id: \.self) { i in
                                    Text(m.state?.presets[String(i)] == nil ? "Shot \(i) (empty)" : "Go to shot \(i)").tag("shot\(i)")
                                }
                            }
                            .fixedSize()
                        }
                        HStack {
                            Text("When it ends").font(.system(size: 12))
                            Spacer()
                            Picker("", selection: $m.meetingEndAction) {
                                Text("Do nothing").tag("none")
                                Text("Stop Follow me").tag("stop-follow")
                                Text("Turn away").tag("away")
                                Text("Go back to before").tag("back")
                            }
                            .fixedSize()
                        }
                        Text("A meeting is any app turning the camera on (Zoom, Meet, Teams, FaceTime…). It's over once the camera has been off for 5 seconds.")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .labelsHidden().pickerStyle(.menu).controlSize(.small)
                    Divider()
                    toggle("Open at login", Binding(get: { m.openAtLogin }, set: { m.setOpenAtLogin($0) }))
                }
            }
            card {
                VStack(alignment: .leading, spacing: 8) {
                    toggle("Keyboard shortcuts everywhere", $m.hotkeysOn)
                    if m.hotkeysOn {
                        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                            ForEach(Shortcuts.help, id: \.0) { keys, what in
                                GridRow {
                                    Text(keys).font(.system(size: 11, weight: .medium)).monospacedDigit()
                                    Text(what).font(.system(size: 11)).foregroundStyle(.secondary)
                                }
                            }
                        }
                        if !m.hotkeysTaken.isEmpty {
                            Text("Already used by another app: " + m.hotkeysTaken.joined(separator: ", "))
                                .font(.system(size: 10)).foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Text("Links like pocket3bar://shot/1 do the same from the Shortcuts app or a Stream Deck.")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            card {
                VStack(alignment: .leading, spacing: 6) {
                    toggle("Hand gestures", $m.gesturesOn)
                    if m.gesturesOn {
                        toggle("Zoom and point too", $m.gestureExtras)
                    }
                    Text(m.gestureExtras
                         ? "Raise your hand clear of your face and hold it still. Open hand (1.5 s): Follow me on or off. Index finger up: zoom in; raised fist: zoom out (again every moment while held). Point sideways: the camera turns that way until your hand comes down. Watched only while the camera is on anyway: in a call, with Follow me, or with the preview."
                         : "Raise an open hand clear of your face and hold it still for 1.5 s to turn Follow me on or off. Watched only while the camera is on anyway: in a call, with Follow me, or with the preview.")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            card {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Debug windows").font(.system(size: 12, weight: .semibold))
                        Text("What the camera sees and why: Follow me, hands, the horizon, and the room scan in 3D.")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    Button("Open") { m.onOpenDebug?(nil) }.controlSize(.small)
                }
                Divider()
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Web panel").font(.system(size: 12, weight: .semibold))
                        Text("The same controls in a browser tab, with keyboard shortcuts.")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    Button("Open") { NSWorkspace.shared.open(BASE) }.controlSize(.small)
                }
            }
            Divider().padding(.horizontal, 4)
            MenuRow(title: "Quit Pocket3Bar", shortcut: "⌘Q") { NSApp.terminate(nil) }
                .keyboardShortcut("q", modifiers: .command)
                .padding(.horizontal, -6).padding(.bottom, -4)
        }
    }

    func back() { withAnimation(.easeInOut(duration: 0.2)) { m.showSettings = false } }

    func card<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        content().padding(12).frame(maxWidth: .infinity, alignment: .leading).tile()
    }

    func ends(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>,
              _ low: String, _ high: String, _ note: String, step: Double = 1) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 12, weight: .semibold))
            HStack(spacing: 8) {
                Text(low).font(.system(size: 10)).foregroundStyle(.secondary)
                Slider(value: Binding(get: { value.wrappedValue }, set: { value.wrappedValue = ($0 / step).rounded() * step }), in: range)
                    .controlSize(.small)
                Text(high).font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Text(note).font(.system(size: 10)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    func toggle(_ title: String, _ on: Binding<Bool>) -> some View {
        HStack {
            Text(title).font(.system(size: 12))
            Spacer()
            Toggle("", isOn: on).labelsHidden().toggleStyle(.switch).controlSize(.mini)
        }
    }
}

// MARK: - App

/// SwiftUI content that reports when its size changes, so the menu can re-fit around it.
final class SizingHostingView<Content: View>: NSHostingView<Content> {
    var onResize: (() -> Void)?
    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        onResize?()
    }
}

/// The menu window. It replaces NSPopover, which mis-places itself when a display is
/// arranged above the main one: it opened under the icon, then jumped ~1,600 pt up onto
/// the other display, mostly off-screen. This one is positioned by hand (see `place`).
final class MenuPanel: NSPanel {
    var onCancel: (() -> Void)?

    init(content: NSView) {
        super.init(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .popUpMenu
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        isReleasedWhenClosed = false
        // Panels hide themselves when the app deactivates, before we hear about it; then the
        // app thought the menu was still open and kept the preview camera on. We hide it.
        hidesOnDeactivate = false
        let radius: CGFloat = 16
        let bg = NSVisualEffectView()
        bg.material = .popover
        bg.blendingMode = .behindWindow
        bg.state = .active
        bg.maskImage = NSImage(size: NSSize(width: 2 * radius + 1, height: 2 * radius + 1), flipped: false) { r in
            NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill()
            return true
        }
        bg.maskImage?.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        bg.maskImage?.resizingMode = .stretch
        content.translatesAutoresizingMaskIntoConstraints = false
        bg.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: bg.topAnchor),
            content.leadingAnchor.constraint(equalTo: bg.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: bg.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: bg.bottomAnchor),
        ])
        contentView = bg
    }

    override var canBecomeKey: Bool { true }   // borderless windows can't by default
    override func cancelOperation(_ sender: Any?) { onCancel?() }   // Esc closes it
}

// MARK: - Global shortcuts, links and the on-screen confirmation

/// System-wide hotkeys through Carbon's RegisterEventHotKey, which needs no Accessibility
/// permission. Each key fires on press and, for the arrows, on release.
final class HotKeys {
    struct Key { let code: Int; let mods: Int; let name: String; let down: () -> Void }
    static var current: HotKeys?
    private var keys: [UInt32: Key] = [:]
    private var refs: [EventHotKeyRef] = []
    private var handler: EventHandlerRef?
    private(set) var taken: [String] = []

    init(_ list: [Key]) {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, ev, _ in
            var id = EventHotKeyID()
            GetEventParameter(ev, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            HotKeys.current?.keys[id.id]?.down()
            return noErr
        }, 1, &spec, nil, &handler)
        for (i, k) in list.enumerated() {
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: OSType(0x50335342), id: UInt32(i + 1))   // 'P3SB'
            if RegisterEventHotKey(UInt32(k.code), UInt32(k.mods), id, GetApplicationEventTarget(), 0, &ref) == noErr, let ref {
                refs.append(ref); keys[UInt32(i + 1)] = k
            } else if !taken.contains(k.name) { taken.append(k.name) }
        }
        HotKeys.current = self
    }

    func remove() {
        refs.forEach { UnregisterEventHotKey($0) }
        refs = []; keys = [:]
        if let handler { RemoveEventHandler(handler) }
        handler = nil
        if HotKeys.current === self { HotKeys.current = nil }
    }
}

enum Shortcuts {
    static let ctrlOpt = controlKey | optionKey
    /// Shown in Settings.
    static let help: [(String, String)] = [
        ("⌃⌥ ← ↑ ↓ →", "Point the camera (hold)"),
        ("⌃⌥⇧ ↑ ↓", "Zoom in, out"),
        ("⌃⌥ 1–4", "Go to a saved shot"),
        ("⌃⌥⇧ 1–4", "Save the shot"),
        ("⌃⌥ T", "Follow me on, off"),
        ("⌃⌥ L", "Level"),
        ("⌃⌥ F", "Turn round"),
        ("⌃⌥ H", "Turn away, and back"),
        ("⌃⌥ P", "Open this menu"),
    ]
}

/// A small pill under the menu bar icon confirming what a shortcut, link or gesture did,
/// since the menu is usually closed then. It ignores the mouse and fades by itself.
final class HUD {   // main thread only
    private var panel: NSPanel?
    private var fade: DispatchWorkItem?

    func show(_ text: String, symbol: String, below icon: NSRect?) {
        let view = NSHostingView(rootView: HUDView(text: text, symbol: symbol))
        let size = view.fittingSize
        let p = panel ?? {
            let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
            p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = true
            p.level = .statusBar; p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            return p
        }()
        panel = p
        p.contentView = view
        // Show it on the screen being worked on (the one with the active window). Every
        // display's menu bar has the icon at the same distance from its right edge.
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let vf = screen.visibleFrame
        let iconScreen = icon.flatMap { i in NSScreen.screens.first { $0.frame.intersects(i) } }
        let midX = icon.flatMap { i in iconScreen.map { vf.maxX - ($0.frame.maxX - i.midX) } } ?? vf.midX
        let x = min(max(midX - size.width / 2, vf.minX + 8), vf.maxX - size.width - 8)
        p.setFrame(NSRect(x: x, y: vf.maxY - size.height - 8, width: size.width, height: size.height), display: true)
        p.alphaValue = 1
        p.orderFrontRegardless()
        fade?.cancel()
        let w = DispatchWorkItem { [weak p] in
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.35; p?.animator().alphaValue = 0 }) { p?.orderOut(nil) }
        }
        fade = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: w)
    }
}

/// The tabs of the Debug window. The first three share the camera picture, each drawing
/// only its own findings on it; Room is the room scan.
enum DebugTab: String, CaseIterable { case follow = "Follow me", hands = "Hands", horizon = "Horizon", room = "Room" }

/// The Debug window: a tab bar over the camera picture (or the room).
struct DebugWindowView: View {
    @ObservedObject var feed: DebugFeed
    @ObservedObject var m: Model
    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $m.debugTab) {
                ForEach(DebugTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .padding(.vertical, 8)
            // The camera picture is only needed on the first three tabs (Room turns the camera
            // on itself while its 3D view shows where you are).
            .onChange(of: m.debugTab) { _, t in
                m.tracker.setDebug(t != .room, t != .room ? { [weak feed] d in feed?.d = d } : nil)
            }
            Divider()
            if m.debugTab == .room { RoomView(room: m.room, m: m) }
            else { DebugView(feed: feed, m: m, tab: m.debugTab) }
        }
        .frame(minWidth: 760, minHeight: 460)
    }
}

struct DebugView: View {
    @ObservedObject var feed: DebugFeed
    @ObservedObject var m: Model
    let tab: DebugTab
    @AppStorage("debugGrid") private var grid = true

    var body: some View {
        let d = feed.d
        HStack(alignment: .top, spacing: 0) {
            GeometryReader { g in
                let fs = d.pictureSize
                let k = min(g.size.width / fs.width, g.size.height / fs.height)
                let w = fs.width * k, h = fs.height * k
                ZStack(alignment: .topLeading) {
                    Color.black
                    if let img = d.image {
                        Image(decorative: img, scale: 1).resizable().frame(width: w, height: h)
                    } else {
                        Text("Waiting for the camera…").foregroundStyle(.white.opacity(0.7))
                            .frame(width: w, height: h)
                    }
                    Canvas { c, _ in draw(c, d, CGSize(width: w, height: h)) }
                        .frame(width: w, height: h)
                }
                .frame(width: w, height: h)
                .contentShape(Rectangle())
                .onTapGesture(coordinateSpace: .local) { p in m.point(at: p.x / w, p.y / h) }
                .help("Click to point the camera there")
                .frame(width: g.size.width, height: g.size.height)
            }
            .background(Color.black)
            stats(d).frame(width: 290)
        }
        .frame(minWidth: 720, minHeight: 440)
    }

    private func draw(_ c: GraphicsContext, _ d: TrackDebug, _ s: CGSize) {
        func P(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * s.width, y: p.y * s.height) }
        func R(_ r: CGRect) -> CGRect { CGRect(x: r.minX * s.width, y: r.minY * s.height, width: r.width * s.width, height: r.height * s.height) }
        if tab == .horizon {
            // A level grid (thirds, plus a stronger middle line) to judge the picture against.
            var g = Path()
            for f in [1.0 / 3, 2.0 / 3] {
                g.move(to: CGPoint(x: 0, y: s.height * f)); g.addLine(to: CGPoint(x: s.width, y: s.height * f))
                g.move(to: CGPoint(x: s.width * f, y: 0)); g.addLine(to: CGPoint(x: s.width * f, y: s.height))
            }
            if grid { c.stroke(g, with: .color(.white.opacity(0.3)), lineWidth: 1) }
            var mid = Path()
            mid.move(to: CGPoint(x: 0, y: s.height / 2)); mid.addLine(to: CGPoint(x: s.width, y: s.height / 2))
            c.stroke(mid, with: .color(.white.opacity(grid ? 0.7 : 0)), lineWidth: 1)
            // The straight edges it found: magenta ones are the vertical ones that set the tilt.
            var vert = Path(), other = Path()
            for e in d.edges {
                if e.vertical { vert.move(to: P(e.a)); vert.addLine(to: P(e.b)) }
                else { other.move(to: P(e.a)); other.addLine(to: P(e.b)) }
            }
            c.stroke(other, with: .color(.white.opacity(0.35)), lineWidth: 1)
            c.stroke(vert, with: .color(Color(red: 1, green: 0.25, blue: 0.85)), lineWidth: 2)
            // Straight up in the picture, to hold the room's vertical against.
            var up = Path()
            up.move(to: CGPoint(x: s.width / 2, y: s.height * 0.05)); up.addLine(to: CGPoint(x: s.width / 2, y: s.height * 0.95))
            c.stroke(up, with: .color(.white.opacity(0.85)), lineWidth: 1.5)
            // The room's true vertical (the vertical edges, averaged), through the middle.
            if let t = d.lean {
                let a = t * .pi / 180, r = s.height * 0.45, cx = s.width / 2, cy = s.height / 2
                var l = Path()
                l.move(to: CGPoint(x: cx + sin(a) * r, y: cy + cos(a) * r))
                l.addLine(to: CGPoint(x: cx - sin(a) * r, y: cy - cos(a) * r))
                c.stroke(l, with: .color(Color(red: 1, green: 0.25, blue: 0.85)), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
            }
            // Vision's guess at the room's horizon, through the middle.
            if let h = d.horizon {
                let a = h * .pi / 180, r = s.width * 0.42, cx = s.width / 2, cy = s.height / 2
                var l = Path()
                l.move(to: CGPoint(x: cx - cos(a) * r, y: cy + sin(a) * r))
                l.addLine(to: CGPoint(x: cx + cos(a) * r, y: cy - sin(a) * r))
                c.stroke(l, with: .color(.cyan), lineWidth: 2)
                c.draw(Text(String(format: "%+.1f°", h)).font(.system(size: 11, weight: .bold)).foregroundStyle(.cyan),
                       at: CGPoint(x: cx + cos(a) * r, y: cy - sin(a) * r - 4), anchor: .bottomTrailing)
            }
        }
        // The face it follows, faintly, for the hands (they must be clear of it).
        if tab == .hands, let f = d.face {
            c.stroke(Path(roundedRect: R(f), cornerRadius: 4), with: .color(.white.opacity(0.5)), lineWidth: 1)
        }
        guard tab != .horizon else { return }
        if tab == .follow { follow(c, d, s) } else { hands(c, d, s) }
    }

    private func follow(_ c: GraphicsContext, _ d: TrackDebug, _ s: CGSize) {
        func P(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * s.width, y: p.y * s.height) }
        func R(_ r: CGRect) -> CGRect { CGRect(x: r.minX * s.width, y: r.minY * s.height, width: r.width * s.width, height: r.height * s.height) }
        // Where it aims the eyes, and the box where it doesn't bother moving.
        let dead = R(d.dead)
        c.stroke(Path(dead), with: .color(.yellow.opacity(0.7)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
        let a = P(d.aim)
        var cross = Path()
        cross.move(to: CGPoint(x: a.x - 10, y: a.y)); cross.addLine(to: CGPoint(x: a.x + 10, y: a.y))
        cross.move(to: CGPoint(x: a.x, y: a.y - 10)); cross.addLine(to: CGPoint(x: a.x, y: a.y + 10))
        c.stroke(cross, with: .color(.yellow), lineWidth: 1.5)
        // Every face it found, with how sure it is.
        for (r, conf) in d.faces {
            let rr = R(r)
            c.stroke(Path(roundedRect: rr, cornerRadius: 4), with: .color(.white.opacity(0.6)), lineWidth: 1)
            c.draw(Text(String(format: "%.0f%%", conf * 100)).font(.system(size: 10, weight: .semibold)).foregroundStyle(.white),
                   at: CGPoint(x: rr.minX, y: rr.maxY + 2), anchor: .topLeading)
        }
        if let f = d.face {
            c.stroke(Path(roundedRect: R(f), cornerRadius: 4), with: .color(.green), lineWidth: 2.5)
        }
        if let g = d.group {
            let gr = R(g).insetBy(dx: -6, dy: -6)
            c.stroke(Path(roundedRect: gr, cornerRadius: 6), with: .color(.mint), style: StrokeStyle(lineWidth: 2, dash: [8, 4]))
            c.draw(Text("everyone (\(d.groupCount))").font(.system(size: 10, weight: .semibold)).foregroundStyle(.mint),
                   at: CGPoint(x: gr.minX, y: gr.minY - 2), anchor: .bottomLeading)
        }
        // Bodies (used when the face is turned away).
        for b in d.bodies {
            c.stroke(Path(roundedRect: R(b), cornerRadius: 4), with: .color(.blue.opacity(0.8)), style: StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
        }
        let target = d.eyes.map { ($0, Color.green) } ?? d.body.map { ($0, Color.blue) }
        if let (p, col) = target {
            let e = P(p)
            c.fill(Path(ellipseIn: CGRect(x: e.x - 5, y: e.y - 5, width: 10, height: 10)), with: .color(col))
            var line = Path(); line.move(to: e); line.addLine(to: a)
            c.stroke(line, with: .color(col.opacity(0.8)), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
        }
    }

    private func hands(_ c: GraphicsContext, _ d: TrackDebug, _ s: CGSize) {
        func P(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * s.width, y: p.y * s.height) }
        // Hands: the skeleton, green if it counts as an open hand.
        let bones: [[Int]] = [[0, 1, 2, 3, 4], [0, 5, 6, 7, 8], [0, 9, 10, 11, 12], [0, 13, 14, 15, 16], [0, 17, 18, 19, 20]]
        for hand in d.hands {
            let col: Color = hand.ok ? .green : .orange
            for chain in bones {
                var p = Path(); var started = false
                for i in chain {
                    guard let j = hand.joints[i] else { started = false; continue }
                    if started { p.addLine(to: P(j)) } else { p.move(to: P(j)); started = true }
                }
                c.stroke(p, with: .color(col), lineWidth: 2)
            }
            for j in hand.joints.compactMap({ $0 }) {
                let q = P(j)
                c.fill(Path(ellipseIn: CGRect(x: q.x - 2.5, y: q.y - 2.5, width: 5, height: 5)), with: .color(col))
            }
            if let w = hand.joints[0] {
                c.draw(Text(hand.note).font(.system(size: 11, weight: .semibold)).foregroundStyle(.white),
                       at: CGPoint(x: P(w).x, y: P(w).y + 8), anchor: .top)
            }
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(k).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(v).multilineTextAlignment(.trailing)
        }
    }

    private func stats(_ d: TrackDebug) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    Circle().fill(d.face != nil ? Color.green : d.body != nil ? Color.blue : Color.orange).frame(width: 8, height: 8)
                    Text(d.state.isEmpty ? "Starting…" : d.state).font(.system(size: 13, weight: .semibold))
                }
                Toggle("Follow me", isOn: Binding(get: { m.trackMode == .on },
                                                  set: { m.setTracking($0 ? .on : .off) }))
                    .toggleStyle(.switch).controlSize(.small)
                switch tab {
                case .follow: followStats(d)
                case .hands: handStats(d)
                default: horizonStats(d)
                }
                Button("Open log") {
                    NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser
                        .appendingPathComponent("Library/Logs/Pocket3Bar.log"))
                }.controlSize(.small)
            }
            .font(.system(size: 11, design: .monospaced))
            .padding(14)
        }
    }

    @ViewBuilder private func followStats(_ d: TrackDebug) -> some View {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Face").font(.system(size: 11, weight: .semibold))
                    row("faces found", d.faces.isEmpty ? "none" : d.faces.map { String(format: "%.0f%%", $0.1 * 100) }.joined(separator: ", "))
                    row("off target x", d.ex.map { String(format: "%+.2f", $0) } ?? "–")
                    row("off target y", d.ey.map { String(format: "%+.2f", $0) } ?? "–")
                    row("speed sent", String(format: "pan %.1f°/s  tilt %.1f°/s", d.vpan, d.vtilt))
                    row("you're moving", {
                        let x = abs(d.yourPan) < 3 ? nil : String(format: "%.0f°/s %@", abs(d.yourPan), (d.yourPan > 0) == (m.tracker.panDirection > 0) ? "right" : "left")
                        let y = abs(d.yourTilt) < 3 ? nil : String(format: "%.0f°/s %@", abs(d.yourTilt), d.yourTilt > 0 ? "up" : "down")
                        return [x, y].compactMap { $0 }.joined(separator: ", ").isEmpty ? "still" : [x, y].compactMap { $0 }.joined(separator: ", ")
                    }())
                    row("looks", String(format: "%.0f a second, %.0f ms each", d.looks, d.faceMs))
                    if let b = d.bodyMs { row("body look", String(format: "%.0f ms, %d found", b, d.bodies.count)) }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Camera").font(.system(size: 11, weight: .semibold))
                    row("video", String(format: "%.0f × %.0f", d.frameSize.width, d.frameSize.height))
                    row("real picture", String(format: "%.0f × %.0f", d.pictureSize.width, d.pictureSize.height))
                    row("view", d.span)
                    row("pan direction", d.mirrored ? "flipped" : "normal")
                }
                Text("Green box: the face it follows. Grey: other faces. Yellow cross: where it puts your eyes; inside the dashed yellow box it doesn't move. Blue: bodies. Click the picture to point the camera there.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func handStats(_ d: TrackDebug) -> some View {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Hand gesture").font(.system(size: 11, weight: .semibold))
                    row("gestures", d.gestures ? "on" : "off (Settings)")
                    row("hands found", d.hands.isEmpty ? "none" : "\(d.hands.count)")
                    ForEach(Array(d.hands.enumerated()), id: \.offset) { _, h in
                        Text("• " + h.note).foregroundStyle(h.ok ? .green : .orange)
                    }
                    ProgressView(value: min(d.palmHeld, d.palmNeeded), total: d.palmNeeded)
                        .controlSize(.small)
                    if let ms = d.handMs { row("hand look", String(format: "%.0f ms, 4 a second", ms)) }
                    Text("Hold a hand clear of your face, still: open hand (1.5 s) turns Follow me on or off; index finger up (1 s) zooms in, a raised fist zooms out; pointing sideways (0.6 s) turns the camera that way. Thumbs up or down and the peace sign are left alone: macOS uses them for reactions. Green hand: a sign; orange: seen, but not counted (the note says why). Outside this window it's watched only while the camera is on anyway: in a call, with Follow me, or with the preview.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
    }

    @ViewBuilder private func horizonStats(_ d: TrackDebug) -> some View {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Level").font(.system(size: 11, weight: .semibold))
                    Toggle("Thirds grid", isOn: $grid).toggleStyle(.switch).controlSize(.mini)
                    row("picture tilt", d.lean.map { abs($0) < 0.5 ? "level" :
                        String(format: "%.1f° %@", abs($0), $0 > 0 ? "up to the right" : "down to the right") } ?? "can't tell")
                    row("vertical edges", d.leanCount > 0 ? "\(d.leanCount) agree" : "too few")
                    row("Vision's horizon", d.horizon.map { String(format: "%+.1f°", $0) } ?? "–")
                    if let ms = d.edgeMs { row("edge look", String(format: "%.0f ms, 2 a second", ms)) }
                    row("horizon setting", m.state.map { "\(Int($0.roll))° (level: \(m.levelRoll)°)" } ?? "–")
                    Button(m.levelling ?? "Find the horizon") { m.findHorizon() }
                        .disabled(m.levelling != nil || m.state == nil).controlSize(.small)
                    HStack(spacing: 6) {
                        Button("Re-centre") { m.recentre() }
                        Button("Reset to 0°") {
                            m.levelRoll = 0
                            m.rollDraft = 0; m.letGo(zoom: false); m.post("api/roll", ["roll": 0])
                        }
                        Button("Use this as level") { if let r = m.state?.roll { m.useAsLevel(Int(r)) } }
                            .disabled(m.state.map { Int($0.roll) == m.levelRoll } ?? true)
                    }.controlSize(.small).disabled(m.levelling != nil)
                    if let r = m.levelResult {
                        Text(r).foregroundStyle(.green).fixedSize(horizontal: false, vertical: true)
                    }
                    Text("Magenta lines are the vertical edges it found (door frames, furniture, corners). The dashed magenta line is their average: the room's real vertical. The white line is straight up in the picture. If the two overlap, the picture is level; the gap between them is how far it's turned. Only vertical edges are used: horizontal ones (ceiling beams, shelves, the bed) slant with perspective wherever the camera points, so judging by them misleads. Cyan: Vision's own horizon guess, for comparison. Find the horizon zooms out, looks ahead and a little either side with the camera level, and straightens the horizon until it's within half a degree. Re-centre points straight ahead and goes back to that setting; Reset to 0° forgets it; Use this as level keeps the current setting instead (also by right-clicking Tilt horizon in the menu).")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
    }
}

// MARK: - Room view: a scan of the room, as a lines map and in 3D

/// One look from "Scan the room": the whole frame (small), its straight edges, and where the
/// camera pointed (degrees).
/// One picture of a room scan: where the camera pointed, the 16:9 picture, its straight edges,
/// and tan of half the picture's width (how wide it sees).
struct ScanStop { let pan: Double; let tilt: Double; let image: CGImage; let edges: [Edge]; let half: Double }

/// The points of the 3D view, packed x y z (metres, y up, -z ahead at pan 0 of the scan's middle)
/// and r g b.
struct RoomCloud {
    let id = UUID()
    var xyz: [Float] = [], rgb: [Float] = []
    var view: [UInt8] = []     // which view each point came from
    var ceil: [Bool] = []      // per point: the ceiling (shown or hidden as a whole)
    var wallDir: [UInt8] = []  // per point: which way its surface faces from above, 0–179°, 255 if not upright
    var vlines: [(SIMD3<Float>, SIMD3<Float>)] = []  // the vertical straight edges (corners, door frames), ends in the room
    var top: Float = 0         // the room's outline: how high it goes (y of its top)
    var lines: [(SIMD3<Float>, SIMD3<Float>)] = []   // the straight edges that aren't vertical, ends in the room
    var box: [SIMD2<Float>] = []   // the room's outline from above (x, z), when one was found
    var edgeXYZ: [Float] = [], edgeRGB: [Float] = []
    var note = ""
    var floor: Float = 0   // how far below the camera the floor is (metres), 0 if not seen
    var mid: Double = 0    // the pan that is straight ahead (-z) in the room's coordinates
    var viewTilt: [Float] = []   // per view: how far up it looked (degrees)
    /// The roof: flat planes running along one of the box's axes. Along the other axis `t`, each
    /// is y = h + k·t, and the roof is the lowest of them (one slope, or two meeting at a ridge).
    struct Roof {
        let c: Float, s: Float, axis: Int, planes: [(k: Float, h: Float)]
        func t(_ x: Float, _ z: Float) -> Float { axis == 0 ? x * c + z * s : -x * s + z * c }
        func y(_ x: Float, _ z: Float) -> Float { let t = t(x, z); return planes.map { $0.h + $0.k * t }.min()! }
        /// Where along `t` the two planes meet, if there are two.
        var ridge: Float? { planes.count == 2 ? (planes[1].h - planes[0].h) / (planes[0].k - planes[1].k) : nil }
    }
    var roof: Roof? = nil
    var bottom: Float = 0  // y of the outline's floor
    /// A place where a wall steps back (a door niche): on which side of the box, from where to
    /// where along it, and how deep.
    struct Notch { let side: Int, from: Float, to: Float, depth: Float }
    var notches: [Notch] = []
    var outline: [SIMD2<Float>] = []        // the box with its recesses, from above (x, z), in order
    var floorRects: [[SIMD2<Float>]] = []   // the floor: the box, then one per recess
    /// A wall or a piece of floor, with the pictures painted onto it. Corners in order: the
    /// image's top left, top right, bottom right, bottom left.
    /// `shape`: the part of that rectangle that's really there (a wall under a sloping roof),
    /// corners in order round it. `ceiling`: shown with the ceiling.
    struct Surface { let corners: [SIMD3<Float>], inward: SIMD3<Float>, image: CGImage?, shape: [SIMD3<Float>], ceiling: Bool }
    var surfaces: [Surface] = []
    var count: Int { xyz.count / 3 }
    var edgeCount: Int { edgeXYZ.count / 3 }
    /// Drop what's far beyond the room, like the corridor seen through a door: the depth
    /// model makes that run off for metres. The room ends a bit past where most points are.
    mutating func trimFar() { var none: [Bool]? = nil; trimFar(&none) }
    mutating func trimFar(_ wallish: inout [Bool]?) {
        func r(_ a: [Float], _ i: Int) -> Float { (a[i] * a[i] + a[i + 2] * a[i + 2]).squareRoot() }
        let rs = stride(from: 0, to: xyz.count, by: 3).map { r(xyz, $0) }.sorted()
        guard rs.count > 100 else { return }
        let cap = rs[rs.count * 95 / 100] * 1.3
        func keep(_ a: inout [Float], _ c: inout [Float]) {
            var a2: [Float] = [], c2: [Float] = []
            a2.reserveCapacity(a.count); c2.reserveCapacity(c.count)
            for i in stride(from: 0, to: a.count, by: 3) where r(a, i) <= cap {
                a2 += a[i..<(i + 3)]; c2 += c[i..<(i + 3)]
            }
            a = a2; c = c2
        }
        if view.count == count {
            view = stride(from: 0, to: xyz.count, by: 3).compactMap { r(xyz, $0) <= cap ? view[$0 / 3] : nil }
        }
        if ceil.count == count {
            ceil = stride(from: 0, to: xyz.count, by: 3).compactMap { r(xyz, $0) <= cap ? ceil[$0 / 3] : nil }
        }
        if wallDir.count == count {
            wallDir = stride(from: 0, to: xyz.count, by: 3).compactMap { r(xyz, $0) <= cap ? wallDir[$0 / 3] : nil }
        }
        if let w = wallish, w.count == count {
            wallish = stride(from: 0, to: xyz.count, by: 3).compactMap { r(xyz, $0) <= cap ? w[$0 / 3] : nil }
        }
        keep(&xyz, &rgb); keep(&edgeXYZ, &edgeRGB)
    }
    mutating func trimFar(wallish w: inout [Bool]) {
        var o: [Bool]? = w
        trimFar(&o)
        w = o ?? []
    }
}

extension RoomCloud {
    /// The way the camera looks at (pan, tilt), through the spot (u, v) of its 16:9 picture
    /// (0–1, top-left origin), in the room's coordinates: the camera is at 0, y is up.
    func direction(pan: Double, tilt: Double, zoom: Double, half T: Double, u: Double = 0.5, v: Double = 0.5,
                   sign: Double = 1) -> SIMD3<Float> {
        let z = max(1, zoom)
        let x = (u - 0.5) * 2 * T / z * sign, up = -(v - 0.5) * 2 * T * 9 / 16 / z
        let yaw = (pan - mid) * .pi / 180, pitch = tilt * .pi / 180
        let cp = cos(pitch), sp = sin(pitch), c = cos(yaw), s = sin(yaw)
        let y1 = up * cp + sp, z1 = up * sp - cp
        return simd_normalize(SIMD3<Float>(Float(x * c - z1 * s), Float(y1), Float(x * s + z1 * c)))
    }
    /// How far a line from the camera goes (along the unit direction d) before it meets the
    /// floor, a wall or the roof. 8 m if nothing.
    func reach(_ d: SIMD3<Float>) -> Float {
        var t: Float = 8
        if d.y < -1e-3, bottom < 0 { t = min(t, bottom / d.y) }
        let n = outline.count
        if n >= 3 {
            for i in 0..<n {
                let a = outline[i], b = outline[(i + 1) % n], e = b - a
                let den = d.x * e.y - d.z * e.x
                guard abs(den) > 1e-6 else { continue }
                // camera + t·d = a + w·e, in (x, z)
                let tt = (a.x * e.y - a.y * e.x) / den, w = (a.x * d.z - a.y * d.x) / den
                if tt > 0, w >= 0, w <= 1 { t = min(t, tt) }
            }
        }
        if d.y > 1e-3 {
            // The roof slopes: a few steps settle where the line meets it.
            var tr: Float = 8
            for _ in 0..<4 {
                let p = d * tr
                let h = roof.map { max(0.3, $0.y(p.x, p.z)) } ?? (top > 0 ? top : 2)
                tr = h / d.y
            }
            t = min(t, tr)
        }
        return max(0.1, t)
    }
}

final class Room: ObservableObject {
    @Published var stops: [ScanStop] = Depth.loadLast()
    @Published var cloud: RoomCloud?
    @Published var status: String?
    @Published var busy = false
    @Published var scanning = false
    // Live, while the 3D view is open: where the camera points (the spot it looks at) and
    // where the person it sees is (from the size of their face), in the room's coordinates.
    @Published var aim: SIMD3<Float>?
    @Published var person: SIMD3<Float>?
    @Published var personNote: String?
    /// Out of sight: `person` is where they were last seen, drawn faded.
    @Published var personLost = false
    @Published var show3D = false
    @Published var showCeiling = false
}

/// The camera's view across the whole frame's width: about 79°, from how well neighbouring
/// room-scan pictures line up (the best-matching pairs agree within a degree; an earlier
/// estimate from one 10° pan gave 72°).
enum Lens {
    static let halfWidth = tan(39.5 * Double.pi / 180)
    /// tan of half the 16:9 picture's width and height at 1×. In portrait video the picture is
    /// the frame's full width; in landscape the frame is the picture (assumed: its long side
    /// sees as far as the portrait frame's long side).
    static func picture(portrait: Bool) -> (x: Double, y: Double) {
        let x = portrait ? halfWidth : halfWidth * 16 / 9
        return (x, x * 9 / 16)
    }
}

/// MoGe-2 (ViT-S, Microsoft, MIT licence; a Core ML build of it): the distance to each pixel in
/// metres. Not shipped with the app; downloaded once (36 MB) when the 3D view is first built,
/// and only used then. Depth Anything only said how near things are within each picture, and
/// stitching those together kept collapsing into a blob; MoGe's metres mostly agree already.
enum Depth {
    static let name = "moge_vits_normal_int8"
    static var dir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Pocket3Bar/models")
    }
    static var compiled: URL { dir.appendingPathComponent(name + ".mlmodelc") }
    static var ready: Bool { FileManager.default.fileExists(atPath: compiled.appendingPathComponent("coremldata.bin").path) }
    struct Failure: LocalizedError { let errorDescription: String? }

    @MainActor static func install(_ say: @escaping (String) -> Void) async throws {
        if ready { return }
        let fm = FileManager.default
        let pkg = dir.appendingPathComponent(name + ".mlpackage")
        // One fixed version of the files, and they must be exactly the ones checked here.
        let base = URL(string: "https://huggingface.co/ebowwa/moge-2-vits-normal-coreml/resolve/e01dfc7e5148e57fbad3b72fee832f8e9d6fdbda/\(name).mlpackage/")!
        let files: [(String, String?)] = [
            ("Manifest.json", nil),
            ("Data/com.apple.CoreML/model.mlmodel", "9a117c8978535ea9d9d02d1aa8031cc85b1d5f0e3acb75ee59eb416023bfd937"),
            ("Data/com.apple.CoreML/weights/weight.bin", "b3a01f24323632b5a4e6d41dfefadb69cad505efeb399c736ca0e8c0817cde2b")]
        for (i, (f, sum)) in files.enumerated() {
            say("Downloading the depth model, once (\(i + 1) of \(files.count))…")
            let (tmp, resp) = try await URLSession.shared.download(from: base.appendingPathComponent(f))
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
                throw Failure(errorDescription: "the depth model didn't download (\((resp as? HTTPURLResponse)?.statusCode ?? 0)).")
            }
            if let sum {
                let got = SHA256.hash(data: try Data(contentsOf: tmp, options: .mappedIfSafe)).map { String(format: "%02x", $0) }.joined()
                guard got == sum else { try? fm.removeItem(at: tmp); throw Failure(errorDescription: "the depth model that came down isn't the expected one.") }
            }
            let dst = pkg.appendingPathComponent(f)
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: dst)
            try fm.moveItem(at: tmp, to: dst)
        }
        say("Preparing the depth model…")
        let c = try await MLModel.compileModel(at: pkg)
        try? fm.removeItem(at: compiled)
        try fm.moveItem(at: c, to: compiled)
        try? fm.removeItem(at: pkg)
        try? fm.removeItem(at: dir.appendingPathComponent("DepthAnythingV2SmallF16P6.mlmodelc"))   // the old one
        debugLog("depth model installed in \(dir.path)")
    }

    /// One view's depth: 1 / metres straight ahead (0 where the model isn't sure) on a w × h
    /// grid, and where the picture sits in it. The model takes a 3:2 picture, so the middle 3:2
    /// of the frame goes in: `rect` runs past the grid's sides, and the strips left and right
    /// have no depth (the neighbouring views cover them).
    struct Map {
        var d: [Float], w: Int, h: Int, rect: CGRect
        var flat: [Bool] = []    // a level surface (floor, desk, bed, ceiling), from the model's normals
        var edgeOn: [Bool] = []  // a surface seen almost side-on: its depth smears out along the view
        var facesDown: [Bool] = []   // a surface facing down: the ceiling (sloping here) and beams' undersides
        /// An upright surface: which way it faces, seen from above, in degrees 0–179 (it doesn't
        /// say which side) with the view's own pan taken out; 255 if not upright.
        var wallDir: [UInt8] = []
        /// At (u, v), 0–1 across the picture, top-left origin.
        func at(_ u: Double, _ v: Double) -> Float? {
            let x = Int(rect.minX + u * rect.width), y = Int(rect.minY + v * rect.height)
            guard x >= 0, y >= 0, x < w, y < h, d[y * w + x] > 0 else { return nil }
            return d[y * w + x]
        }
        /// Whether the surface at (u, v) is level (floor, desk top, ceiling).
        func isFlat(_ u: Double, _ v: Double) -> Bool {
            let x = Int(rect.minX + u * rect.width), y = Int(rect.minY + v * rect.height)
            return x >= 0 && y >= 0 && x < w && y < h && flat.count == w * h && flat[y * w + x]
        }
    }

    /// `T`: the lens's tan(half the width) for this picture. MoGe gives points up to a shift
    /// along the view; with the lens known, the shift that makes them line up with their pixels
    /// has a closed form. Then its own scale makes them metres.
    static func map(_ model: MLModel, _ img: CGImage, _ T: Double, pitch: Double) -> Map? {
        let W = 768, H = 512
        let cw = Double(img.height) * 1.5, x0 = (Double(img.width) - cw) / 2, k = Double(W) / cw
        var px = [UInt8](repeating: 0, count: W * H * 4)
        guard let ctx = CGContext(data: &px, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let input = try? MLMultiArray(shape: [1, 3, NSNumber(value: H), NSNumber(value: W)], dataType: .float32)
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: -x0 * k, y: 0, width: Double(img.width) * k, height: Double(H)))
        let ip = input.dataPointer.assumingMemoryBound(to: Float.self)
        for i in 0..<(W * H) { for c in 0..<3 { ip[c * W * H + i] = Float(px[i * 4 + c]) / 255 } }
        guard let out = try? model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["image": input])),
              let pts = out.featureValue(for: "points")?.multiArrayValue, let mk = out.featureValue(for: "mask")?.multiArrayValue,
              let ms = out.featureValue(for: "metric_scale")?.multiArrayValue, pts.dataType == .float16,
              let nm = out.featureValue(for: "normal")?.multiArrayValue, nm.dataType == .float16
        else { return nil }
        // The arrays' rows are padded: index them by their strides.
        let P = pts.dataPointer.assumingMemoryBound(to: Float16.self), M = mk.dataPointer.assumingMemoryBound(to: Float16.self)
        let ps = pts.strides.map(\.intValue), mst = mk.strides.map(\.intValue)
        let scale = Double(ms.dataType == .float16 ? Float(ms.dataPointer.assumingMemoryBound(to: Float16.self)[0]) : ms[0].floatValue)
        let ty = T * Double(img.height) / Double(img.width)
        func xn(_ x: Int) -> Double { ((x0 + (Double(x) + 0.5) / k) / Double(img.width) - 0.5) * 2 * T }
        func yn(_ y: Int) -> Double { ((Double(y) + 0.5) / Double(H) - 0.5) * 2 * ty }
        func pt(_ x: Int, _ y: Int, _ c: Int) -> Double { Double(P[y * ps[1] + x * ps[2] + c * ps[3]]) }
        func ok(_ x: Int, _ y: Int) -> Bool { M[y * mst[1] + x * mst[2]] > 0.5 }
        var num = 0.0, den = 0.0
        for y in stride(from: 0, to: H, by: 4) { for x in stride(from: 0, to: W, by: 4) where ok(x, y) {
            let a = xn(x), b = yn(y), z = pt(x, y, 2)
            num += a * (pt(x, y, 0) - a * z) + b * (pt(x, y, 1) - b * z); den += a * a + b * b
        } }
        guard den > 0, scale > 0 else { return nil }
        let t = num / den
        var d = [Float](repeating: 0, count: W * H), flat = [Bool](repeating: false, count: W * H), edgeOn = flat, down = flat
        var dir = [UInt8](repeating: 255, count: W * H)
        // Normals are x right, y down, z ahead of the camera; up in the room is −y tipped by the tilt.
        let N = nm.dataPointer.assumingMemoryBound(to: Float16.self), ns = nm.strides.map(\.intValue)
        let cp = Float(cos(pitch)), sp = Float(sin(pitch))
        for y in 0..<H { for x in 0..<W where ok(x, y) {
            let z = (pt(x, y, 2) + t) * scale
            if z > 0.05 { d[y * W + x] = Float(1 / z) }
            let o = y * ns[1] + x * ns[2]
            let nx = Float(N[o]), ny = Float(N[o + ns[3]]), nz = Float(N[o + 2 * ns[3]])
            let up = -cp * ny + sp * nz
            flat[y * W + x] = abs(up) > 0.9
            down[y * W + x] = up < -0.5
            if abs(up) < 0.3 {
                // Ahead (x right, z back) after the tilt, as `ray` does it.
                let z1 = -ny * sp - nz * cp
                var deg = atan2(z1, nx) * 180 / .pi
                if deg < 0 { deg += 180 }
                dir[y * W + x] = UInt8(min(179, Int(deg)))
            }
            let a = Float(xn(x)), b = Float(yn(y))
            edgeOn[y * W + x] = abs(nx * a + ny * b + nz) < 0.2 * (a * a + b * b + 1).squareRoot() * (nx * nx + ny * ny + nz * nz).squareRoot()
        } }
        var m = Map(d: d, w: W, h: H, rect: CGRect(x: -x0 * k, y: 0, width: Double(img.width) * k, height: Double(H)))
        m.flat = flat; m.edgeOn = edgeOn; m.facesDown = down; m.wallDir = dir
        return m
    }

    /// The last scan, as saved by `save`, so the 3D can be rebuilt without scanning again.
    static func loadLast() -> [ScanStop] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: scanDir, includingPropertiesForKeys: nil) else { return [] }
        return files.filter { $0.pathExtension == "json" }.compactMap { url -> ScanStop? in
            guard let d = try? Data(contentsOf: url),
                  let m = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let pan = m["pan"] as? Double, let tilt = m["tilt"] as? Double,
                  let src = CGImageSourceCreateWithURL(url.deletingPathExtension().appendingPathExtension("jpg") as CFURL, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
                  // A copy in memory: the file is replaced when the 3D is built again.
                  let ctx = CGContext(data: nil, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { return nil }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
            guard let copy = ctx.makeImage() else { return nil }
            let edges = (m["edges"] as? [[Double]] ?? []).filter { $0.count == 5 }.map {
                Edge(a: CGPoint(x: $0[0], y: $0[1]), b: CGPoint(x: $0[2], y: $0[3]), vertical: $0[4] > 0)
            }
            // How wide it sees is the lens's current figure, not what was known at the scan.
            let half = Lens.picture(portrait: m["portrait"] as? Bool ?? true).x
            return ScanStop(pan: pan, tilt: tilt, image: copy, edges: edges, half: half)
        }.sorted { $0.pan < $1.pan }
    }

    /// Solves M x = r (n × n, row-major) by Gaussian elimination; nil if it's singular.
    static func solve(_ M: [Double], _ r: [Double], _ n: Int) -> [Double]? {
        var a = M, b = r
        for c in 0..<n {
            guard let p = (c..<n).max(by: { abs(a[$0 * n + c]) < abs(a[$1 * n + c]) }), abs(a[p * n + c]) > 1e-12 else { return nil }
            if p != c { for j in 0..<n { a.swapAt(p * n + j, c * n + j) }; b.swapAt(p, c) }
            for i in (c + 1)..<n {
                let f = a[i * n + c] / a[c * n + c]
                guard f != 0 else { continue }
                for j in c..<n { a[i * n + j] -= f * a[c * n + j] }
                b[i] -= f * b[c]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for i in stride(from: n - 1, through: 0, by: -1) {
            var s = b[i]
            for j in (i + 1)..<n { s -= a[i * n + j] * x[j] }
            x[i] = s / a[i * n + i]
        }
        return x
    }

    /// The last scan's pictures and depth maps, kept for checking what the model saw.
    static var scanDir: URL { dir.deletingLastPathComponent().appendingPathComponent("last-scan") }
    static func save(_ s: ScanStop, _ m: Map) {
        let fm = FileManager.default
        try? fm.createDirectory(at: scanDir, withIntermediateDirectories: true)
        let name = fileName(s)
        func write(_ img: CGImage, _ file: String, _ type: CFString) {
            let url = scanDir.appendingPathComponent(file) as CFURL
            guard let d = CGImageDestinationCreateWithURL(url, type, 1, nil) else { return }
            CGImageDestinationAddImage(d, img, nil); CGImageDestinationFinalize(d)
        }
        write(s.image, "view\(name).jpg", "public.jpeg" as CFString)
        let meta: [String: Any] = ["pan": s.pan, "tilt": s.tilt, "portrait": s.half == Lens.picture(portrait: true).x,
                                   "edges": s.edges.map { [$0.a.x, $0.a.y, $0.b.x, $0.b.y, $0.vertical ? 1 : 0] }]
        if let j = try? JSONSerialization.data(withJSONObject: meta) {
            try? j.write(to: scanDir.appendingPathComponent("view\(name).json"))
        }
        // Depth of the picture's part of the map: white = near.
        let x0 = max(0, Int(m.rect.minX.rounded(.up))), y0 = max(0, Int(m.rect.minY.rounded(.up)))
        let w = min(m.w, Int(m.rect.maxX)) - x0, h = min(m.h, Int(m.rect.maxY)) - y0
        guard w > 0, h > 0 else { return }
        let valid = m.d.filter { $0 > 0 }
        let lo = valid.min() ?? 0, hi = max((valid.max() ?? 1), lo + 1e-6)
        var px = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w { px[y * w + x] = UInt8(max(0, min(255, (m.d[(y0 + y) * m.w + x0 + x] - lo) / (hi - lo) * 255))) } }
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0), let img = ctx.makeImage() else { return }
        write(img, "depth\(name).png", "public.png" as CFString)
        debugLog(String(format: "room 3D: view %.0f°/%.0f° %.2f…%.2f m", s.pan, s.tilt, 1 / hi, 1 / lo))
    }

    /// The views' pixels as points in one room. The camera only turns (it doesn't move), so
    /// each pixel is a direction; the model's nearness gives the distance along it. Its
    /// nearness is relative to each picture, so each view is scaled to match its neighbour
    /// where they see the same directions. Each point comes from the view that looked most
    /// directly at it.
    /// The gimbal's reported pan can be a degree or so off at a stop, which shows as things
    /// doubled where two pictures meet. Line each picture up with its neighbour (the turn
    /// that makes them match best, within ±3° of the reported one), outwards from the middle.
    static func alignPans(_ all: [ScanStop]) -> [ScanStop] {
        // Each ring on its own: neighbours are the ones next to it at the same tilt.
        let rows = Dictionary(grouping: all) { Int(($0.tilt / 10).rounded()) }
        guard rows.count == 1 else {
            return rows.keys.sorted(by: >).flatMap { alignPans(rows[$0]!) }
        }
        let stops = all.sorted { $0.pan < $1.pan }
        guard stops.count > 1, let T = stops.first?.half else { return stops }
        let W = 320, H = 180, asp = Double(H) / Double(W)
        let grays: [[Float]] = stops.map { s in
            var px = [UInt8](repeating: 0, count: W * H)
            if let c = CGContext(data: &px, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W,
                                 space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) {
                c.interpolationQuality = .high
                c.draw(s.image, in: CGRect(x: 0, y: 0, width: W, height: H))
            }
            return px.map(Float.init)
        }
        func match(_ a: Int, _ b: Int, _ turn: Double) -> Double {
            let d = turn * .pi / 180, cd = cos(d), sd = sin(d), ga = grays[a], gb = grays[b]
            var n: Float = 0, sx: Float = 0, sy: Float = 0, sxx: Float = 0, syy: Float = 0, sxy: Float = 0
            for py in stride(from: 4, to: H - 4, by: 3) {
                for px in stride(from: 4, to: W - 4, by: 3) {
                    let rx = (Double(px) / Double(W) - 0.5) * 2 * T, ry = -(Double(py) / Double(H) - 0.5) * 2 * T * asp
                    let bx = rx * cd - sd, bz = rx * sd + cd
                    guard bz > 0.1 else { continue }
                    let x = ((bx / bz) / (2 * T) + 0.5) * Double(W), y = (0.5 - (ry / bz) / (2 * T * asp)) * Double(H)
                    guard x >= 0, y >= 0, x < Double(W - 1), y < Double(H - 1) else { continue }
                    let x0 = Int(x), y0 = Int(y), fx = Float(x - Double(x0)), fy = Float(y - Double(y0))
                    let v = (gb[y0 * W + x0] * (1 - fx) + gb[y0 * W + x0 + 1] * fx) * (1 - fy)
                          + (gb[(y0 + 1) * W + x0] * (1 - fx) + gb[(y0 + 1) * W + x0 + 1] * fx) * fy
                    let u = ga[py * W + px]
                    n += 1; sx += u; sy += v; sxx += u * u; syy += v * v; sxy += u * v
                }
            }
            guard n > 200 else { return -1 }
            let cov = sxy / n - sx / n * sy / n, va = sxx / n - sx / n * sx / n, vb = syy / n - sy / n * sy / n
            return Double(cov / max(1e-6, (va * vb).squareRoot()))
        }
        // The turn from picture i-1 to i, where the pictures say so clearly.
        var turns = (1..<stops.count).map { stops[$0].pan - stops[$0 - 1].pan }
        var notes: [String] = []
        for i in 1..<stops.count {
            let reported = turns[i - 1]
            var best = (turn: reported, m: match(i - 1, i, reported))
            for t in stride(from: reported - 3, through: reported + 3, by: 0.1) {
                let m = match(i - 1, i, t)
                if m > best.m { best = (t, m) }
            }
            let clear = best.m > 0.6 && abs(best.turn - reported) < 2.9   // not stuck at the edge of the search
            if clear { turns[i - 1] = best.turn }
            notes.append(String(format: "%.0f°%@%+.1f (%.2f)", stops[i].pan, clear ? "" : " kept ", best.turn - reported, best.m))
        }
        let mid = stops.count / 2
        var pans = stops.map(\.pan)
        for i in stride(from: mid + 1, to: stops.count, by: 1) { pans[i] = pans[i - 1] + turns[i - 1] }
        for i in stride(from: mid - 1, through: 0, by: -1) { pans[i] = pans[i + 1] - turns[i] }
        debugLog("room 3D: lined up " + notes.joined(separator: ", "))
        return stops.indices.map { i in
            let s = stops[i]
            return ScanStop(pan: pans[i], tilt: s.tilt, image: s.image, edges: s.edges, half: s.half)
        }
    }

    /// Files of one view: pan, and the tilt when it isn't level (the lower ring).
    static func fileName(_ s: ScanStop) -> String {
        String(format: "%+04.0f", s.pan) + (abs(s.tilt) > 3 ? String(format: "t%+03.0f", s.tilt) : "")
    }

    static func build(_ given: [ScanStop], progress: @escaping @Sendable (String) -> Void = { _ in }) throws -> RoomCloud {
        let stops = alignPans(given)
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .all
        let model = try MLModel(contentsOf: compiled, configuration: cfg)
        guard let T = stops.first?.half else { throw Failure(errorDescription: "no pictures to build from.") }
        let mid = stops.map(\.pan).reduce(0, +) / Double(stops.count)
        struct View {
            let s: ScanStop, map: Map, rgb: [UInt8], aspect: Double, yaw: Double, pitch: Double
            let person: Mask?
            var k: Float = 1   // this view's correction: its 1/metres × k
            var fwd = SIMD3<Double>(0, 0, -1)
            func isPerson(_ u: Double, _ y: Double) -> Bool { person?.at(u, y) ?? false }
            func inv(_ u: Double, _ y: Double) -> Float? { map.at(u, y).map { $0 * k } }
        }
        var views: [View] = []
        // The last scan's files are replaced afterwards, not before: they may be what's being rebuilt.
        let old = (try? FileManager.default.contentsOfDirectory(at: scanDir, includingPropertiesForKeys: nil)) ?? []
        var kept = Set<String>()
        for (i, s) in stops.enumerated() {
            progress(String(format: "Depth of each picture: %d of %d (looking %.0f°, %@)…", i + 1, stops.count, s.pan,
                            s.tilt > 3 ? "up" : s.tilt < -3 ? "down" : "level"))
            let name = fileName(s)
            kept.formUnion(["view\(name).jpg", "view\(name).json", "depth\(name).png"])
            guard let m = map(model, s.image, s.half, pitch: s.tilt * .pi / 180) else { continue }
            save(s, m)
            let person = Mask(person: s.image)
            let w = s.image.width, h = s.image.height
            var rgb = [UInt8](repeating: 0, count: w * h * 4)
            if let c = CGContext(data: &rgb, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                 space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
                c.draw(s.image, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            var v = View(s: s, map: m, rgb: rgb, aspect: Double(h) / Double(w), yaw: (s.pan - mid) * .pi / 180,
                         pitch: s.tilt * .pi / 180, person: person)
            let cp = cos(v.pitch), sp = sin(v.pitch)
            v.fwd = SIMD3(cp * sin(v.yaw), sp, -cp * cos(v.yaw))
            views.append(v)
        }
        for f in old where !kept.contains(f.lastPathComponent) { try? FileManager.default.removeItem(at: f) }
        guard !views.isEmpty else { throw Failure(errorDescription: "the depth model gave nothing back.") }

        // Direction of (u, v) in a view, in the room (1 ahead of that view), and back again.
        // Tilt first (up is +), then pan (+ turns right).
        func ray(_ v: View, _ u: Double, _ y: Double) -> SIMD3<Double> {
            let x = (u - 0.5) * 2 * T, up = -(y - 0.5) * 2 * T * v.aspect
            let cp = cos(v.pitch), sp = sin(v.pitch), c = cos(v.yaw), s = sin(v.yaw)
            let y1 = up * cp + sp, z1 = up * sp - cp
            return SIMD3(x * c - z1 * s, y1, x * s + z1 * c)
        }
        func project(_ v: View, _ r: SIMD3<Double>, margin: Double = 0.03) -> (Double, Double)? {
            let cp = cos(v.pitch), sp = sin(v.pitch), c = cos(v.yaw), s = sin(v.yaw)
            let x = r.x * c + r.z * s, z1 = -r.x * s + r.z * c
            let up = r.y * cp + z1 * sp, z = -r.y * sp + z1 * cp
            guard z < -0.05 else { return nil }
            let u = (x / -z) / (2 * T) + 0.5, y = 0.5 - (up / -z) / (2 * T * v.aspect)
            guard u > margin, u < 1 - margin, y > margin, y < 1 - margin else { return nil }
            return (u, y)
        }
        // MoGe's metres are mostly right, but each picture's can be 10–20% off. One number per
        // view fixes that: where two views see the same thing, how much nearer one says it is
        // (the middle of all those ratios, so people and odd pixels don't count). Then all the
        // views' numbers at once, in logs, each held near 1: so nothing can shrink away, and the
        // room keeps MoGe's size. A point 1 ahead of view k is `f` ahead of view j.
        progress("Matching the overlaps between the \(views.count) pictures, so they agree on size…")
        struct Pair { let k: Int, j: Int, m: Double, n: Int }
        var pairs: [Pair] = []
        for k in views.indices {
            for j in (k + 1)..<views.count where simd_dot(views[k].fwd, views[j].fwd) > 0.3 {
                var logs: [Double] = []
                for gy in stride(from: 0.03, to: 0.97, by: 0.03) {
                    for gx in stride(from: 0.02, to: 0.98, by: 0.015) {
                        let r = ray(views[k], gx, gy)
                        // Not on a person: they move between pictures, so they'd match up wrong.
                        guard !views[k].isPerson(gx, gy), let d = views[k].map.at(gx, gy), let q = project(views[j], r),
                              !views[j].isPerson(q.0, q.1), let dj = views[j].map.at(q.0, q.1) else { continue }
                        logs.append(log(simd_dot(r, views[j].fwd) * Double(dj) / Double(d)))   // log(k_k / k_j) that makes them agree
                    }
                }
                guard logs.count >= 100 else { continue }
                logs.sort()
                pairs.append(Pair(k: k, j: j, m: logs[logs.count / 2], n: logs.count))
            }
        }
        // The floor is one level plane, so every view that sees it must put it at the same height
        // below the camera: that pins each view's scale too. Per view, the heights of its level
        // surfaces (as MoGe says, before any correction).
        let flatYs: [[Double]] = views.map { v in
            var ys: [Double] = []
            let m = v.map
            for gy in stride(from: 0.02, to: 0.98, by: 0.01) { for gx in stride(from: 0.02, to: 0.98, by: 0.01) {
                let x = Int(m.rect.minX + gx * m.rect.width), y = Int(m.rect.minY + gy * m.rect.height)
                guard x >= 0, y >= 0, x < m.w, y < m.h, m.flat[y * m.w + x], !v.isPerson(gx, gy), let d = m.at(gx, gy) else { continue }
                let p = ray(v, gx, gy) / Double(d)
                if p.y < -0.15 { ys.append(-p.y) }
            } }
            return ys.sorted()
        }
        /// The floor: the lowest of the level layers below the camera (the desk top and the bed
        /// are level too, and often bigger in the pictures).
        func floorHeight(_ ys: [Double], least: Int = 200) -> Double? {
            var bins = [Int](repeating: 0, count: 50)
            for y in ys { let b = Int(y / 0.05); if b < bins.count { bins[b] += 1 } }
            let wide = bins.indices.map { b in (max(0, b - 1)...min(bins.count - 1, b + 1)).reduce(0) { $0 + bins[$1] } }
            guard let top = wide.max(), top >= least,
                  let b = wide.indices.last(where: { wide[$0] >= top / 5 && wide[$0] >= wide[max(0, $0 - 1)] && wide[$0] >= wide[min(bins.count - 1, $0 + 1)] })
            else { return nil }
            // The middle of the points around that layer.
            let near = ys.filter { abs($0 - (Double(b) + 0.5) * 0.05) < 0.12 }
            return near.isEmpty ? nil : near[near.count / 2]
        }
        let n = views.count
        var L = [Double](repeating: 0, count: n), w = pairs.map { _ in 1.0 }
        var floorH: Double? = nil
        for pass in 0..<6 {
            var M = [Double](repeating: 0, count: n * n), r = [Double](repeating: 0, count: n)
            for (pi, p) in pairs.enumerated() {
                let c = w[pi]
                M[p.k * n + p.k] += c; M[p.j * n + p.j] += c; M[p.k * n + p.j] -= c; M[p.j * n + p.k] -= c
                r[p.k] += c * p.m; r[p.j] -= c * p.m
            }
            for k in 0..<n { M[k * n + k] += 0.1 }   // held near MoGe's own metres
            // From the second round: each view's floor at the room's floor height. A view's
            // heights are its 1/k, so log k = log(its floor / the floor).
            if pass >= 2, let h = floorH {
                for k in 0..<n {
                    let s = exp(L[k])
                    let own = flatYs[k].filter { abs($0 / s - h) < 0.25 * h }
                    guard own.count >= 40 else { continue }
                    let fk = own[own.count / 2]
                    let c = 2.0 * min(1, Double(own.count) / 300)
                    M[k * n + k] += c; r[k] += c * log(fk / h)
                }
            }
            guard let x = solve(M, r, n) else { break }
            L = x
            // Pairs that still disagree a lot after this (a mirror, someone moving) count less.
            for (pi, p) in pairs.enumerated() { let e = abs(L[p.k] - L[p.j] - p.m); w[pi] = e < 0.1 ? 1 : 0.1 / e }
            // The floor height is read once, from the views matched to each other only, and then
            // kept: read again each round it would creep lower and lower, the room growing with it.
            if pass == 1 {
                // Views disagree on it by up to 30%, so each view that sees the floor gets one
                // vote (its own lowest level layer near the lowest one overall), and the floor is
                // the middle of the votes in logs.
                let all = views.indices.flatMap { k in flatYs[k].map { $0 / exp(L[k]) } }.sorted()
                if let low = floorHeight(all) {
                    let votes = views.indices.compactMap { k -> Double? in
                        let own = flatYs[k].map { $0 / exp(L[k]) }.filter { $0 > 0.7 * low && $0 < 1.1 * low }
                        guard own.count >= 30 else { return nil }
                        return floorHeight(own, least: 30)
                    }
                    if !votes.isEmpty { floorH = exp(votes.map(log).reduce(0, +) / Double(votes.count)) }
                    debugLog("room 3D floor votes " + votes.map { String(format: "%.2f", $0) }.joined(separator: " "))
                }
            }
        }
        for k in 0..<n { views[k].k = Float(exp(max(-0.7, min(0.7, L[k])))) }
        let fit = pairs.map { abs(L[$0.k] - L[$0.j] - $0.m) }
        let floorSpread: Double = {
            guard let h = floorH else { return 0 }
            let per = views.indices.compactMap { k -> Double? in
                let own = flatYs[k].map { $0 / exp(L[k]) }.filter { abs($0 - h) < 0.25 * h }
                return own.count >= 40 ? own[own.count / 2] : nil
            }
            return per.isEmpty ? 0 : (per.map { ($0 - h) * ($0 - h) }.reduce(0, +) / Double(per.count)).squareRoot()
        }()

        // Which view looked most directly at a direction (and has it in its picture), and the
        // next best one, to blend with towards the join.
        func owners(_ r: SIMD3<Double>) -> (Int, Int?) {
            let rn = simd_normalize(r)
            var best: (Int, Double)? = nil, second: (Int, Double)? = nil
            for m in views.indices {
                let d = simd_dot(rn, views[m].fwd)
                guard d > 0.5, project(views[m], r, margin: 0.01) != nil else { continue }
                if best == nil || d > best!.1 { second = best; best = (m, d) }
                else if second == nil || d > second!.1 { second = (m, d) }
            }
            return (best?.0 ?? -1, second?.0)
        }
        progress("Joining the pictures into one cloud of points…")
        var out = RoomCloud()
        out.mid = mid
        var plan: [(Float, Float, Int)] = []   // seen from above, wall height only: for checking
        var wallish: [Bool] = []   // per point: above the camera and not a person, so most likely wall
        out.note = views.map { String(format: "%.0f/%.0f°: ×%.2f", $0.s.pan, $0.s.tilt, 1 / $0.k) }.joined(separator: ", ")
            + String(format: "; pairs off by %.0f%% after", 100 * (exp(fit.reduce(0, +) / Double(max(1, fit.count))) - 1))
        for (k, v) in views.enumerated() {
            let m = v.map, w = v.s.image.width, h = v.s.image.height
            let x0 = max(0, Int(m.rect.minX.rounded(.up))), x1 = min(m.w, Int(m.rect.maxX)) - 1
            let y0 = max(0, Int(m.rect.minY.rounded(.up))), y1 = min(m.h, Int(m.rect.maxY)) - 1
            guard x1 > x0 + 2, y1 > y0 + 2 else { continue }
            // Every other pixel: still more points than the screen shows, in a quarter of the time.
            for py in stride(from: y0 + 1, to: y1, by: 2) {
                for px in stride(from: x0 + 1, to: x1, by: 2) {
                    let u = (Double(px) + 0.5 - m.rect.minX) / m.rect.width, y = (Double(py) + 0.5 - m.rect.minY) / m.rect.height
                    let r = ray(v, u, y)
                    let (own, next) = owners(r)
                    guard own == k else { continue }
                    let i = py * m.w + px, d = m.d[i]
                    guard d > 0 else { continue }
                    var inv = v.k * d
                    // Towards the join with the next view, blend in what that view says (half
                    // and half at the join), so neighbouring views meet without a step.
                    if let j = next, let q = project(views[j], r), let dj = views[j].inv(q.0, q.1) {
                        let rn = simd_normalize(r)
                        let tk = acos(min(1, simd_dot(rn, v.fwd))), tj = acos(min(1, simd_dot(rn, views[j].fwd)))
                        let invj = Float(simd_dot(r, views[j].fwd)) * dj
                        let wj = Float(min(0.5, 0.5 * tk / max(1e-6, tj)))
                        inv = inv * (1 - wj) + invj * wj
                    }
                    var p = r * Double(1 / inv)
                    // The floor is flat and its height known: a level pixel near it goes exactly
                    // on it, where its direction meets the floor. (Seen this low and slanting,
                    // the model's depth for the floor is its worst.)
                    if let fh = floorH, m.flat[i], r.y < -0.03, abs(-p.y - fh) < 0.2 * fh, !v.isPerson(u, y) {
                        p = r * (fh / -r.y)
                        guard simd_length(p) < 8 else { continue }
                    } else {
                        // Skip the smear between a near thing and what's behind it, and
                        // surfaces seen side-on (they smear out towards the camera).
                        guard m.d[i + 1] > 0, m.d[i - 1] > 0, m.d[i + m.w] > 0, m.d[i - m.w] > 0, !m.edgeOn[i] else { continue }
                        let gr = max(abs(m.d[i + 1] - m.d[i - 1]), abs(m.d[i + m.w] - m.d[i - m.w]))
                        // Further than ~8 m: noise. Nearer than 40 cm: the monitor's edge, or
                    // something out of focus beside the camera.
                    guard gr < 0.06 * d, inv > 0.12, inv < 2.5 else { continue }
                    }
                    out.xyz += [Float(p.x), Float(p.y), Float(p.z)]
                    out.view.append(UInt8(k))
                    let ceiling = m.facesDown[i] && p.y > 0.2
                    out.ceil.append(ceiling)
                    let wd = m.wallDir[i]
                    out.wallDir.append(wd == 255 ? 255 : UInt8((Int(wd) + Int((v.yaw * 180 / .pi).rounded()) % 180 + 360) % 180))
                    wallish.append(r.y > 0.12 && !m.flat[i] && !ceiling && !v.isPerson(u, y))
                    let ci = (min(h - 1, Int(y * Double(h))) * w + min(w - 1, Int(u * Double(w)))) * 4
                    out.rgb += [Float(v.rgb[ci]) / 255, Float(v.rgb[ci + 1]) / 255, Float(v.rgb[ci + 2]) / 255]
                }
            }
            // The straight edges, on the nearer side of what they divide.
            for e in v.s.edges {
                let n = max(2, Int(hypot(Double(e.b.x - e.a.x) * m.rect.width, Double(e.b.y - e.a.y) * m.rect.height)))
                guard owners(ray(v, Double(e.a.x + e.b.x) / 2, Double(e.a.y + e.b.y) / 2)).0 == k else { continue }
                var along: [SIMD3<Float>] = []
                defer {
                    // Its two ends, each the middle of its last quarter (single pixels are noisy).
                    if along.count >= 8 {
                        let q = along.count / 4
                        let a = along[..<q].reduce(SIMD3<Float>(0, 0, 0), +) / Float(q)
                        let b = along[(along.count - q)...].reduce(SIMD3<Float>(0, 0, 0), +) / Float(q)
                        if e.vertical { out.vlines.append((a, b)) } else { out.lines.append((a, b)) }
                    }
                }
                for t in 0...n {
                    let f = Double(t) / Double(n)
                    let u = Double(e.a.x) + Double(e.b.x - e.a.x) * f, y = Double(e.a.y) + Double(e.b.y - e.a.y) * f
                    var best: Float = -1
                    for dy in -1...1 { for dx in -1...1 {
                        if let d = m.at(u + Double(dx) / m.rect.width, y + Double(dy) / m.rect.height) { best = max(best, d) }
                    } }
                    guard best > 0 else { continue }
                    let inv = v.k * best
                    guard inv > 0.12 else { continue }
                    let q = ray(v, u, y) * Double(1 / inv) * 0.985   // just in front of the surface, so it isn't hidden in it
                    along.append(SIMD3(Float(q.x), Float(q.y), Float(q.z)))
                    out.edgeXYZ += [Float(q.x), Float(q.y), Float(q.z)]
                    out.edgeRGB += e.vertical ? [1, 0.1, 0.9] : [0.1, 0.95, 1]
                }
            }
        }
        out.trimFar(wallish: &wallish)
        // The plan shows the points as they came, before they're put onto the walls.
        for i in stride(from: 0, to: out.xyz.count, by: 3 * 4) where wallish[i / 3] {
            plan.append((out.xyz[i], out.xyz[i + 2], Int(out.view[i / 3])))
        }
        out.viewTilt = views.map { Float($0.s.tilt) }
        progress("Finding the floor, the walls, the recesses and the roof…")
        let layout = squareUp(&out, wallish, floor: floorH.map { Float($0) })
        out.note += "; " + layout
        if let h = floorH {
            out.floor = Float(h)
            out.note += String(format: "; floor %.2f m below the camera (views agree within %.0f cm)", h, floorSpread * 100)
        }
        writePlan(plan, views.count, box: out.outline)

        // The walls and floor as surfaces with the pictures on them. Each spot of a surface
        // takes its colour from the view that looked at it most squarely and actually saw it
        // there (its depth agrees, and it isn't you): so the wall behind you comes from a
        // picture you weren't in. What no view saw takes the surface's usual colour.
        var painted: [String] = []
        func paint(_ p: [SIMD3<Float>], inward: SIMD3<Float>, name: String, shape: [SIMD3<Float>]? = nil) -> RoomCloud.Surface {
            let kind = name.prefix { $0.isLetter }, num = (Int(name.dropFirst(kind.count)) ?? 0) + 1
            progress("Painting the photos onto the \(kind == "roof" ? "ceiling" : kind) \(num)…")
            // The floor is seen at a slant, where the model's depth is at its worst: there a level
            // spot within 50% will do (the desk top is 2.4× nearer than the floor under it).
            let isFloor = inward.y > 0.5, level = abs(inward.y) > 0.5
            let U = p[1] - p[0], V = p[3] - p[0], cm: Float = 0.015
            let W = max(2, min(500, Int(simd_length(U) / cm))), H = max(2, min(500, Int(simd_length(V) / cm)))
            var px = [UInt8](repeating: 255, count: W * H * 4), got = [Bool](repeating: false, count: W * H)
            var samples: [[UInt8]] = [[], [], []], whyNot = [0, 0, 0, 0, 0]
            for iy in 0..<H {
                for ix in 0..<W {
                    let X = p[0] + U * ((Float(ix) + 0.5) / Float(W)) + V * ((Float(iy) + 0.5) / Float(H))
                    let r = SIMD3<Double>(Double(X.x), Double(X.y), Double(X.z)), rn = simd_normalize(r)
                    var pick: (v: Int, d: Double, u: Double, y: Double)? = nil, any = pick, why = 0
                    for (k, v) in views.enumerated() {
                        let d = simd_dot(rn, v.fwd)
                        guard d > 0.45, d > (pick?.d ?? 0), let (u, y) = project(v, r, margin: 0.01) else { continue }
                        guard !v.isPerson(u, y) else { why = max(why, 1); continue }
                        if level, d > (any?.d ?? 0) { any = (k, d, u, y) }
                        guard let inv = v.inv(u, y) else { why = max(why, 2); continue }
                        let off = abs(simd_dot(r, v.fwd) * Double(inv) - 1)
                        if off < 0.5, d > (any?.d ?? 0) { any = (k, d, u, y) }
                        guard off < 0.2 || (isFloor && off < 0.5 && v.map.isFlat(u, y)) else { why = max(why, off < 0.5 ? 4 : 3); continue }
                        pick = (k, d, u, y)
                    }
                    if pick == nil { whyNot[why] += 1 }
                    // Nothing saw the surface itself here: on the floor, then what's on it (the
                    // bed, say), as in a panorama, and on the roof the beams under it; on a
                    // wall, what's nearly where the wall is
                    // (the model bends walls close by). Never a picture with you in it.
                    guard let c = pick ?? any else { continue }
                    let v = views[c.v], w = v.s.image.width, h = v.s.image.height
                    let ci = (min(h - 1, Int(c.y * Double(h))) * w + min(w - 1, Int(c.u * Double(w)))) * 4
                    let o = (iy * W + ix) * 4
                    for ch in 0..<3 { px[o + ch] = v.rgb[ci + ch] }
                    got[iy * W + ix] = true
                    if pick != nil, (iy * W + ix) % 7 == 0 { for ch in 0..<3 { samples[ch].append(v.rgb[ci + ch]) } }
                }
            }
            let usual = samples.map { $0.isEmpty ? UInt8(180) : $0.sorted()[$0.count / 2] }
            for j in 0..<(W * H) where !got[j] { for ch in 0..<3 { px[j * 4 + ch] = usual[ch] } }
            let img = CGContext(data: &px, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
            if let img, let d = CGImageDestinationCreateWithURL(scanDir.appendingPathComponent(name + ".png") as CFURL, UTType.png.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(d, img, nil); CGImageDestinationFinalize(d)
            }
            painted.append(String(format: "%@ %.0f%% seen bare, %.0f%% painted", name, 100 * Float(W * H - whyNot.reduce(0, +)) / Float(W * H),
                                  100 * Float(got.filter { $0 }.count) / Float(W * H)))
            return RoomCloud.Surface(corners: p, inward: inward, image: img, shape: shape ?? p, ceiling: inward.y < -0.5)
        }
        let ol = out.outline
        if ol.count >= 4 {
            let y0 = out.bottom - 0.01
            // As in squareUp: the roof, never under 30 cm above the camera.
            func roofY(_ q: SIMD2<Float>) -> Float { out.roof.map { max(0.3, $0.y(q.x, q.y)) } ?? max(out.top, y0 + 1) }
            // Which way round the outline goes, so each wall knows which side is the room.
            var area: Float = 0
            for k in ol.indices { let a = ol[k], b = ol[(k + 1) % ol.count]; area += a.x * b.y - b.x * a.y }
            for k in ol.indices {
                let a = ol[k], b = ol[(k + 1) % ol.count], d = b - a
                guard simd_length(d) > 0.02 else { continue }
                let n2 = simd_normalize(area > 0 ? SIMD2(-d.y, d.x) : SIMD2(d.y, -d.x))
                let A = a - n2 * 0.02, B = b - n2 * 0.02   // just behind the points on it
                // Its top runs under the roof: up to the ridge and down again if it crosses it.
                var tops = [(A, roofY(A))]
                if let r = out.roof, let m = r.ridge {
                    let ta = r.t(A.x, A.y), tb = r.t(B.x, B.y)
                    if (ta - m) * (tb - m) < 0 { let R = A + (B - A) * ((m - ta) / (tb - ta)); tops.append((R, roofY(R))) }
                }
                tops.append((B, roofY(B)))
                let y1 = tops.map(\.1).max()!
                let shape = [SIMD3(A.x, y0, A.y), SIMD3(B.x, y0, B.y)] + tops.reversed().map { SIMD3($0.0.x, $0.1, $0.0.y) }
                out.surfaces.append(paint([SIMD3(A.x, y1, A.y), SIMD3(B.x, y1, B.y), SIMD3(B.x, y0, B.y), SIMD3(A.x, y0, A.y)],
                                          inward: SIMD3(n2.x, 0, n2.y), name: "wall\(k)", shape: shape))
            }
            for (k, r) in out.floorRects.enumerated() where r.count == 4 {
                out.surfaces.append(paint(r.map { SIMD3($0.x, y0, $0.y) }, inward: SIMD3(0, 1, 0), name: "floor\(k)"))
            }
            // The roof over each piece of floor, in two where the ridge crosses it. Each piece is
            // flat, so its picture fits it.
            if let roof = out.roof {
                var n = 0
                for r in out.floorRects where r.count == 4 {
                    let ts = r.map { roof.t($0.x, $0.y) }, tlo = ts.min()!, thi = ts.max()!
                    // The rectangle's other axis, from its corners.
                    let us = r.map { roof.axis == 0 ? -$0.x * roof.s + $0.y * roof.c : $0.x * roof.c + $0.y * roof.s }, ulo = us.min()!, uhi = us.max()!
                    var cuts = [tlo, thi]
                    if let m = roof.ridge, m > tlo + 0.02, m < thi - 0.02 { cuts = [tlo, m, thi] }
                    for j in 0..<(cuts.count - 1) {
                        func world(_ t: Float, _ u: Float) -> SIMD2<Float> {
                            let (qa, qb) = roof.axis == 0 ? (t, u) : (u, t)
                            return SIMD2(qa * roof.c - qb * roof.s, qa * roof.s + qb * roof.c)
                        }
                        let q = [world(cuts[j], ulo), world(cuts[j + 1], ulo), world(cuts[j + 1], uhi), world(cuts[j], uhi)]
                        let p = q.map { SIMD3($0.x, roofY($0) + 0.02, $0.y) }
                        var nrm = simd_normalize(simd_cross(p[1] - p[0], p[3] - p[0]))
                        if nrm.y > 0 { nrm = -nrm }
                        out.surfaces.append(paint(p, inward: nrm, name: "roof\(n)")); n += 1
                    }
                }
            }
            debugLog("room 3D surfaces (pictures saved as wallN/floorN/roofN.png): " + painted.joined(separator: ", "))
        }
        return out
    }

    /// Rooms are boxes: find the two directions the walls run (the turn that lines the most
    /// wall points up) and the wall on each side, and draw that box. MoGe's walls are straight
    /// already, so the points stay where they are (pulling them onto the box flattened the
    /// recess). A side the camera never saw is closed where the other walls end, drawn dashed.
    static func squareUp(_ out: inout RoomCloud, _ wallish: [Bool], floor floorDepth: Float? = nil) -> String {
        var P: [SIMD2<Float>] = []
        for i in stride(from: 0, to: min(wallish.count, out.count), by: 2) where wallish[i] {
            P.append(SIMD2(out.xyz[3 * i], out.xyz[3 * i + 2]))
        }
        guard P.count > 2000 else { return "no box (too few wall points)" }
        let radii = P.map { simd_length($0) }.sorted()
        let R = radii[radii.count * 99 / 100]
        // 1. Which way the walls run. Each point counts for the wall it covers: a wall half a
        //    metre away fills a picture with points, one across the room only a few.
        let bin: Float = 0.05, nb = Int(2 * R / bin) + 2
        let wt = P.map { min(simd_length_squared($0), 16) }
        var best = (score: -1.0, deg: Float(0))
        for deg in stride(from: Float(0), to: 90, by: 0.5) {
            let c = cos(deg * .pi / 180), s = sin(deg * .pi / 180)
            var ha = [Float](repeating: 0, count: nb), hb = ha
            for (p, w) in zip(P, wt) {
                let a = p.x * c + p.y * s, b = -p.x * s + p.y * c
                ha[min(nb - 1, max(0, Int((a + R) / bin)))] += w
                hb[min(nb - 1, max(0, Int((b + R) / bin)))] += w
            }
            let score = (ha + hb).reduce(0.0) { $0 + Double($1 * $1) }
            if score > best.score { best = (score, deg) }
        }
        // Better still, the straight level edges: skirting, door tops, where wall meets roof,
        // beams, furniture. Nearly all of them run along one wall or the other, and each is
        // a sharp line where the wall points are a blur.
        let level = out.lines.compactMap { l -> (SIMD2<Float>, SIMD2<Float>, Float)? in
            let pa = SIMD2(l.0.x, l.0.z), pb = SIMD2(l.1.x, l.1.z), len = simd_distance(pa, pb)
            guard len >= 0.3, len < 6, abs(l.0.y - l.1.y) < 0.25 * len else { return nil }
            return (pa, pb, len)
        }
        var lineHist = [Float](repeating: 0, count: 180)   // half degrees, 0–90
        for (pa, pb, len) in level {
            var deg = atan2(pb.y - pa.y, pb.x - pa.x) * 180 / .pi
            deg = deg.truncatingRemainder(dividingBy: 90); if deg < 0 { deg += 90 }
            lineHist[min(179, Int(deg * 2))] += len
        }
        let lineLen = lineHist.reduce(0, +), wallsSay = best.deg
        if lineLen >= 4 {
            let wide = (0..<180).map { b in (-3...3).reduce(Float(0)) { $0 + lineHist[(b + $1 + 180) % 180] } }
            let peak = wide.indices.max { wide[$0] < wide[$1] }!
            // The middle of what's near the peak (going round at 0/90).
            var sum: Float = 0, wsum: Float = 0
            for j in -6...6 { let w = lineHist[(peak + j + 180) % 180]; sum += w * Float(peak + j); wsum += w }
            var deg = (sum / max(wsum, 1e-6) + 0.25) / 2
            deg = deg.truncatingRemainder(dividingBy: 90); if deg < 0 { deg += 90 }
            best.deg = deg
        }
        let c = cos(best.deg * .pi / 180), s = sin(best.deg * .pi / 180)
        let A = P.map { SIMD2($0.x * c + $0.y * s, -$0.x * s + $0.y * c) }
        // 2. The wall on each side: the busiest line among the further half of what that side sees.
        //    Sides: +a, -a, +b, -b.
        var wall = [Float](repeating: 0, count: 4), seen = [Bool](repeating: false, count: 4), snapped = seen
        for side in 0..<4 {
            let axis = side < 2 ? 0 : 1, sign: Float = side % 2 == 0 ? 1 : -1
            let t = A.compactMap { q -> Float? in
                let along = sign * q[axis], across = abs(q[1 - axis])
                return along > 0 && along >= across ? along : nil
            }.sorted()
            let half = A.compactMap { q -> Float? in sign * q[axis] > 0 ? sign * q[axis] : nil }.sorted()
            if t.count >= 400 {
                let w: Float = 0.03, n = Int(t.last! / w) + 3
                var h = [Int](repeating: 0, count: n)
                for v in t { h[Int(v / w)] += 1 }
                let lo = Int(t[t.count / 2] / w)
                var top = (cnt: -1, at: lo)
                for i in max(1, lo)..<(n - 1) {
                    let cnt = h[i - 1] + h[i] + h[i + 1]
                    if cnt > top.cnt { top = (cnt, i) }
                }
                wall[side] = (Float(top.at) + 0.5) * w; seen[side] = true
                // Then onto the lines that run along that wall near there, if there are enough:
                // the middle of them, by length.
                var near: [(Float, Float)] = []
                for (pa, pb, len) in level {
                    let qa = SIMD2(pa.x * c + pa.y * s, -pa.x * s + pa.y * c), qb = SIMD2(pb.x * c + pb.y * s, -pb.x * s + pb.y * c)
                    guard abs(qa[axis] - qb[axis]) < 0.14 * len else { continue }   // along the wall, within 8°
                    let at = sign * (qa[axis] + qb[axis]) / 2
                    if abs(at - wall[side]) < 0.35 { near.append((at, len)) }
                }
                let total = near.reduce(0) { $0 + $1.1 }
                if total >= 0.8 {
                    near.sort { $0.0 < $1.0 }
                    var acc: Float = 0
                    for (at, len) in near { acc += len; if acc >= total / 2 { wall[side] = at; snapped[side] = true; break } }
                }
            } else {
                // Never seen: close the room where the walls either side of it end.
                wall[side] = max(0.25, half.isEmpty ? 0.25 : half[half.count * 98 / 100])
            }
        }
        // 2b. The corners: an upright edge where two walls meet. A wall with no lines along it
        //     (bare, like the one behind the desk) goes through the corners at its ends.
        let upright = out.vlines.compactMap { l -> (SIMD2<Float>, Float)? in
            let h = abs(l.0.y - l.1.y), pa = SIMD2(l.0.x, l.0.z), pb = SIMD2(l.1.x, l.1.z)
            guard h >= 0.4, simd_distance(pa, pb) < 0.25 * h else { return nil }
            let m = (pa + pb) / 2
            return (SIMD2(m.x * c + m.y * s, -m.x * s + m.y * c), h)
        }
        let cornerSides = [(0, 2), (1, 2), (1, 3), (0, 3)]
        var cornerAt: [SIMD2<Float>?] = [nil, nil, nil, nil]
        for (ci, (sa, sb)) in cornerSides.enumerated() where seen[sa] || seen[sb] {
            let want = SIMD2((sa == 0 ? 1 : -1) * wall[sa], (sb == 2 ? 1 : -1) * wall[sb])
            let near = upright.filter { simd_distance($0.0, want) < 0.45 }
            guard near.reduce(0, { $0 + $1.1 }) >= 0.6 else { continue }
            func mid(_ k: Int) -> Float { let v = near.map { $0.0[k] }.sorted(); return v[v.count / 2] }
            cornerAt[ci] = SIMD2(mid(0), mid(1))
        }
        var byCorner = [Bool](repeating: false, count: 4)
        for side in 0..<4 where !snapped[side] {
            let axis = side < 2 ? 0 : 1, sign: Float = side % 2 == 0 ? 1 : -1
            let ends = cornerSides.indices.filter { cornerSides[$0].0 == side || cornerSides[$0].1 == side }.compactMap { cornerAt[$0] }
            guard !ends.isEmpty else { continue }
            wall[side] = max(0.15, ends.map { sign * $0[axis] }.reduce(0, +) / Float(ends.count))
            byCorner[side] = true
        }
        // 3. How far the box is in each direction, and how far the points are.
        func boxDist(_ dir: SIMD2<Float>) -> (Float, Int) {
            let a = dir.x * c + dir.y * s, b = -dir.x * s + dir.y * c
            var t = Float.infinity, which = 0
            let cand: [(Float, Int)] = [(a > 1e-4 ? wall[0] / a : .infinity, 0), (a < -1e-4 ? wall[1] / -a : .infinity, 1),
                                        (b > 1e-4 ? wall[2] / b : .infinity, 2), (b < -1e-4 ? wall[3] / -b : .infinity, 3)]
            for (v, i) in cand where v < t { t = v; which = i }
            return (t, which)
        }
        func azBin(_ x: Float, _ z: Float) -> Float {
            var d = atan2(x, -z) * 180 / .pi
            if d < 0 { d += 360 }
            return d
        }
        var per = [[Float]](repeating: [], count: 360)
        for p in P { per[min(359, Int(azBin(p.x, p.y)))].append(simd_length(p)) }
        var ratio = [Float?](repeating: nil, count: 360)
        for b in 0..<360 where per[b].count >= 20 {
            let d = per[b].sorted()[per[b].count * 3 / 4]
            let az = (Float(b) + 0.5) * .pi / 180
            let (t, side) = boxDist(SIMD2(sin(az), -cos(az)))
            let r = t / d
            if seen[side], r > 0.7, r < 1.4 { ratio[b] = r }
        }
        let known = (0..<360).filter { ratio[$0] != nil }
        guard !known.isEmpty else { return "no box (walls not clear)" }
        var fill = [Float](repeating: 1, count: 360)
        for b in 0..<360 {
            if let r = ratio[b] { fill[b] = r; continue }
            // Between the nearest known bins either side (going round).
            let next = known.first { $0 > b } ?? (known[0] + 360), prev = known.last { $0 < b } ?? (known.last! - 360)
            let rn = ratio[(next + 360) % 360]!, rp = ratio[(prev + 360) % 360]!
            let f = Float(b - prev) / Float(max(1, next - prev))
            fill[b] = rp + (rn - rp) * f
        }
        var smooth = fill
        for b in 0..<360 { smooth[b] = (-3...3).reduce(Float(0)) { $0 + fill[(b + $1 + 360) % 360] } / 7 }
        func scale(_ x: Float, _ z: Float) -> Float {
            let a = azBin(x, z) - 0.5, i = Int(floor(a)), f = a - floor(a)
            return smooth[(i + 360) % 360] * (1 - f) + smooth[(i + 1 + 360) % 360] * f
        }
        _ = scale   // how far off the box each direction is: only reported now
        // 4. The box itself, in yellow: floor and ceiling outline and the four corners. Sides
        //    never seen are dashed.
        let ys = stride(from: 1, to: out.xyz.count, by: 3 * 7).map { out.xyz[$0] }.sorted()
        let y0 = floorDepth.map { -$0 } ?? ys[ys.count * 3 / 100], y1 = ys[ys.count * 97 / 100]
        var cornersA: [SIMD2<Float>] = [SIMD2(wall[0], wall[2]), SIMD2(-wall[1], wall[2]), SIMD2(-wall[1], -wall[3]), SIMD2(wall[0], -wall[3])]
        func back(_ q: SIMD2<Float>) -> SIMD2<Float> { SIMD2(q.x * c - q.y * s, q.x * s + q.y * c) }
        var corners = cornersA.map(back)
        out.box = corners
        out.top = y1
        out.bottom = y0
        // 4b. Recesses: where, over at least half a metre along a wall, the camera sees well past
        //     it (a door niche, an alcove), the wall steps back there by as much as it sees.
        let hasCeil = out.ceil.count == out.count, hasDir = out.wallDir.count == out.count
        func faces(_ i: Int, _ ax: Int) -> Bool {
            guard hasDir, out.wallDir[i] != 255 else { return false }
            var r = (Float(out.wallDir[i]) - best.deg).truncatingRemainder(dividingBy: 180); if r < 0 { r += 180 }
            return ax == 0 ? (r < 20 || r > 160) : abs(r - 90) < 20
        }
        var profile: [String] = [], moves: [String] = []
        for side in 0..<4 where seen[side] {
          for pass in 0..<2 {
            let ax = side < 2 ? 0 : 1, sign: Float = side % 2 == 0 ? 1 : -1
            // Along the side, the other axis: from, to.
            let (lo, hi) = ax == 0 ? (-wall[3], wall[2]) : (-wall[1], wall[0])
            let bw: Float = 0.1, nb = max(1, Int((hi - lo) / bw))
            var deep = [Int](repeating: 0, count: nb), on = deep
            var how = [[Float]](repeating: [], count: nb), howFacing = how
            for i in stride(from: 0, to: out.count, by: 2) where !(hasCeil && out.ceil[i]) && out.xyz[3 * i + 1] > y0 + 0.1 {
                let q = SIMD2(out.xyz[3 * i] * c + out.xyz[3 * i + 2] * s, -out.xyz[3 * i] * s + out.xyz[3 * i + 2] * c)
                let t = q[1 - ax]
                guard t > lo + 0.05, t < hi - 0.05 else { continue }
                let b = min(nb - 1, Int((t - lo) / bw)), beyond = sign * q[ax] - wall[side]
                if abs(beyond) < 0.08 { on[b] += 1 }
                else if beyond > 0.1, beyond < 1.2 {
                    deep[b] += 1; how[b].append(beyond)
                    if faces(i, ax) { howFacing[b].append(beyond) }
                }
            }
            let open = (0..<nb).map { deep[$0] >= 20 && 2 * deep[$0] >= on[$0] }
            profile.append("\(["+a", "-a", "+b", "-b"][side]) " + (0..<nb).map { b in
                deep[b] + on[b] < 20 ? " " : String(min(9, 10 * deep[b] / (deep[b] + on[b])))
            }.joined())
            // Runs of open bins (one closed bin inside a run is let through), half a metre or more.
            var found: [RoomCloud.Notch] = []
            var b = 0
            while b < nb {
                guard open[b] else { b += 1; continue }
                var e = b
                while e + 1 < nb && (open[e + 1] || (e + 2 < nb && open[e + 2])) { e += 1 }
                if e - b + 1 >= 5 {
                    let facing = (b...e).flatMap { howFacing[$0] }, all = (b...e).flatMap { how[$0] }
                    let vals = facing.count >= 30 ? facing : all
                    // The back of the recess: the most common distance past the wall.
                    var hist = [Int](repeating: 0, count: 40)
                    for v in vals { hist[min(39, Int(v / 0.03))] += 1 }
                    let peak = hist.indices.max { hist[$0] < hist[$1] }!
                    let depth = min(1.2, (Float(peak) + 0.5) * 0.03)
                    // A recess is a step: the wall either side of it is clean (points on it,
                    // not past it); where views just disagree about the wall, it isn't. And
                    // not right by the camera, where the model bends walls.
                    func pastShare(_ r: ClosedRange<Int>) -> Float? {
                        let d = r.reduce(0) { $0 + deep[$1] }, n = r.reduce(0) { $0 + deep[$1] + on[$1] }
                        return n >= 40 ? Float(d) / Float(n) : nil
                    }
                    let before = b >= 1 ? pastShare(max(0, b - 5)...(b - 1)) : nil, after = e + 1 < nb ? pastShare((e + 1)...min(nb - 1, e + 5)) : nil
                    let clean = (before ?? 0) <= 0.35 && (after ?? 0) <= 0.35 && (before != nil || after != nil)
                    profile.append(String(format: "(run %.1f…%.1f m, %.0f cm, wall %.2f m away, either side %.0f%%/%.0f%% past)", lo + Float(b) * bw, lo + Float(e + 1) * bw, depth * 100, wall[side],
                                          100 * (before ?? -0.01), 100 * (after ?? -0.01)))
                    // Where the views disagree about a wall by 20 cm, a 20 cm step is no news:
                    // shallow ones only where the wall either side is really clean.
                    let veryClean = (before ?? 1) <= 0.2 && (after ?? 1) <= 0.2
                    if depth >= (veryClean ? 0.15 : 0.25), wall[side] >= 0.8, clean || e - b + 1 > nb * 6 / 10 {
                        found.append(RoomCloud.Notch(side: side, from: max(lo + 0.1, lo + Float(b) * bw),
                                                     to: min(hi - 0.1, lo + Float(e + 1) * bw), depth: depth))
                    }
                }
                b = e + 1
            }
            // Past the wall along most of it: then the wall itself is further, not a recess.
            if pass == 0, let whole = found.first(where: { $0.to - $0.from > 0.6 * (hi - lo) }) {
                wall[side] += whole.depth
                moves.append(String(format: "%@ %.0f cm further", ["+a", "-a", "+b", "-b"][side], whole.depth * 100))
                continue
            }
            out.notches += found
            break
          }
        }
        if !moves.isEmpty {
            cornersA = [SIMD2(wall[0], wall[2]), SIMD2(-wall[1], wall[2]), SIMD2(-wall[1], -wall[3]), SIMD2(wall[0], -wall[3])]
            corners = cornersA.map(back)
            out.box = corners
        }
        let notches = out.notches
        /// How far the room goes towards `side` at `t` along it: the wall, or the back of a recess.
        func reach(_ side: Int, _ t: Float) -> Float {
            var w = wall[side]
            for n in notches where n.side == side && t > n.from && t < n.to { w = max(w, wall[side] + n.depth) }
            return w
        }
        // The outline from above: the box's corners, stepping back round each recess. The side
        // of each edge too (edge k runs outline[k] → outline[k+1]).
        var poly: [SIMD2<Float>] = [], polySide: [Int] = []
        let sideOf = [2, 1, 3, 0]   // edge i of the box runs cornersA[i] → cornersA[i+1]
        for i in 0..<4 {
            let side = sideOf[i], ax = side < 2 ? 0 : 1, sign: Float = side % 2 == 0 ? 1 : -1
            let a = cornersA[i], z = cornersA[(i + 1) % 4], up = z[1 - ax] > a[1 - ax]
            poly.append(a); polySide.append(side)
            func pt(_ t: Float, _ off: Float) -> SIMD2<Float> { var p = SIMD2<Float>(0, 0); p[ax] = sign * off; p[1 - ax] = t; return p }
            for n in notches.filter({ $0.side == side }).sorted(by: { up ? $0.from < $1.from : $0.from > $1.from }) {
                let (t0, t1) = up ? (n.from, n.to) : (n.to, n.from)
                poly += [pt(t0, wall[side]), pt(t0, wall[side] + n.depth), pt(t1, wall[side] + n.depth), pt(t1, wall[side])]
                polySide += [side, side, side, side]
                out.floorRects.append([pt(t0, wall[side]), pt(t1, wall[side]), pt(t1, wall[side] + n.depth), pt(t0, wall[side] + n.depth)].map(back))
            }
        }
        out.outline = poly.map(back)
        out.floorRects.insert(corners, at: 0)
        // 4c. The roof. Along one axis the ceiling's height stays the same and along the other
        //     it rises in a straight line, or rises and falls again past a ridge. Per 20 cm
        //     along each axis, the middle height of the ceiling points (the beams under it are
        //     the fewer); then one straight line, or two meeting at a ridge, whichever fits.
        var roofNote = "no roof found"
        if hasCeil {
            var bestFit: (gain: Float, axis: Int, planes: [(k: Float, h: Float)], err: Float)? = nil
            for ax in 0..<2 {
                let (lo, hi) = ax == 0 ? (-wall[1], wall[0]) : (-wall[3], wall[2])
                let bw: Float = 0.2, nb = Int((hi - lo) / bw) + 1
                var ys = [[Float]](repeating: [], count: nb)
                for i in stride(from: 0, to: out.count, by: 2) where out.ceil[i] {
                    let q = SIMD2(out.xyz[3 * i] * c + out.xyz[3 * i + 2] * s, -out.xyz[3 * i] * s + out.xyz[3 * i + 2] * c)
                    let t = q[ax]
                    // Not right by a wall, where the wall's top and the roof mix.
                    guard t > lo + 0.25, t < hi - 0.25 else { continue }
                    ys[Int((t - lo) / bw)].append(out.xyz[3 * i + 1])
                }
                let pts: [(t: Float, y: Float, w: Float)] = ys.indices.compactMap { b in
                    ys[b].count >= 150 ? (lo + (Float(b) + 0.5) * bw, ys[b].sorted()[ys[b].count / 2], Float(min(ys[b].count, 2000))) : nil
                }
                guard pts.count >= 6 else { continue }
                func fit(_ p: ArraySlice<(t: Float, y: Float, w: Float)>) -> (k: Float, h: Float, sse: Float)? {
                    guard p.count >= 3 else { return nil }
                    var sw: Float = 0, st: Float = 0, sy: Float = 0, stt: Float = 0, sty: Float = 0
                    for q in p { sw += q.w; st += q.w * q.t; sy += q.w * q.y; stt += q.w * q.t * q.t; sty += q.w * q.t * q.y }
                    let den = sw * stt - st * st
                    guard abs(den) > 1e-6 else { return nil }
                    let k = (sw * sty - st * sy) / den, h = (sy - k * st) / sw
                    return (k, h, p.reduce(0) { $0 + $1.w * ($1.y - h - k * $1.t) * ($1.y - h - k * $1.t) })
                }
                let W = pts.reduce(0) { $0 + $1.w }, mean = pts.reduce(0) { $0 + $1.w * $1.y } / W
                let total = pts.reduce(0) { $0 + $1.w * ($1.y - mean) * ($1.y - mean) } / W
                guard let one = fit(pts[...]) else { continue }
                var model = (planes: [(k: one.k, h: one.h)], err: one.sse / W)
                // Two planes only if they fit much better, rise to a ridge and fall past it.
                for m in 3...(pts.count - 3) {
                    guard let l = fit(pts[..<m]), let r = fit(pts[m...]), l.k > 0.05, r.k < -0.05 else { continue }
                    let err = (l.sse + r.sse) / W
                    if err < 0.5 * model.err { model = ([(l.k, l.h), (r.k, r.h)], err) }
                }
                let gain = total - model.err   // how much of the up and down it explains
                if gain > (bestFit?.gain ?? 0) { bestFit = (gain, ax, model.planes, model.err) }
            }
            // Barely any slope (under 10 cm either way): a flat ceiling at the middle height.
            if let f = bestFit, f.gain > 0.01 {
                out.roof = RoomCloud.Roof(c: c, s: s, axis: f.axis, planes: f.planes)
                roofNote = "roof sloping along " + (f.axis == 0 ? "a" : "b") + ": " + f.planes.map {
                    String(format: "%.0f°", atan(abs($0.k)) * 180 / .pi)
                }.joined(separator: " and ") + (out.roof?.ridge.map { String(format: ", ridge at %.1f m", $0) } ?? "")
                    + String(format: " (off by %.0f cm)", f.err.squareRoot() * 100)
            } else {
                let ys = (0..<out.count).filter { out.ceil[$0] }.map { out.xyz[3 * $0 + 1] }.sorted()
                if ys.count > 200 {
                    out.roof = RoomCloud.Roof(c: c, s: s, axis: 0, planes: [(0, ys[ys.count / 2])])
                    roofNote = String(format: "flat ceiling %.2f m above the camera", ys[ys.count / 2])
                }
            }
        }
        let roof = out.roof
        // The roof starts no lower than 30 cm above the camera: below that it's no roof.
        func roofY(_ x: Float, _ z: Float) -> Float { roof.map { max(0.3, $0.y(x, z)) } ?? y1 }

        // 5. Nothing outside the room: what's beyond a wall goes onto it, and nothing below the
        //    floor. An upright surface facing along a wall and within 30 cm of it is that wall
        //    (or a door or picture on it), so it goes onto it, flat: no thick or wavy walls.
        var moved = 0
        func into(_ a: inout [Float], _ i: Int, dir: UInt8) -> Bool {
            var q = SIMD2(a[3 * i] * c + a[3 * i + 2] * s, -a[3 * i] * s + a[3 * i + 2] * c)
            var changed = false
            if dir != 255 {
                var r = (Float(dir) - best.deg).truncatingRemainder(dividingBy: 180); if r < 0 { r += 180 }
                if let ax = r < 20 || r > 160 ? 0 : (abs(r - 90) < 20 ? 1 : nil) {
                    let sign: Float = q[ax] >= 0 ? 1 : -1, side = (ax == 0 ? 0 : 2) + (sign > 0 ? 0 : 1)
                    // Onto the wall, or the back of the recess here, whichever is nearer.
                    let here = sign * q[ax], deepest = reach(side, q[1 - ax])
                    let plane = abs(deepest - here) < abs(wall[side] - here) ? deepest : wall[side]
                    if plane - here < 0.3 { q[ax] = sign * plane; changed = true }
                }
            }
            for ax in 0..<2 {
                for side in ax == 0 ? [0, 1] : [2, 3] {
                    let sign: Float = side % 2 == 0 ? 1 : -1, t = q[1 - ax]
                    guard sign * q[ax] > reach(side, t) else { continue }
                    changed = true
                    // Just beside a recess and no deeper than it: its side wall, so onto that.
                    if let n = notches.first(where: { $0.side == side && t > $0.from - 0.2 && t < $0.to + 0.2
                                                      && sign * q[ax] < wall[side] + $0.depth + 0.15 }) {
                        q[1 - ax] = min(max(t, n.from + 0.001), n.to - 0.001)
                        q[ax] = sign * min(sign * q[ax], wall[side] + n.depth)
                    } else {
                        q[ax] = sign * reach(side, t)
                    }
                }
            }
            if a[3 * i + 1] < y0 { a[3 * i + 1] = y0; changed = true }
            let top = roofY(q.x * c - q.y * s, q.x * s + q.y * c)
            if a[3 * i + 1] > top { a[3 * i + 1] = top; changed = true }
            if changed { a[3 * i] = q.x * c - q.y * s; a[3 * i + 2] = q.x * s + q.y * c }
            return changed
        }
        for i in 0..<out.count where into(&out.xyz, i, dir: hasDir ? out.wallDir[i] : 255) { moved += 1 }
        for i in 0..<out.edgeCount { _ = into(&out.edgeXYZ, i, dir: 255) }
        func line(_ p: SIMD3<Float>, _ q: SIMD3<Float>, dashed: Bool) {
            let n = max(2, Int(simd_length(q - p) / 0.01))
            for j in 0...n where !dashed || (j / 6) % 2 == 0 {
                let v = p + (q - p) * Float(j) / Float(n)
                out.edgeXYZ += [v.x, v.y, v.z]; out.edgeRGB += [1, 0.85, 0.1]
            }
        }
        let ol = out.outline
        for k in ol.indices {
            let a = ol[k], b = ol[(k + 1) % ol.count], dashed = !seen[polySide[k]]
            line(SIMD3(a.x, y0, a.y), SIMD3(b.x, y0, b.y), dashed: dashed)
            // Along the top, under the roof: a point at a time, so it bends over a ridge.
            let n = max(2, Int(simd_distance(a, b) / 0.01))
            for j in 0...n where !dashed || (j / 6) % 2 == 0 {
                let v = a + (b - a) * Float(j) / Float(n)
                out.edgeXYZ += [v.x, roofY(v.x, v.y), v.y]; out.edgeRGB += [1, 0.85, 0.1]
            }
            line(SIMD3(a.x, y0, a.y), SIMD3(a.x, roofY(a.x, a.y), a.y), dashed: false)
        }
        out.top = ol.map { roofY($0.x, $0.y) }.max() ?? y1
        let size = (wall[0] + wall[1], wall[2] + wall[3])
        debugLog("room 3D past the walls (tenths past, per 10 cm): " + profile.joined(separator: " | "))
        return String(format: "box %.1f × %.1f m turned %.1f° (walls alone say %.1f°, %.0f m of level lines), sides seen %@, on lines %@, by corners %@ (%d corners), %d/360 directions on the box, %d%% of points put on it%@, recesses: %@, %@",
                      size.0, size.1, best.deg, wallsSay, lineLen, seen.map { $0 ? "y" : "n" }.joined(),
                      snapped.map { $0 ? "y" : "n" }.joined(), byCorner.map { $0 ? "y" : "n" }.joined(),
                      cornerAt.compactMap { $0 }.count, known.count, 100 * moved / max(1, out.count),
                      moves.isEmpty ? "" : " (walls moved: " + moves.joined(separator: ", ") + ")",
                      notches.isEmpty ? "none" : notches.map { String(format: "%@ %.1f…%.1f m, %.0f cm deep", ["+a", "-a", "+b", "-b"][$0.side], $0.from, $0.to, $0.depth * 100) }.joined(separator: " and "), roofNote)
    }

    /// The room from above (only what's above the camera, so walls rather than furniture),
    /// each view in its own colour, saved next to the scan as plan.png. For checking the shape.
    static func writePlan(_ pts: [(Float, Float, Int)], _ nViews: Int, box: [SIMD2<Float>]) {
        let S = 800
        guard !pts.isEmpty, let ctx = CGContext(data: nil, width: S, height: S, bitsPerComponent: 8, bytesPerRow: 0,
                                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return }
        ctx.setFillColor(gray: 0, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: S, height: S))
        let rs = pts.map { ($0.0 * $0.0 + $0.1 * $0.1).squareRoot() }.sorted()
        let R = CGFloat(rs[rs.count * 97 / 100]) * 1.1, k = CGFloat(S) / (2 * R)
        for (x, z, v) in pts {
            let c = NSColor(hue: CGFloat(v) / CGFloat(max(1, nViews)), saturation: 0.9, brightness: 1, alpha: 0.5)
            ctx.setFillColor(c.cgColor)
            ctx.fill(CGRect(x: CGFloat(S) / 2 + CGFloat(x) * k, y: CGFloat(S) / 2 + CGFloat(z) * k, width: 1.5, height: 1.5))
        }
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fillEllipse(in: CGRect(x: S / 2 - 5, y: S / 2 - 5, width: 10, height: 10))
        if box.count >= 3 {
            ctx.setStrokeColor(NSColor.yellow.cgColor); ctx.setLineWidth(2)
            ctx.addLines(between: (box + [box[0]]).map { CGPoint(x: CGFloat(S) / 2 + CGFloat($0.x) * k, y: CGFloat(S) / 2 + CGFloat($0.y) * k) })
            ctx.strokePath()
        }
        // 1 m grid ticks
        ctx.setStrokeColor(NSColor(white: 1, alpha: 0.25).cgColor)
        var m: CGFloat = 1
        while m * k < CGFloat(S) / 2 { ctx.stroke(CGRect(x: CGFloat(S) / 2 - m * k, y: CGFloat(S) / 2 - m * k, width: 2 * m * k, height: 2 * m * k)); m += 1 }
        guard let img = ctx.makeImage(),
              let d = CGImageDestinationCreateWithURL(scanDir.appendingPathComponent("plan.png") as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(d, img, nil); CGImageDestinationFinalize(d)
    }

    /// Where a person is in a picture (Vision's person segmentation), 0–1 top-left like `Map`.
    struct Mask {
        let m: [UInt8], w: Int, h: Int
        init?(person img: CGImage) {
            let req = VNGeneratePersonSegmentationRequest()
            req.qualityLevel = .balanced
            req.outputPixelFormat = kCVPixelFormatType_OneComponent8
            try? VNImageRequestHandler(cgImage: img, options: [:]).perform([req])
            guard let pb = req.results?.first?.pixelBuffer else { return nil }
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
            w = CVPixelBufferGetWidth(pb); h = CVPixelBufferGetHeight(pb)
            let row = CVPixelBufferGetBytesPerRow(pb), p = base.assumingMemoryBound(to: UInt8.self)
            var m = [UInt8](repeating: 0, count: w * h)
            for y in 0..<h { for x in 0..<w { m[y * w + x] = p[y * row + x] } }
            guard m.contains(where: { $0 > 127 }) else { return nil }
            self.m = m
        }
        func at(_ u: Double, _ v: Double) -> Bool {
            let x = Int(u * Double(w)), y = Int(v * Double(h))
            guard x >= 0, y >= 0, x < w, y < h else { return false }
            return m[y * w + x] > 127
        }
    }
}

/// The scan laid out side by side: left to right is the camera turning right, each view's
/// middle strip, with the straight edges it found (magenta: vertical).
struct RoomMap: View {
    let stops: [ScanStop]
    var onPoint: ((_ pan: Double, _ tilt: Double) -> Void)?
    /// Every picture where it looks: pan across, tilt up, in degrees. Each ring of the scan is a
    /// row, and each picture shows the part nearest its own middle. (Looking up, a picture
    /// spans more pan, so it's drawn wider.)
    struct Cell { let s: ScanStop, frame: CGRect, clip: CGRect }
    struct Layout {
        let cells: [Cell], half: Double, aspect: Double
        init?(_ stops: [ScanStop], _ size: CGSize) {
            guard let first = stops.first else { return nil }
            let half = first.half, aspect = Double(first.image.height) / Double(first.image.width)
            self.half = half; self.aspect = aspect
            let vfov = 2 * atan(half * aspect) * 180 / .pi
            func span(_ t: Double) -> Double { 2 * atan(half / max(0.3, cos(t * .pi / 180))) * 180 / .pi }
            let rings = Dictionary(grouping: stops) { Int(($0.tilt / 10).rounded()) }.sorted { $0.key > $1.key }
            let tilts = rings.map { r in r.value.map(\.tilt).reduce(0, +) / Double(r.value.count) }
            let lo = stops.map { $0.pan - span($0.tilt) / 2 }.min()!, hi = stops.map { $0.pan + span($0.tilt) / 2 }.max()!
            let top = tilts.first! + vfov / 2, bottom = tilts.last! - vfov / 2
            let k = min(size.width / (hi - lo), size.height / (top - bottom))
            let x0 = (size.width - (hi - lo) * k) / 2, y0 = (size.height - (top - bottom) * k) / 2
            func X(_ pan: Double) -> Double { x0 + (pan - lo) * k }
            func Y(_ tilt: Double) -> Double { y0 + (top - tilt) * k }
            var cells: [Cell] = []
            for (ri, ring) in rings.enumerated() {
                let row = ring.value.sorted { $0.pan < $1.pan }, t = tilts[ri]
                let up = ri == 0 ? top : (tilts[ri - 1] + t) / 2
                let down = ri == rings.count - 1 ? bottom : (t + tilts[ri + 1]) / 2
                for (i, s) in row.enumerated() {
                    let w = span(s.tilt)
                    let left = i == 0 ? s.pan - w / 2 : (row[i - 1].pan + s.pan) / 2
                    let right = i == row.count - 1 ? s.pan + w / 2 : (s.pan + row[i + 1].pan) / 2
                    let frame = CGRect(x: X(s.pan - w / 2), y: Y(s.tilt + vfov / 2), width: w * k, height: vfov * k)
                    let clip = CGRect(x: X(left), y: Y(up), width: (right - left) * k, height: (up - down) * k)
                    cells.append(Cell(s: s, frame: frame, clip: clip.intersection(frame)))
                }
            }
            self.cells = cells
        }
        /// The pan and tilt that point the camera at a spot on the map: where that pixel of
        /// that picture really looks, from the picture's own pan and tilt and the lens.
        func aim(_ p: CGPoint) -> (pan: Double, tilt: Double)? {
            guard let c = cells.first(where: { $0.clip.contains(p) }) else { return nil }
            let u = (p.x - c.frame.minX) / c.frame.width, v = (p.y - c.frame.minY) / c.frame.height
            let x = (u - 0.5) * 2 * half, up = -(v - 0.5) * 2 * half * aspect
            let t = c.s.tilt * .pi / 180
            let fy = up * cos(t) + sin(t), fz = cos(t) - up * sin(t)
            return (c.s.pan + atan2(x, fz) * 180 / .pi, atan2(fy, (x * x + fz * fz).squareRoot()) * 180 / .pi)
        }
    }
    var body: some View {
        GeometryReader { g in
            Canvas { c, size in
                guard let L = Layout(stops, size) else { return }
                for cell in L.cells {
                    let frame = cell.frame
                    c.drawLayer { l in
                        l.clip(to: Path(cell.clip))
                        l.draw(Image(decorative: cell.s.image, scale: 1), in: frame)
                        var vert = Path(), other = Path()
                        for e in cell.s.edges {
                            let a = CGPoint(x: frame.minX + e.a.x * frame.width, y: frame.minY + e.a.y * frame.height)
                            let b = CGPoint(x: frame.minX + e.b.x * frame.width, y: frame.minY + e.b.y * frame.height)
                            if e.vertical { vert.move(to: a); vert.addLine(to: b) } else { other.move(to: a); other.addLine(to: b) }
                        }
                        l.stroke(other, with: .color(Color(red: 0.3, green: 0.9, blue: 1).opacity(0.8)), lineWidth: 1)
                        l.stroke(vert, with: .color(Color(red: 1, green: 0.25, blue: 0.85)), lineWidth: 1.5)
                    }
                }
            }
            .frame(width: g.size.width, height: g.size.height)
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { p in
                guard let a = Layout(stops, g.size)?.aim(p) else { return }
                debugLog(String(format: "room map: clicked (%.0f, %.0f) → pan %.1f°, tilt %.1f°", p.x, p.y, a.pan, a.tilt))
                onPoint?(a.pan, a.tilt)
            }
            .help("Click to point the camera there")
        }
    }
}

/// The 3D view: drag to turn it, scroll or pinch to zoom. The red dot is the camera.
struct Room3D: NSViewRepresentable {
    let cloud: RoomCloud
    var showCeiling = false
    var aim: SIMD3<Float>? = nil, person: SIMD3<Float>? = nil, lost = false
    final class Coordinator { var id: UUID?; var ceiling: SCNNode?; var marks: SCNNode? }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> SCNView {
        let v = SCNView()
        v.backgroundColor = .black
        v.allowsCameraControl = true
        v.antialiasingMode = .none
        v.rendersContinuously = false
        return v
    }
    func updateNSView(_ v: SCNView, context: Context) {
        context.coordinator.ceiling?.isHidden = !showCeiling
        // Every update, after the room is (re)built: the live marks.
        defer { Room3D.mark(context.coordinator.marks, aim: aim, person: person, lost: lost, floorY: cloud.bottom < 0 ? cloud.bottom : -1.2) }
        guard context.coordinator.id != cloud.id else { return }
        context.coordinator.id = cloud.id
        let scene = SCNScene()
        // The ceiling on its own, so it can be hidden: from above it's in the way of everything.
        var rest: ([Float], [Float]) = ([], []), top: ([Float], [Float]) = ([], [])
        let hasCeil = cloud.ceil.count == cloud.count
        rest.0.reserveCapacity(cloud.xyz.count); rest.1.reserveCapacity(cloud.xyz.count)
        for i in 0..<cloud.count {
            let r = (3 * i)..<(3 * i + 3)
            if hasCeil && cloud.ceil[i] { top.0 += cloud.xyz[r]; top.1 += cloud.rgb[r] } else { rest.0 += cloud.xyz[r]; rest.1 += cloud.rgb[r] }
        }
        scene.rootNode.addChildNode(Room3D.points(rest.0, rest.1, size: 0.012, px: (1, 3)))
        let ceiling = Room3D.points(top.0, top.1, size: 0.012, px: (1, 3))
        ceiling.isHidden = !showCeiling
        context.coordinator.ceiling = ceiling
        scene.rootNode.addChildNode(ceiling)
        scene.rootNode.addChildNode(Room3D.points(cloud.edgeXYZ, cloud.edgeRGB, size: 0.03, px: (2.5, 6)))
        if !cloud.surfaces.isEmpty {
            scene.rootNode.addChildNode(Room3D.shell(cloud, ceiling: false))
            ceiling.addChildNode(Room3D.shell(cloud, ceiling: true))
        }
        let dot = SCNNode(geometry: SCNSphere(radius: 0.06))
        dot.geometry?.firstMaterial?.diffuse.contents = NSColor.systemRed
        dot.geometry?.firstMaterial?.lightingModel = .constant
        scene.rootNode.addChildNode(dot)
        let marks = SCNNode()
        scene.rootNode.addChildNode(marks)
        context.coordinator.marks = marks
        // Start above and behind the camera, looking at the middle of the room.
        var c = SIMD3<Float>(0, 0, 0)
        let n = max(1, cloud.count)
        for i in stride(from: 0, to: cloud.xyz.count, by: 3) { c += SIMD3(cloud.xyz[i], cloud.xyz[i + 1], cloud.xyz[i + 2]) }
        c /= Float(n)
        let cam = SCNNode()
        cam.camera = SCNCamera()
        cam.camera?.zNear = 0.01
        cam.camera?.zFar = 200
        cam.camera?.fieldOfView = 60
        // Far enough back to see it all (the sizes are metres).
        let rs = stride(from: 0, to: cloud.xyz.count, by: 3).map { (cloud.xyz[$0] * cloud.xyz[$0] + cloud.xyz[$0 + 2] * cloud.xyz[$0 + 2]).squareRoot() }.sorted()
        let R = CGFloat(rs.isEmpty ? 3 : rs[rs.count * 9 / 10])
        if cloud.box.count == 4 {
            // High above the room, on the side where the camera stands (the side it saw least,
            // so nothing is in the way), looking down at the middle of the floor.
            let mid = cloud.box.reduce(SIMD2<Float>(0, 0), +) / 4
            let half = CGFloat(simd_distance(cloud.box[0], cloud.box[2]) / 2)
            let toCam = simd_length(mid) > 0.1 ? -simd_normalize(mid) : SIMD2<Float>(0, 1)
            let floorY = -(cloud.floor > 0 ? cloud.floor : 1.2)
            c = SIMD3(mid.x, floorY * 0.6, mid.y)
            cam.position = SCNVector3(CGFloat(mid.x + toCam.x) * 1 + CGFloat(toCam.x) * half * 0.9, half * 1.5,
                                      CGFloat(mid.y + toCam.y) * 1 + CGFloat(toCam.y) * half * 0.9)
        } else {
            // Above and just behind the camera, looking the way most of the room is.
            let back = simd_normalize(SIMD2<Float>(c.x, c.z) + SIMD2(0, 1e-3))
            cam.position = SCNVector3(-CGFloat(back.x) * R * 0.5, R * 1.1, -CGFloat(back.y) * R * 0.5)
        }
        cam.look(at: SCNVector3(c.x, c.y, c.z))
        scene.rootNode.addChildNode(cam)
        v.scene = scene
        v.pointOfView = cam
        v.defaultCameraController.target = SCNVector3(c.x, c.y, c.z)
        v.defaultCameraController.interactionMode = .orbitTurntable
    }
    /// Live marks: a cyan line from the camera to the spot it points at, and a green dot for
    /// the person it sees, on a pin down to a ring on the floor (so how high it is reads).
    static func mark(_ node: SCNNode?, aim: SIMD3<Float>?, person: SIMD3<Float>?, lost: Bool, floorY: Float) {
        guard let node else { return }
        node.childNodes.forEach { $0.removeFromParentNode() }
        func mat(_ c: NSColor) -> SCNMaterial {
            let m = SCNMaterial(); m.lightingModel = .constant; m.diffuse.contents = c; return m
        }
        func rod(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ r: CGFloat, _ c: NSColor) -> SCNNode {
            let len = simd_distance(a, b)
            let g = SCNCylinder(radius: r, height: CGFloat(len)); g.materials = [mat(c)]
            let n = SCNNode(geometry: g)
            n.simdPosition = (a + b) / 2
            if len > 1e-4 { n.simdOrientation = simd_quatf(from: SIMD3(0, 1, 0), to: (b - a) / len) }
            return n
        }
        func ball(_ p: SIMD3<Float>, _ r: CGFloat, _ c: NSColor) -> SCNNode {
            let g = SCNSphere(radius: r); g.materials = [mat(c)]
            let n = SCNNode(geometry: g); n.simdPosition = p; return n
        }
        if let a = aim {
            node.addChildNode(rod(.zero, a, 0.012, .systemTeal))
            node.addChildNode(ball(a, 0.05, .systemTeal))
        }
        if let p = person {
            // Faded where they were last seen.
            let green = NSColor.systemGreen.withAlphaComponent(lost ? 0.3 : 1)
            node.addChildNode(ball(p, 0.11, green))
            let foot = SIMD3(p.x, floorY, p.z)
            node.addChildNode(rod(p, foot, 0.01, NSColor.systemGreen.withAlphaComponent(lost ? 0.2 : 0.7)))
            let ring = SCNTube(innerRadius: 0.16, outerRadius: 0.2, height: 0.01); ring.materials = [mat(green)]
            let r = SCNNode(geometry: ring); r.simdPosition = foot + SIMD3(0, 0.01, 0)
            node.addChildNode(r)
        }
    }

    /// The room's walls and floor as plain surfaces just behind the points, so what the camera
    /// couldn't see (behind a person, under the desk) is still wall. Each faces into the room
    /// only: from outside you look straight through it.
    static func shell(_ cloud: RoomCloud, ceiling: Bool) -> SCNNode {
        let node = SCNNode()
        for s in cloud.surfaces where s.corners.count == 4 && s.ceiling == ceiling && s.shape.count >= 3 {
            // Where each corner of its shape is on its picture: along the rectangle's sides.
            let c = s.corners, U = c[1] - c[0], V = c[3] - c[0]
            var v = s.shape
            var uv = v.map { CGPoint(x: CGFloat(simd_dot($0 - c[0], U) / simd_length_squared(U)), y: CGFloat(simd_dot($0 - c[0], V) / simd_length_squared(V))) }
            // Wound so its front is the room's side.
            if simd_dot(simd_cross(v[1] - v[0], v[2] - v[0]), s.inward) < 0 { v.reverse(); uv.reverse() }
            let idx = (1..<(v.count - 1)).flatMap { [Int32(0), Int32($0), Int32($0 + 1)] }
            let g = SCNGeometry(sources: [SCNGeometrySource(vertices: v.map { SCNVector3($0.x, $0.y, $0.z) }),
                                          SCNGeometrySource(textureCoordinates: uv)],
                                elements: [SCNGeometryElement(indices: idx, primitiveType: .triangles)])
            let m = SCNMaterial()
            m.lightingModel = .constant; m.isDoubleSided = false; m.cullMode = .back
            m.diffuse.contents = s.image ?? NSColor(white: 0.7, alpha: 1)
            g.materials = [m]
            node.addChildNode(SCNNode(geometry: g))
        }
        return node
    }

    static func points(_ xyz: [Float], _ rgb: [Float], size: CGFloat, px: (CGFloat, CGFloat)) -> SCNNode {
        let n = xyz.count / 3
        guard n > 0 else { return SCNNode() }
        let src = SCNGeometrySource(data: xyz.withUnsafeBufferPointer { Data(buffer: $0) }, semantic: .vertex, vectorCount: n,
                                    usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
        let col = SCNGeometrySource(data: rgb.withUnsafeBufferPointer { Data(buffer: $0) }, semantic: .color, vectorCount: n,
                                    usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
        let idx = (0..<UInt32(n)).map { $0 }
        let el = SCNGeometryElement(data: idx.withUnsafeBufferPointer { Data(buffer: $0) }, primitiveType: .point,
                                    primitiveCount: n, bytesPerIndex: 4)
        el.pointSize = size
        el.minimumPointScreenSpaceRadius = px.0
        el.maximumPointScreenSpaceRadius = px.1
        let geo = SCNGeometry(sources: [src, col], elements: [el])
        let mat = SCNMaterial()
        mat.lightingModel = .constant
        mat.diffuse.contents = NSColor.white
        geo.materials = [mat]
        return SCNNode(geometry: geo)
    }
}

struct RoomView: View {
    @ObservedObject var room: Room
    @ObservedObject var m: Model
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if room.scanning {
                    Button("Cancel scan") { m.cancelScan() }.keyboardShortcut(.cancelAction)
                } else {
                    Button("Scan the room") { m.scanRoom() }
                        .disabled(room.busy || m.state == nil || m.levelling != nil || m.turnedAway)
                        .help(m.turnedAway ? "The camera is turned away: turn it back first." : "")
                }
                Button(Depth.ready ? "Build 3D" : "Build 3D (downloads 36 MB once)") { m.buildRoom3D() }
                    .disabled(room.busy || room.stops.isEmpty)
                Picker("", selection: $room.show3D) {
                    Text("Lines map").tag(false)
                    Text("3D").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 160)
                if room.show3D { Toggle("Ceiling", isOn: $room.showCeiling).toggleStyle(.checkbox) }
                Text(room.status ?? "The camera looks all the way round, zoomed out, and comes back. About half a minute.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 0)
            }
            .padding(10)
            ZStack {
                Color.black
                if room.show3D {
                    if let c = room.cloud {
                        Room3D(cloud: c, showCeiling: room.showCeiling, aim: room.aim, person: room.person, lost: room.personLost)
                            .onAppear { m.locating(true) }
                            .onDisappear { m.locating(false) }
                            .overlay(alignment: .bottomLeading) {
                                VStack(alignment: .leading, spacing: 3) {
                                    if let n = room.personNote { Text(n).foregroundStyle(Color.green.opacity(room.personLost ? 0.6 : 1)) }
                                    Text("Red: the camera. Cyan: where it points. Green: you, from your face's size (roughly); faded: where you were last seen.")
                                        .foregroundStyle(.white.opacity(0.6))
                                }
                                .font(.system(size: 11)).padding(8)
                                .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 6)).padding(8)
                                .allowsHitTesting(false)
                            }
                    } else { Text("Scan the room, then Build 3D.").foregroundStyle(.white.opacity(0.7)) }
                } else if room.stops.isEmpty {
                    Text("Nothing scanned yet.").foregroundStyle(.white.opacity(0.7))
                } else {
                    RoomMap(stops: room.stops) { pan, tilt in m.lookAt(pan: pan, tilt: tilt) }
                }
            }
        }
    }
}

struct HUDView: View {
    let text: String, symbol: String
    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).font(.system(size: 12, weight: .semibold))
            Text(text).font(.system(size: 13, weight: .medium)).lineLimit(1)
        }
        .fixedSize()
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))
        .padding(1)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var item: NSStatusItem!
    var panel: MenuPanel!
    var hosting: SizingHostingView<PanelView>!
    var lastHide = 0.0
    var model: Model!
    var hotkeys: HotKeys?
    let hud = HUD()
    var debugWindow: NSWindow?
    let debugFeed = DebugFeed()

    func applicationWillFinishLaunching(_ n: Notification) {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleURL(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass),
                                                     andEventID: AEEventID(kAEGetURL))
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        MainActor.assumeIsolated {
            model = Model()
            model.onIconChange = { [weak self] in self?.updateIcon() }
            model.onMeetingStart = { [weak self] in self?.show() }
            model.onHotkeysChange = { [weak self] in self?.installHotkeys() }
            model.onGesture = { [weak self] a in self?.perform(a) }
            model.onOpenDebug = { [weak self] t in self?.openDebug(t) }
        }
        installHotkeys()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(toggle)
        hosting = SizingHostingView(rootView: PanelView(m: model))
        hosting.onResize = { [weak self] in
            guard let self, let panel = self.panel, panel.isVisible else { return }   // nil while it's built
            DispatchQueue.main.async { self.place() }
        }
        panel = MenuPanel(content: hosting)
        panel.delegate = self
        panel.onCancel = { [weak self] in   // Esc: back from settings, else close
            guard let self else { return }
            MainActor.assumeIsolated {
                if self.model.showSettings { withAnimation(.easeInOut(duration: 0.2)) { self.model.showSettings = false } }
                else { self.hide() }
            }
        }
        updateIcon()
        // When the camera turns on, macOS adds its green indicator to the menu bar and the
        // icons shift; keep the open menu under ours.
        if let bw = item.button?.window {
            NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: bw, queue: .main) {
                [weak self] _ in if let self, self.panel.isVisible { self.place() }
            }
        }
    }

    func applicationWillTerminate(_ n: Notification) {
        MainActor.assumeIsolated { model?.stopServer() }
    }

    func updateIcon() {
        MainActor.assumeIsolated {
            let name: String
            if model.state == nil || model.error != nil { name = "video.slash" }
            else if model.turnedAway { name = "eye.slash" }
            else if model.trackMode == .on { name = "person.crop.square.badge.video" }
            else { name = "video" }
            let img = NSImage(systemSymbolName: name, accessibilityDescription: "Pocket 3")
                ?? NSImage(systemSymbolName: "video", accessibilityDescription: "Pocket 3")
            img?.isTemplate = true
            item?.button?.image = img
            item?.button?.toolTip = model.turnedAway ? "Pocket 3 · turned away" : model.trackMode == .on ? "Pocket 3 · tracking" : "Pocket 3"
        }
    }

    @objc func toggle() {
        if panel.isVisible { hide() }
        // A click on the icon first takes focus from the open menu, which closes it; don't
        // let that same click open it again.
        else if CACurrentMediaTime() - lastHide > 0.25 { show() }
    }

    func show() {
        guard !panel.isVisible else { return }
        MainActor.assumeIsolated { model.popoverOpen = true; model.refresh() }
        NSApp.activate(ignoringOtherApps: true)
        place()
        panel.makeKeyAndOrderFront(nil)
    }

    func hide() {
        if panel.isVisible {
            panel.orderOut(nil)
            lastHide = CACurrentMediaTime()
        }
        MainActor.assumeIsolated { model.popoverOpen = false }   // always: this stops the preview camera
    }

    /// Put the menu under the icon, on the icon's display: left edge at the icon, slid left
    /// only as far as needed to fit, never off-screen. The top stays put when the content
    /// grows or shrinks.
    func place() {
        guard let b = item.button, let bw = b.window else { return }
        let icon = bw.convertToScreen(b.convert(b.bounds, to: nil))
        let screen = bw.screen ?? NSScreen.screens.first { $0.frame.intersects(icon) } ?? NSScreen.main!
        let visible = screen.visibleFrame, margin: CGFloat = 6
        let size = hosting.fittingSize
        let top = min(icon.minY, visible.maxY) - 4
        let height = min(size.height, top - visible.minY - margin)
        let x = max(visible.minX + margin, min(icon.minX, visible.maxX - margin - size.width))
        panel.setFrame(NSRect(x: x, y: top - height, width: size.width, height: height), display: true)
    }

    func windowDidResignKey(_ n: Notification) {   // clicked elsewhere
        if (n.object as? NSWindow) === panel { hide() }
    }

    func windowWillClose(_ n: Notification) {
        guard let w = n.object as? NSWindow, w === debugWindow else { return }
        // Made afresh next time, so the camera and the room's 3D view start (and stop) again.
        MainActor.assumeIsolated { model.tracker.setDebug(false, nil); model.locating(false) }
        debugWindow = nil
    }

    /// The Debug window: the camera frame with everything Follow me, the hand gesture and
    /// the horizon find drawn on top, one tab each, and the room scan.
    func openDebug(_ tab: DebugTab? = nil) {
        hide()
        NSApp.activate(ignoringOtherApps: true)
        MainActor.assumeIsolated {
            let feed = debugFeed
            let was = model.debugTab
            if let tab { model.debugTab = tab }
            if let w = debugWindow { w.makeKeyAndOrderFront(nil); return }
            if tab == nil && was == .room { model.debugTab = .follow }
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 640),
                             styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            w.title = "Debug"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: DebugWindowView(feed: feed, m: model))
            w.center()
            w.delegate = self
            debugWindow = w
            w.makeKeyAndOrderFront(nil)
            if model.debugTab != .room { model.tracker.setDebug(true) { [weak feed] d in feed?.d = d } }
        }
    }

    /// The room scan: the Debug window's Room tab.
    func openRoom() { openDebug(.room) }

    func openSettings() {
        show()
        MainActor.assumeIsolated { model.showSettings = true }
    }

    @objc func handleURL(_ e: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        let url = e.paramDescriptor(forKeyword: keyDirectObject)?.stringValue ?? ""
        let action = url.replacingOccurrences(of: "pocket3bar://", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        DispatchQueue.main.async { self.perform(action) }
    }

    /// One place for everything a shortcut or a pocket3bar:// link can do:
    ///   show, settings, follow, hold, free, track[/off], level, flip,
    ///   shot/N, save/N, zoom/in, zoom/out, zoom/2.5, room/map, room/3d, room/ceiling
    func perform(_ action: String) {
        MainActor.assumeIsolated {
            let parts = action.lowercased().split(separator: "/").map(String.init)
            let m = model!
            func say(_ t: String, _ sym: String) {
                if !panel.isVisible { hud.show(t, symbol: sym, below: iconFrame) }
            }
            switch (parts.first ?? "", parts.count > 1 ? parts[1] : nil) {
            case ("show", _): show()
            case ("settings", _): openSettings()
            case ("debug", _): openDebug()
            case ("horizon", _): MainActor.assumeIsolated { model.findHorizon() }
            case ("room", let v):
                openRoom()
                if v == "map" { m.room.show3D = false } else if v == "3d" { m.room.show3D = true }
                if v == "ceiling" { m.room.showCeiling.toggle() }
            case ("scan", _): openRoom(); m.scanRoom()
            case ("build3d", _): openRoom(); m.buildRoom3D()
            case ("cancel-scan", _): m.cancelScan()
            case ("follow", _), ("track", nil), ("track", "on"):
                m.setFraming(.follow); say("Follow me", "person.crop.square.badge.video")
            case ("hold", _), ("track", "off"), ("track-off", _):
                m.setFraming(.hold); say("Holding the shot", "lock")
            case ("free", _):
                m.setFraming(.free); say("Moving freely", "wind")
            case ("toggle-follow", _):
                if m.framing == .follow { m.setFraming(.hold); say("Follow me off", "lock") }
                else { m.setFraming(.follow); say("Follow me", "person.crop.square.badge.video") }
            case ("level", _): m.recentre(); say("Level", "scope")
            case ("flip", _): m.flip(); say("Turning round", "arrow.triangle.2.circlepath")
            case ("privacy", _), ("away", _):
                m.privacy(); say(m.turnedAway ? "Turned away" : "Turned back", m.turnedAway ? "eye.slash" : "eye")
            case ("shot", let n?):
                guard let i = Int(n), (1...4).contains(i) else { return }
                if m.state?.presets[n] != nil { m.preset(i, save: false); say("Shot \(i)", "rectangle.on.rectangle") }
                else { say("Shot \(i) is empty", "rectangle.dashed") }
            case ("save", let n?):
                guard let i = Int(n), (1...4).contains(i) else { return }
                m.preset(i, save: true); say("Saved shot \(i)", "plus.rectangle.on.rectangle")
            case ("move", _):
                // move/<to>/<secs> or move/<from>/<to>/<secs>: a slow move to a saved shot.
                let n = parts.dropFirst().compactMap { Int($0) }
                guard n.count == parts.count - 1, n.count == 2 || n.count == 3, let secs = n.last,
                      let to = n.dropLast().last, (1...4).contains(to) else { return }
                let from = n.count == 3 ? n[0] : nil
                guard m.state?.presets[String(to)] != nil, from.map({ m.state?.presets[String($0)] != nil }) ?? true else {
                    say("That shot is empty", "rectangle.dashed"); return
                }
                m.slowMove(to: to, from: from, dur: Double(secs))
                say("Slow move to shot \(to) · " + Model.durationText(Double(secs)), "film")
            case ("push", let v?):
                // push/in/<secs> or push/out/<secs>: a slow zoom, keeping the aim.
                guard v == "in" || v == "out", parts.count == 3, let secs = Double(parts[2]) else { return }
                m.slowZoom(in: v == "in", dur: secs)
                say("Slow zoom \(v) · " + Model.durationText(secs), "film")
            case ("stop", _): m.stopMove(); say("Stopped", "stop.fill")
            case ("zoom", let v?):
                let z: Double?
                switch v {
                case "in": z = m.zoomStep(0.5)
                case "out": z = m.zoomStep(-0.5)
                default:
                    z = Double(v).map { v in m.state.map { min($0.ranges.zoom[1], max($0.ranges.zoom[0], v)) } ?? v }
                    if let z { m.post("api/zoom", ["zoom": z]) }
                }
                if let z { say(String(format: "Zoom %.1f×", z), "plus.magnifyingglass") }
            default:
                debugLog("unknown action: \(action)")
            }
        }
    }

    var iconFrame: NSRect? {
        guard let b = item?.button, let w = b.window else { return nil }
        return w.convertToScreen(b.convert(b.bounds, to: nil))
    }

    func installHotkeys() {
        hotkeys?.remove(); hotkeys = nil
        MainActor.assumeIsolated {
            guard model.hotkeysOn else { model.hotkeysTaken = []; return }
            let co = Shortcuts.ctrlOpt, cos = co | shiftKey
            var keys: [HotKeys.Key] = []
            let act = { [weak self] (a: String) in { () -> Void in DispatchQueue.main.async { self?.perform(a) } } }
            for (i, code) in [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4].enumerated() {
                keys.append(.init(code: code, mods: co, name: "⌃⌥\(i + 1)", down: act("shot/\(i + 1)")))
                keys.append(.init(code: code, mods: cos, name: "⌃⌥⇧\(i + 1)", down: act("save/\(i + 1)")))
            }
            keys.append(.init(code: kVK_ANSI_T, mods: co, name: "⌃⌥T", down: act("toggle-follow")))
            keys.append(.init(code: kVK_ANSI_L, mods: co, name: "⌃⌥L", down: act("level")))
            keys.append(.init(code: kVK_ANSI_F, mods: co, name: "⌃⌥F", down: act("flip")))
            keys.append(.init(code: kVK_ANSI_H, mods: co, name: "⌃⌥H", down: act("privacy")))
            keys.append(.init(code: kVK_ANSI_P, mods: co, name: "⌃⌥P", down: { [weak self] in DispatchQueue.main.async { self?.toggle() } }))
            keys.append(.init(code: kVK_UpArrow, mods: cos, name: "⌃⌥⇧↑", down: act("zoom/in")))
            keys.append(.init(code: kVK_DownArrow, mods: cos, name: "⌃⌥⇧↓", down: act("zoom/out")))
            for (code, name) in [(kVK_LeftArrow, "←"), (kVK_RightArrow, "→"), (kVK_UpArrow, "↑"), (kVK_DownArrow, "↓")] {
                keys.append(.init(code: code, mods: co, name: "⌃⌥" + name, down: { [weak self] in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.model.arrowDown(UInt16(code)) } }
                }))
            }
            let h = HotKeys(keys)
            hotkeys = h
            model.hotkeysTaken = h.taken
            if !h.taken.isEmpty { debugLog("shortcuts already taken: \(h.taken)") }
        }
    }
}

@main
struct Main {
    static func main() {
        let app = NSApplication.shared
        let d = AppDelegate()
        app.delegate = d
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
