import Combine
import Foundation

/// Follows an agent's live status line for a task session over the terminal relay,
/// like the web inbox's useLiveStatus. It opens a status-only socket
/// (`?mode=status`): no terminal bytes, only text frames `{ t: "status", text, live }`.
/// The daemon builds the line from the CLI's lifecycle hooks; `text` is empty
/// between turns, and `live` is false while no daemon is connected to the session.
@MainActor
public final class PortalLiveStatus: ObservableObject {
    public struct Line: Equatable, Sendable {
        public let text: String
        public let live: Bool
        public init(text: String, live: Bool) { self.text = text; self.live = live }
    }
    public typealias TicketProvider = @Sendable (_ sessionID: String) async throws -> String
    public typealias SocketURLProvider = @Sendable (_ sessionID: String, _ ticket: String) throws -> URL

    /// nil until the relay's first frame arrives.
    @Published public private(set) var line: Line?

    public let sessionID: String
    private let ticketProvider: TicketProvider
    private let socketURLProvider: SocketURLProvider

    public init(sessionID: String, ticketProvider: @escaping TicketProvider, socketURLProvider: @escaping SocketURLProvider) {
        self.sessionID = sessionID
        self.ticketProvider = ticketProvider
        self.socketURLProvider = socketURLProvider
    }

    /// Follows the status until the calling task is cancelled (use it from `.task`).
    /// Reconnects with backoff (1s, 2s … 32s) and gives up after six failures in a row
    /// or when the server refuses the session.
    public func run() async {
        var failures = 0
        while !Task.isCancelled {
            var socket: URLSessionWebSocketTask?
            do {
                let ticket = try await ticketProvider(sessionID)
                guard !ticket.isEmpty else { throw URLError(.badServerResponse) }
                let candidate = URLSession.shared.webSocketTask(with: try socketURLProvider(sessionID, ticket))
                socket = candidate
                candidate.resume()
                try await withTaskCancellationHandler {
                    while !Task.isCancelled {
                        let message = try await candidate.receive()
                        failures = 0
                        guard case .string(let text) = message, let next = Self.parse(text) else { continue }
                        if next != line { line = next }
                    }
                } onCancel: {
                    candidate.cancel(with: .goingAway, reason: nil)
                }
            } catch {
                socket?.cancel(with: .goingAway, reason: nil)
                guard !Task.isCancelled else { return }
                if let apiError = error as? CustomerAPIError, [401, 403, 404].contains(apiError.status) { return }
                failures += 1
                guard failures <= 6 else { return }
                do { try await Task.sleep(for: .seconds(pow(2, Double(failures - 1)))) } catch { return }
            }
        }
    }

    /// Reads one relay text frame; nil for anything that isn't a status frame.
    nonisolated public static func parse(_ text: String) -> Line? {
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)),
              value["t"]?.string == "status", let line = value["text"]?.string else { return nil }
        return Line(text: line, live: value["live"] != .bool(false))
    }
}
