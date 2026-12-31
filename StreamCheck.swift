import SwiftUI

// Menu bar app that keeps a public and a LAN stream open and logs when either has a problem.
// Overrides: open StreamCheck.app --args -publicURL https://... -lanURL http://... -history /path/to/file.jsonl

// One event per line, oldest first.
let historyURL = UserDefaults.standard.string(forKey: "history").map { URL(fileURLWithPath: $0) }
    ?? URL.applicationSupportDirectory.appending(path: "StreamCheck/history.jsonl")

// Lets only one copy run, wherever it was launched from. The system drops the lock when the app ends,
// even if it crashes.
enum SingleInstance {
    static let showWindow = Notification.Name("local.streamcheck.showWindow")
    private static var lock: Int32 = -1

    // If another copy is running, has it show its window and quits this one.
    static func claim() {
        let folder = URL.applicationSupportDirectory.appending(path: "StreamCheck")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        lock = open(folder.appending(path: "lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) != 0, errno == EWOULDBLOCK else { return }
        DistributedNotificationCenter.default().postNotificationName(
            showWindow, object: nil, userInfo: nil, deliverImmediately: true)
        exit(0)
    }
}

enum Setup: String, Codable, CaseIterable {
    case publicStream = "public"
    case lan

    var title: String {
        switch self {
            case .publicStream: "Public"
            case .lan: "LAN"
        }
    }

    // Empty if the stream isn't monitored.
    var savedURL: String {
        get { UserDefaults.standard.string(forKey: rawValue + "URL") ?? defaultURL }
        nonmutating set { UserDefaults.standard.set(newValue, forKey: rawValue + "URL") }
    }

    private var defaultURL: String {
        switch self {
            case .publicStream: "https://live.amperwave.net/manifest/audacy-knxamaac-imc"
            case .lan: ""
        }
    }
}

func parseStreamURL(_ text: String) -> URL? {
    guard let url = URL(string: text, encodingInvalidCharacters: false),
          let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
          let host = url.host(), !host.isEmpty
    else { return nil }
    return url
}

struct Event: Codable, Identifiable {
    enum Kind: String, Codable {
        case connected, restored
        case interrupted            // an outage: the server can't be reached, or the data stopped
        case badResponse            // a URL issue: the server answered, but not with a stream
        case exited, exitMissing    // the app
    }

    var id = UUID()
    let time: Date
    let kind: Kind
    var setup: Setup?       // this and the URL are missing for the app's own events
    var url: String?
    var errorCode: Int?     // interrupted and badResponse: URLError code, HTTP status, or 0 if the stream ended
    var outage: Int?        // length in seconds of the outage this event ended

    var label: String {
        switch kind {
            case .connected: "Connected"
            case .restored: "Restored after \(outage ?? 0)s"
            case .interrupted: "Outage: \(reason)"
            case .badResponse:
                "URL issue: \(reason)" + (outage.map { " (outage ended after \($0)s)" } ?? "")
            case .exited: "App exited"
            case .exitMissing: "No exit entry found for the last run"
        }
    }

    private var reason: String {
        switch errorCode {
            case 0: kind == .interrupted ? "server ended the stream" : "ended without a stream"
            case let status? where status >= 400: "HTTP \(status)"
            case URLError.timedOut.rawValue: "timed out"
            case URLError.notConnectedToInternet.rawValue:
                // macOS reports a denied Local Network permission this way too.
                setup == .lan ? "no network, or Local Network access denied" : "no internet connection"
            case URLError.cannotFindHost.rawValue, URLError.dnsLookupFailed.rawValue:
                "hostname lookup failed"
            case URLError.cannotConnectToHost.rawValue: "could not connect"
            case URLError.networkConnectionLost.rawValue: "connection lost"
            case URLError.badURL.rawValue: "invalid URL"
            case URLError.cannotDecodeContentData.rawValue: "not an audio stream"
            case URLError.httpTooManyRedirects.rawValue: "too many redirects"
            case URLError.secureConnectionFailed.rawValue: "no secure connection"
            case let code? where Probe.certificateErrors.contains(code): "invalid certificate"
            default: kind == .interrupted ? "transfer failed" : "unexpected response"
        }
    }

    var color: Color {
        switch kind {
            case .connected, .restored: .green
            case .interrupted: .red
            case .badResponse, .exitMissing: .orange
            case .exited: .secondary
        }
    }
}

// One attempt at a stream. Plain HTTP is allowed, since LAN servers rarely have certificates.
final class Probe: NSObject, URLSessionDataDelegate {
    struct Failure {
        let code: Int
        let isOutage: Bool    // otherwise the server answered, but not with a stream
        let time: Date        // for an outage, when data last arrived
    }

    static let certificateErrors = Set([
        URLError.serverCertificateUntrusted, .serverCertificateHasBadDate,
        .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
    ].map(\.rawValue))
    private static let responseErrors = certificateErrors.union([
        URLError.badURL, .unsupportedURL, .httpTooManyRedirects, .redirectToNonExistentLocation,
        .badServerResponse, .cannotParseResponse, .cannotDecodeRawData, .cannotDecodeContentData,
        .zeroByteResource, .userAuthenticationRequired, .clientCertificateRequired,
        .clientCertificateRejected, .secureConnectionFailed,
    ].map(\.rawValue))

    private let onConnect: (Date) -> Void    // both are called on the main queue
    private let onEnd: (Failure) -> Void
    private let timer: DispatchSourceTimer
    private var task: URLSessionDataTask?

    // Used only on the session's serial queue, which the timer shares.
    private var redirects = 0
    private var responded = false
    private var received = 0
    private var lastData: Date?
    private var connected: Bool { received >= 4096 }
    private var seconds = 0
    private var bytesThisSecond = 0
    private var recentSeconds: [Int] = []
    private var failure: Int?

    init(url: URL, onConnect: @escaping (Date) -> Void, onEnd: @escaping (Failure) -> Void) {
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

    func stop() { task?.cancel() }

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
        if let status = (response as? HTTPURLResponse)?.statusCode, status >= 400 {
            fail(status)
        } else if response.mimeType?.lowercased().hasPrefix("text/") == true {
            fail(URLError.cannotDecodeContentData.rawValue)    // a web page, such as a router's login
        }
        completionHandler(failure == nil ? .allow : .cancel)
    }

    // 4 KiB of data counts as connected.
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let wasConnected = connected
        let now = Date()
        received += data.count
        bytesThisSecond += data.count
        lastData = now
        if !wasConnected, connected {
            DispatchQueue.main.async { self.onConnect(now) }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        timer.cancel()
        let code = failure ?? error.map { ($0 as NSError).code } ?? 0
        // A stream that ends before it connected was never a stream, such as a playlist.
        let isOutage = code == 0 ? connected : code < 400 && !Self.responseErrors.contains(code)
        let now = Date()
        let failure = Failure(code: code, isOutage: isOutage, time: isOutage ? lastData ?? now : now)
        DispatchQueue.main.async { self.onEnd(failure) }
    }
}

final class Monitor: ObservableObject {
    enum Status {
        case off, connecting, connected, urlIssue
        case outage(since: Date)

        var label: String {
            switch self {
                case .off: "Not set"
                case .connecting: "Connecting…"
                case .connected: "Connected"
                case .urlIssue: "URL issue"
                case .outage: "Outage"
            }
        }
    }

    struct Stream {
        var url = ""
        var status = Status.off
        var probe: Probe?
        var attempt = 0    // callbacks and retries from earlier attempts are ignored
    }

    @Published private(set) var streams: [Setup: Stream] = [:]
    @Published private(set) var events: [Event] = []    // newest first, including earlier runs
    @Published private(set) var saveFailed = false

    private var unsaved: [Event] = []    // oldest first; retried with the next event
    private var sleeps = 0
    private var activity: NSObjectProtocol?
    private var signals: [DispatchSourceSignal] = []

    var hasOutage: Bool {
        streams.values.contains { if case .outage = $0.status { true } else { false } }
    }
    var hasURLIssue: Bool {
        streams.values.contains { if case .urlIssue = $0.status { true } else { false } }
    }

    init() {
        loadHistory()
        for setup in Setup.allCases {
            let url = setup.savedURL
            var stream = Stream(url: url, status: url.isEmpty ? .off : .connecting)
            // If the last run ended with a problem on the same URL, carry on with it. An outage's length
            // then includes time the app was closed, since when the stream returned is unknown.
            if !url.isEmpty, let last = events.first(where: { $0.setup == setup }), last.url == url {
                if last.kind == .interrupted { stream.status = .outage(since: last.time) }
                if last.kind == .badResponse { stream.status = .urlIssue }
            }
            streams[setup] = stream
        }
        // The last run crashed, was force quit, or couldn't save its exit.
        if let last = events.first, last.kind != .exited {
            record(Event(time: Date(), kind: .exitMissing))
        }
        // Keep App Nap from delaying detection while no window is visible.
        activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "Monitoring streams")
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.record(Event(time: Date(), kind: .exited)) }
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.willSleep() }
        workspace.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.didWake() }
        // Quit normally when killed, so the exit is recorded.
        signals = [SIGTERM, SIGINT, SIGHUP].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { NSApplication.shared.terminate(nil) }
            source.resume()
            return source
        }
        Setup.allCases.forEach(probe)
    }

    func setURL(_ url: String, for setup: Setup) {
        guard url != streams[setup]!.url else { return }
        setup.savedURL = url
        stop(setup)
        streams[setup]!.url = url
        streams[setup]!.status = url.isEmpty ? .off : .connecting
        probe(setup)
    }

    // Sleep drops the connections, which is not an outage.
    private func willSleep() {
        sleeps += 1
        for setup in Setup.allCases {
            stop(setup)
            if case .connected = streams[setup]!.status { streams[setup]!.status = .connecting }
        }
    }

    // Gives the network time to come back.
    private func didWake() {
        let sleep = sleeps
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
            guard sleep == self.sleeps else { return }
            for setup in Setup.allCases where self.streams[setup]!.probe == nil { self.probe(setup) }
        }
    }

    private func stop(_ setup: Setup) {
        streams[setup]!.attempt += 1
        streams[setup]!.probe?.stop()
        streams[setup]!.probe = nil
    }

    private func probe(_ setup: Setup) {
        stop(setup)
        let stream = streams[setup]!
        guard !stream.url.isEmpty else { return }
        guard let url = parseStreamURL(stream.url) else {
            return didFail(setup, .init(code: URLError.badURL.rawValue, isOutage: false, time: Date()))
        }
        let isCurrent = { self.streams[setup]!.attempt == stream.attempt }
        streams[setup]!.probe = Probe(url: url, onConnect: {
            if isCurrent() { self.didConnect(setup, at: $0) }
        }, onEnd: { failure in
            guard isCurrent() else { return }
            self.didFail(setup, failure)
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                if isCurrent() { self.probe(setup) }
            }
        })
    }

    private func didConnect(_ setup: Setup, at now: Date) {
        let outage = endedOutage(setup, at: now)
        streams[setup]!.status = .connected
        record(Event(
            time: now, kind: outage == nil ? .connected : .restored, setup: setup,
            url: streams[setup]!.url, outage: outage))
    }

    // Only a change of problem is recorded, not each failed retry.
    private func didFail(_ setup: Setup, _ failure: Probe.Failure) {
        switch (streams[setup]!.status, failure.isOutage) {
            case (.outage, true), (.urlIssue, false): return
            default: break
        }
        // A server that answers is reachable, so a URL issue ends an outage.
        let outage = failure.isOutage ? nil : endedOutage(setup, at: failure.time)
        streams[setup]!.status = failure.isOutage ? .outage(since: failure.time) : .urlIssue
        record(Event(
            time: failure.time, kind: failure.isOutage ? .interrupted : .badResponse, setup: setup,
            url: streams[setup]!.url, errorCode: failure.code, outage: outage))
    }

    private func endedOutage(_ setup: Setup, at now: Date) -> Int? {
        guard case .outage(let since) = streams[setup]!.status else { return nil }
        return Int(now.timeIntervalSince(since).rounded())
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
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Table(monitor.events) {
            TableColumn("Time") { event in
                Text(event.time, format: .dateTime.month().day().hour().minute().second())
                    .monospacedDigit()
            }
            .width(150)
            TableColumn("Stream") { event in
                Text(event.setup?.title ?? "")
            }
            .width(50)
            TableColumn("Event") { event in
                Text(event.label).foregroundStyle(event.color).help(event.url ?? "")
            }
        }
        .overlay {
            if monitor.events.isEmpty {
                Text(monitor.streams.values.allSatisfy(\.url.isEmpty) ? "No streams set" : "Connecting…")
                    .foregroundStyle(.secondary)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if monitor.saveFailed {
                Text("Can't save history").foregroundStyle(.red).padding(6)
            }
        }
        .toolbar {
            Button("Settings", systemImage: "gearshape") { openWindow(id: "settings") }
        }
        .frame(minWidth: 460, minHeight: 200)
    }
}

// A class because @State needs a compiler plugin that the Command Line Tools lack.
final class Drafts: ObservableObject {
    @Published var urls: [Setup: String] = [:]
}

struct SettingsView: View {
    let monitor: Monitor
    @Environment(\.dismiss) private var dismiss
    @StateObject private var drafts = Drafts()

    private func draft(_ setup: Setup) -> String {
        (drafts.urls[setup] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func isValid(_ setup: Setup) -> Bool {
        draft(setup).isEmpty || parseStreamURL(draft(setup)) != nil
    }

    var body: some View {
        Form {
            ForEach(Setup.allCases, id: \.self) { setup in
                TextField(
                    "\(setup.title) stream URL",
                    text: Binding(get: { drafts.urls[setup] ?? "" }, set: { drafts.urls[setup] = $0 }),
                    prompt: Text("Not monitored"))
                if !isValid(setup) {
                    Text("Enter a full http:// or https:// URL, or leave it empty.")
                        .font(.callout).foregroundStyle(.red)
                }
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    for setup in Setup.allCases { monitor.setURL(draft(setup), for: setup) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!Setup.allCases.allSatisfy(isValid))
            }
        }
        .padding()
        .frame(width: 520)
        .onAppear { drafts.urls = monitor.streams.mapValues(\.url) }
    }
}

struct TrayMenu: View {
    @ObservedObject var monitor: Monitor
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        ForEach(Setup.allCases, id: \.self) { setup in
            Text("\(setup.title): \(monitor.streams[setup]!.status.label)")
        }
        Divider()
        Button("Show Window") { show("events") }
        Button("Settings…") { show("settings") }
        Button("Quit") { NSApplication.shared.terminate(nil) }
    }

    private func show(_ id: String) {
        openWindow(id: id)
        NSApplication.shared.activate()
    }
}

struct TrayIcon: View {
    @ObservedObject var monitor: Monitor
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            if monitor.hasOutage {
                Image(systemName: "exclamationmark.triangle.fill").accessibilityLabel("Stream outage")
            } else if monitor.hasURLIssue {
                Image(systemName: "questionmark.circle").accessibilityLabel("Stream URL issue")
            } else {
                Image(systemName: "antenna.radiowaves.left.and.right").accessibilityLabel("StreamCheck")
            }
        }
        // The icon is always present, so this works while the window is closed.
        .onReceive(DistributedNotificationCenter.default().publisher(for: SingleInstance.showWindow)) { _ in
            openWindow(id: "events")
            NSApplication.shared.activate()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    // Closing the window keeps monitoring from the tray.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct StreamCheckApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @StateObject private var monitor = Monitor()    // created after init, so only by the one instance

    init() { SingleInstance.claim() }

    var body: some Scene {
        Window("StreamCheck", id: "events") {
            EventsView(monitor: monitor)
        }
        .defaultSize(width: 560, height: 320)
        .defaultLaunchBehavior(.presented)

        Window("StreamCheck Settings", id: "settings") {
            SettingsView(monitor: monitor)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        MenuBarExtra {
            TrayMenu(monitor: monitor)
        } label: {
            TrayIcon(monitor: monitor)
        }
    }
}
