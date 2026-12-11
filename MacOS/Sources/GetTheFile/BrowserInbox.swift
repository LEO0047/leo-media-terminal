import Foundation

extension AppState {
    func receiveBrowserLinks() async {
        let inbox = engine.supportDir.appendingPathComponent("inbox", isDirectory: true)
        while !Task.isCancelled {
            for file in (try? FileManager.default.contentsOfDirectory(
                at: inbox, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            )) ?? [] where file.pathExtension == "json" {
                receiveBrowserLink(file)
            }
            try? await Task.sleep(for: .milliseconds(600))
        }
    }

    private func receiveBrowserLink(_ file: URL) {
        struct Request: Decodable {
            var url: URL
            var title: String
            var thumbnail: String?
        }
        guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
              let data = try? Data(contentsOf: file), data.count <= 65_536,
              let request = try? JSONDecoder().decode(Request.self, from: data),
              ["http", "https"].contains(request.url.scheme ?? ""),
              request.url.host != nil, request.url.user == nil, request.url.password == nil,
              ["m3u8", "mp4"].contains(request.url.pathExtension.lowercased())
        else { return }

        enqueueBrowserMedia(request.url, title: request.title, thumbnail: request.thumbnail, id: id)
        try? FileManager.default.removeItem(at: file)
    }

    static func mediaFileTitle(_ rawTitle: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let cleaned = rawTitle.components(separatedBy: forbidden).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        var title = ""
        var byteCount = 0
        for character in cleaned {
            byteCount += character.utf8.count
            if byteCount > 172 { break }
            title.append(character)
        }
        return title.isEmpty ? "影片" : title
    }

    func enqueueBrowserMedia(_ source: URL, title rawTitle: String, thumbnail: String? = nil, id: UUID = UUID()) {
        let title = Self.mediaFileTitle(rawTitle)
        let url = source.absoluteString
        let hls = source.pathExtension.lowercased() == "m3u8"
        let duplicate = downloads.items.contains { item in
            if item.id == id { return true }
            guard item.url == url else { return false }
            if item.status == .done, let path = item.filePath {
                return FileManager.default.fileExists(atPath: path)
            }
            return item.status.isActive || item.status == .paused
        }
        if !duplicate {
            var item = DownloadItem(id: id, url: url, title: title, thumbnail: SourcePoster.address(thumbnail), format: .mp4,
                                    height: settings.defaultHeight, directory: settings.downloadDirectory,
                                    isHLS: hls, file: !hls)
            if hls {
                item.customName = title
            } else {
                item.customName = "\(title).mp4"
            }
            downloads.enqueue([item])
            page = .downloads
            showToast("已加入下載佇列")
        } else {
            page = .downloads
            showToast("這個影片來源已在佇列中")
        }
    }
}
