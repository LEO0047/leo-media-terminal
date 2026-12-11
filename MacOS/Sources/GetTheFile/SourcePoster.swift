import Foundation

enum SourcePoster {
    static func address(_ value: String?) -> String? {
        guard let value, value.utf8.count <= 8192 else { return nil }
        return MediaPage.webURL(value)?.absoluteString
    }

    /// Only fetch bounded HTML for page links without existing artwork.
    static func pageURL(for item: DownloadItem) -> URL? {
        guard item.status.isActive, item.thumbnail == nil, !item.isFile, !item.isHLS,
              let url = MediaPage.webURL(item.url),
              !["mp4", "m3u8", "m3u", "webm", "mov", "mkv", "m4a", "mp3", "zip", "pdf"].contains(url.pathExtension.lowercased())
        else { return nil }
        return url
    }

    static func parse(_ html: Data, relativeTo page: URL) -> String? {
        // Foundation's HTML tidy parser discards HTML5 video elements. Preserve
        // their attributes in a recognized container before normalizing the markup.
        let markup = String(decoding: html, as: UTF8.self)
            .replacingOccurrences(of: #"(?i)<video(?=[\s/>])"#, with: "<div data-media-terminal-video='1'", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)</video\s*>"#, with: "</div>", options: .regularExpression)
        guard let document = try? XMLDocument(data: Data(markup.utf8), options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever]),
              let nodes = try? document.nodes(forXPath: "//base | //div[@data-media-terminal-video] | //meta") else { return nil }
        var base = page
        var videos: [String?] = []
        var tags: [String: String] = [:]
        for case let element as XMLElement in nodes {
            func attribute(_ key: String) -> String? { element.attribute(forName: key)?.stringValue }
            switch element.name?.lowercased() {
            case "base":
                if base == page, let href = attribute("href"), let result = URL(string: href, relativeTo: page) {
                    base = result.absoluteURL
                }
            case "div": videos.append(attribute("poster"))
            case "meta":
                if let key = (attribute("property") ?? attribute("name"))?.lowercased(), tags[key] == nil {
                    tags[key] = attribute("content")
                }
            default: continue
            }
        }
        let candidates = [videos.count == 1 ? videos[0] : nil, tags["og:image:secure_url"], tags["og:image"], tags["twitter:image"]]
        for case let raw? in candidates {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty, let url = URL(string: value, relativeTo: base),
               let cover = address(url.absoluteURL.absoluteString) { return cover }
        }
        return nil
    }

    static func fetch(_ page: URL) async -> String? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 6
        configuration.timeoutIntervalForResource = 10
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: page)
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
                  ["text/html", "application/xhtml+xml"].contains(response.mimeType ?? ""),
                  let target = response.url, address(target.absoluteString) != nil else { return nil }
            var html = Data()
            for try await byte in bytes {
                html.append(byte)
                if html.count >= 192 * 1024 { break }
            }
            return parse(html, relativeTo: target)
        } catch { return nil }
    }
}
