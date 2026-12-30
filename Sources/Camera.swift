import SwiftUI
import Photos

enum CameraError: LocalizedError {
    case status(Int), address
    var errorDescription: String? {
        switch self {
        case .status(503): return "Câmera ocupada (gravando ou em modo vídeo?)"
        case .status(let c): return "A câmera respondeu com erro \(c)"
        case .address: return "Endereço inválido"
        }
    }
}

// A câmera recusa listas enquanto transfere: um pedido por vez.
actor Gate {
    private var busy = false
    private var queue: [CheckedContinuation<Void, Never>] = []
    func lock() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { queue.append($0) }
    }
    func unlock() {
        if queue.isEmpty { busy = false } else { queue.removeFirst().resume() }
    }
}

@MainActor
final class Camera: ObservableObject {
    @AppStorage("address") var address = "192.168.1.2:8080"
    @Published var connected = false
    @Published var photos: [String] = []
    @Published var selected: Set<String> = []
    @Published var status = "Desconectado"
    @Published var downloading = false
    @Published var hasMore = false

    private let gate = Gate()
    private var pending: [(dir: String, page: Int)] = []
    private var loaded = false
    private var loading = false
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 15
        c.allowsCellularAccess = false
        return URLSession(configuration: c)
    }()

    func get(_ path: String, range: String? = nil) async throws -> (Data, HTTPURLResponse) {
        guard let url = URL(string: "http://\(address)\(path)") else { throw CameraError.address }
        var request = URLRequest(url: url)
        if let range { request.setValue(range, forHTTPHeaderField: "Range") }
        await gate.lock()
        do {
            let (data, response) = try await session.data(for: request)
            await gate.unlock()
            guard let http = response as? HTTPURLResponse else { throw CameraError.status(0) }
            guard http.statusCode == 200 || http.statusCode == 206 else { throw CameraError.status(http.statusCode) }
            return (data, http)
        } catch {
            await gate.unlock()
            throw error
        }
    }

    private struct Paths: Decodable { let path: [String]? }
    private struct Count: Decodable { let pagenumber: Int }

    private func list(_ path: String) async throws -> [String] {
        try JSONDecoder().decode(Paths.self, from: await get(path).0).path ?? []
    }

    // Verifica a conexão a cada 3 s e recupera sozinho.
    func monitor() async {
        while !Task.isCancelled {
            if !downloading {
                do {
                    _ = try await get("/ccapi/ver100/deviceinformation")
                    if !connected { connected = true; status = "Conectado" }
                    if !loaded { await reload() }
                } catch {
                    connected = false
                    status = "Reconectando…"
                }
            }
            try? await Task.sleep(for: .seconds(3))
        }
    }

    func reload() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            var dirs: [String] = []
            for card in try await list("/ccapi/ver120/contents") {
                dirs += try await list(card)
            }
            var pages: [(dir: String, page: Int)] = []
            for dir in dirs.sorted() {
                let count = try JSONDecoder().decode(Count.self, from: await get(dir + "?kind=number").0)
                for page in 0..<count.pagenumber { pages.append((dir, page + 1)) }
            }
            pending = pages
            photos = []
            try await loadPage()
            loaded = true
            status = "Conectado"
        } catch {
            status = error.localizedDescription
        }
    }

    // Do mais recente para o mais antigo, 100 por vez.
    func loadPage() async throws {
        guard let next = pending.last else { return }
        let items = try await list("\(next.dir)?page=\(next.page)")
        pending.removeLast()
        photos += items.reversed()
        hasMore = !pending.isEmpty
    }

    func downloadSelected() async {
        let access = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard access == .authorized || access == .limited else {
            status = "Permita o acesso às Fotos nos Ajustes"
            return
        }
        downloading = true
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            downloading = false
            UIApplication.shared.isIdleTimerDisabled = false
        }
        var failures = 0
        while let path = selected.sorted().first, failures < 20 {
            do {
                try await download(path)
                selected.remove(path)
                failures = 0
            } catch {
                failures += 1
                status = "Falha, tentando de novo (\(failures))"
                try? await Task.sleep(for: .seconds(3))
            }
        }
        status = selected.isEmpty ? "Download concluído" : "Parou. Toque em Baixar para continuar."
    }

    // Baixa em blocos de 2 MB e retoma de onde parou.
    private func download(_ path: String) async throws {
        let name = (path as NSString).lastPathComponent
        let key = path.replacingOccurrences(of: "/", with: "_")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(key)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(name)

        struct Info: Decodable { let filesize: Int; let lastmodifieddate: String }
        let info = try JSONDecoder().decode(Info.self, from: await get(path + "?kind=info").0)

        // Descarta um pedaço antigo se o arquivo na câmera mudou.
        let stamp = folder.appendingPathComponent("stamp")
        let mark = "\(info.filesize) \(info.lastmodifieddate)"
        if (try? String(contentsOf: stamp, encoding: .utf8)) != mark {
            try? FileManager.default.removeItem(at: file)
            try mark.write(to: stamp, atomically: true, encoding: .utf8)
        }
        if !FileManager.default.fileExists(atPath: file.path) {
            FileManager.default.createFile(atPath: file.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var offset = Int(try handle.seekToEnd())
        while offset < info.filesize {
            let end = min(offset + 2_000_000, info.filesize) - 1
            let (data, http) = try await get(path, range: "bytes=\(offset)-\(end)")
            guard !data.isEmpty else { throw CameraError.status(0) }
            if http.statusCode == 200 { // veio o arquivo inteiro
                try handle.truncate(atOffset: 0)
                offset = 0
            }
            try handle.write(contentsOf: data)
            offset += data.count
            status = "\(name): \(offset * 100 / max(info.filesize, 1))%"
        }
        try handle.close()

        let isVideo = ["mp4", "mov"].contains(file.pathExtension.lowercased())
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.forAsset().addResource(with: isVideo ? .video : .photo, fileURL: file, options: nil)
        }
        try? FileManager.default.removeItem(at: folder)
    }
}
