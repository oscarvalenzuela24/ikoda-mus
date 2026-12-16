import Foundation

/// Reading Apple Music's catalogue for an album's animated cover: which catalogue song is
/// the one playing, which loop to take from its HLS ladder, and the one file that loop is.
/// Everything here is pure, so it is tested against real responses.
public enum MotionArtworkCatalog {
    /// The shapes Apple publishes: an album's square cover and the tall one Music shows full
    /// screen on the Lock Screen; an artist's square portrait and the wide one for wide pages.
    public enum Shape: String, Sendable, CaseIterable, Codable, CodingKeyRepresentable {
        case square, tall, wide

        /// Width over height.
        public var aspect: Double {
            switch self {
            case .square: 1
            case .tall: 3.0 / 4
            case .wide: 16.0 / 9
            }
        }
    }

    /// An album's animated covers, or an artist's moving portraits, as the catalogue lists them.
    public struct Covers: Sendable, Equatable, Codable {
        /// Apple's album id (an artist's is `artist<id>`), which names the files cached for it.
        public var albumID: String
        /// Each shape's HLS master playlist.
        public var masters: [Shape: URL]
        /// Each shape's still first frame, a template with `{w}` and `{h}`.
        public var previews: [Shape: String]

        public func preview(_ shape: Shape, pixels: Int) -> URL? {
            guard let template = previews[shape] ?? previews[.square] else { return nil }
            let height = Int((Double(pixels) / shape.aspect).rounded())
            let filled = template.replacingOccurrences(of: "{w}", with: String(pixels))
                .replacingOccurrences(of: "{h}", with: String(height))
            return URL(string: filled).flatMap { isMediaURL($0) ? $0 : nil }
        }
    }

    // MARK: Matching

    /// The catalogue search for a song. YouTube Music's album names come from the same
    /// distributors as Apple's, so title, artist and album together pin the release.
    static func searchURL(for song: Song, storefront: String = "us") -> URL? {
        let artist = song.artists.first?.name ?? song.artistLine
        return searchURL(term: "\(song.title) \(artist)", limit: 10, storefront: storefront)
    }

    /// Stage 2 (auditoría §82.31): when the plain title+artist search matched nothing,
    /// the album in the term disambiguates generic titles and deeper ranking; the
    /// matching stays exactly as strict, this only widens recall.
    static func albumSearchURL(for song: Song, storefront: String = "us") -> URL? {
        let artist = song.artists.first?.name ?? song.artistLine
        return searchURL(term: "\(song.title) \(artist) \(song.album?.title ?? "")", limit: 50, storefront: storefront)
    }

    /// The device's own storefront (§82.33): some albums are named (or only exist) in
    /// the regional catalogue, never matching in `us`. Two letters only ("419" and
    /// friends are not storefronts); the `us` stages always run first.
    static func deviceStorefront() -> String? {
        guard let region = Locale.current.region?.identifier.lowercased(),
              region.count == 2, region.allSatisfy({ $0.isLetter }) else { return nil }
        return region == "us" ? nil : region
    }

    private static func searchURL(term: String, limit: Int, storefront: String) -> URL? {
        var components = URLComponents(string: "https://amp-api-edge.music.apple.com/v1/catalog/\(storefront)/search")
        components?.queryItems = [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "types", value: "songs"),
            URLQueryItem(name: "include[songs]", value: "albums"),
            URLQueryItem(name: "format[resources]", value: "map"),
            URLQueryItem(name: "extend", value: "editorialVideo"),
            URLQueryItem(name: "l", value: "en-US"),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "platform", value: "web"),
        ]
        return components?.url
    }

    /// Only songs from an album are looked up: without an album there is no cover to
    /// show, and a near miss would show someone else's art. A video row that IS a song
    /// of an album (OMV/ASV rows in queues) counts (§82.32): the cover is the album's.
    static func isLookable(_ song: Song) -> Bool {
        guard let album = song.album?.title, !normalized(album).isEmpty else { return false }
        return isSearchable(song)
    }

    /// Title+artist present (album may be missing): enough to enter the loose stage
    /// (§82.33) when the finder could not name the album.
    static func isSearchable(_ song: Song) -> Bool {
        !normalized(song.title).isEmpty && !normalized(song.artistLine).isEmpty
    }

    /// The animated covers of the album the playing song is on, or nil when the catalogue
    /// has none for it. A result counts only when its title, artist and album all agree and
    /// its length is within tolerance: a wrong animated cover is worse than the still one.
    /// Two passes (§82.31): strict (±8 s, as always) first; if that finds no motion art, a
    /// relaxed pass (±30 s) — YouTube lengths carry intro/outro padding the studio track
    /// doesn't, and the cover is the ALBUM's, so a same-title/artist/album match at ±30 s
    /// still lends the right album's art. Title+artist+album must agree in both passes.
    public static func covers(in json: JSON, for song: Song) -> Covers? {
        // §82.32: relaxed pass widened to ±60 s — title+artist+album exact already pin
        // this recording's album; lengths beyond that are a different cut.
        for tolerance in [8.0, 60.0] {
            if let covers = covers(in: json, for: song, tolerance: tolerance) { return covers }
        }
        return nil
    }

    private static func covers(in json: JSON, for song: Song, tolerance: TimeInterval) -> Covers? {
        let songs = json["resources"]["songs"]
        let albums = json["resources"]["albums"]
        for result in json["results"]["songs"]["data"].array {
            guard let id = result["id"].string else { continue }
            let entry = songs[id]
            guard matches(song, entry["attributes"], tolerance: tolerance),
                  let covers = buildCovers(entry: entry, albums: albums) else { continue }
            return covers
        }
        return nil
    }

    /// The covers of a matched catalogue entry's album, or nil when its editorialVideo
    /// carries no usable master. Master and poster are looked up independently
    /// (§82.32): one key may carry the video without a previewFrame while the other
    /// carries both. Con tall basta (§82.30): hay albumes cuyo editorialVideo solo
    /// trae la variante vertical.
    private static func buildCovers(entry: JSON, albums: JSON) -> Covers? {
        guard let albumID = entry["relationships"]["albums"]["data"][0]["id"].string else { return nil }
        let video = albums[albumID]["attributes"]["editorialVideo"]
        var masters: [Shape: URL] = [:]
        var previews: [Shape: String] = [:]
        for (shape, keys) in [(Shape.square, ["motionDetailSquare", "motionSquareVideo1x1"]),
                              (Shape.tall, ["motionDetailTall", "motionTallVideo3x4"])] {
            for key in keys {
                if masters[shape] == nil,
                   let url = video[key]["video"].string.flatMap(URL.init(string:)), isMediaURL(url) {
                    masters[shape] = url
                }
                if previews[shape] == nil {
                    previews[shape] = video[key]["previewFrame"]["url"].string
                }
            }
        }
        guard masters[.square] != nil || masters[.tall] != nil else { return nil }
        return Covers(albumID: albumID, masters: masters, previews: previews)
    }

    /// Loose stage (§82.33) for songs whose album metadata is missing and could not be
    /// found: title+artist (and duration ±8 s when both sides have one) must agree —
    /// the album check is dropped because it is unknown, not because it disagreed.
    /// Accepted ONLY when exactly one album among the matches publishes motion art:
    /// with the album name unknown, uniqueness is what keeps another album's cover
    /// from being lent to this song.
    static func coversLoose(in json: JSON, for song: Song) -> Covers? {
        guard isSearchable(song) else { return nil }
        let songs = json["resources"]["songs"]
        let albums = json["resources"]["albums"]
        var found: [String: Covers] = [:]
        for result in json["results"]["songs"]["data"].array {
            guard let id = result["id"].string else { continue }
            let candidate = songs[id]["attributes"]
            guard artistMatches(song, candidate["artistName"].string ?? ""),
                  title(song.title) == title(candidate["name"].string ?? "") else { continue }
            if let duration = song.duration, duration > 0,
               let millis = candidate["durationInMillis"].double, millis > 0,
               abs(duration - millis / 1000) > 8 { continue }
            guard let covers = buildCovers(entry: songs[id], albums: albums) else { continue }
            found[covers.albumID] = covers
        }
        guard found.count == 1 else { return nil }
        return found.values.first
    }

    /// Whether ANY result is this recording (relaxed pass): the recording was found but
    /// its album publishes no motion art — a definitive "none" worth remembering for
    /// weeks, unlike a metadata miss (nothing matched), which must not be cached long
    /// (§82.31: the 14-day poison that shadowed real covers).
    static func hasMatch(in json: JSON, for song: Song) -> Bool {
        let songs = json["resources"]["songs"]
        for result in json["results"]["songs"]["data"].array {
            guard let id = result["id"].string else { continue }
            if matches(song, songs[id]["attributes"], tolerance: 60) { return true }
        }
        return false
    }

    static func matches(_ song: Song, _ candidate: JSON, tolerance: TimeInterval = 8) -> Bool {
        guard isLookable(song) else { return false }
        guard artistMatches(song, candidate["artistName"].string ?? "") else { return false }
        guard title(song.title) == title(candidate["name"].string ?? "") else { return false }
        guard album(song.album?.title ?? "") == album(candidate["albumName"].string ?? "") else { return false }
        if let duration = song.duration, duration > 0, let millis = candidate["durationInMillis"].double, millis > 0 {
            return abs(duration - millis / 1000) <= tolerance
        }
        return true
    }

    /// Apple's artistName is the primary credit ("A"); YouTube's byline is the full
    /// credit ("A, B & C", "A feat. B"). Exact equality first; otherwise token-wise:
    /// connectors dropped, Apple's tokens must be a subset of ours starting with the
    /// same primary token (§82.31). Title+album+duration still have to agree, so this
    /// cannot lend another recording's cover.
    static func artistMatches(_ song: Song, _ theirName: String) -> Bool {
        let theirs = normalized(theirName)
        guard !theirs.isEmpty else { return false }
        let ours = [song.artistLine, song.artists.first?.name ?? ""].map(normalized)
        if ours.contains(theirs) { return true }
        let connectors: Set<String> = ["feat", "ft", "featuring", "and", "with", "x"]
        func tokens(_ value: String) -> [String] {
            value.split(separator: " ").map(String.init).filter { !connectors.contains($0) }
        }
        let theirTokens = tokens(theirs)
        guard let first = theirTokens.first else { return false }
        let theirSet = Set(theirTokens)
        return ours.contains { candidate in
            let candidateTokens = tokens(candidate)
            return candidateTokens.first == first && theirSet.isSubset(of: Set(candidateTokens))
        }
    }

    /// Letters and digits only, lowercased and diacritic-folded (§82.31: one service
    /// writes "Rosalía", the other "Rosalia"), so "Man’s" and "Man's" agree.
    static func normalized(_ value: String) -> String {
        let folded = value.precomposedStringWithCompatibilityMapping
            .folding(options: [.diacriticInsensitive], locale: nil).lowercased()
        var out = ""
        var gap = false
        for scalar in folded.unicodeScalars {
            if CharacterSet.letters.contains(scalar) || CharacterSet.decimalDigits.contains(scalar) {
                if gap, !out.isEmpty { out.append(" ") }
                out.unicodeScalars.append(scalar)
                gap = false
            } else {
                gap = true
            }
        }
        return out
    }

    /// One service writes "(feat. X)" into the title and the other doesn't; §82.31 also
    /// strips the unbracketed trailing "feat. X" form. §82.32: trailing upload/
    /// soundtrack decorations go too ("(Official Audio)", "(From …)", "(Radio Edit)",
    /// "(Remix)"…). "(Live)" deliberately stays: a live recording is different.
    static func title(_ value: String) -> String {
        let stripped = value
            .replacingOccurrences(of: #"\s*[\(\[](?:feat\.?|ft\.?|featuring|with)\s[^\)\]]*[\)\]]"#,
                                  with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s+(?:feat\.?|ft\.?|featuring)\s+.+$"#,
                                  with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"(?:\s*[\(\[][^\)\]]*(?:\bfrom\b|official|radio edit|remix|soundtrack|audio|video|lyric)[^\)\]]*[\)\]])+\s*$"#,
                                  with: "", options: [.regularExpression, .caseInsensitive])
        return normalized(stripped)
    }

    /// Apple names a single "X - Single" and an EP "X - EP"; YouTube Music names both "X".
    /// §82.31: edition suffixes ("(Deluxe)", "(Special Edition)", "(Taylor's Version)"…)
    /// are stripped on BOTH sides, so "X (Deluxe)" on YouTube still finds the standard
    /// album's motion art on Apple (same artwork); Single/EP stripping is now
    /// case-insensitive too. A different album NAME still never matches.
    /// §82.32: applied to a fixpoint ("X - Single (Deluxe)" → edition off, then Single)
    /// and "(EP)"/"(Single)"/"(Remaster)"/soundtrack suffixes count as editions too.
    static func album(_ value: String) -> String {
        var stripped = value
        for _ in 0..<2 {
            stripped = stripped
                .replacingOccurrences(of: #"\s*[\(\[][^\)\]]*(?:edition|edici[oó]n|deluxe|special|expanded|anniversary|remaster|remasterizad[oa]|collector|clean|explicit|version|versi[oó]n|single|ep|soundtrack)[^\)\]]*[\)\]]\s*$"#,
                                      with: "", options: [.regularExpression, .caseInsensitive])
                .replacingOccurrences(of: #"\s+-\s+(?:Single|EP)\s*$"#, with: "", options: [.regularExpression, .caseInsensitive])
        }
        return normalized(stripped)
    }

    // MARK: The loop

    struct Variant: Equatable {
        var url: URL
        var width: Int
        var height: Int
        var bandwidth: Int
        var hevc: Bool
    }

    /// The video rungs of a master playlist (I-frame-only trick play rungs are left out).
    static func variants(master: URL, playlist: String) -> [Variant] {
        guard isMediaURL(master), playlist.hasPrefix("#EXTM3U") else { return [] }
        var variants: [Variant] = []
        var attributes: [String: String]?
        for raw in playlist.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                attributes = parseAttributes(String(line.dropFirst("#EXT-X-STREAM-INF:".count)))
            } else if !line.isEmpty, !line.hasPrefix("#") {
                defer { attributes = nil }
                guard let a = attributes,
                      let size = a["RESOLUTION"]?.split(separator: "x").compactMap({ Int($0) }), size.count == 2,
                      // The average follows the file's size; the peak doesn't.
                      let bandwidth = (a["AVERAGE-BANDWIDTH"] ?? a["BANDWIDTH"]).flatMap({ Int($0) }),
                      let url = URL(string: line, relativeTo: master)?.absoluteURL, isMediaURL(url) else { continue }
                let codecs = (a["CODECS"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                let hevc = codecs.contains { $0.hasPrefix("hvc1.") || $0.hasPrefix("hev1.") }
                // §82.33: avc3/hvc3 and codec-less rungs count too (any avc/hvc/hev
                // family, or no CODECS attr) — dropping them left whole albums
                // with no usable rung while the ladder had plenty.
                guard codecs.isEmpty || codecs.contains(where: { $0.hasPrefix("avc") || $0.hasPrefix("hvc") || $0.hasPrefix("hev") }) else { continue }
                // Every cover probed is SDR; anything else would need the whole surface to change.
                if let range = a["VIDEO-RANGE"], range != "SDR" { continue }
                variants.append(Variant(url: url, width: size[0], height: size[1], bandwidth: bandwidth, hevc: hevc))
            }
        }
        return variants
    }

    /// Larger rungs than this cost several times the bytes for nothing a phone or a Mac
    /// window shows: a full-width cover on a 3x phone is about 1080 pixels.
    static let largestWidth = 1080

    /// The cheapest rung that fills `pixels` across: the smallest size that does, at its
    /// leanest encode (often HEVC; every device Koda runs on decodes it in hardware).
    static func pick(_ variants: [Variant], pixels: Int) -> Variant? {
        // A moving picture hides a slight upscale, so a rung within 15 % of the size will do.
        let wanted = Int(Double(min(pixels, largestWidth)) * 0.85)
        let byCost: (Variant, Variant) -> Bool = { a, b in
            a.width != b.width ? a.width < b.width : a.bandwidth < b.bandwidth
        }
        let fitting = variants.filter { $0.width >= wanted && $0.width <= largestWidth }
        if let best = fitting.min(by: byCost) { return best }
        // Nothing that large: the largest there is.
        return variants.filter { $0.width <= largestWidth }.max { a, b in byCost(b, a) }
    }

    /// The one file a rung's media playlist cuts into byte ranges. Apple serves each loop as a
    /// single fragmented MP4, which plays as a local file once downloaded whole; a playlist of
    /// separate segments would need stitching, so it gives no file and the cover stays still.
    static func singleFile(media: URL, playlist: String) -> URL? {
        guard playlist.hasPrefix("#EXTM3U"), playlist.contains("#EXT-X-ENDLIST") else { return nil }
        var files = Set<URL>()
        var expectedOffset = 0
        for raw in playlist.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-MAP:") {
                let a = parseAttributes(String(line.dropFirst("#EXT-X-MAP:".count)))
                // §82.34: MAP BYTERANGE sin @ofrece offset 0 implicito (spec HLS).
                guard let uri = a["URI"], let url = URL(string: uri, relativeTo: media)?.absoluteURL,
                      let range = a["BYTERANGE"].flatMap({ byteRange($0, defaultOffset: 0) }), range.offset == 0 else { return nil }
                files.insert(url)
                expectedOffset = range.length
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                // §82.34: sin @ el rango sigue al anterior (optional en la spec);
                // con @ la contiguidad se sigue verificando exacta.
                guard let range = byteRange(String(line.dropFirst("#EXT-X-BYTERANGE:".count)), defaultOffset: expectedOffset),
                      range.offset == expectedOffset else { return nil }
                expectedOffset += range.length
            } else if !line.isEmpty, !line.hasPrefix("#") {
                guard let url = URL(string: line, relativeTo: media)?.absoluteURL else { return nil }
                files.insert(url)
            }
        }
        guard files.count == 1, let file = files.first, isMediaURL(file), expectedOffset > 0 else { return nil }
        return file
    }

    private static func byteRange(_ value: String, defaultOffset: Int) -> (length: Int, offset: Int)? {
        let parts = value.split(separator: "@")
        guard parts.count == 1 || parts.count == 2, let length = Int(parts[0]), length > 0 else { return nil }
        let offset = parts.count == 2 ? Int(parts[1]) : defaultOffset
        guard let offset else { return nil }
        return (length, offset)
    }

    private static func parseAttributes(_ list: String) -> [String: String] {
        var out: [String: String] = [:]
        var key = ""
        var value = ""
        var inKey = true
        var quoted = false
        for character in list {
            if inKey {
                if character == "=" { inKey = false } else if character != "," { key.append(character) }
            } else if character == "\"" {
                quoted.toggle()
            } else if character == ",", !quoted {
                out[key.trimmingCharacters(in: .whitespaces)] = value
                key = ""
                value = ""
                inKey = true
            } else {
                value.append(character)
            }
        }
        if !key.isEmpty { out[key.trimmingCharacters(in: .whitespaces)] = value }
        return out
    }

    // MARK: Hosts and the web token

    /// Apple's video and image hosts, over HTTPS; nothing in a response sends Koda elsewhere.
    static func isMediaURL(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil, let host = url.host() else { return false }
        return host.hasSuffix(".itunes.apple.com") || host.hasSuffix(".mzstatic.com")
    }

    /// Music on the web, where the public token comes from (it redirects to a storefront path).
    static func isWebURL(_ url: URL) -> Bool {
        url.scheme == "https" && url.user == nil && url.password == nil && url.host() == "music.apple.com"
    }

    /// The web player's script bundle, named in its page.
    static func scriptPath(inPage html: String) -> String? {
        if let found = html.firstMatch(of: /\/assets\/[^"'<>\s]*index[^"'<>\s]*\.js/).map({ String($0.output) }) { return found }
        // §82.32: bundle renamed without "index" — the page's first module script.
        return html.firstMatch(of: /\/assets\/[^"'<>\s]+\.js/).map { String($0.output) }
    }

    /// The anonymous token Music on the web reads the catalogue with, from its script bundle.
    static func webToken(inScript script: String, now: Date) -> String? {
        for match in script.matches(of: /eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+/) {
            let token = String(match.output)
            if isUsableToken(token, now: now) { return token }
        }
        return nil
    }

    /// Music on the web's own token (issuer AMPWebPlay), good for at least another hour.
    static func isUsableToken(_ token: String, now: Date) -> Bool {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return false }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload), let json = try? JSON(data: data),
              json["iss"].string == "AMPWebPlay", let expiry = json["exp"].double else { return false }
        return expiry > now.timeIntervalSince1970 + 3600
    }
}
