import Foundation
import Network

public struct CastDevice: CustomStringConvertible {
    /// The friendly name the TV gives itself, such as "JioSTB".
    public let name: String
    /// The model, such as "JMSD200A".
    public let model: String
    public let id: String
    public let endpoint: NWEndpoint

    public var description: String { "\(name) (\(model))" }
}

public enum CastDiscovery {
    public static let serviceType = "_googlecast._tcp"

    /// Browses Bonjour for Cast receivers for `seconds`, then returns what it found. With
    /// `until`, it returns as soon as a matching device turns up.
    public static func browse(for seconds: TimeInterval = 3, until wanted: ((CastDevice) -> Bool)? = nil,
                              log: @escaping (String) -> Void = { _ in }) async -> [CastDevice] {
        await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "localcast.discovery")
            let browser = NWBrowser(for: .bonjourWithTXTRecord(type: serviceType, domain: nil), using: .tcp)
            var latest: Set<NWBrowser.Result> = []
            browser.stateUpdateHandler = { state in
                switch state {
                case .failed(let error), .waiting(let error):
                    log("Looking for TVs failed: \(CastChannel.explain(error))")
                default:
                    break
                }
            }
            var finished = false
            func finish() {
                guard !finished else { return }
                finished = true
                browser.cancel()
                // A TV seen on two interfaces (Wi-Fi and Ethernet) appears twice; keep one.
                var byId: [String: CastDevice] = [:]
                for device in latest.compactMap(device(from:)) where byId[device.id] == nil {
                    byId[device.id] = device
                }
                continuation.resume(returning: byId.values.sorted { $0.name < $1.name })
            }
            browser.browseResultsChangedHandler = { results, _ in
                latest = results
                if let wanted, results.compactMap(device(from:)).contains(where: wanted) { finish() }
            }
            browser.start(queue: queue)
            queue.asyncAfter(deadline: .now() + seconds) { finish() }
        }
    }

    static func device(from result: NWBrowser.Result) -> CastDevice? {
        guard case let .service(serviceName, _, _, _) = result.endpoint else { return nil }
        var txt: [String: String] = [:]
        if case let .bonjour(record) = result.metadata { txt = record.dictionary }
        return CastDevice(name: txt["fn"] ?? serviceName, model: txt["md"] ?? "unknown model",
                          id: txt["id"] ?? serviceName, endpoint: result.endpoint)
    }
}
