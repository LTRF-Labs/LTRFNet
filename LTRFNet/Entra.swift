import CryptoKit
import Foundation
import Network

/// Gets tokens for the CA from Entra: the authorization code flow with PKCE in the default browser, then the refresh
/// token. The client is the Azure CLI's public client, which the CA accepts, so the tenant needs no app registration.
struct Entra: Sendable {
    static let clientID = "04b07795-8ddb-461a-bbee-02f9e1bf7b46"

    let tenant: String
    let resource: String

    struct Tokens: Decodable, Sendable {
        let access_token: String
        let refresh_token: String?
    }

    /// Entra refused the refresh token: the user must sign in again.
    struct SignInRequired: LocalizedError { let errorDescription: String? }

    private var scope: String { "\(resource)/.default offline_access" }
    private var endpoint: URL { URL(string: "https://login.microsoftonline.com")!.appending(path: tenant).appending(path: "oauth2/v2.0") }

    /// Opens the sign-in page with `open` and returns the tokens after the redirect to 127.0.0.1.
    func signIn(open: @escaping @Sendable (URL) -> Void) async throws -> Tokens {
        let verifier = Self.random(), state = Self.random()
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let loopback = try Loopback(state: state)
        let (code, redirectURI) = try await loopback.code { redirectURI in
            open(authorizeURL(redirectURI: redirectURI, state: state, challenge: challenge))
        }
        return try await token([("grant_type", "authorization_code"), ("code", code), ("redirect_uri", redirectURI), ("code_verifier", verifier)])
    }

    func refresh(_ refreshToken: String) async throws -> Tokens {
        try await token([("grant_type", "refresh_token"), ("refresh_token", refreshToken)])
    }

    func authorizeURL(redirectURI: String, state: String, challenge: String) -> URL {
        var url = URLComponents(url: endpoint.appending(path: "authorize"), resolvingAgainstBaseURL: false)!
        url.queryItems = [("client_id", Self.clientID), ("response_type", "code"), ("redirect_uri", redirectURI), ("scope", scope),
                          ("state", state), ("code_challenge", challenge), ("code_challenge_method", "S256")].map(URLQueryItem.init)
        return url.url!
    }

    func tokenRequest(_ fields: [(String, String)]) -> URLRequest {
        // Only unreserved characters stay as they are: a form parser reads "+" as a space.
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let body = ([("client_id", Self.clientID), ("scope", scope)] + fields)
            .map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: unreserved)!)" }.joined(separator: "&")
        var request = URLRequest(url: endpoint.appending(path: "token"), timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(body.utf8)
        return request
    }

    private func token(_ fields: [(String, String)]) async throws -> Tokens {
        let (data, response) = try await URLSession.shared.data(for: tokenRequest(fields))
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 200 { return try JSONDecoder().decode(Tokens.self, from: data) }
        struct Refusal: Decodable { let error: String; let error_description: String? }
        let refusal = try? JSONDecoder().decode(Refusal.self, from: data)
        // Without the trace IDs.
        let detail = (refusal?.error_description ?? String(decoding: data, as: UTF8.self)).components(separatedBy: " Trace ID:")[0]
        let message = "Entra refused (\(code)): \(detail)"
        if let error = refusal?.error, ["invalid_grant", "interaction_required"].contains(error) { throw SignInRequired(errorDescription: message) }
        throw Failure(message)
    }

    private static func random() -> String { base64URL(Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })) }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// A one-shot HTTP listener on 127.0.0.1 that waits for Entra's redirect. Only `queue` changes its state.
final class Loopback: @unchecked Sendable {
    private let queue = DispatchQueue(label: "se.ltrf.ltrfnet.loopback")
    private let listener: NWListener
    private let state: String
    private var continuation: CheckedContinuation<(code: String, redirectURI: String), Error>?
    private var redirectURI = ""
    private var done = false

    init(state: String) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        self.state = state
    }

    /// Starts to listen, gives `ready` the redirect URI, and returns the code and the redirect URI after the redirect.
    /// A request with a wrong state gets 400 and the listener waits on; it stops after 10 minutes.
    func code(ready: @escaping @Sendable (String) -> Void) async throws -> (code: String, redirectURI: String) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    guard !done else { return continuation.resume(throwing: CancellationError()) }
                    self.continuation = continuation
                    listener.stateUpdateHandler = { [self] in
                        switch $0 {
                        case .ready:
                            redirectURI = "http://localhost:\(listener.port!.rawValue)"
                            ready(redirectURI)
                        case .failed(let error): finish(.failure(error))
                        default: break
                        }
                    }
                    listener.newConnectionHandler = { [self] in
                        $0.start(queue: queue)
                        receive($0, Data())
                    }
                    listener.start(queue: queue)
                    queue.asyncAfter(deadline: .now() + 600) { [self] in finish(.failure(Failure("Sign-in timed out"))) }
                }
            }
        } onCancel: {
            queue.async { [self] in finish(.failure(CancellationError())) }
        }
    }

    private func finish(_ result: Result<String, Error>) {
        guard !done else { return }
        done = true
        listener.cancel()
        continuation?.resume(with: result.map { ($0, redirectURI) })
    }

    private func receive(_ connection: NWConnection, _ received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [self] data, _, isComplete, error in
            let received = received + (data ?? Data())
            guard let end = received.range(of: Data("\r\n\r\n".utf8)) else {
                if isComplete || error != nil || received.count > 65536 { connection.cancel() } else { receive(connection, received) }
                return
            }
            respond(connection, to: String(decoding: received[..<end.lowerBound], as: UTF8.self))
        }
    }

    /// Answers "GET /?code=…&state=… HTTP/1.1".
    private func respond(_ connection: NWConnection, to head: String) {
        let target = head.split(separator: " ").dropFirst().first.map(String.init) ?? ""
        let items = URLComponents(string: target)?.queryItems ?? []
        let value = { (name: String) in items.first { $0.name == name }?.value }
        let result: Result<String, Error>?, text: String
        if value("state") != state {
            result = nil
            text = "Wrong state."
        } else if let code = value("code") {
            result = .success(code)
            text = "LTRFNet: signed in. You can close this tab."
        } else {
            let message = (value("error_description") ?? value("error") ?? "No code").components(separatedBy: .newlines)[0]
            result = .failure(Failure("Sign-in failed: \(message)"))
            text = "LTRFNet: sign-in failed: \(message)"
        }
        let body = Data(text.utf8), status = (try? result?.get()) != nil ? "200 OK" : "400 Bad Request"
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { [self] _ in
            connection.cancel()
            if let result { finish(result) }
        })
    }
}
