import Foundation

/// Where a dropped or opened URL sits in a Blu-ray folder tree.
struct BDMVLocation: Sendable, Hashable {
    /// The folder that contains `BDMV/`.
    let rootURL: URL
    let bdmvURL: URL
    /// Set when the URL was a `.mpls` file.
    let playlistID: Int?
}

/// Recognizes decrypted Blu-ray folders: a disc root containing `BDMV/`, the `BDMV` folder itself,
/// or a `BDMV/PLAYLIST/*.mpls` file, in any letter case. A standalone `.m2ts` stays a plain file.
enum BDMVFolderResolver {
    static func locate(_ url: URL) -> BDMVLocation? {
        guard url.isFileURL else { return nil }
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        guard let isDirectory = try? resolved.resourceValues(forKeys: [.isDirectoryKey]).isDirectory else { return nil }
        if !isDirectory {
            guard resolved.pathExtension.lowercased() == "mpls" else { return nil }
            let playlistFolder = resolved.deletingLastPathComponent()
            let bdmv = playlistFolder.deletingLastPathComponent()
            guard playlistFolder.lastPathComponent.lowercased() == "playlist", bdmv.lastPathComponent.lowercased() == "bdmv" else {
                return nil
            }
            return BDMVLocation(
                rootURL: bdmv.deletingLastPathComponent(), bdmvURL: bdmv,
                playlistID: Int(resolved.deletingPathExtension().lastPathComponent)
            )
        }
        if resolved.lastPathComponent.lowercased() == "bdmv", child(named: "playlist", in: resolved) != nil {
            return BDMVLocation(rootURL: resolved.deletingLastPathComponent(), bdmvURL: resolved, playlistID: nil)
        }
        if let bdmv = child(named: "bdmv", in: resolved), child(named: "playlist", in: bdmv) != nil {
            return BDMVLocation(rootURL: resolved, bdmvURL: bdmv, playlistID: nil)
        }
        return nil
    }

    /// The disc folder name for display (`MOVIE` for `MOVIE/BDMV/PLAYLIST/00800.mpls`).
    static func discName(_ url: URL) -> String {
        locate(url)?.rootURL.lastPathComponent ?? url.lastPathComponent
    }

    private static func child(named name: String, in folder: URL) -> URL? {
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return urls.first { url in
            url.lastPathComponent.lowercased() == name
                && (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
    }

    /// A selection for the requested `.mpls`, or the main playlist of the disc.
    static func selection(_ location: BDMVLocation) throws -> ResolvedMediaSelection {
        let provider = BDMVProviderRegistry.provider
        var catalog = try provider.catalog(at: location.bdmvURL)
        let playlistID: Int
        if let requested = location.playlistID {
            // A stub or duplicate left out of the catalog still opens when named directly.
            if catalog.playlist(requested) == nil {
                let selected = try provider.playlist(at: location.bdmvURL, playlistID: requested)
                catalog = BDMVCatalog(rootURL: catalog.rootURL, bdmvURL: catalog.bdmvURL,
                                      playlists: (catalog.playlists + [selected]).sorted { $0.playlistID < $1.playlistID })
            }
            playlistID = requested
        } else if let main = catalog.mainPlaylist {
            playlistID = main.playlistID
        } else {
            throw PsychoFrameError.invalidBDMVFolder("\(location.rootURL.lastPathComponent) has no playable playlists.")
        }
        var selection = ResolvedMediaSelection(
            source: .bdmvPlaylist(folderURL: catalog.rootURL, playlistID: playlistID),
            catalog: nil, preferredTitleSetNumber: nil, staging: nil
        )
        selection.bdmvCatalog = catalog
        return selection
    }
}

extension ResolvedMediaSelection {
    /// The same Blu-ray disc with another playlist (and angle), checked against the catalog.
    public func selectingPlaylist(_ playlistID: Int, angle: Int = 1) throws -> Self {
        guard let bdmvCatalog else {
            throw PsychoFrameError.invalidBDMVFolder("The selection is not a Blu-ray folder.")
        }
        guard let playlist = bdmvCatalog.playlist(playlistID) else {
            throw PsychoFrameError.bdmvPlaylistNotFound(playlistID)
        }
        guard angle >= 1, angle <= playlist.angleCount else {
            throw PsychoFrameError.bdmvAngleOutOfRange(requested: angle, available: playlist.angleCount)
        }
        var selection = Self(
            source: .bdmvPlaylist(folderURL: bdmvCatalog.rootURL, playlistID: playlistID, angle: angle),
            catalog: nil, preferredTitleSetNumber: nil, staging: nil
        )
        selection.bdmvCatalog = bdmvCatalog
        return selection
    }
}

extension PsychoFrameTools {
    /// Reads every playable playlist of a decrypted Blu-ray folder: a disc root containing
    /// `BDMV/`, the `BDMV` folder, or a `.mpls` file. Works in both build flavors.
    @concurrent
    public static func catalogBDMV(at url: URL) async throws -> BDMVCatalog {
        try Task.checkCancellation()
        return try BDMVProviderRegistry.provider.catalog(at: url)
    }
}
