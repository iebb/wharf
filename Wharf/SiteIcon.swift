import Foundation

/// Fetches a site icon from the connection's own host, once, after a connect
/// succeeds (design §10.3). No third-party service. Failure keeps the kind
/// square and says nothing.
enum SiteIconFetcher {
    static func fetch(_ connection: Connection) async -> Data? {
        guard connection.service == .webdav, let page = pageURL(connection) else { return nil }
        let host = page.host ?? ""
        guard !host.isEmpty, let scheme = page.scheme, scheme == "https" || scheme == "http" else { return nil }
        let session = URLSession(configuration: shortLived, delegate: SameHost(host: host), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let credential = credential(connection)
        if let html = await data(page, session: session, credential: credential, limit: 512 * 1024),
           let text = String(data: html, encoding: .utf8) ?? String(data: html, encoding: .isoLatin1) {
            for href in iconHrefs(text) {
                guard let url = URL(string: href, relativeTo: page), url.host?.lowercased() == host.lowercased(),
                      let icon = await data(url, session: session, credential: credential, limit: SiteIconRules.maxBytes),
                      SiteIconRules.accepted(data: icon) else { continue }
                return icon
            }
        }
        guard let favicon = URL(string: "/favicon.ico", relativeTo: page),
              let icon = await data(favicon, session: session, credential: credential, limit: SiteIconRules.maxBytes),
              SiteIconRules.accepted(data: icon) else { return nil }
        return icon
    }

    /// https for a bare host; a WebDAV or S3 address keeps its own scheme and origin.
    static func pageURL(_ connection: Connection) -> URL? {
        switch connection.service {
        case .webdav, .s3, .s3Compatible:
            guard var components = URLComponents(string: connection.address), let host = components.host, !host.isEmpty else { return nil }
            if components.scheme != "http" && components.scheme != "https" { components.scheme = "https" }
            components.path = "/"
            components.query = nil
            components.fragment = nil
            components.user = nil
            components.password = nil
            return components.url
        case .sftp, .ftp, .smb:
            let host = PlaceText.host(from: connection.address)
            guard !host.isEmpty else { return nil }
            return URL(string: "https://\(host)/")
        case .telegram, .email, .dropboxSample, .oneDriveSample, .googleDriveSample:
            return nil
        }
    }

    /// `<link rel>` hrefs that name an icon, apple-touch-icon first.
    static func iconHrefs(_ html: String) -> [String] {
        var found: [(priority: Int, href: String)] = []
        let pattern = #"<link\b[^>]*>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let range = NSRange(html.startIndex..., in: html)
        for match in regex.matches(in: html, range: range) {
            guard let span = Range(match.range, in: html) else { continue }
            let tag = String(html[span])
            let rel = attribute("rel", in: tag)?.lowercased() ?? ""
            guard rel.split(whereSeparator: { $0 == " " || $0 == "\t" }).contains(where: { $0 == "icon" || $0 == "apple-touch-icon" }) else { continue }
            guard let href = attribute("href", in: tag), !href.isEmpty else { continue }
            found.append((rel.contains("apple-touch-icon") ? 0 : 1, href))
        }
        return found.sorted { $0.priority < $1.priority }.map(\.href)
    }

    private static func attribute(_ name: String, in tag: String) -> String? {
        let pattern = #"\b"# + name + #"\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)) else { return nil }
        for index in 1...3 {
            if let range = Range(match.range(at: index), in: tag) { return String(tag[range]) }
        }
        return nil
    }

    private static var shortLived: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 12
        configuration.waitsForConnectivity = false
        return configuration
    }

    private static func credential(_ connection: Connection) -> (String, String)? {
        let user = connection.user
        guard !user.isEmpty else { return nil }
        let password = KeychainStore.get(account: KeychainStore.passwordAccount(connection.id)) ?? ""
        return (user, password)
    }

    private static func data(_ url: URL, session: URLSession, credential: (String, String)?, limit: Int) async -> Data? {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let credential {
            let token = Data("\(credential.0):\(credential.1)".utf8).base64EncodedString()
            request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        }
        guard let (bytes, response) = try? await session.bytes(for: request),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              (http.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init) ?? 0) <= limit else { return nil }
        var data = Data()
        do {
            for try await byte in bytes {
                if data.count >= limit { return nil }
                data.append(byte)
            }
        } catch { return nil }
        return data
    }
}

/// Refuses a redirect onto any other host.
private final class SameHost: NSObject, URLSessionTaskDelegate {
    let host: String
    init(host: String) { self.host = host }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
        request.url?.host?.lowercased() == host.lowercased() ? request : nil
    }
}

extension AppModel {
    /// What Home and the sidebar draw for a place.
    func placeIcon(connection: Connection) -> PlaceIcon {
        let choice = PlaceIconStore.load(connection.id)
        let account = ChatIconCache.picture(connection: connection.id, path: "account")
        let automatic = IconPolicy.automatic(service: connection.service, site: choice.site, accountPhoto: account)
        return IconPolicy.resolved(choice: choice, automatic: automatic, kind: PlaceKind(connection.service))
    }

    func placeIcon(folder id: UUID) -> PlaceIcon {
        IconPolicy.resolved(choice: PlaceIconStore.load(id), automatic: nil, kind: .files)
    }

    func deviceIcon() -> PlaceIcon {
        IconPolicy.resolved(choice: PlaceIconStore.load(IconChoice.deviceID), automatic: nil, kind: .device)
    }

    func saveIcon(_ choice: IconChoice, id: UUID) {
        PlaceIconStore.save(choice, id: id)
        objectWillChange.send()
    }

    /// Once, after the connection's own root lists successfully.
    func fetchAutomaticIcon(for id: UUID) {
        guard let connection = connections.first(where: { $0.id == id }) else { return }
        if connection.service == .telegram {
            guard ChatIconCache.picture(connection: id, path: "account") == nil, !iconFetches.contains(id) else { return }
            iconFetches.insert(id)
            Task { await fetchAccountPhoto(id) }
            return
        }
        var choice = PlaceIconStore.load(id)
        guard connection.service == .webdav, !choice.siteFetched, !iconFetches.contains(id) else { return }
        iconFetches.insert(id)
        choice.siteFetched = true
        PlaceIconStore.save(choice, id: id)
        Task { await fetchSiteIcon(id) }
    }

    private func fetchSiteIcon(_ id: UUID) async {
        guard let connection = connections.first(where: { $0.id == id }) else { return }
        let data = await SiteIconFetcher.fetch(connection)
        guard connections.contains(where: { $0.id == id }) else { return }
        var choice = PlaceIconStore.load(id)
        choice.siteFetched = true
        if let data, SiteIconRules.accepted(data: data) { choice.site = data }
        PlaceIconStore.save(choice, id: id)
        objectWillChange.send()
    }

    private func fetchAccountPhoto(_ id: UUID) async {
        guard let service = try? await telegramService(id), let data = try? await service.accountPhoto() else { return }
        guard connections.contains(where: { $0.id == id }), let image = data as Data? else { return }
        let stored = await Task.detached { () -> Data in
            guard let image = ImageDecoding.downsample(image, maxPixel: 256), let jpeg = image.jpegData(compressionQuality: 0.85) else { return image }
            return jpeg
        }.value
        ChatIconCache.store(stored, connection: id, path: "account")
        objectWillChange.send()
    }
}
