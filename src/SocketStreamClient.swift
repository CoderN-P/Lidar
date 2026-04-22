/*
A lightweight Socket.IO client built on the official Socket.IO-Client-Swift library.
*/

import Foundation
#if canImport(SocketIO)
import SocketIO
#endif

struct SocketServerConfiguration {
    let serverURL: URL
    var namespace = "/"
    var path = "/socket.io/"
    var headers: [String: String] = [:]
    var queryItems: [URLQueryItem] = []

    fileprivate var normalizedNamespace: String {
        namespace == "/" ? "/" : (namespace.hasPrefix("/") ? namespace : "/\(namespace)")
    }

    fileprivate var normalizedPath: String {
        path.hasPrefix("/") ? path : "/\(path)"
    }
}

final class SocketStreamClient: NSObject {
    enum ConnectionState: Equatable {
        case disconnected
        case connecting
        case connected
        case error(String)
    }

    struct IncomingEvent {
        let name: String
        let payload: [Any]
        let receivedAt: Date
    }

    private let configuration: SocketServerConfiguration
    private var eventContinuations: [UUID: AsyncStream<IncomingEvent>.Continuation] = [:]

    #if canImport(SocketIO)
    private var socketManager: SocketManager?
    private var socket: SocketIOClient?
    #endif

    private(set) var connectionState: ConnectionState = .disconnected

    var isConnected: Bool {
        connectionState == .connected
    }

    init(configuration: SocketServerConfiguration) {
        self.configuration = configuration
    }

    deinit {
        #if canImport(SocketIO)
        socket?.disconnect()
        socket?.removeAllHandlers()
        #endif

        for continuation in eventContinuations.values {
            continuation.finish()
        }
    }

    func connect() {
        switch connectionState {
        case .connected, .connecting:
            return
        case .disconnected, .error:
            break
        }

        #if canImport(SocketIO)
        let connectParams = Dictionary(uniqueKeysWithValues: configuration.queryItems.map { ($0.name, $0.value ?? "") })

        var options: SocketIOClientConfiguration = [
            .path(configuration.normalizedPath),
            .forceWebsockets(true),
            .reconnects(true)
        ]

        if !configuration.headers.isEmpty {
            options.insert(.extraHeaders(configuration.headers))
        }

        if !connectParams.isEmpty {
            options.insert(.connectParams(connectParams))
        }

        let manager = SocketManager(socketURL: configuration.serverURL, config: options)
        let client = manager.defaultSocket

        socketManager = manager
        socket = client
        bindSocketHandlers(client)

        connectionState = .connecting
        client.connect()
        #else
        connectionState = .error("Socket.IO dependency missing. Add package 'socket.io-client-swift' to the project.")
        yieldEvent(named: "error", payload: ["Socket.IO dependency missing. Add package 'socket.io-client-swift' to the project."])
        #endif
    }

    func disconnect() {
        #if canImport(SocketIO)
        socket?.disconnect()
        #endif

        connectionState = .disconnected
    }

    func emit(event name: String, payload: [Any] = []) {
        guard connectionState == .connected else {
            return
        }

        #if canImport(SocketIO)
        socket?.emit(name, payload)
        #else
        _ = name
        _ = payload
        #endif
    }

    func eventStream() -> AsyncStream<IncomingEvent> {
        let streamID = UUID()

        return AsyncStream { continuation in
            eventContinuations[streamID] = continuation
            continuation.onTermination = { [weak self] _ in
                self?.eventContinuations.removeValue(forKey: streamID)
            }
        }
    }

    #if canImport(SocketIO)
    private func bindSocketHandlers(_ client: SocketIOClient) {
        client.removeAllHandlers()

        client.on(clientEvent: .connect) { [weak self] data, _ in
            guard let self else { return }
            self.connectionState = .connected
            self.yieldEvent(named: "connect", payload: data)
        }

        client.on(clientEvent: .disconnect) { [weak self] data, _ in
            guard let self else { return }
            self.connectionState = .disconnected
            self.yieldEvent(named: "disconnect", payload: data)
        }

        client.on(clientEvent: .error) { [weak self] data, _ in
            guard let self else { return }
            let message = data.first.map { String(describing: $0) } ?? "Socket.IO error"
            self.connectionState = .error(message)
            self.yieldEvent(named: "error", payload: data)
        }

        client.onAny { [weak self] anyEvent in
            guard let self else { return }

            switch anyEvent.event {
            case "connect", "disconnect", "error":
                return
            default:
                self.yieldEvent(named: anyEvent.event, payload: anyEvent.items ?? [])
            }
        }
    }
    #endif

    private func yieldEvent(named name: String, payload: [Any]) {
        let event = IncomingEvent(name: name, payload: payload, receivedAt: Date())

        for continuation in eventContinuations.values {
            continuation.yield(event)
        }
    }
}
