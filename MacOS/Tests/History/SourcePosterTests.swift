import XCTest
@testable import GetTheFile

final class SourcePosterTests: XCTestCase {
    let page = URL(string: "https://example.invalid/watch/123")!

    func testSingleVideoAndRelativeURLs() {
        let html = """
        <html><head><base href="/assets/"><meta property="og:image" content="page.jpg"></head>
        <body><video poster="poster.jpg?x=1&amp;y=2"></video></body></html>
        """
        XCTAssertEqual(SourcePoster.parse(Data(html.utf8), relativeTo: page), "https://example.invalid/assets/poster.jpg?x=1&y=2")
    }

    func testMultiplePlayersAndInvalidImages() {
        let html = """
        <html><head><meta property="og:image" content="file:///tmp/private">
        <meta name="twitter:image" content="//img.example.invalid/cover.jpg"></head>
        <body><video poster="ad.jpg"></video><video poster="other.jpg"></video></body></html>
        """
        XCTAssertEqual(SourcePoster.parse(Data(html.utf8), relativeTo: page), "https://img.example.invalid/cover.jpg")
        XCTAssertNil(SourcePoster.address("https://user:password@example.invalid/secret"))
    }

    func testPageLookupsOnlyForPendingWorkWithoutArt() {
        var item = DownloadItem(url: page.absoluteString, title: "Synthetic", format: .mp4, height: 0, directory: "/tmp")
        XCTAssertEqual(SourcePoster.pageURL(for: item), page)
        item.thumbnail = "https://example.invalid/known.jpg"
        XCTAssertNil(SourcePoster.pageURL(for: item))
        item.thumbnail = nil
        item.status = .done
        XCTAssertNil(SourcePoster.pageURL(for: item))
        item.status = .running
        item.url = "https://example.invalid/large.mp4"
        XCTAssertNil(SourcePoster.pageURL(for: item))
    }
}
