import Foundation
import Network

/// Listens for phones on the local network (and any VPN) and advertises itself over Bonjour.
final class ReceiverServer: ObservableObject {
    enum Status: Equatable { case starting, ready, failed(String) }

    @Published private(set) var sessions: [DeviceSession] = []
    @Published private(set) var status: Status = .starting
    @Published private(set) var lastNotice: String?

    let settings: AppSettings
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "myrmyr.listener")

    init(settings: AppSettings) {
        self.settings = settings
    }

    func start() {
        guard listener == nil else { return }
        startListening()
    }

    private func startListening() {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        if let tcp = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        let port = NWEndpoint.Port(rawValue: settings.port) ?? NWEndpoint.Port(rawValue: Wire.defaultPort)!
        do {
            let listener = try NWListener(using: parameters, on: port)
            listener.service = NWListener.Service(name: settings.receiverName, type: Wire.serviceType)
            listener.stateUpdateHandler = { [weak self] state in
                DispatchQueue.main.async {
                    switch state {
                    case .ready: self?.status = .ready
                    case .failed(let error):
                        self?.status = .failed("Can't listen on port \(port): \(error.localizedDescription)")
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                DispatchQueue.main.async { self?.accept(connection) }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            status = .failed("Can't listen on port \(port): \(error.localizedDescription)")
        }
    }

    func restart() {
        sessions.forEach { $0.disconnect() }
        listener?.cancel()
        listener = nil
        startListening()
    }

    private func accept(_ connection: NWConnection) {
        let session = DeviceSession(connection: connection, settings: settings) { [weak self] ended in
            guard let self else { return }
            self.sessions.removeAll { $0 === ended }
            if case let .ended(reason?) = ended.phase { self.lastNotice = reason }
        }
        sessions.append(session)
        session.start()
    }
}
