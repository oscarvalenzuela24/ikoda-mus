import Foundation

/// Lo que la parte de Spotify recuerda entre arranques: el catálogo, las páginas abiertas y qué
/// canción de YouTube corresponde a cada una de Spotify. Ficheros JSON pequeños; lo que no se
/// pueda leer se vuelve a pedir y ya está.
struct SpotifyDisk: Sendable {
    let directory: URL
    /// Una sola cola: dos guardados seguidos del mismo fichero no pueden aterrizar al revés.
    private static let queue = DispatchQueue(label: "ivors.Koda.spotify-disk", qos: .utility)

    private func file(_ name: String) -> URL {
        let safe = String(name.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" })
        return directory.appending(path: safe + ".json")
    }

    func load<T: Decodable & Sendable>(_ type: T.Type, _ name: String) async -> T? {
        let url = file(name)
        return await withCheckedContinuation { continuation in
            Self.queue.async {
                let value = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
                continuation.resume(returning: value)
            }
        }
    }

    func save<T: Encodable & Sendable>(_ value: T, _ name: String) {
        let url = file(name)
        let directory = directory
        Self.queue.async {
            guard let data = try? JSONEncoder().encode(value) else { return }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    func removeAll() {
        let directory = directory
        Self.queue.async { try? FileManager.default.removeItem(at: directory) }
    }

    /// Deja los `limit` ficheros más recientes.
    func prune(keeping limit: Int) {
        let directory = directory
        Self.queue.async {
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            guard files.count > limit else { return }
            let dated = files.map { url in
                (url: url, date: (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast)
            }
            for old in dated.sorted(by: { $0.date > $1.date }).dropFirst(limit) {
                try? FileManager.default.removeItem(at: old.url)
            }
        }
    }
}
