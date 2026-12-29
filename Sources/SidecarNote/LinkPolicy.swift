import Foundation

/// What ⌘-clicking a link does.
enum LinkAction: Equatable {
    case open(URL)
    /// Shown in Finder rather than opened.
    case reveal(URL)
    case refuse
}

/// A note can come from anywhere and hides a link's target until the caret is on its line, so a click must
/// never be enough to run something: only web and mail links and harmless files among the notes open directly.
enum LinkPolicy {
    /// Documents that open in a viewer or editor. HTML and SVG are left out: they can carry scripts.
    private static let documentTypes: Set<String> = [
        "md", "markdown", "txt", "pdf", "png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "tif", "tiff", "bmp",
    ]

    /// `link` is a URL, or a path relative to the notes `folder`.
    static func action(for link: String, in folder: URL) -> LinkAction {
        var file = folder.appendingPathComponent(link.removingPercentEncoding ?? link)
        if let url = URL(string: link), let scheme = url.scheme?.lowercased() {
            switch scheme {
            case "http", "https", "mailto": return .open(url)
            case "file" where ["", "localhost"].contains(url.host() ?? "") && url.path.hasPrefix("/"): file = url
            default: return .refuse
            }
        }
        // Judge and open the real file: ".." and symbolic links may lead out of the folder or to another type.
        guard let target = realFile(file), let root = realFile(folder) else { return .refuse }
        let isInside = target.pathComponents.starts(with: root.pathComponents)
        return isInside && isDocument(target) ? .open(target) : .reveal(target)
    }

    private static func isDocument(_ file: URL) -> Bool {
        guard documentTypes.contains(file.pathExtension.lowercased()),
              let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isAliasFileKey, .isExecutableKey])
        else { return false }
        // A Finder alias is a regular file that opens whatever it points to.
        return values.isRegularFile == true && values.isAliasFile == false && values.isExecutable == false
    }

    /// The file's path without symbolic links or "..", nil if it doesn't exist.
    private static func realFile(_ url: URL) -> URL? {
        guard let path = realpath(url.path, nil) else { return nil }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path))
    }
}
