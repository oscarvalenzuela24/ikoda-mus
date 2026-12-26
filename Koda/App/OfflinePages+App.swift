import Foundation
import KodaCore

/// Album and playlist pages come from YouTube; each one that loads is kept, and served back
/// when there is no connection so its downloaded songs can still be played from it.
extension AppModel {
    func albumPage(_ summary: AlbumSummary) async throws -> AlbumPage {
        let pages = offlinePages
        do {
            let page = try await music.album(summary.id)
            Task.detached(priority: .utility) { pages.save(page) }
            return page
        } catch {
            let audio = player.audioStore
            let kept = await Task.detached { pages.album(summary, held: audio?.completeSongs ?? []) }.value
            guard let kept else { throw error }
            return kept
        }
    }

    func playlistPage(_ id: String) async throws -> PlaylistPage {
        let pages = offlinePages
        do {
            let page = try await music.playlist(id)
            keepOffline(page)
            return page
        } catch {
            guard let kept = await Task.detached(operation: { pages.playlist(id) }).value else { throw error }
            return kept
        }
    }

    func keepOffline(_ page: PlaylistPage) {
        let pages = offlinePages
        Task.detached(priority: .utility) { pages.save(page) }
    }
}
