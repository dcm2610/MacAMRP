//
//  iTunesArtworkFetcher.swift
//  MacAMRP
//
//  Finds album artwork URLs in Apple's public iTunes catalogue.
//

import Foundation

/// Resolves a track to its album cover.
///
/// Rule: a cover is only returned when both the artist and the album title match.
/// Showing the fallback icon is better than showing another album's cover.
final class iTunesArtworkFetcher {
    private struct Response: Decodable {
        let results: [Item]
    }

    private struct Item: Decodable {
        let artistId: Int?
        let artistName: String?
        let collectionName: String?
        let trackName: String?
        let artworkUrl100: String?

        var artworkURL: String? {
            artworkUrl100?.replacingOccurrences(of: "100x100bb", with: "600x600bb")
        }
    }

    /// Completed lookups. A nil value means the catalogue has no match.
    /// Failed requests are never stored, so they can be retried.
    private var cache: [[String]: String?] = [:]

    // MARK: - Lookup

    /// Returns a 600×600 cover URL, or nil if the catalogue has no match.
    /// Throws if a request fails or the task is cancelled.
    func fetchArtworkURL(track: String, artist: String, album: String) async throws -> String? {
        let key = album.isEmpty ? ["track", artist, track] : ["album", artist, album, track]
        if let cached = cache[key] { return cached }

        let url = album.isEmpty
            ? try await findSongArtwork(track: track, artist: artist)
            : try await findAlbumArtwork(track: track, artist: artist, album: album)
        cache[key] = .some(url)
        return url
    }

    private func findAlbumArtwork(track: String, artist: String, album: String) async throws -> String? {
        // A different edition (e.g. Deluxe) is only used if no source has the exact title.
        var otherEdition: String?

        func exactMatch(in items: [Item]) -> String? {
            let candidates = items.filter { Self.artistsMatch($0.artistName, artist) }
            if let exact = candidates.first(where: {
                $0.artworkURL != nil && Self.normalize($0.collectionName ?? "") == Self.normalize(album)
            }) {
                return exact.artworkURL
            }
            otherEdition = otherEdition ?? candidates.first {
                $0.artworkURL != nil && Self.baseTitle($0.collectionName ?? "") == Self.baseTitle(album)
            }?.artworkURL
            return nil
        }

        // 1. Album search: one request, but Apple's index omits some albums.
        if let url = exactMatch(in: try await search("\(artist) \(album)", entity: "album")) { return url }

        // 2. The artist's discography, which includes albums that search omits.
        let artistIDs = try await search(artist, entity: "musicArtist", limit: 10)
            .filter { Self.normalize($0.artistName ?? "") == Self.normalize(artist) }
            .compactMap(\.artistId)
        for id in artistIDs.prefix(3) {
            if let url = exactMatch(in: try await discography(artistID: id)) { return url }
        }

        // 3. Song search: covers compilations, whose album artist differs from the track artist.
        if let url = exactMatch(in: try await search("\(artist) \(track)", entity: "song", limit: 50)) { return url }

        return otherEdition
    }

    /// Used only when the album title is unknown.
    private func findSongArtwork(track: String, artist: String) async throws -> String? {
        try await search("\(artist) \(track)", entity: "song").first {
            $0.artworkURL != nil
                && Self.artistsMatch($0.artistName, artist)
                && Self.normalize($0.trackName ?? "") == Self.normalize(track)
        }?.artworkURL
    }

    // MARK: - Network

    private func search(_ term: String, entity: String, limit: Int = 25) async throws -> [Item] {
        try await request("search", ["term": term, "media": "music", "entity": entity, "limit": "\(limit)"])
    }

    private func discography(artistID: Int) async throws -> [Item] {
        try await request("lookup", ["id": "\(artistID)", "entity": "album", "limit": "200"])
    }

    private func request(_ endpoint: String, _ parameters: [String: String]) async throws -> [Item] {
        var components = URLComponents(string: "https://itunes.apple.com/\(endpoint)")!
        var items = parameters.map { URLQueryItem(name: $0.key, value: $0.value) }
        // Search the user's own storefront; the API defaults to the US.
        if let region = Locale.current.region?.identifier, region.count == 2 {
            items.append(URLQueryItem(name: "country", value: region))
        }
        components.queryItems = items
        // URLComponents leaves "+" as is, which the server would read as a space.
        components.percentEncodedQuery = components.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")

        let (data, response) = try await URLSession.shared.data(from: components.url!)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(Response.self, from: data).results
    }

    // MARK: - Matching

    /// Ignores case, accents and punctuation, and treats "&" as "and".
    private static func normalize(_ text: String) -> String {
        let folded = text
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "&", with: " and ")
            .replacingOccurrences(of: "['’‘]", with: "", options: .regularExpression)
        let words = folded.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        // Titles made only of symbols (e.g. "÷") have no words, so compare them as they are.
        return words.isEmpty ? folded.trimmingCharacters(in: .whitespaces) : words.joined(separator: " ")
    }

    /// The album title without "- Single" / "- EP" or an edition label.
    /// Other brackets are kept: "(Taylor's Version)" is a different album.
    private static func baseTitle(_ title: String) -> String {
        let label = #"[^()\[\]]*\b(deluxe|expanded|remaster(ed)?|anniversary|bonus|special edition)\b[^()\[\]]*"#
        let stripped = title
            .replacingOccurrences(of: #"\s+-\s+(single|ep)\s*$"#, with: "",
                                  options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s*[(\[]"# + label + #"[)\]]"#, with: "",
                                  options: [.regularExpression, .caseInsensitive])
        return normalize(stripped)
    }

    /// True if one name contains the other as whole words, so "A" matches "A & B"
    /// but "Air" doesn't match "Fairground".
    private static func artistsMatch(_ candidate: String?, _ artist: String) -> Bool {
        let a = normalize(candidate ?? ""), b = normalize(artist)
        guard !a.isEmpty, !b.isEmpty else { return false }
        return " \(a) ".contains(" \(b) ") || " \(b) ".contains(" \(a) ")
    }
}
