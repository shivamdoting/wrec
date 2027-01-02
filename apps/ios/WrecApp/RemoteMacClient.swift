// Native URLSession + Network.framework (Bonjour _wrec._tcp) client for talking
// to the macOS wrec daemon over LAN with seamless Tailscale fallback.

import Foundation
import Network

enum RemoteMacError: LocalizedError {
    case noReachableEndpoint
    case unauthorized
    case server(String)
    case malformed

    var errorDescription: String? {
        switch self {
        case .noReachableEndpoint: "Mac unreachable on LAN or Tailscale"
        case .unauthorized: "Device not authorized — re-pair with `wrec remote pair`"
        case .server(let msg): msg
        case .malformed: "Unexpected response from Mac daemon"
        }
    }
}

struct DiscoveredMac: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let host: String
    let port: Int
}

actor RemoteMacClient {
    private let session: URLSession
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 300
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)

        let enc = JSONEncoder()
        enc.keyEncodingStrategy = .convertToSnakeCase
        self.encoder = enc

        let dec = JSONDecoder()
        dec.keyDecodingStrategy = .convertFromSnakeCase
        self.decoder = dec
    }

    // MARK: - Pairing

    struct PairResponse: Decodable {
        let ok: Bool
        let deviceId: String?
        let token: String?
        let hostName: String?
        let channel: String?
        let error: String?
    }

    func pair(payload: PairingPayload, deviceName: String) async throws -> PairedMacNode {
        var candidates: [String] = []
        if let lan = payload.lanIP, !lan.isEmpty { candidates.append(lan) }
        if let ts = payload.tailscaleIP, !ts.isEmpty { candidates.append(ts) }
        if candidates.isEmpty { candidates.append(payload.hostName) }

        var lastError: Error = RemoteMacError.noReachableEndpoint
        for host in candidates {
            guard let url = URL(string: "http://\(host):\(payload.port)/pair") else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: [
                "code": payload.code,
                "device_name": deviceName,
            ])
            do {
                let (data, resp) = try await session.data(for: req)
                guard let http = resp as? HTTPURLResponse else { continue }
                let decoded = try decoder.decode(PairResponse.self, from: data)
                if http.statusCode == 200, decoded.ok,
                   let id = decoded.deviceId, let token = decoded.token
                {
                    return PairedMacNode(
                        id: id,
                        name: decoded.hostName ?? payload.hostName,
                        lanHost: payload.lanIP,
                        tailscaleHost: payload.tailscaleIP,
                        port: payload.port,
                        token: token,
                        channel: decoded.channel ?? "release"
                    )
                } else {
                    throw RemoteMacError.server(decoded.error ?? "Pairing rejected (\(http.statusCode))")
                }
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    // MARK: - Reachability & RTT

    struct Reachability: Sendable {
        let label: String // "LAN" or "TS"
        let host: String
        let rttMs: Int
    }

    func resolveEndpoint(for node: PairedMacNode) async -> Reachability? {
        for (label, host) in node.endpoints {
            guard let url = URL(string: "http://\(host):\(node.port)/health") else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 2.0
            let start = Date()
            if let (_, resp) = try? await session.data(for: req),
               let http = resp as? HTTPURLResponse, http.statusCode == 200
            {
                let ms = max(1, Int(Date().timeIntervalSince(start) * 1000))
                return Reachability(label: label, host: host, rttMs: ms)
            }
        }
        return nil
    }

    // MARK: - RPC (same exact methods as crates/daemon/src/server.rs)

    private struct RpcEnvelope<P: Encodable>: Encodable {
        let id: UInt64
        let method: String
        let params: P
    }

    private struct RpcResponse<R: Decodable>: Decodable {
        let ok: Bool
        let result: R?
        let error: RpcAgentError?
    }

    private struct RpcAgentError: Decodable {
        let code: String
        let message: String
    }

    private struct EmptyObj: Encodable {}
    private struct JobIdObj: Encodable { let jobId: UInt64 }
    private struct TargetsRes: Decodable { let targets: [CaptureTarget] }
    private struct JobRes: Decodable { let job: JobSnapshot }
    private struct JobsListRes: Decodable { let activeJobId: UInt64?; let jobs: [JobSnapshot] }

    private struct StartParams: Encodable {
        struct Selector: Encodable {
            let type = "id"
            let kind: CaptureSourceKind
            let id: UInt64
        }
        struct Options: Encodable {
            let sourceKind: CaptureSourceKind
            let fps: FrameRate
            let codec: Codec
            let quality: Quality
            let resolution: Resolution
            let includeCursor: Bool
            let includeSystemAudio: Bool
            let includeMicrophone: Bool
            let hideWrec: Bool
        }
        let selector: Selector?
        let options: Options
        let queue: Bool
    }

    func rpc<P: Encodable, R: Decodable>(
        node: PairedMacNode,
        host: String,
        method: String,
        params: P
    ) async throws -> R {
        guard let url = URL(string: "http://\(host):\(node.port)/rpc") else {
            throw RemoteMacError.malformed
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(node.token)", forHTTPHeaderField: "Authorization")
        req.httpBody = try encoder.encode(
            RpcEnvelope(id: UInt64(Date().timeIntervalSince1970 * 1000), method: method, params: params)
        )

        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw RemoteMacError.malformed }
        if http.statusCode == 401 { throw RemoteMacError.unauthorized }
        let env = try decoder.decode(RpcResponse<R>.self, from: data)
        if env.ok, let res = env.result { return res }
        throw RemoteMacError.server(env.error?.message ?? "RPC \(method) failed")
    }

    func listTargets(node: PairedMacNode, host: String) async throws -> [CaptureTarget] {
        let res: TargetsRes = try await rpc(node: node, host: host, method: "targets.list", params: EmptyObj())
        return res.targets
    }

    func activeJob(node: PairedMacNode, host: String) async throws -> JobSnapshot? {
        let res: JobsListRes = try await rpc(node: node, host: host, method: "jobs.list", params: EmptyObj())
        guard let activeId = res.activeJobId else { return nil }
        return res.jobs.first { $0.id == activeId }
    }

    func startRecording(
        node: PairedMacNode,
        host: String,
        target: CaptureTarget?,
        settings: RecorderSettings
    ) async throws -> JobSnapshot {
        let selector = target.map { StartParams.Selector(kind: $0.kind, id: $0.id) }
        let params = StartParams(
            selector: selector,
            options: StartParams.Options(
                sourceKind: settings.source,
                fps: settings.effectiveFps(),
                codec: settings.codec,
                quality: settings.quality,
                resolution: settings.effectiveResolution(),
                includeCursor: settings.includeCursor,
                includeSystemAudio: settings.includeSystemAudio,
                includeMicrophone: settings.includeMicrophone,
                hideWrec: settings.hideWrec
            ),
            queue: true
        )
        let res: JobRes = try await rpc(node: node, host: host, method: "record.start", params: params)
        return res.job
    }

    func pauseJob(node: PairedMacNode, host: String, jobId: UInt64) async throws -> JobSnapshot {
        let res: JobRes = try await rpc(node: node, host: host, method: "job.pause", params: JobIdObj(jobId: jobId))
        return res.job
    }

    func resumeJob(node: PairedMacNode, host: String, jobId: UInt64) async throws -> JobSnapshot {
        let res: JobRes = try await rpc(node: node, host: host, method: "job.resume", params: JobIdObj(jobId: jobId))
        return res.job
    }

    func stopJob(node: PairedMacNode, host: String, jobId: UInt64) async throws -> JobSnapshot {
        let res: JobRes = try await rpc(node: node, host: host, method: "job.stop", params: JobIdObj(jobId: jobId))
        return res.job
    }

    // MARK: - Streaming job.watch (NDJSON over HTTP)

    func watchStream(
        node: PairedMacNode,
        host: String,
        jobId: UInt64?
    ) -> AsyncThrowingStream<WatchEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var urlStr = "http://\(host):\(node.port)/watch"
                if let jobId { urlStr += "?job_id=\(jobId)" }
                guard let url = URL(string: urlStr) else {
                    continuation.finish(throwing: RemoteMacError.malformed)
                    return
                }
                var req = URLRequest(url: url)
                req.setValue("Bearer \(node.token)", forHTTPHeaderField: "Authorization")
                req.timeoutInterval = 3600

                do {
                    let (bytes, resp) = try await session.bytes(for: req)
                    if let http = resp as? HTTPURLResponse, http.statusCode == 401 {
                        continuation.finish(throwing: RemoteMacError.unauthorized)
                        return
                    }
                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        guard let data = line.data(using: .utf8),
                              let ev = try? decoder.decode(WatchEvent.self, from: data)
                        else { continue }
                        if ev.event == "ping" { continue }
                        continuation.yield(ev)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Clips List, Pull (Range Download), Push (Upload)

    private struct RemoteClipDTO: Decodable {
        let id: UInt64
        let filename: String
        let startedAtMs: Int64
        let durationMs: Int64?
        let fileSizeBytes: UInt64
        let codec: String
    }

    private struct ClipsListRes: Decodable {
        let clips: [RemoteClipDTO]
    }

    func listClips(node: PairedMacNode, host: String) async throws -> [ClipItem] {
        guard let url = URL(string: "http://\(host):\(node.port)/clips") else {
            throw RemoteMacError.malformed
        }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(node.token)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw RemoteMacError.malformed }
        if http.statusCode == 401 { throw RemoteMacError.unauthorized }
        let res = try decoder.decode(ClipsListRes.self, from: data)
        return res.clips.map { dto in
            ClipItem(
                id: "mac:\(node.id):\(dto.id)",
                remoteId: dto.id,
                filename: dto.filename,
                localURL: nil,
                origin: .mac,
                nodeName: node.name,
                createdAt: Date(timeIntervalSince1970: Double(dto.startedAtMs) / 1000.0),
                durationMs: dto.durationMs,
                sizeBytes: dto.fileSizeBytes,
                codec: dto.codec
            )
        }
    }

    func pullClip(node: PairedMacNode, host: String, clip: ClipItem) async throws -> URL {
        guard let remoteId = clip.remoteId,
              let url = URL(string: "http://\(host):\(node.port)/clips/\(remoteId)")
        else { throw RemoteMacError.malformed }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(node.token)", forHTTPHeaderField: "Authorization")
        let (tempURL, resp) = try await session.download(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw RemoteMacError.server("Clip download failed")
        }
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent(clip.filename)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tempURL, to: dest)
        return dest
    }

    func pushClip(node: PairedMacNode, host: String, fileURL: URL) async throws {
        let encodedName = fileURL.lastPathComponent
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "ios-clip.mov"
        guard let url = URL(string: "http://\(host):\(node.port)/clips?filename=\(encodedName)") else {
            throw RemoteMacError.malformed
        }
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.setValue("Bearer \(node.token)", forHTTPHeaderField: "Authorization")
        let (_, resp) = try await session.upload(for: req, fromFile: fileURL)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw RemoteMacError.server("Push to Mac failed")
        }
    }
}

/// Passive Bonjour browser for `_wrec._tcp.` on local Wi-Fi. Only runs while the
/// Nodes / Pair sheet is open so idle networking stays at zero.
@MainActor
@Observable
final class BonjourMacBrowser {
    private(set) var discovered: [DiscoveredMac] = []
    private var browser: NWBrowser?

    func start() {
        stop()
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: "_wrec._tcp", domain: "local."), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let found: [DiscoveredMac] = results.compactMap { res in
                guard case .service(let name, _, _, _) = res.endpoint else { return nil }
                return DiscoveredMac(id: name, name: name, host: "\(name).local", port: 7420)
            }
            Task { @MainActor in
                self?.discovered = found
            }
        }
        b.start(queue: .global(qos: .utility))
        browser = b
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }
}
