import Foundation

/// Decide si una canción de YouTube Music es la misma grabación que una pista de Spotify.
/// Prefiere no encontrarla a equivocarse: lo que no aparece aquí lo toca Spotify, pero otra
/// canción en su lugar es lo peor que puede pasar.
enum SpotifyMatcher {
    /// La mejor de las candidatas, o nil si ninguna es la misma grabación.
    static func best(_ candidates: [Song], for track: SpotifyTrack) -> Song? {
        var best: (song: Song, score: Double)?
        for song in candidates {
            guard let score = score(song, for: track) else { continue }
            if best == nil || score > best!.score { best = (song, score) }
        }
        return best?.song
    }

    /// Nil = no es la misma. Más alto, mejor.
    static func score(_ song: Song, for track: SpotifyTrack) -> Double? {
        let wanted = Title(track.title), found = Title(song.title)
        guard !wanted.core.isEmpty, !found.core.isEmpty else { return nil }

        // Un directo, un remix o un karaoke es otra grabación. Cuando solo uno de los dos lo dice
        // en el título, vale si el álbum del otro lo dice.
        let album = Title(track.albumTitle ?? ""), foundAlbum = Title(song.album?.title ?? "")
        guard found.versions.subtracting(wanted.versions).isSubset(of: album.versions),
              wanted.versions.subtracting(found.versions).isSubset(of: foundAlbum.versions) else { return nil }

        var off: Double?
        if let duration = song.duration, duration > 0, track.duration > 0 { off = abs(duration - track.duration) }
        if let off, off > 20 { return nil }
        let sameAlbum = !album.core.isEmpty && album.core == foundAlbum.core

        var score = 0.0
        if wanted.core == found.core || wanted.core.replacingOccurrences(of: " ", with: "") == found.core.replacingOccurrences(of: " ", with: "") {
            score += 40
        } else {
            // Títulos escritos de otra forma: casi todas las palabras, y que dure lo mismo.
            guard similarity(wanted.core, found.core) >= 0.6, let off, off <= 4 else { return nil }
            score += 20
        }

        let artists = track.artists.isEmpty ? [track.artistLine] : track.artists.map(\.name)
        let line = padded(plain(song.artistLine))
        let foundArtists = Set((song.artists.map(\.name) + [song.artistLine]).map(plain))
        func credits(_ name: String) -> Bool {
            let name = plain(name)
            guard !name.isEmpty else { return false }
            return foundArtists.contains(name) || line.contains(padded(name))
        }
        if let first = artists.first, credits(first) {
            score += 30
        } else if artists.contains(where: credits) || foundArtists.contains(where: { !$0.isEmpty && padded(plain(track.artistLine)).contains(padded($0)) }) {
            score += 20
        } else {
            // El artista puede venir en otro alfabeto: entonces el resto tiene que ser idéntico, y
            // un sencillo que se llama como la canción no prueba nada (así entran las versiones).
            guard isLatin(track.artistLine) != isLatin(song.artistLine),
                  score == 40, sameAlbum, album.core != wanted.core, let off, off <= 3 else { return nil }
        }

        if sameAlbum { score += 8 }
        if let off { score += off <= 2 ? 15 : off <= 5 ? 10 : off <= 10 ? 3 : -10 }
        // El vídeo suele llevar entradas y silencios que la canción no tiene.
        if song.isVideo { score -= 12 }
        return score
    }

    /// Un título sin adornos, y qué versión dice ser.
    struct Title {
        var core: String
        var versions: Set<String> = []

        init(_ title: String) {
            var text = SpotifyMatcher.folded(title)
            for phrase in ["original mix", "album version", "single version", "radio edit", "original version", "version original",
                           "version album", "stereo mix", "mono version", "stereo version", "stereo"] {
                text = text.replacingOccurrences(of: phrase, with: " ")
            }
            versions = Self.versions(in: SpotifyMatcher.plain(text))
            // Lo que va entre paréntesis o tras un guion con espacios es adorno: la versión ya se ha leído.
            var core = text.replacingOccurrences(of: #"\([^)]*\)|\[[^\]]*\]"#, with: " ", options: .regularExpression)
            if let dash = core.range(of: #"\s[-–—]\s"#, options: .regularExpression), dash.lowerBound > core.startIndex {
                core = String(core[..<dash.lowerBound])
            }
            core = core.replacingOccurrences(of: #"\s(feat|ft|featuring)\.?\s.*$"#, with: " ", options: .regularExpression)
            let plain = SpotifyMatcher.plain(core)
            self.core = plain.isEmpty ? SpotifyMatcher.plain(text) : plain
        }

        private static let words: [String: String] = [
            "live": "live", "vivo": "live", "directo": "live", "unplugged": "live", "concert": "live",
            "remix": "remix", "rmx": "remix", "mix": "remix", "mixed": "remix", "bootleg": "remix", "mashup": "remix", "rework": "remix",
            "karaoke": "karaoke", "instrumental": "instrumental", "acappella": "acapella", "acapella": "acapella", "cappella": "acapella",
            "acoustic": "acoustic", "acustico": "acoustic", "acustica": "acoustic", "acoustique": "acoustic", "stripped": "acoustic",
            "sped": "sped", "speed": "sped", "nightcore": "sped", "slowed": "slowed", "reverb": "slowed", "8d": "8d",
            "cover": "cover", "tribute": "cover", "demo": "demo", "extended": "extended", "orchestral": "orchestral", "lofi": "lofi",
            "reprise": "reprise", "interlude": "interlude",
        ]

        private static func versions(in text: String) -> Set<String> {
            var found = Set(text.split(separator: " ").compactMap { words[String($0)] })
            // En directo ya se da por hecho que puede ser acústica: cada sitio lo cuenta a su manera.
            if found.contains("live") { found.remove("acoustic") }
            // "French version", "Taylor's Version": otra grabación.
            if let named = text.range(of: #"\b\w+ (version|ver)\b"#, options: .regularExpression) {
                let word = String(text[named].split(separator: " ").first ?? "")
                if words[word] == nil, !["remaster", "remastered", "deluxe", "explicit", "clean", "full", "new", "studio"].contains(word) { found.insert(word + " version") }
            }
            // Una remasterización es la misma grabación; "Pt. 2" y compañía, otra canción.
            if let part = text.range(of: #"\b(pt|part|parte|vol)\s(\d+|[ivx]+)\b"#, options: .regularExpression) {
                found.insert("part " + String(text[part].split(separator: " ").last ?? ""))
            }
            return found
        }
    }

    /// Palabras en común sobre el total.
    private static func similarity(_ a: String, _ b: String) -> Double {
        let a = Set(a.split(separator: " ")), b = Set(b.split(separator: " "))
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        return Double(a.intersection(b).count) / Double(a.union(b).count)
    }

    private static func isLatin(_ text: String) -> Bool {
        text.unicodeScalars.contains { ("a"..."z").contains($0) || ("A"..."Z").contains($0) }
    }

    private static func padded(_ text: String) -> String { " \(text) " }

    private static func folded(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US")).lowercased()
            .replacingOccurrences(of: "’", with: "'")
    }

    static func plain(_ text: String) -> String {
        folded(text).replacingOccurrences(of: "&", with: " and ")
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }
}
