import SwiftUI
import SystemConfiguration

// Menu bar app that keeps a public and a LAN stream open and logs when either has a problem.
// For testing only, launch arguments stand in for the saved settings:
//     open StreamCheck.app --args -publicURL https://... -lanEnabled NO -lanInterface en1
//         -history /path/to/folder

let historyFolder = UserDefaults.standard.string(forKey: "history").map { URL(fileURLWithPath: $0) }
    ?? URL.applicationSupportDirectory.appending(path: "StreamCheck")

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

// The ports in the system's Network settings, in its order: BSD name and title, such as en1 and Wi-Fi (en1).
func networkPorts() -> [(name: String, title: String)] {
    guard let preferences = SCPreferencesCreate(nil, "StreamCheck" as CFString, nil),
          let set = SCNetworkSetCopyCurrent(preferences),
          let services = SCNetworkSetCopyServices(set) as? [SCNetworkService]
    else { return [] }
    let order = SCNetworkSetGetServiceOrder(set) as? [String] ?? []
    func rank(_ service: SCNetworkService) -> Int {
        let id = SCNetworkServiceGetServiceID(service) as String?
        return id.flatMap(order.firstIndex) ?? order.count
    }
    return services.filter(SCNetworkServiceGetEnabled).sorted { rank($0) < rank($1) }.compactMap { service in
        guard let port = SCNetworkServiceGetInterface(service),
              let name = SCNetworkInterfaceGetBSDName(port) as String?
        else { return nil }
        // Some titles already end with the BSD name.
        let title = SCNetworkServiceGetName(service) as String? ?? name
        return (name, title.contains(name) ? title : "\(title) (\(name))")
    }
}

enum Setup: String, CaseIterable {
    case publicStream = "public"
    case lan

    var title: String {
        switch self {
            case .publicStream: "Public"
            case .lan: "LAN"
        }
    }

    // One event per line, oldest first.
    var historyURL: URL { historyFolder.appending(path: rawValue + ".jsonl") }

    var savedURL: String {
        get { UserDefaults.standard.string(forKey: rawValue + "URL") ?? defaultURL }
        nonmutating set { UserDefaults.standard.set(newValue, forKey: rawValue + "URL") }
    }

    // Until it is first set, a stream with a URL is on.
    var savedEnabled: Bool {
        get {
            let key = rawValue + "Enabled"
            return UserDefaults.standard.object(forKey: key) == nil
                ? !savedURL.isEmpty : UserDefaults.standard.bool(forKey: key)
        }
        nonmutating set { UserDefaults.standard.set(newValue, forKey: rawValue + "Enabled") }
    }

    // The network interface the stream is checked over, as a BSD name such as en1. Nil leaves the choice to
    // macOS, which prefers Ethernet, so Wi-Fi is only checked while no cable is plugged in.
    var savedInterface: String? {
        get { UserDefaults.standard.string(forKey: rawValue + "Interface").flatMap { $0.isEmpty ? nil : $0 } }
        nonmutating set { UserDefaults.standard.set(newValue, forKey: rawValue + "Interface") }
    }

    // Nil if this stream can't use the URL. The LAN stream takes only a private IP over plain HTTP, so it
    // never depends on DNS, certificates or the internet.
    func parse(_ text: String) -> URL? {
        guard let url = URL(string: text, encodingInvalidCharacters: false),
              let scheme = url.scheme?.lowercased(), let host = url.host(), !host.isEmpty
        else { return nil }
        switch self {
            case .publicStream: return ["http", "https"].contains(scheme) ? url : nil
            case .lan: return scheme == "http" && isPrivateIP(host) ? url : nil
        }
    }

    var urlHint: String {
        switch self {
            case .publicStream: "Enter a full http:// or https:// URL."
            case .lan: "Enter a private IP, such as http://192.168.1.20:8200/ or http://[fd00::20]:8200/."
        }
    }

    private var defaultURL: String {
        switch self {
            case .publicStream: "https://live.amperwave.net/manifest/audacy-knxamaac-imc"
            case .lan: ""
        }
    }
}

// 10.0.0.0/8, 172.16.0.0/12 or 192.168.0.0/16, written in full, or an IPv6 unique local address (fc00::/7).
func isPrivateIP(_ host: String) -> Bool {
    var address6 = in6_addr()
    if inet_pton(AF_INET6, host, &address6) == 1 {
        return withUnsafeBytes(of: address6) { $0[0] & 0xFE == 0xFC }
    }
    var address = in_addr()
    guard inet_pton(AF_INET, host, &address) == 1 else { return false }
    let ip = UInt32(bigEndian: address.s_addr)
    return ip >> 24 == 10 || ip >> 20 == 0xAC1 || ip >> 16 == 0xC0A8
}

struct Event: Codable, Identifiable {
    enum Kind: String, Codable {
        case connected, restored
        case interrupted            // an outage: the server can't be reached, or the data stopped
        case badResponse            // a URL issue: the server answered, but not with a stream
        case stopped                // turned off in Settings, so earlier problems are not carried on
        case urlChanged             // in Settings, while monitored; earlier problems are not carried on
        case interfaceChanged       // the same, for the network interface
        case exited, exitMissing    // the app, recorded for each monitored stream
        case slept, woke            // the Mac, recorded for each monitored stream
    }

    var id = UUID()
    let time: Date
    let kind: Kind
    let url: String
    var interface: String?  // the network interface in use, or nil if macOS chose it
    var errorCode: Int?     // interrupted and badResponse: URLError code, HTTP status, or 0 if the stream ended
    var outage: Int?        // length in seconds of the outage this event ended

    // The app or the Mac, rather than the stream, so an earlier problem still stands.
    var isSystemEvent: Bool { [.exited, .exitMissing, .slept, .woke].contains(kind) }

    func label(for setup: Setup) -> String {
        switch kind {
            case .connected: "Connected"
            case .restored: "Restored after \(outage ?? 0)s"
            case .interrupted: "Outage: \(reason(for: setup))"
            case .badResponse:
                "URL issue: \(reason(for: setup))" + (outage.map { " (outage ended after \($0)s)" } ?? "")
            case .stopped: "Monitoring turned off"
            case .urlChanged: "URL changed"
            case .interfaceChanged: "Network interface changed to \(interface ?? "automatic")"
            case .exited: "App exited"
            case .exitMissing: "No exit entry found for the last run"
            case .slept: "Mac went to sleep, monitoring paused"
            case .woke: "Mac woke up"
        }
    }

    private func reason(for setup: Setup) -> String {
        switch errorCode {
            case 0: kind == .interrupted ? "server ended the stream" : "ended without a stream"
            case let status? where status >= 300: "HTTP \(status)"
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
            case Probe.cannotBind: "this macOS can't check a chosen network interface"
            case URLError.secureConnectionFailed.rawValue:
                kind == .interrupted ? "connection lost" : "no secure connection"
            case let code? where Probe.certificateErrors.contains(code): "invalid certificate"
            default: kind == .interrupted ? "transfer failed" : "unexpected response"
        }
    }

    var color: Color {
        switch kind {
            case .connected, .restored: .green
            case .interrupted: .red
            case .badResponse, .exitMissing: .orange
            case .stopped, .urlChanged, .interfaceChanged, .exited, .slept, .woke: .secondary
        }
    }
}

// One attempt at a stream, over one network interface if given. The LAN stream is reached directly: no
// redirects and no proxy.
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

    // URLSession has no public way to choose the interface, so this uses NSURLRequest's private one. A
    // request bound to an interface that is down fails, rather than going over another. One bound to an
    // interface that is gone, such as an unplugged adapter, would go over any, so none is made.
    private static let bind = NSSelectorFromString("setBoundInterfaceIdentifier:")
    static let canBind = NSMutableURLRequest.instancesRespond(to: bind)
    static let cannotBind = URLError.cannotLoadFromNetwork.rawValue
    static func isGone(_ interface: String?) -> Bool { interface.map { if_nametoindex($0) == 0 } ?? false }

    private let setup: Setup
    private let interface: String?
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

    init(
        url: URL, setup: Setup, interface: String?,
        onConnect: @escaping (Date) -> Void, onEnd: @escaping (Failure) -> Void
    ) {
        self.setup = setup
        self.interface = interface
        self.onConnect = onConnect
        self.onEnd = onEnd
        let queue = DispatchQueue(label: "probe")
        timer = DispatchSource.makeTimerSource(queue: queue)
        super.init()

        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        if setup == .lan { config.connectionProxyDictionary = [:] }
        config.timeoutIntervalForResource = 10 * 365 * 86400    // the default ends streams after 7 days
        let operations = OperationQueue()
        operations.maxConcurrentOperationCount = 1
        operations.underlyingQueue = queue
        let session = URLSession(configuration: config, delegate: self, delegateQueue: operations)
        let task = session.dataTask(with: bound(URLRequest(url: url)))
        self.task = task
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.resume()
        task.resume()
        session.finishTasksAndInvalidate()    // releases this object once the task ends
    }

    func stop() { task?.cancel() }

    private func bound(_ request: URLRequest) -> URLRequest {
        guard let interface else { return request }
        let copy = (request as NSURLRequest).mutableCopy() as! NSMutableURLRequest
        copy.perform(Self.bind, with: interface)
        return copy as URLRequest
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
        // Without a new request, the redirect itself is the response, which is a URL issue.
        guard setup == .publicStream else { return completionHandler(nil) }
        redirects += 1
        if redirects > 5 { fail(URLError.httpTooManyRedirects.rawValue) }
        if Self.isGone(interface) { fail(URLError.notConnectedToInternet.rawValue) }
        completionHandler(failure == nil ? bound(request) : nil)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        responded = true
        timer.schedule(deadline: .now() + 1, repeating: 1)    // so the first speed sample is a full second
        if let status = (response as? HTTPURLResponse)?.statusCode, status >= 300 {
            fail(status)
        } else if let type = response.mimeType?.lowercased(),
                  ["text/", "image/", "html", "json", "xml", "mpegurl"].contains(where: type.contains) {
            fail(URLError.cannotDecodeContentData.rawValue)    // a web page, API reply or playlist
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
        // A connection dropped during the TLS handshake has the same code as a server that can't do TLS.
        let streamError = (error as NSError?)?.userInfo["_kCFStreamErrorCodeKey"] as? Int
        let dropped = [errSSLClosedNoNotify, errSSLClosedAbort, errSSLClosedGraceful].map(Int.init)
            .contains(streamError)
        // A stream that ends before it connected was never a stream, such as a playlist.
        let isOutage = code == 0 ? connected : code < 300 && (dropped || !Self.responseErrors.contains(code))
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
                case .off: "Off"
                case .connecting: "Connecting…"
                case .connected: "Connected"
                case .urlIssue: "URL issue"
                case .outage: "Outage"
            }
        }

        var color: Color {
            switch self {
                case .off, .connecting: .secondary
                case .connected: .green
                case .urlIssue: .orange
                case .outage: .red
            }
        }
    }

    struct Stream {
        var url: String
        var isEnabled: Bool
        var interface: String?
        var status = Status.off
        var probe: Probe?
        var attempt = 0    // callbacks and retries from earlier attempts are ignored
        var events: [Event] = []     // newest first, including earlier runs
        var unsaved: [Event] = []    // oldest first; retried with the next event
        var historyError: String?

        var isMonitored: Bool { isEnabled && !url.isEmpty }
    }

    @Published private(set) var streams: [Setup: Stream] = [:]

    func interfaceTitle(_ setup: Setup) -> String? {
        streams[setup]!.interface.map { name in networkPorts().first { $0.name == name }?.title ?? name }
    }

    private var sleeps = 0
    private var isAsleep = false
    private var activity: NSObjectProtocol?
    private var signals: [DispatchSourceSignal] = []

    var hasOutage: Bool {
        streams.values.contains { if case .outage = $0.status { true } else { false } }
    }
    var hasURLIssue: Bool {
        streams.values.contains { if case .urlIssue = $0.status { true } else { false } }
    }

    init() {
        for setup in Setup.allCases {
            let url = setup.savedURL
            var stream = Stream(url: url, isEnabled: setup.savedEnabled, interface: setup.savedInterface)
            if stream.isMonitored { stream.status = .connecting }
            stream.events = loadHistory(setup)
            // If the last run ended with a problem on the same URL and interface, carry on with it. An
            // outage's length then includes time the app was closed, since when the stream returned is
            // unknown.
            if stream.isMonitored, let last = stream.events.first(where: { !$0.isSystemEvent }),
               last.url == url, last.interface == stream.interface {
                if last.kind == .interrupted { stream.status = .outage(since: last.time) }
                if last.kind == .badResponse { stream.status = .urlIssue }
            }
            streams[setup] = stream
            // The last run crashed, was force quit, or couldn't save its exit.
            if let last = stream.events.first, last.kind != .exited, last.kind != .stopped {
                recordSystemEvent(.exitMissing, setup)
            }
        }
        // Keep App Nap from delaying detection while no window is visible.
        activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "Monitoring streams")
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in Setup.allCases.forEach { self?.recordSystemEvent(.exited, $0) } }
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

    // Restarts each stream that Settings changes, once, with all of its new settings.
    func configure(_ settings: (Setup) -> (url: String, isEnabled: Bool, interface: String?)) {
        for setup in Setup.allCases {
            let (url, isEnabled, interface) = settings(setup)
            let (oldURL, wasMonitored) = (streams[setup]!.url, streams[setup]!.isMonitored)
            let interfaceChanged = interface != streams[setup]!.interface
            let streamChanged = url != oldURL || isEnabled != streams[setup]!.isEnabled
            guard interfaceChanged || streamChanged else { continue }
            // Only what changed is saved, so a launch argument is never saved as a setting.
            if streamChanged {
                setup.savedURL = url
                setup.savedEnabled = isEnabled
            }
            if interfaceChanged { setup.savedInterface = interface }
            stop(setup)
            streams[setup]!.url = url
            streams[setup]!.isEnabled = isEnabled
            streams[setup]!.interface = interface
            if wasMonitored, !isEnabled {
                record(Event(time: Date(), kind: .stopped, url: oldURL), setup)
            }
            if wasMonitored, isEnabled {
                if url != oldURL { record(Event(time: Date(), kind: .urlChanged, url: url), setup) }
                if interfaceChanged { record(Event(time: Date(), kind: .interfaceChanged, url: url), setup) }
            }
            restart(setup)
        }
    }

    // Starts over with a new connection, without carrying on an earlier problem.
    private func restart(_ setup: Setup) {
        streams[setup]!.status = streams[setup]!.isMonitored ? .connecting : .off
        probe(setup)
    }

    // Sleep drops the connections, which is not an outage. It is recorded, so the history explains the
    // gap and the new connection after it.
    private func willSleep() {
        sleeps += 1
        for setup in Setup.allCases {
            stop(setup)
            if !isAsleep { recordSystemEvent(.slept, setup) }
            if case .connected = streams[setup]!.status { streams[setup]!.status = .connecting }
        }
        isAsleep = true
    }

    // Gives the network time to come back.
    private func didWake() {
        if isAsleep { Setup.allCases.forEach { recordSystemEvent(.woke, $0) } }
        isAsleep = false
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
        guard stream.isMonitored else { return }
        guard let url = setup.parse(stream.url) else {
            return didFail(setup, .init(code: URLError.badURL.rawValue, isOutage: false, time: Date()))
        }
        let isCurrent = { self.streams[setup]!.attempt == stream.attempt }
        let onEnd = { (failure: Probe.Failure) in
            guard isCurrent() else { return }
            self.didFail(setup, failure)
            // A LAN server is the user's own, so it can be retried sooner.
            DispatchQueue.main.asyncAfter(deadline: .now() + (setup == .lan ? 1 : 5)) {
                if isCurrent() { self.probe(setup) }
            }
        }
        // Without a request over the chosen interface, nothing shows that the stream can be reached.
        let interface = stream.interface
        if interface != nil, !Probe.canBind || Probe.isGone(interface) {
            let code = Probe.canBind ? URLError.notConnectedToInternet.rawValue : Probe.cannotBind
            return onEnd(.init(code: code, isOutage: true, time: Date()))
        }
        streams[setup]!.probe = Probe(url: url, setup: setup, interface: interface, onConnect: {
            if isCurrent() { self.didConnect(setup, at: $0) }
        }, onEnd: onEnd)
    }

    private func didConnect(_ setup: Setup, at now: Date) {
        let outage = endedOutage(setup, at: now)
        streams[setup]!.status = .connected
        record(Event(
            time: now, kind: outage == nil ? .connected : .restored,
            url: streams[setup]!.url, outage: outage), setup)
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
            time: failure.time, kind: failure.isOutage ? .interrupted : .badResponse,
            url: streams[setup]!.url, errorCode: failure.code, outage: outage), setup)
    }

    private func endedOutage(_ setup: Setup, at now: Date) -> Int? {
        guard case .outage(let since) = streams[setup]!.status else { return nil }
        return Int(now.timeIntervalSince(since).rounded())
    }

    private func recordSystemEvent(_ kind: Event.Kind, _ setup: Setup) {
        guard streams[setup]!.isMonitored else { return }
        record(Event(time: Date(), kind: kind, url: streams[setup]!.url), setup)
    }

    private func record(_ event: Event, _ setup: Setup) {
        var event = event
        event.interface = streams[setup]!.interface
        streams[setup]!.events.insert(event, at: 0)
        if streams[setup]!.events.count > 5000 { streams[setup]!.events.removeLast() }
        streams[setup]!.unsaved.append(event)
        do {
            try saveHistory(setup)
            streams[setup]!.historyError = nil
        } catch {
            streams[setup]!.historyError = "Can't save history"
        }
    }

    // Also restarts monitoring, so the new history begins with the stream's current state.
    func clearHistory(_ setup: Setup) {
        // Unlike FileManager, unlink never deletes a folder. A missing file means nothing was ever saved.
        guard unlink(setup.historyURL.path) == 0 || errno == ENOENT else {
            streams[setup]!.historyError = "Can't clear history"
            return
        }
        streams[setup]!.events = []
        streams[setup]!.unsaved = []
        streams[setup]!.historyError = nil
        restart(setup)
    }

    private func saveHistory(_ setup: Setup) throws {
        try FileManager.default.createDirectory(at: historyFolder, withIntermediateDirectories: true)
        let descriptor = open(setup.historyURL.path, O_RDWR | O_CREAT | O_APPEND, 0o644)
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
        while let event = streams[setup]!.unsaved.first {
            try file.write(contentsOf: encoder.encode(event) + newline)
            streams[setup]!.unsaved.removeFirst()
        }
    }

    private func loadHistory(_ setup: Setup) -> [Event] {
        // Unreadable lines are skipped but stay in the file, since saving only ever appends.
        guard let data = try? Data(contentsOf: setup.historyURL) else { return [] }
        let lines = data.split(separator: UInt8(ascii: "\n"))
        return lines.compactMap { try? JSONDecoder().decode(Event.self, from: $0) }
            .suffix(5000).reversed()
    }
}

// A class because @State needs a compiler plugin that the Command Line Tools lack.
final class ClearPrompt: ObservableObject {
    @Published var isShown = false
}

struct StreamView: View {
    let setup: Setup
    let stream: Monitor.Stream
    let interface: String?    // its title, if one is chosen
    let clearHistory: () -> Void
    @StateObject private var clearPrompt = ClearPrompt()

    private var status: String {
        guard case .outage(let since) = stream.status else { return stream.status.label }
        let time = Date.FormatStyle.dateTime.hour().minute().second()
        let isToday = Calendar.current.isDateInToday(since)
        return "Outage since \(since.formatted(isToday ? time : time.month().day()))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(stream.url.isEmpty ? "No URL set" : stream.url)
                .foregroundStyle(stream.url.isEmpty ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(stream.url)
            HStack {
                HStack(spacing: 6) {
                    Circle().fill(stream.status.color).frame(width: 9, height: 9)
                    Text(status).monospacedDigit()
                    if let interface {
                        Text("over \(interface)").foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
                Spacer()
                Button("Clear History…") { clearPrompt.isShown = true }
                    .disabled(stream.events.isEmpty)
            }
            Table(stream.events) {
                TableColumn("Time") { event in
                    Text(event.time, format: .dateTime.month().day().hour().minute().second())
                        .monospacedDigit()
                }
                .width(150)
                TableColumn("Event") { event in
                    Text(event.label(for: setup)).foregroundStyle(event.color)
                        .help(event.interface.map { "\(event.url) over \($0)" } ?? event.url)
                }
            }
            if let error = stream.historyError {
                Text(error).foregroundStyle(.red)
            }
        }
        .padding()
        .confirmationDialog("Clear the \(setup.title) history?", isPresented: $clearPrompt.isShown) {
            Button("Clear History", role: .destructive, action: clearHistory)
        } message: {
            Text("This deletes every event in this tab\(stream.isMonitored ? " and restarts monitoring" : ""). "
                + "You can't undo this.")
        }
    }
}

extension OpenWindowAction {
    // Opens the window in front of other apps, on the current desktop.
    func inFront(_ id: String) {
        self(id: id)
        DispatchQueue.main.async {    // a new window exists only after this update
            guard let window = AppDelegate.windows.first(where: { $0.identifier?.rawValue == id })
            else { return }
            AppDelegate.updateDock()
            window.collectionBehavior.insert(.moveToActiveSpace)
            window.deminiaturize(nil)
            window.makeKeyAndOrderFront(nil)
            // Plain activate() is only a request, and macOS leaves the window behind the active app.
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }
}

struct EventsView: View {
    @ObservedObject var monitor: Monitor
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        TabView {
            ForEach(Setup.allCases, id: \.self) { setup in
                StreamView(
                    setup: setup, stream: monitor.streams[setup]!, interface: monitor.interfaceTitle(setup),
                    clearHistory: { monitor.clearHistory(setup) })
                    .tabItem { Text(setup.title) }
            }
        }
        .toolbar {
            Button("Settings", systemImage: "gearshape") { openWindow.inFront("settings") }
        }
        .frame(minWidth: 460, minHeight: 280)
    }
}

// A class because @State needs a compiler plugin that the Command Line Tools lack.
final class Drafts: ObservableObject {
    @Published var urls: [Setup: String] = [:]
    @Published var enabled: [Setup: Bool] = [:]
    @Published var interfaces: [Setup: String] = [:]    // streams left to macOS have none
    @Published var ports: [(name: String, title: String)] = []
}

struct SettingsView: View {
    let monitor: Monitor
    @Environment(\.dismiss) private var dismiss
    @StateObject private var drafts = Drafts()

    private func draft(_ setup: Setup) -> String {
        (drafts.urls[setup] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func isEnabled(_ setup: Setup) -> Bool { drafts.enabled[setup] ?? false }

    // A stream that is off may have no URL.
    private func isValid(_ setup: Setup) -> Bool {
        setup.parse(draft(setup)) != nil || (!isEnabled(setup) && draft(setup).isEmpty)
    }

    var body: some View {
        Form {
            ForEach(Setup.allCases, id: \.self) { setup in
                Toggle(
                    "Monitor the \(setup == .lan ? "LAN" : "public") stream",
                    isOn: Binding(get: { isEnabled(setup) }, set: { drafts.enabled[setup] = $0 }))
                TextField(
                    "\(setup.title) stream URL",
                    text: Binding(get: { drafts.urls[setup] ?? "" }, set: { drafts.urls[setup] = $0 }))
                if !isValid(setup) {
                    Text(setup.urlHint)
                        .font(.callout).foregroundStyle(.red)
                }
                Picker(
                    "\(setup.title) network interface",
                    selection: Binding(
                        get: { drafts.interfaces[setup] }, set: { drafts.interfaces[setup] = $0 })
                ) {
                    Text("Automatic").tag(String?.none)
                    ForEach(drafts.ports, id: \.name) { port in
                        Text(port.title).tag(String?.some(port.name))
                    }
                }
            }
            Text("Automatic follows macOS, which uses Ethernet while a cable is plugged in.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    monitor.configure { (draft($0), isEnabled($0), drafts.interfaces[$0]) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!Setup.allCases.allSatisfy(isValid))
            }
        }
        .padding()
        .frame(width: 520)
        .onAppear {
            drafts.urls = monitor.streams.mapValues(\.url)
            drafts.enabled = monitor.streams.mapValues(\.isEnabled)
            drafts.interfaces = monitor.streams.compactMapValues(\.interface)
            // A chosen interface that has since been removed, such as a USB adapter, stays selectable.
            var ports = networkPorts()
            let missing = Set(drafts.interfaces.values).filter { name in !ports.contains { $0.name == name } }
            ports += missing.sorted().map { ($0, $0) }
            drafts.ports = ports
        }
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
        Button("Show Window") { openWindow.inFront("events") }
        Button("Settings…") { openWindow.inFront("settings") }
        Button("Quit") { NSApplication.shared.terminate(nil) }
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
            openWindow.inFront("events")
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    // The app's own windows, not those of the menu bar icon.
    static var windows: [NSWindow] {
        NSApplication.shared.windows.filter { ["events", "settings"].contains($0.identifier?.rawValue) }
    }

    // Shows the app in the Dock and Cmd-Tab while it has a window open.
    static func updateDock() {
        let isOpen = windows.contains { $0.isVisible || $0.isMiniaturized }
        NSApplication.shared.setActivationPolicy(isOpen ? .regular : .accessory)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        DispatchQueue.main.async { Self.updateDock() }
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: .main
        ) { _ in DispatchQueue.main.async { Self.updateDock() } }    // once it has closed
    }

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
        .defaultSize(width: 560, height: 420)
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
