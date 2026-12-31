import SwiftUI

// Menu bar app that keeps a stream open and logs when it is interrupted.
// Overrides: open StreamCheck.app --args -url https://... -history /path/to/file.jsonl
let streamURL = UserDefaults.standard.string(forKey: "url")
    ?? "https://live.amperwave.net/manifest/audacy-knxamaac-imc"
// One event per line, oldest first.
let historyURL = UserDefaults.standard.string(forKey: "history").map { URL(fileURLWithPath: $0) }
    ?? URL.applicationSupportDirectory.appending(path: "StreamCheck/history.jsonl")

struct Event: Codable, Identifiable {
    enum Kind: String, Codable {
        case connected, interrupted, restored    // the stream
        case exited, exitMissing                 // the app
    }

    var id = UUID()
    let time: Date
    let kind: Kind
    var url = streamURL
    var errorCode: Int?     // interrupted only: URLError code, HTTP status, or 0 if the server ended the stream
    var outage: Int?        // restored only, in seconds

    var label: String {
        switch kind {
            case .connected: "Connected"
            case .restored: "Restored after \(outage ?? 0)s"
            case .exited: "App exited"
            case .exitMissing: "No exit entry found for the last run"
            case .interrupted:
                switch errorCode {
                    case 0: "Error: server ended the stream"
                    case let status? where status >= 400: "Error: HTTP \(status)"
                    case URLError.timedOut.rawValue: "Timeout"
                    case URLError.notConnectedToInternet.rawValue: "Error: no internet connection"
                    case URLError.cannotFindHost.rawValue, URLError.dnsLookupFailed.rawValue:
                        "Error: hostname lookup failed"
                    case URLError.cannotConnectToHost.rawValue: "Error: could not connect"
                    default: "Error: transfer failed"
                }
        }
    }

    var color: Color {
        switch kind {
            case .connected, .restored: .green
            case .interrupted: .red
            case .exited: .secondary
            case .exitMissing: .orange
        }
    }
}

// One attempt at the stream. App Transport Security limits it, and any redirect, to HTTPS.
final class Probe: NSObject, URLSessionDataDelegate {
    private let onConnect: (Date) -> Void    // both are called on the main queue
    private let onEnd: (Int, Date) -> Void
    private let timer: DispatchSourceTimer
    private var task: URLSessionDataTask?

    // Used only on the session's serial queue, which the timer shares.
    private var redirects = 0
    private var responded = false
    private var received = 0
    private var seconds = 0
    private var bytesThisSecond = 0
    private var recentSeconds: [Int] = []
    private var failure: Int?

    init(url: URL, onConnect: @escaping (Date) -> Void, onEnd: @escaping (Int, Date) -> Void) {
        self.onConnect = onConnect
        self.onEnd = onEnd
        let queue = DispatchQueue(label: "probe")
        timer = DispatchSource.makeTimerSource(queue: queue)
        super.init()

        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        config.timeoutIntervalForResource = 10 * 365 * 86400    // the default ends streams after 7 days
        let operations = OperationQueue()
        operations.maxConcurrentOperationCount = 1
        operations.underlyingQueue = queue
        let session = URLSession(configuration: config, delegate: self, delegateQueue: operations)
        let task = session.dataTask(with: url)
        self.task = task
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.resume()
        task.resume()
        session.finishTasksAndInvalidate()    // releases this object once the task ends
    }

    private func fail(_ code: Int) {
        guard failure == nil else { return }
        failure = code
        task?.cancel()
    }

    // Times out after 12s without a response, or 10s averaging under 1000 bytes/s.
    private func tick() {
        seconds += 1
        guard responded else {
            if seconds >= 12 { fail(URLError.timedOut.rawValue) }
            return
        }
        recentSeconds.append(bytesThisSecond)
        bytesThisSecond = 0
        if recentSeconds.count > 10 { recentSeconds.removeFirst() }
        if recentSeconds.count == 10, recentSeconds.reduce(0, +) < 10_000 {
            fail(URLError.timedOut.rawValue)
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        redirects += 1
        if redirects > 5 { fail(URLError.httpTooManyRedirects.rawValue) }
        completionHandler(failure == nil ? request : nil)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        responded = true
        timer.schedule(deadline: .now() + 1, repeating: 1)    // so the first speed sample is a full second
        if let status = (response as? HTTPURLResponse)?.statusCode, status >= 400 { fail(status) }
        completionHandler(failure == nil ? .allow : .cancel)
    }

    // 4 KiB of data counts as connected.
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let wasConnected = received >= 4096
        received += data.count
        bytesThisSecond += data.count
        if !wasConnected, received >= 4096 {
            let now = Date()
            DispatchQueue.main.async { self.onConnect(now) }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        timer.cancel()
        let code = failure ?? error.map { ($0 as NSError).code } ?? 0
        let now = Date()
        DispatchQueue.main.async { self.onEnd(code, now) }
    }
}

final class Monitor: ObservableObject {
    @Published var interrupted = false
    @Published var events: [Event] = []    // newest first, including earlier runs
    @Published var saveFailed = false

    private var lost: Date?
    private var unsaved: [Event] = []    // oldest first; retried with the next event
    private var activity: NSObjectProtocol?
    private var signals: [DispatchSourceSignal] = []

    init() {
        loadHistory()
        // If the last run ended mid-outage on the same URL, carry on with that outage. Its length then
        // includes time the app was closed, since when the stream returned is unknown.
        if let last = events.first(where: { $0.kind != .exited && $0.kind != .exitMissing }),
           last.kind == .interrupted, last.url == streamURL {
            lost = last.time
            interrupted = true
        }
        // The last run crashed, was force quit, or couldn't save its exit.
        if let last = events.first, last.kind != .exited {
            record(Event(time: Date(), kind: .exitMissing))
        }
        // Keep App Nap from delaying detection while no window is visible.
        activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "Monitoring stream")
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.record(Event(time: Date(), kind: .exited)) }
        // Quit normally when killed, so the exit is recorded.
        signals = [SIGTERM, SIGINT, SIGHUP].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { NSApplication.shared.terminate(nil) }
            source.resume()
            return source
        }
        probe()
    }

    private func probe() {
        guard let url = URL(string: streamURL) else {
            return didDisconnect(URLError.badURL.rawValue, at: Date())
        }
        _ = Probe(url: url, onConnect: { self.didConnect(at: $0) }, onEnd: { code, time in
            self.didDisconnect(code, at: time)
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self.probe() }
        })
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

    private func didDisconnect(_ code: Int, at now: Date) {
        guard lost == nil else { return }
        lost = now
        interrupted = true
        record(Event(time: now, kind: .interrupted, errorCode: code))
    }

    private func record(_ event: Event) {
        events.insert(event, at: 0)
        if events.count > 5000 { events.removeLast() }
        unsaved.append(event)
        do {
            try saveHistory()
            saveFailed = false
        } catch {
            saveFailed = true
        }
    }

    private func saveHistory() throws {
        try FileManager.default.createDirectory(
            at: historyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let descriptor = open(historyURL.path, O_RDWR | O_CREAT | O_APPEND, 0o644)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)

        let newline = Data("\n".utf8)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes    // keeps URLs readable

        // A write cut short leaves a partial last line; end it so it can't damage the next one.
        let end = try file.seekToEnd()
        if end > 0 {
            try file.seek(toOffset: end - 1)
            if try file.read(upToCount: 1) != newline { try file.write(contentsOf: newline) }
        }
        while let event = unsaved.first {
            try file.write(contentsOf: encoder.encode(event) + newline)
            unsaved.removeFirst()
        }
    }

    private func loadHistory() {
        // Unreadable lines are skipped but stay in the file, since saving only ever appends.
        guard let data = try? Data(contentsOf: historyURL) else { return }
        let lines = data.split(separator: UInt8(ascii: "\n"))
        events = lines.compactMap { try? JSONDecoder().decode(Event.self, from: $0) }
            .suffix(5000).reversed()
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
                Text(event.label).foregroundStyle(event.color)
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
