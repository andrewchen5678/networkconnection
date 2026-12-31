import SwiftUI

// Menu bar version of ~/streamcheck.sh, using the same curl flags to detect interruptions.
// Overrides: open StreamCheck.app --args -url https://... -history /path/to/file.json
let streamURL = UserDefaults.standard.string(forKey: "url")
    ?? "https://live.amperwave.net/manifest/audacy-knxamaac-imc"
let historyURL = UserDefaults.standard.string(forKey: "history").map { URL(fileURLWithPath: $0) }
    ?? URL.applicationSupportDirectory.appending(path: "StreamCheck/history.json")

struct Event: Codable, Identifiable {
    enum Kind: String, Codable { case connected, interrupted, restored }

    var id = UUID()
    let time: Date
    let kind: Kind
    var curlCode: Int32?    // interrupted only
    var outage: Int?        // restored only, in seconds

    var label: String {
        switch kind {
            case .connected: "Connected"
            case .restored: "Restored after \(outage ?? 0)s"
            case .interrupted:
                switch curlCode {
                    case 28: "Timeout"
                    case 0: "Error: server ended the stream"
                    case 6: "Error: hostname lookup failed"
                    case 7: "Error: could not connect"
                    case 22: "Error: HTTP error"
                    default: "Error: transfer failed"
                }
        }
    }
}

final class Monitor: ObservableObject {
    @Published var interrupted = false
    @Published var events: [Event] = []    // newest first, including earlier runs
    @Published var saveFailed = false

    private var lost: Date?
    private var historyProtected = false    // existing file couldn't be loaded; never overwrite it
    private var curl: Process?
    private var stopping = false
    private var activity: NSObjectProtocol?

    init() {
        loadHistory()
        // If the last run ended mid-outage, carry on with that outage. Its length then
        // includes time the app was closed, since when the stream returned is unknown.
        if let last = events.first, last.kind == .interrupted {
            lost = last.time
            interrupted = true
        }
        // Keep App Nap from delaying detection while no window is visible.
        activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "Monitoring stream")
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.stop() }
        Thread.detachNewThread { [weak self] in self?.loop() }
    }

    private func stop() {
        stopping = true
        curl?.terminate()
    }

    // Runs on its own thread; state changes are sent to the main queue in order.
    private func loop() {
        while true {
            autoreleasepool {
                let code = runCurl()
                let now = Date()
                DispatchQueue.main.async { self.didDisconnect(code, at: now) }
            }
            sleep(5)
        }
    }

    private func runCurl() -> Int32 {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.arguments = [
            "-q", "-fsSL", "--proto", "=https", "--max-redirs", "5", "--no-buffer",
            "--limit-rate", "12500000", "--connect-timeout", "12",
            "--speed-limit", "1000", "--speed-time", "10",
            "--globoff", "--", streamURL,
        ]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return -1 }
        DispatchQueue.main.async { self.curl = process }

        // 4 KiB of data counts as connected; then drain until curl exits.
        let feed = pipe.fileHandleForReading
        if let first = try? feed.read(upToCount: 4096), first.count == 4096 {
            let now = Date()
            DispatchQueue.main.async { self.didConnect(at: now) }
            while autoreleasepool(invoking: {
                (try? feed.read(upToCount: 4096))?.isEmpty == false
            }) {}
        }
        process.waitUntilExit()
        // Report signals the way a shell does (128 + signal).
        return process.terminationStatus + (process.terminationReason == .uncaughtSignal ? 128 : 0)
    }

    private func didConnect(at now: Date) {
        if let lost {
            let seconds = Int(now.timeIntervalSince(lost).rounded())
            record(Event(time: now, kind: .restored, outage: seconds))
        } else {
            record(Event(time: now, kind: .connected))
        }
        lost = nil
        interrupted = false
    }

    private func didDisconnect(_ code: Int32, at now: Date) {
        guard !stopping, lost == nil else { return }
        lost = now
        interrupted = true
        record(Event(time: now, kind: .interrupted, curlCode: code))
    }

    private func record(_ event: Event) {
        events.insert(event, at: 0)
        if events.count > 5000 { events.removeLast() }
        guard !historyProtected else { return }
        do {
            try FileManager.default.createDirectory(
                at: historyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Atomic, so a crash mid-save can't leave a damaged file.
            try JSONEncoder().encode(events).write(to: historyURL, options: .atomic)
            saveFailed = false
        } catch {
            saveFailed = true
        }
    }

    private func loadHistory() {
        do {
            events = try JSONDecoder().decode([Event].self, from: Data(contentsOf: historyURL))
        } catch CocoaError.fileReadNoSuchFile {
            // First run.
        } catch is DecodingError {
            // Keep a damaged file aside instead of overwriting it.
            let name = "history-unreadable-\(Int(Date().timeIntervalSince1970)).json"
            do {
                try FileManager.default.moveItem(
                    at: historyURL, to: historyURL.deletingLastPathComponent().appending(path: name))
            } catch {
                historyProtected = true
            }
        } catch {
            historyProtected = true
        }
        saveFailed = historyProtected
    }
}

struct EventsView: View {
    @ObservedObject var monitor: Monitor

    var body: some View {
        Table(monitor.events) {
            TableColumn("Time") { event in
                Text(event.time, format: .dateTime.month().day().hour().minute().second())
                    .monospacedDigit()
            }
            .width(150)
            TableColumn("Event") { event in
                Text(event.label).foregroundStyle(event.kind == .interrupted ? .red : .green)
            }
        }
        .overlay {
            if monitor.events.isEmpty { Text("Connecting…").foregroundStyle(.secondary) }
        }
        .safeAreaInset(edge: .bottom) {
            if monitor.saveFailed {
                Text("Can't save history").foregroundStyle(.red).padding(6)
            }
        }
        .frame(minWidth: 380, minHeight: 200)
    }
}

struct TrayMenu: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Show Window") {
            openWindow(id: "events")
            NSApplication.shared.activate()
        }
        Button("Quit") { NSApplication.shared.terminate(nil) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    // Closing the window keeps monitoring from the tray.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct StreamCheckApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @StateObject private var monitor = Monitor()

    var body: some Scene {
        Window("StreamCheck", id: "events") {
            EventsView(monitor: monitor)
        }
        .defaultSize(width: 420, height: 300)
        .defaultLaunchBehavior(.presented)

        MenuBarExtra {
            TrayMenu()
        } label: {
            Image(systemName: monitor.interrupted
                ? "exclamationmark.triangle.fill"
                : "antenna.radiowaves.left.and.right")
                .accessibilityLabel(monitor.interrupted ? "Stream interrupted" : "StreamCheck")
        }
    }
}
