//  ForumsClient.swift
//
//  Copyright 2017 Awful Contributors. CC BY-NC-SA 3.0 US https://github.com/Awful/Awful.app

import AwfulExtensions
import AwfulScraping
import CoreData
import Foundation
import HTMLReader
import os

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier!, category: "ForumsClient")

/// Sends data to and scrapes data from the Something Awful Forums.
public final class ForumsClient {
    private var backgroundManagedObjectContext: NSManagedObjectContext?
    private var lastModifiedObserver: LastModifiedContextObserver?
    private var urlSession: URLSession?

    /// Carries attachment bytes (`attachment.php`) on its own connections, capped at two, so
    /// multi-megabyte image downloads stay off the connections page and form requests use.
    /// Shares cookies with `urlSession` via `HTTPCookieStorage.shared`.
    private var attachmentSession: URLSession?

    /// A block to call when the login session is destroyed. Not called when logging out from Awful.
    public var didRemotelyLogOut: (() -> Void)?

    /**
     Called (on the main actor) when the Forums answer with a Cloudflare challenge instead of a page.

     Return `true` once the challenge is cleared and `HTTPCookieStorage.shared` holds the new clearance cookie; the original request is then retried once. Return `false` to fail the request with ``ServerError/cloudflareChallenge(url:)``. When unset, challenges fail immediately.
     */
    public var cloudflareChallengeHandler: CloudflareChallengeCoordinator.Handler?
    private let challengeCoordinator = CloudflareChallengeCoordinator()

    /**
     Called (on the main actor) when the Forums redirect a request to another host, which is how an outage looks: every page bounces to a status page like `https://maintenance.somethingawful.com/`.

     The parameter is the URL the Forums sent us to. Return `true` once the user has seen it and the original request should be retried once. Return `false` to fail the request with ``ServerError/forumsUnavailable(statusPageURL:)``. When unset, redirected requests fail immediately.
     */
    public var forumsUnavailableHandler: SharedPromptCoordinator<URL>.Handler?
    private let outageCoordinator = SharedPromptCoordinator<URL>()

    /// Convenient singleton.
    public static let shared = ForumsClient()
    private init() {}
    
    /**
     The Forums endpoint for the client. Typically https://forums.somethingawful.com

     Setting a new baseURL cancels all in-flight requests.
     */
    public var baseURL: URL? {
        didSet {
            guard oldValue != baseURL else { return }
            urlSession?.invalidateAndCancel()
            urlSession = nil
            attachmentSession?.invalidateAndCancel()
            attachmentSession = nil

            if baseURL != nil {
                urlSession = URLSession(configuration: makeSessionConfiguration(), delegate: CachebustingSessionDelegate(), delegateQueue: nil)

                let attachmentConfig = makeSessionConfiguration()
                attachmentConfig.httpMaximumConnectionsPerHost = 2
                attachmentSession = URLSession(configuration: attachmentConfig, delegate: CachebustingSessionDelegate(), delegateQueue: nil)
            }
        }
    }

    private func makeSessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.default
        var headers = config.httpAdditionalHeaders ?? [:]
        headers["User-Agent"] = awfulUserAgent
        config.httpAdditionalHeaders = headers

#if DEBUG
        let protocolClasses = [FixtureURLProtocol.self] + (config.protocolClasses ?? [])
        config.protocolClasses = protocolClasses
#endif
        return config
    }

    /// A managed object context into which data is imported after scraping.
    public var managedObjectContext: NSManagedObjectContext? {
        didSet {
            if let oldValue = oldValue {
                NotificationCenter.default.removeObserver(self, name: .NSManagedObjectContextDidSave, object: oldValue)
            }
            if let oldBackground = backgroundManagedObjectContext {
                NotificationCenter.default.removeObserver(self, name: .NSManagedObjectContextDidSave, object: oldBackground)
                backgroundManagedObjectContext = nil
                lastModifiedObserver = nil
            }
            
            guard let newValue = managedObjectContext else { return }

            NotificationCenter.default.addObserver(self, selector: #selector(mainManagedObjectContextDidSave), name: .NSManagedObjectContextDidSave, object: newValue)

            let background = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
            backgroundManagedObjectContext = background
            background.persistentStoreCoordinator = newValue.persistentStoreCoordinator
            NotificationCenter.default.addObserver(self, selector: #selector(backgroundManagedObjectContextDidSave), name: .NSManagedObjectContextDidSave, object: background)

            lastModifiedObserver = LastModifiedContextObserver(managedObjectContext: background)
        }
    }

    @objc private func mainManagedObjectContextDidSave(_ notification: Notification) {
        guard let context = backgroundManagedObjectContext else { return }
        context.perform { context.mergeChanges(fromContextDidSave: notification) }
    }

    @objc private func backgroundManagedObjectContextDidSave(_ notification: Notification) {
        guard let context = managedObjectContext else { return }

        let updatedObjectIDs: [NSManagedObjectID] = {
            guard
                let userInfo = notification.userInfo,
                let updatedObjects = userInfo[NSUpdatedObjectsKey] as? Set<NSManagedObject>
                else { return [] }
            return updatedObjects.map { $0.objectID }
        }()

        context.perform {
            updatedObjectIDs
                .compactMap { context.object(with: $0) }
                .forEach { $0.willAccessValue(forKey: nil) }
            
            context.mergeChanges(fromContextDidSave: notification)
        }
    }

    private var loginCookie: HTTPCookie? {
        baseURL
            .flatMap { urlSession?.configuration.httpCookieStorage?.cookies(for: $0) }?
            .first { $0.name == "bbuserid" }
    }

    /// Whether or not a valid, logged-in session exists.
    public var isLoggedIn: Bool {
        loginCookie != nil
    }
    
    /// When the valid, logged-in session expires.
    public var loginCookieExpiryDate: Date? {
        loginCookie?.expiresDate
    }

    // MARK: Archives (time machine)

    /// Posted (on the main queue) whenever ``currentArchivesTimeframe`` changes.
    public static let archivesTimeframeDidChange = Notification.Name("AwfulArchivesTimeframeDidChange")

    /// The forum used to read/write the session-wide archives lock. The lock is cookie-scoped and not
    /// forum-specific, so any always-present public forum works; GBS (1) is a stable choice.
    private let archivesAnchorForumID = "1"

    /// The archived timeframe the session is currently locked to, or `nil` for live forums.
    ///
    /// Mirrors the Forums' server-side, cookie-scoped "time machine" state. It's refreshed from every
    /// thread-list load and by the archives methods below. Observe ``archivesTimeframeDidChange``.
    @MainActor public private(set) var currentArchivesTimeframe: ArchivesTimeframe? {
        didSet {
            guard oldValue != currentArchivesTimeframe else { return }
            NotificationCenter.default.post(name: Self.archivesTimeframeDidChange, object: self)
        }
    }

    /// Hop for the fetch methods below, which run on arbitrary executors while the property (and
    /// everyone observing it) lives on the main actor.
    @MainActor private func updateArchivesTimeframe(_ timeframe: ArchivesTimeframe?) {
        currentArchivesTimeframe = timeframe
    }

    // MARK: Probation

    /// Posted (on the main queue) after every thread list or bookmarks page is scraped, whether or not ``probationNotice`` changed, so observers holding a stale copy can catch up.
    public static let probationNoticeDidUpdate = Notification.Name("AwfulProbationNoticeDidUpdate")

    /// The logged-in user's probation notice as of the most recent thread list or bookmarks page, or `nil` if they're not on probation (or no such page has loaded yet).
    @MainActor public private(set) var probationNotice: ProbationNoticeScrapeResult?

    @MainActor private func updateProbationNotice(_ notice: ProbationNoticeScrapeResult?) {
        probationNotice = notice
        NotificationCenter.default.post(name: Self.probationNoticeDidUpdate, object: self)
    }

    enum Error: Swift.Error {
        case failedTransferToMainContext
        case missingURLSession
        case invalidBaseURL
        case missingDataAndError
        case missingManagedObjectContext
        case requestSerializationError(String)
    }

    private enum Method: String {
        case get = "GET"
        case post = "POST"
    }

    /**
     Sends a request, passing an outage redirect through ``forumsUnavailableHandler`` and any Cloudflare challenge through ``cloudflareChallengeHandler``, retrying once if the user clears either.

     Every Forums request goes through here so neither reaches a scraper.
     */
    private func send(
        _ request: URLRequest,
        using session: URLSession,
        willRedirect: ((_ response: HTTPURLResponse, _ newRequest: URLRequest) async -> URLRequest?)? = nil
    ) async throws -> (Data, URLResponse) {
        let forumsHost = baseURL?.host?.lowercased()
        // Only page and form requests can tell us the Forums are down. Attachment and picture bytes are left alone, so a redirect to wherever they're hosted is followed as before.
        let watchForOutage = session === urlSession && request.url?.host?.lowercased() == forumsHost

        /// Performs the request, refusing to follow a redirect off the Forums host. Returns the URL that redirect pointed at, if there was one.
        func perform() async throws -> (Data, URLResponse, offsiteRedirect: URL?) {
            guard watchForOutage else {
                let (data, response) = if let willRedirect {
                    try await session.data(for: request, willRedirect: willRedirect)
                } else {
                    try await session.data(for: request)
                }
                return (data, response, nil)
            }

            let offsite = OffsiteRedirect()
            let (data, response) = try await session.data(for: request) { response, newRequest in
                if let url = newRequest.url, url.host?.lowercased() != forumsHost {
                    offsite.url = url
                    return nil
                }
                return await willRedirect?(response, newRequest) ?? newRequest
            }
            return (data, response, offsite.url)
        }

        func databaseUnavailablePage(_ result: (Data, URLResponse, offsiteRedirect: URL?)) -> DatabaseUnavailableScrapeResult? {
            guard watchForOutage else { return nil }
            let contentType = (result.1 as? HTTPURLResponse)?.allHeaderFields["Content-Type"] as? String
            return Self.databaseUnavailablePage(in: result.0, contentType: contentType)
        }

        /// The page to show the user when the Forums are down: where a redirect pointed, or the Forums' own "Database Unavailable" page at the request's URL. A POST's URL isn't worth revisiting, so the front page stands in for it.
        func outageStatusPageURL(_ result: (Data, URLResponse, offsiteRedirect: URL?)) -> URL? {
            if let redirect = result.offsiteRedirect { return redirect }
            guard databaseUnavailablePage(result) != nil else { return nil }
            return request.httpMethod == "POST" ? baseURL : request.url
        }

        let startedAt = Date()
        var first = try await perform()
        if let statusPageURL = outageStatusPageURL(first) {
            logger.info("Forums are down for \(request.httpMethod ?? "GET") \(request.url?.absoluteString ?? "?", privacy: .public); status page \(statusPageURL, privacy: .public)")
            let retry = await outageCoordinator.resolve(statusPageURL, requestStartedAt: startedAt, handler: forumsUnavailableHandler)
            if retry {
                try Task.checkCancellation()
                first = try await perform()
            }
            if let stillRedirected = first.offsiteRedirect {
                throw ServerError.forumsUnavailable(statusPageURL: stillRedirected)
            }
            // Thrown here rather than left to checkServerErrors so that JSON endpoints, which never reach the scrapers, fail the same way as pages do.
            if let page = databaseUnavailablePage(first) {
                throw ServerError.databaseUnavailable(title: page.title, message: page.message)
            }
        }
        guard let challenge = CloudflareChallenge(request: request, response: first.1, data: first.0) else {
            return (first.0, first.1)
        }

        logger.info("Cloudflare challenge (\(challenge.statusCode)) for \(challenge.requestMethod) \(challenge.url, privacy: .public) ray=\(challenge.rayID ?? "-", privacy: .public)")
        let cleared = await challengeCoordinator.resolve(challenge, requestStartedAt: startedAt, handler: cloudflareChallengeHandler)
        guard cleared else {
            throw ServerError.cloudflareChallenge(url: challenge.url)
        }
        try Task.checkCancellation()

        logger.info("Cloudflare challenge cleared; retrying \(challenge.requestMethod) \(challenge.url, privacy: .public) with cookies \(self.cloudflareCookieNames().joined(separator: ","), privacy: .public)")
        let second = try await perform()
        if let statusPageURL = second.offsiteRedirect {
            throw ServerError.forumsUnavailable(statusPageURL: statusPageURL)
        }
        if let stillChallenged = CloudflareChallenge(request: request, response: second.1, data: second.0) {
            // One retry only. If the clearance didn't take, give up rather than loop.
            logger.error("Still challenged after clearance for \(stillChallenged.url, privacy: .public) ray=\(stillChallenged.rayID ?? "-", privacy: .public)")
            throw ServerError.cloudflareChallenge(url: stillChallenged.url)
        }
        return (second.0, second.1)
    }

    /// The Forums' "Database Unavailable" page, if that's what the response is. A cheap check for the body class keeps the full parse off the normal path, and the scraper then confirms it so a post that merely mentions the class name doesn't count.
    static func databaseUnavailablePage(in data: Data, contentType: String?) -> DatabaseUnavailableScrapeResult? {
        guard data.prefix(64 * 1024).range(of: Data("database_error".utf8)) != nil else { return nil }
        return try? DatabaseUnavailableScrapeResult(HTMLDocument(data: data, contentTypeHeader: contentType), url: nil)
    }

    /// Names (never values) of the Cloudflare cookies currently held for the Forums, for logging.
    private func cloudflareCookieNames() -> [String] {
        baseURL
            .flatMap { urlSession?.configuration.httpCookieStorage?.cookies(for: $0) }?
            .filter(CloudflareChallenge.isCloudflareCookie)
            .map(\.name)
        ?? []
    }

    /// Deletes the Forums session cookies while keeping Cloudflare's, so a fresh login isn't immediately challenged again.
    private func removeForumsCookiesPreservingCloudflare() {
        guard let storage = urlSession?.configuration.httpCookieStorage else { return }
        for cookie in storage.cookies ?? [] where !CloudflareChallenge.isCloudflareCookie(cookie) {
            storage.deleteCookie(cookie)
        }
    }

    private func fetch(
        method: Method,
        urlString: String,
        parameters: some Sequence<KeyValuePairs<String, Any>.Element>,
        willRedirect: @escaping (_ response: HTTPURLResponse, _ newRequest: URLRequest) async -> URLRequest? = { $1 }
    ) async throws -> (Data, URLResponse) {
        guard let urlSession else {
            throw Error.missingURLSession
        }

        let wasLoggedIn = isLoggedIn

        let result: Result<(Data, URLResponse), Swift.Error>
        do {
            guard let url = URL(string: urlString, relativeTo: baseURL),
                  let components = URLComponents(url: url, resolvingAgainstBaseURL: true)
            else { throw ForumsClient.Error.invalidBaseURL }

            let parameters = parameters.lazy.map(win1252Escaped(_:))

            var request: URLRequest
            switch method {
            case .get:
                var queryItems = components.queryItems ?? []
                queryItems.append(contentsOf: parameters.map { URLQueryItem(name: $0, value: $1) })
                var components = components
                components.queryItems = queryItems
                request = URLRequest(url: components.url!)

            case .post:
                request = URLRequest(url: url)
                try request.setMultipartFormData(parameters, encoding: .windowsCP1252)
            }
            request.httpMethod = method.rawValue
            let tuple = try await send(request, using: urlSession, willRedirect: willRedirect)
            result = .success(tuple)
        } catch {
            result = .failure(error)
        }

        if wasLoggedIn, !isLoggedIn, let didRemotelyLogOut {
            Task { @MainActor in
                didRemotelyLogOut()
            }
        }

        return try result.get()
    }

    // MARK: Forums Session

    public func logIn(
        username: String,
        password: String
    ) async throws -> User {
        guard let backgroundContext = backgroundManagedObjectContext,
              let mainContext = managedObjectContext
        else { throw Error.missingManagedObjectContext }

        // Not that we'll parse any JSON from the login attempt, but tacking `json=1` on to `urlString` might avoid pointless server-side rendering.
        let (data, response) = try await fetch(method: .post, urlString: "account.php?json=1", parameters: [
            "action": "login",
            "username": username,
            "password" : password,
            "next": "/index.php?json=1",
        ])
        let result: IndexScrapeResult
        do {
            result = try IndexScrapeResult(json: data)
        } catch {
            // We can fail to decode JSON when the server responds with an error as HTML. We may actually be logged in despite the error (e.g. a banned user can "log in" but do basically nothing). However, subsequent launches will crash because we don't actually store the logged-in user's ID. We can avoid the crash by clearing cookies, so we seem logged out.
            removeForumsCookiesPreservingCloudflare()

            if let error = error as? DecodingError,
               case .dataCorrupted = error
            {
                // Response data was not JSON. Maybe it was a server error delivered as HTML?
                _ = try parseHTML(data: data, response: response)
            }
            
            // We couldn't figure out a more helpful error, so throw the decoding error.
            throw error
        }
        let userID = try await backgroundContext.perform {
            let managed = try result.upsert(into: backgroundContext)
            try backgroundContext.save()
            return managed.currentUser.objectID
        }
        return try await mainContext.perform {
            guard let user = mainContext.object(with: userID) as? User else {
                throw Error.failedTransferToMainContext
            }
            return user
        }
    }

    // MARK: Forums

    public func taxonomizeForums() async throws {
        guard let context = backgroundManagedObjectContext else {
            throw Error.missingManagedObjectContext
        }
        let (data, _) = try await fetch(method: .get, urlString: "index.php?json=1", parameters: [])
        let result = try IndexScrapeResult(json: data)
        try await context.perform {
            try result.upsert(into: context)
            try context.save()
        }
    }

    // MARK: Search

    /// Fetches the initial search page form with forum list and search options.
    /// - Returns: HTMLDocument containing the search form
    public func fetchSearchPage() async throws -> HTMLDocument {
        let (data, response) = try await fetch(method: .get, urlString: "query.php", parameters: [:])
        let (document, _) = try parseHTML(data: data, response: response)
        return document
    }



    /// Performs a forum search with the given query and selected forum IDs.
    /// - Parameters:
    ///   - query: The search query string
    ///   - forumIDs: Array of forum ID strings to search within
    /// - Returns: The search results document, and the URL it was ultimately loaded from. The URL
    ///   matters because the forums redirect a search POST to `query.php?action=results&qid=N`, and
    ///   that query ID is the only handle on the results once the search screen goes away.
    public func searchForums(
        query: String,
        forumIDs: [String]
    ) async throws -> (document: HTMLDocument, url: URL?) {
        guard let urlSession else { throw Error.missingURLSession }
        guard let baseURL else { throw Error.invalidBaseURL }
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true) else {
            throw Error.invalidBaseURL
        }

        components.path = "/query.php"
        var queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "action", value: "query")
        ]
        queryItems.append(contentsOf: forumIDs.map { URLQueryItem(name: "forums[]", value: $0) })
        components.queryItems = queryItems

        guard let url = components.url,
              let queryString = components.percentEncodedQuery?.data(using: .utf8)
        else {
            throw Error.requestSerializationError("Could not create search query string")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = queryString

        let (data, response) = try await send(request, using: urlSession)
        return try parseHTML(data: data, response: response)
    }

    /// Navigates to a specific page of forum search results.
    /// - Parameters:
    ///   - queryID: The search query ID from the initial search
    ///   - page: The page number to navigate to
    /// - Returns: HTMLDocument containing the search results for the specified page
    public func searchForumsPage(
        queryID: String,
        page: Int
    ) async throws -> HTMLDocument {
        let (data, response) = try await fetch(method: .get, urlString: "query.php", parameters: [
            "action": "results",
            "qid": queryID,
            "page": String(page)
        ])
        let (document, _) = try parseHTML(data: data, response: response)
        return document
    }

    // MARK: SAclopedia (dictionary.php)

    /// Fetches a random SAclopedia topic (`dictionary.php` with no parameters).
    public func randomGlossaryTopic() async throws -> GlossaryTopicScrapeResult {
        let (data, response) = try await fetch(method: .get, urlString: "dictionary.php", parameters: [:])
        let (document, url) = try parseHTML(data: data, response: response)
        return try GlossaryTopicScrapeResult(document, url: url)
    }

    /// Fetches a specific SAclopedia topic by its ID (`dictionary.php?act=3&topicid=N`).
    public func glossaryTopic(id: String) async throws -> GlossaryTopicScrapeResult {
        let (data, response) = try await fetch(method: .get, urlString: "dictionary.php", parameters: [
            "act": "3",
            "topicid": id,
        ])
        let (document, url) = try parseHTML(data: data, response: response)
        return try GlossaryTopicScrapeResult(document, url: url)
    }

    /// Fetches the SAclopedia topics beginning with `letter` (`dictionary.php?act=5&l=CODE`,
    /// where `CODE` is the ASCII value of the uppercased letter, A=65 … Z=90).
    public func glossaryTopics(letter: Character) async throws -> GlossaryIndexScrapeResult {
        guard let code = letter.uppercased().first?.asciiValue else {
            throw Error.requestSerializationError("Invalid SAclopedia letter: \(letter)")
        }
        let (data, response) = try await fetch(method: .get, urlString: "dictionary.php", parameters: [
            "act": "5",
            "l": String(code),
        ])
        let (document, url) = try parseHTML(data: data, response: response)
        return try GlossaryIndexScrapeResult(document, url: url)
    }

    // MARK: Account features (member.php?action=accountfeatures)

    /// Fetches the logged-in user's purchased upgrades (Platinum, Archives, No-Ads).
    public func accountFeatures() async throws -> AccountFeaturesScrapeResult {
        let (data, response) = try await fetch(method: .get, urlString: "member.php", parameters: [
            "action": "accountfeatures",
        ])
        let (document, url) = try parseHTML(data: data, response: response)
        return try AccountFeaturesScrapeResult(document, url: url)
    }

    // MARK: Threads

    /// - Parameter tagged: A thread tag to use for filtering forums, or `nil` for no filtering.
    public func listThreads(
        in forum: Forum,
        tagged threadTag: ThreadTag? = nil,
        page: Int
    ) async throws -> [AwfulThread] {
        guard let backgroundContext = backgroundManagedObjectContext,
              let mainContext = managedObjectContext
        else { throw Error.missingManagedObjectContext }

        let (forumID, forumObjectID) = await forum.onOwnContext { forum, _ in
            (forum.forumID, forum.objectID)
        }
        var parameters: Dictionary<String, Any> = [
            "forumid": forumID,
            "perpage": "40",
            "pagenumber": "\(page)"]
        if let threadTagID = threadTag?.threadTagID, !threadTagID.isEmpty {
            parameters["posticon"] = threadTagID
        }

        let (data, response) = try await fetch(method: .get, urlString: "forumdisplay.php", parameters: parameters)
        let (document, url) = try parseHTML(data: data, response: response)
        let result = try ThreadListScrapeResult(document, url: url)
        // Keep the archives mirror in sync for free. Only update when the form is present (upgrade
        // owners) so a page without it never clobbers a known lock.
        if let archivesForm = result.archivesForm {
            await updateArchivesTimeframe(archivesForm.selectedTimeframe)
        }
        await updateProbationNotice(result.probationNotice)
        let threadIDs = try await backgroundContext.perform {
            let threads = try result.upsert(into: backgroundContext)
            _ = try result.upsertAnnouncements(into: backgroundContext)

            let forum = backgroundContext.object(with: forumObjectID) as! Forum
            forum.canPost = result.canPostNewThread

            if
                page == 1,
                var threadsToForget = threads.first?.forum?.threads
            {
                threadsToForget.subtract(threads)
                threadsToForget.forEach { $0.threadListPage = 0 }
            }

            try backgroundContext.save()
            return threads.map(\.objectID)
        }
        return await mainContext.perform {
            threadIDs.compactMap { mainContext.object(with: $0) as? AwfulThread }
        }
    }

    public func listBookmarkedThreads(
        page: Int
    ) async throws -> [AwfulThread] {
        guard let backgroundContext = backgroundManagedObjectContext,
              let mainContext = managedObjectContext
        else { throw Error.missingManagedObjectContext }

        let (data, response) = try await fetch(method: .get, urlString: "bookmarkthreads.php", parameters: [
            "action": "view",
            "perpage": "40",
            "pagenumber": "\(page)",
        ])
        let (document, url) = try parseHTML(data: data, response: response)
        let result = try ThreadListScrapeResult(document, url: url)
        await updateProbationNotice(result.probationNotice)
        let threadIDs = try await backgroundContext.perform {
            let threads = try result.upsert(into: backgroundContext)
            _ = try result.upsertAnnouncements(into: backgroundContext)

            AwfulThread.clearStaleBookmarks(notIn: threads, fromPage: page, in: backgroundContext)

            try backgroundContext.save()
            return threads.map(\.objectID)
        }
        return await mainContext.perform {
            threadIDs.compactMap { mainContext.object(with: $0) as? AwfulThread }
        }
    }

    // MARK: Archives (time machine)

    /// Loads a forum page and scrapes the archives form: the years the site offers plus the current
    /// lock state. Requires the Archives upgrade (throws otherwise, since the form isn't rendered).
    public func fetchArchivesForm() async throws -> ArchivesFormScrapeResult {
        let (data, response) = try await fetch(method: .get, urlString: "forumdisplay.php", parameters: [
            "forumid": archivesAnchorForumID,
        ])
        let (document, url) = try parseHTML(data: data, response: response)
        let result = try ArchivesFormScrapeResult(document, url: url)
        await updateArchivesTimeframe(result.selectedTimeframe)
        return result
    }

    /// Locks the session into an archived timeframe (posts the time machine's "GO"). `year` is
    /// required; a `nil` `month` means the whole year, and `day` is ignored without a `month`.
    public func setArchivesTimeframe(month: Int?, day: Int?, year: Int) async throws {
        let day = month == nil ? nil : day
        let dayValue = day.map(String.init) ?? ""
        let (data, response) = try await fetch(
            method: .post,
            urlString: "forumdisplay.php?forumid=\(archivesAnchorForumID)",
            parameters: [
                "ac_month": month.map(String.init) ?? "",
                // The day field is named `bday_day` on the live site but `ac_day` in some captures;
                // send both (the backend ignores the unknown one) so the day sticks either way.
                "bday_day": dayValue,
                "ac_day": dayValue,
                "ac_year": String(year),
                "set": "GO",
            ]
        )
        // Let server error pages (banned, database down, …) throw before recording anything.
        let (document, url) = try parseHTML(data: data, response: response)
        // Prefer the server's echoed state; fall back to what we asked for if the form won't scrape.
        if let scraped = try? ArchivesFormScrapeResult(document, url: url) {
            await updateArchivesTimeframe(scraped.selectedTimeframe)
        } else {
            await updateArchivesTimeframe(ArchivesTimeframe(month: month, day: day, year: year))
        }
    }

    /// Returns to live forums (posts the time machine's "Remove").
    public func removeArchivesTimeframe() async throws {
        let (data, response) = try await fetch(
            method: .post,
            urlString: "forumdisplay.php?forumid=\(archivesAnchorForumID)",
            parameters: ["rem": "Remove"]
        )
        // Let server error pages throw so we don't record a switch that never happened.
        _ = try parseHTML(data: data, response: response)
        await updateArchivesTimeframe(nil)
    }

    public func setThread(
        _ thread: AwfulThread,
        isBookmarked: Bool
    ) async throws {
        let threadID: String = await thread.onOwnContext { $0.threadID }
        _ = try await fetch(method: .post, urlString: "bookmarkthreads.php", parameters: [
            "json": "1",
            "action": isBookmarked ? "add" : "remove",
            "threadid": threadID,
        ])
        try await thread.onOwnContext { thread, context in
            thread.bookmarked = isBookmarked
            if isBookmarked, thread.bookmarkListPage <= 0 {
                thread.bookmarkListPage = 1
            }
            try context.save()
        }
    }

    public func rate(
        _ thread: AwfulThread,
        as rating: Int
    ) async throws {
        let threadID: String = await thread.onOwnContext { $0.threadID }
        _ = try await fetch(method: .post, urlString: "threadrate.php", parameters: [
            "vote": "\(rating.clamped(to: 1...5))",
            "threadid": threadID,
        ])
    }

    public func setBookmarkColor(
        _ thread: AwfulThread,
        as category: StarCategory
    ) async throws {
        let threadID: String = await thread.onOwnContext { $0.threadID }
        // we can set the bookmark color by sending a "category_id" parameter with an "add" action
        _ = try await fetch(method: .post, urlString: "bookmarkthreads.php", parameters: [
            "threadid": threadID,
            "action": "add",
            "category_id": "\(category.rawValue)",
            "json": "1",
        ])
        try await thread.onOwnContext { thread, context in
            if thread.bookmarkListPage <= 0 {
                thread.bookmarkListPage = 1
            }
            if thread.starCategory != category {
                thread.starCategory = category
            }
            try context.save()
        }
    }

    public func markThreadAsSeenUpTo(
        _ post: Post
    ) async throws {
        guard case let (threadID?, threadIndex) = await post.onOwnContext({ post, _ in
            (post.thread?.threadID, post.threadIndex)
        }) else {
            assertionFailure("post needs a thread ID")
            let error = NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError, userInfo: nil)
            throw error
        }
        try await markThreadAsSeenUpTo(threadID: threadID, index: Int(threadIndex))
    }

    /// Like `markThreadAsSeenUpTo(_:)`, for a post known only by its thread and its index within that thread.
    public func markThreadAsSeenUpTo(
        threadID: String,
        index: Int
    ) async throws {
        _ = try await fetch(method: .post, urlString: "showthread.php", parameters: [
            "action": "setseen",
            "threadid": threadID,
            "index": "\(index)",
        ])
    }

    public func markUnread(
        _ thread: AwfulThread
    ) async throws {
        let threadID: String = await thread.onOwnContext { $0.threadID }
        _ = try await fetch(method: .post, urlString: "showthread.php", parameters: [
            "threadid": threadID,
            "action": "resetseen",
            "json": "1",
        ])
    }

    public func listAvailablePostIcons(
        inForumIdentifiedBy forumID: String
    ) async throws -> (primary: [ThreadTag], secondary: [ThreadTag]) {
        guard let backgroundContext = backgroundManagedObjectContext,
              let mainContext = managedObjectContext
        else { throw Error.missingManagedObjectContext }

        let (data, response) = try await fetch(method: .get, urlString: "newthread.php", parameters: [
            "action": "newthread",
            "forumid": forumID,
        ])
        let (document, url) = try parseHTML(data: data, response: response)
        let result = try PostIconListScrapeResult(document, url: url)
        let tagIDs = try await backgroundContext.perform {
            let managed = try result.upsert(into: backgroundContext)
            try backgroundContext.save()
            return (primary: managed.primary.map(\.objectID), secondary: managed.secondary.map(\.objectID))
        }

        return await mainContext.perform {
            (
                primary: tagIDs.primary.compactMap { mainContext.object(with: $0) as? ThreadTag },
                secondary: tagIDs.secondary.compactMap { mainContext.object(with: $0) as? ThreadTag }
            )
        }
    }

    public struct PostNewThreadResult {
        public let thread: AwfulThread
        /// Where to add the poll, when a poll was asked for and the forums handed us the form in
        /// their response. Nil otherwise; fall back to `newPollForm(threadID:optionCount:)`.
        public let pollForm: NewPollForm?
    }

    /**
     - Parameter formData: A `PostNewThreadFormData` returned by `previewOriginalPostForThread(in:bbcode:)`.
     - Parameter subject: The thread title. Smart punctuation is replaced with plain equivalents, as the Forums reject it in thread titles.
     - Parameter pollOptionCount: How many options the poll should start with, or nil for no poll.
       Note that asking for a poll makes the forums serve up a second form (see `pollForm` on the
       result); the thread itself is live either way.
     - Parameter attachment: Optional attachment data including the file data, filename, and MIME type.
     */
    public func postThread(
        using formData: PostNewThreadFormData,
        subject: String,
        threadTag someThreadTag: ThreadTag?,
        secondaryTag someSecondaryTag: ThreadTag?,
        bbcode: String,
        pollOptionCount: Int? = nil,
        attachment: (data: Data, filename: String, mimeType: String)? = nil
    ) async throws -> PostNewThreadResult {
        guard let backgroundContext = backgroundManagedObjectContext,
              let mainContext = managedObjectContext
        else { throw Error.missingManagedObjectContext }

        let subject = subject.replacingSmartPunctuation()
        let form = SubmittableForm(formData.form)
        try form.enter(text: subject, for: "subject")
        try form.clearText(for: "message")
        try form.enter(text: bbcode, for: "message")

        // `objectID` is safe to read from any thread, and the tags may belong to any context.
        let threadTagObjectID = someThreadTag?.objectID
        let secondaryTagObjectID = someSecondaryTag?.objectID
        let (tagImageName, secondaryTagImageName) = try await backgroundContext.perform {
            _ = try formData.postIcons.upsert(into: backgroundContext)
            try backgroundContext.save()

            let tagImageName = threadTagObjectID
                .flatMap { backgroundContext.object(with: $0) as? ThreadTag }
                .flatMap(\.imageName)
            let secondaryTagImageName = secondaryTagObjectID
                .flatMap { backgroundContext.object(with: $0) as? ThreadTag }
                .flatMap(\.imageName)
            return (tagImageName: tagImageName, secondaryTagImageName: secondaryTagImageName)
        }
        if let tagImageName,
           let icon = formData.postIcons.primaryIcons.first(where: { $0.url.map(ThreadTag.imageName) == tagImageName }),
           !formData.postIcons.selectedPrimaryIconFormName.isEmpty
       {
           try form.select(value: icon.id, for: formData.postIcons.selectedPrimaryIconFormName)
       }
        if let secondaryTagImageName,
           let icon = formData.postIcons.secondaryIcons.first(where: { $0.url.map(ThreadTag.imageName) == secondaryTagImageName }),
           !formData.postIcons.selectedSecondaryIconFormName.isEmpty
       {
           try form.select(value: icon.id, for: formData.postIcons.selectedSecondaryIconFormName)
       }
        // Asking for a poll just means ticking a box on this form; the poll itself gets filled in
        // afterwards, on a second page, by which point the thread is already live.
        // Track each control separately so a partial failure doesn't send the same parameter both
        // via the form and via the hand-rolled fallback below.
        var pollBoxWasTicked = false
        var pollOptionCountWasEntered = false
        let clampedPollOptionCount = pollOptionCount.map {
            min(max($0, PollSubmission.optionCountRange.lowerBound), PollSubmission.optionCountRange.upperBound)
        }
        if let clampedPollOptionCount {
            do {
                guard let tickedValue = formData.form.checkboxValue(named: "postpoll") else {
                    throw SubmittableForm.Error.missingControl(type: "checkbox", named: "postpoll")
                }
                try form.select(value: tickedValue, for: "postpoll")
                pollBoxWasTicked = true
                // `polloptions` ships with a value already in it, and `enter` appends, so clear first.
                try form.clearText(for: "polloptions")
                try form.enter(text: "\(clampedPollOptionCount)", for: "polloptions")
                pollOptionCountWasEntered = true
            } catch is SubmittableForm.Error {
                // This forum's form doesn't have the poll controls, or the preview response dropped
                // them. Fall through and send the missing parameters by hand below.
            }
        }

        let submission = form.submit(button: formData.form.submitButton(named: "submit"))
        var params = prepareFormEntries(submission)
        if let clampedPollOptionCount {
            if !pollBoxWasTicked {
                params.append((key: "postpoll", value: "yes"))
            }
            if !pollOptionCountWasEntered {
                params.append((key: "polloptions", value: "\(clampedPollOptionCount)"))
            }
        }
        // Past this point a failure doesn't mean the thread wasn't made, so flag the ambiguous ones for the caller rather than inviting a retry that could post it twice.
        let threadID: String
        let pollForm: NewPollForm?
        do {
            let (data, response): (Data, URLResponse)
            if let attachment {
                (data, response) = try await submitMultipart(to: "newthread.php", formParams: params, attachment: attachment)
            } else {
                (data, response) = try await fetch(method: .post, urlString: "newthread.php", parameters: params)
            }
            let (document, url) = try parseHTML(data: data, response: response)

            // Only worth looking when we asked for a poll: the response to an ordinary thread post has
            // no poll form on it, and we'd rather not change how that path behaves at all.
            pollForm = pollOptionCount == nil ? nil : firstPollForm(in: document, url: url)

            guard let foundThreadID = findNewThreadID(
                in: document,
                response: response,
                pollForm: pollForm,
                expectingPoll: pollOptionCount != nil
            ) else {
                throw AwfulCoreError.parseError(description: "The new thread could not be located. Maybe it didn't actually get made. Double-check if your thread has appeared, then try again.")
            }
            threadID = foundThreadID
        } catch {
            throw SubmissionError.rethrow(error, kind: .thread, logging: logger, what: "New thread POST")
        }
        // Save the new thread before handing it out. An unsaved object inserted into the main
        // context would be a separate record from the one that loading its posts page upserts
        // (in the background context), so it would never get a title or page count.
        let threadObjectID = try await backgroundContext.perform {
            let thread = AwfulThread.objectForKey(objectKey: ThreadKey(threadID: threadID), in: backgroundContext)
            if thread.title == nil {
                thread.title = subject
            }
            try backgroundContext.save()
            return thread.objectID
        }
        let thread = await mainContext.perform {
            mainContext.object(with: threadObjectID) as! AwfulThread
        }
        return PostNewThreadResult(thread: thread, pollForm: pollForm)
    }

    /**
     Fetches the form for adding a poll to a thread that was posted with `postpoll=yes`.

     Also the retry path: the thread is live regardless of whether the poll made it, so this can be
     called again later with the same thread ID.
     */
    public func newPollForm(
        threadID: String,
        optionCount: Int
    ) async throws -> NewPollForm {
        let (data, response) = try await fetch(method: .get, urlString: "poll.php", parameters: [
            "threadid": threadID,
            "polloptions": "\(optionCount)",
        ])
        let (document, url) = try parseHTML(data: data, response: response)
        guard let form = firstPollForm(in: document, url: url) else {
            throw AwfulCoreError.parseError(description: "Could not find the new poll form. The thread may already have a poll.")
        }
        return form
    }

    /// Adds a poll to the thread that `form` came from.
    public func postPoll(
        using form: NewPollForm,
        _ poll: PollSubmission
    ) async throws {
        let poll = poll.normalized
        try poll.validate()

        // The forums decide how many option fields to serve up, and may not have given us as many
        // as we need (we can ask for more, but SA clamps at 25). Ask again rather than give up.
        var form = form
        if form.optionCount < poll.options.count {
            let update = try form.makeOptionCountUpdateForm(count: poll.options.count)
            let (data, response) = try await fetch(
                method: .post,
                urlString: form.actionPath,
                parameters: prepareFormEntries(update.submit(button: form.updateOptionCountButton))
            )
            let (document, url) = try parseHTML(data: data, response: response)
            guard let updated = firstPollForm(in: document, url: url) else {
                throw AwfulCoreError.parseError(description: "Could not find the new poll form after asking for more options.")
            }
            form = updated
        }

        form.poll = poll
        let submission = try form.makeSubmittableForm().submit(button: form.submitButton)
        let (data, response) = try await fetch(
            method: .post,
            urlString: form.actionPath,
            parameters: prepareFormEntries(submission)
        )

        // `parseHTML` already throws for the forums' standard error pages, which covers most
        // rejections. Beyond that we only have a heuristic: vBulletin re-renders the form it didn't
        // accept. Deliberately lenient — a false "it failed" is worse than a false "it worked",
        // because retrying would post a second poll to a live thread.
        // TODO: capture a real poll.php POST response as a fixture and tighten this up.
        let (document, _) = try parseHTML(data: data, response: response)
        if document.firstNode(matchingParsedSelector: .cached("input[name = 'question']")) != nil {
            let message = document
                .firstNode(matchingParsedSelector: .cached("#content center div.standard"))
                .map { $0.textContent.trimmingCharacters(in: .whitespacesAndNewlines) }
            throw AwfulCoreError.pollSubmissionRejected(message: message?.isEmpty == false ? message : nil)
        }
    }

    /**
     Fetches a poll's results without voting on it.

     This is how "see the results first" works: a thread page shows either a ballot or results, never
     both, so the only way to peek is to ask `poll.php` directly.
     */
    public func pollResults(pollID: String) async throws -> ThreadPoll {
        let (data, response) = try await fetch(method: .get, urlString: "poll.php", parameters: [
            "action": "showresults",
            "pollid": pollID,
        ])
        let (document, url) = try parseHTML(data: data, response: response)
        guard let result = try? ThreadPollScrapeResult(document, url: url) else {
            throw AwfulCoreError.parseError(description: "Could not find the poll's results.")
        }
        return result.poll
    }

    /**
     Reads a thread's poll straight off the thread page.

     The thread page is the authoritative rendering — it's what the reader sees, and its totals are
     the ones they'll compare against. Asks for a single post per page since we only want the poll
     block, which sits outside the posts anyway.
     */
    public func threadPoll(threadID: String) async throws -> ThreadPoll {
        let (data, response) = try await fetch(method: .get, urlString: "showthread.php", parameters: [
            "threadid": threadID,
            "perpage": "1",
            "pagenumber": "1",
            "noseen": "1",
        ])
        let (document, url) = try parseHTML(data: data, response: response)
        guard var poll = (try? ThreadPollScrapeResult(document, url: url))?.poll else {
            throw AwfulCoreError.parseError(description: "Could not find the thread's poll.")
        }
        poll.threadID = threadID
        return poll
    }

    /**
     Votes on a poll.

     - Parameter optionIDs: The `ThreadPoll.Option.id`s the user picked.
     - Returns: The poll as it stands after voting, with results where we could get them.
     */
    @discardableResult
    public func votePoll(
        _ poll: ThreadPoll,
        choosing optionIDs: [Int]
    ) async throws -> ThreadPoll {
        guard let ballot = poll.ballot else {
            throw AwfulCoreError.pollVotingUnavailable
        }
        guard !optionIDs.isEmpty else {
            throw AwfulCoreError.pollVoteInvalid(message: String(
                localized: "Please pick an option.", bundle: .module
            ))
        }
        guard ballot.allowsMultipleChoice || optionIDs.count == 1 else {
            throw AwfulCoreError.pollVoteInvalid(message: String(
                localized: "This poll only takes one answer.", bundle: .module
            ))
        }

        var params: [(key: String, value: Any)] = ballot.hiddenFields.map {
            (key: $0.name, value: $0.value as Any)
        }
        for id in optionIDs {
            guard let option = poll.options.first(where: { $0.id == id }),
                  let name = option.formName
            else { continue }
            // `?? "on"` matches what `Form` assumes for a checkbox with no `value` attribute; in
            // practice the scraper always fills this in.
            params.append((key: name, value: (option.formValue ?? "on") as Any))
        }
        // Every ID skipped (e.g. options scraped from a results table, which carry no form
        // controls) would mean POSTing a "vote" with nothing picked.
        guard params.count > ballot.hiddenFields.count else {
            throw AwfulCoreError.pollVoteInvalid(message: String(
                localized: "Please pick an option.", bundle: .module
            ))
        }

        let (data, response) = try await fetch(method: .post, urlString: ballot.actionPath, parameters: params)

        // `parseHTML` throws for the forums' standard error pages, which is how a rejected vote
        // ("you already voted", "this poll is closed") reaches the user with a real message.
        // Everything past that is a guess, and we guess in favour of "it worked": a false failure
        // would have people voting twice.
        // TODO: capture a real poll.php pollvote response as a fixture and tighten this up.
        let (document, url) = try parseHTML(data: data, response: response)
        var voted = poll
        voted.hasVoted = true
        voted.ballot = nil

        /*
         Once you've voted the thread page shows the results itself, and those are the numbers to
         report: they're what the reader sees, and they have been seen to disagree with the ones
         `poll.php?action=showresults` gives for the same poll. So take the vote response only when
         it actually *is* a thread page — `body[data-thread]` is the giveaway — then go and read the
         thread page, and only fall back to the results page if we can't.
         */
        let respondedWithThreadPage = document
            .firstNode(matchingParsedSelector: .cached("body[data-thread]")) != nil
        if respondedWithThreadPage,
           var result = (try? ThreadPollScrapeResult(document, url: url))?.poll,
           result.hasResults
        {
            result.threadID = result.threadID ?? poll.threadID
            return result
        }
        if let threadID = poll.threadID,
           let results = try? await threadPoll(threadID: threadID),
           results.hasResults
        {
            return results
        }
        if let pollID = poll.pollID, let results = try? await pollResults(pollID: pollID) {
            return results
        }

        return voted
    }

    /// The first `<form>` on the page that looks like a new poll form, if any.
    private func firstPollForm(in document: HTMLDocument, url: URL?) -> NewPollForm? {
        // Match on shape rather than the `action` attribute, which could be "poll.php", "/poll.php",
        // or fully qualified.
        for element in document.nodes(matchingParsedSelector: .cached("form")) {
            guard let form = try? Form(element, url: url),
                  let pollForm = try? NewPollForm(form)
            else { continue }
            return pollForm
        }
        return nil
    }

    /**
     Digs the new thread's ID out of the response to posting it.

     Posting with a poll lands on `poll.php` rather than the usual "thread posted" page, so when we
     asked for one there are extra places worth looking. Without a poll this is exactly the
     long-standing behaviour: the first `showthread` link on the page.
     */
    private func findNewThreadID(
        in document: HTMLDocument,
        response: URLResponse,
        pollForm: NewPollForm?,
        expectingPoll: Bool
    ) -> String? {
        func threadID(fromURLString string: String) -> String? {
            URLComponents(string: string)?
                .queryItems?
                .first { $0.name == "threadid" }?
                .value
        }

        if expectingPoll {
            if let url = response.url?.absoluteString, let threadID = threadID(fromURLString: url) {
                return threadID
            }
            if let pollForm, !pollForm.threadID.isEmpty {
                return pollForm.threadID
            }
            for selector in ["a[href *= 'poll.php']", "a.bclast[href *= 'showthread']"] {
                if let href = document.firstNode(matchingParsedSelector: .cached(selector))?["href"],
                   let threadID = threadID(fromURLString: href)
                {
                    return threadID
                }
            }
        }

        return document
            .firstNode(matchingParsedSelector: .cached("a[href *= 'showthread']"))?["href"]
            .flatMap(threadID(fromURLString:))
    }

    public struct PostNewThreadFormData: Sendable {
        fileprivate let form: Form
        fileprivate let postIcons: PostIconListScrapeResult
        /// The attachment size and dimension limits from the new thread form, if they could be parsed.
        public let attachmentLimits: (maxFileSize: Int, maxDimension: Int)?
    }

    /// - Returns: The promise of the previewed post's HTML.
    public func previewOriginalPostForThread(
        in forum: Forum,
        bbcode: String
    ) async throws -> (previewHTML: String, formData: PostNewThreadFormData) {
        let previewParameters: [KeyValuePairs<String, Any>.Element]
        do {
            let forumID: String = await forum.onOwnContext { $0.forumID }
            let (data, response) = try await fetch(method: .get, urlString: "newthread.php", parameters: [
                "action": "newthread",
                "forumid": forumID,
            ])
            let (document, url) = try parseHTML(data: data, response: response)
            guard let htmlForm = document.firstNode(matchingParsedSelector: .cached("form[name = 'vbform']")) else {
                if
                    let specialMessage = document.firstNode(matchingParsedSelector: .cached("#content center div.standard")),
                    specialMessage.textContent.contains("accepting")
                {
                    throw AwfulCoreError.forbidden(description: "You're not allowed to post threads in this forum")
                }
                else {
                    throw AwfulCoreError.parseError(description: "Could not find new thread form")
                }
            }

            let form = try Form(htmlForm, url: url)
            let submittable = SubmittableForm(form)

            try submittable.clearText(for: "message")
            try submittable.enter(text: bbcode, for: "message")

            let submission = submittable.submit(button: form.submitButton(named: "preview"))
            previewParameters = prepareFormEntries(submission)
        }

        try Task.checkCancellation()

        do {
            let (data, response) = try await fetch(method: .post, urlString: "newthread.php", parameters: previewParameters)
            let (document, url) = try parseHTML(data: data, response: response)
            guard let postbody = document.firstNode(matchingParsedSelector: .cached(".postbody")) else {
                throw AwfulCoreError.parseError(description: "Could not find previewed original post")
            }
            workAroundAnnoyingImageBBcodeTagNotMatching(in: postbody)

            let htmlForm = try document.requiredNode(matchingSelector: "form[name = 'vbform']")
            let form = try Form(htmlForm, url: url)
            let postIcons = try PostIconListScrapeResult(htmlForm, url: url)
            let postData = PostNewThreadFormData(
                form: form,
                postIcons: postIcons,
                attachmentLimits: parseAttachmentLimits(from: document)
            )
            return (previewHTML: postbody.innerHTML, formData: postData)
        }
    }
    
    /**
     Returns info for a random flag image that can sit atop a page of posts in a thread.
     
     Generally only seen in FYAD.
     */
    public func flagForThread(
        in forum: Forum
    ) async throws -> Flag {
        let forumID: String = await forum.onOwnContext { $0.forumID }
        let (data, _) = try await fetch(method: .get, urlString: "flag.php", parameters: [
            "forumid": forumID,
        ])
        return try JSONDecoder().decode(Flag.self, from: data)
    }
    
    public struct Flag: Decodable {
        public let created: String?
        public let path: String
        public let username: String?
    }

    // MARK: Announcements

    /**
     Populates already-scraped announcements with their `bodyHTML`.
     
     - Note: Announcements must first be scraped as part of a thread list for this method to do anything.
     */
    public func listAnnouncements() async throws -> [Announcement] {
        guard let backgroundContext = backgroundManagedObjectContext,
              let mainContext = managedObjectContext
        else { throw Error.missingManagedObjectContext }

        let (data, response) = try await fetch(method: .get, urlString: "announcement.php", parameters: [
            "forumid": "1",
        ])
        let (document, url) = try parseHTML(data: data, response: response)
        let result = try AnnouncementListScrapeResult(document, url: url)
        let announcementIDs = try await backgroundContext.perform {
            let announcements = try result.upsert(into: backgroundContext)
            try backgroundContext.save()
            return announcements.map(\.objectID)
        }
        return await mainContext.perform {
            announcementIDs.compactMap { mainContext.object(with: $0) as? Announcement }
        }
    }

    // MARK: Posts

    /**
     - Parameter writtenBy: A `User` whose posts should be the only ones listed. If `nil`, posts from all authors are listed.
     - Parameter updateLastReadPost: If `true`, the "last read post" marker on the Forums is updated to include the posts loaded on the page (which is probably what you want). If `false`, the next time the user asks for "next unread post" they'll get the same answer again.
     - Returns: A cancellable promise of:
         - posts: The posts that appeared on the page of the thread.
         - firstUnreadPost: The index of the first unread post on the page (this index starts at 1), or `nil` if no unread post is found.
         - advertisementHTML: Raw HTML of an SA-hosted banner ad.
         - poll: The thread's poll, if the page had one.
     */
    public func listPosts(
        in thread: AwfulThread,
        writtenBy author: User?,
        page: ThreadPage,
        updateLastReadPost: Bool
    ) async throws -> (posts: [Post], firstUnreadPost: Int?, advertisementHTML: String, poll: ThreadPoll?) {
        guard let backgroundContext = backgroundManagedObjectContext,
              let mainContext = managedObjectContext
        else { throw Error.missingManagedObjectContext }

        let threadID: String = await thread.onOwnContext { $0.threadID }
        var parameters: Dictionary<String, Any> = [
            "threadid": threadID,
            "perpage": "40",
        ]

        switch page {
        case .nextUnread:
            parameters["goto"] = "newpost"
        case .last:
            parameters["goto"] = "lastpost"
        case .specific(let pageNumber):
            parameters["pagenumber"] = "\(pageNumber)"
        }

        if !updateLastReadPost {
            parameters["noseen"] = "1"
        }

        if let userID: String = await author?.onOwnContext({ $0.userID }) {
            parameters["userid"] = userID
        }

        // SA: We set perpage=40 above to effectively ignore the user's "number of posts per page" setting on the Forums proper. When we get redirected (i.e. goto=newpost or goto=lastpost), the page we're redirected to is appropriate for our hardcoded perpage=40. However, the redirected URL has **no** perpage parameter, so it defaults to the user's setting from the Forums proper. This block maintains our hardcoded perpage value.
        func redirect(
            response: HTTPURLResponse,
            newRequest: URLRequest
        ) async -> URLRequest? {
            var components = newRequest.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: true) }
            let queryItems = (components?.queryItems ?? [])
                .filter { $0.name != "perpage" }
            components?.queryItems = queryItems
                + [URLQueryItem(name: "perpage", value: "40")]

            var request = newRequest
            request.url = components?.url
            return request
        }

        let (data, response) = try await fetch(method: .get, urlString: "showthread.php", parameters: parameters, willRedirect: redirect)
        let (document, url) = try parseHTML(data: data, response: response)
        let result = try PostsPageScrapeResult(document, url: url)

        try Task.checkCancellation()

        let postIDs = try await backgroundContext.perform {
            let posts = try result.upsert(into: backgroundContext)
            try backgroundContext.save()
            return posts.map(\.objectID)
        }
        let posts = await mainContext.perform {
            postIDs.compactMap { mainContext.object(with: $0) as? Post }
        }
        return (
            posts: posts,
            // post index is 1-based
            firstUnreadPost: result.jumpToPostIndex.map { $0 + 1 },
            advertisementHTML: result.advertisement,
            poll: result.poll
        )
    }

    /**
     - Parameter post: An ignored post whose author and innerHTML should be filled.
     */
    public func readIgnoredPost(
        _ post: Post
    ) async throws {
        guard let backgroundContext = backgroundManagedObjectContext,
              post.managedObjectContext != nil
        else { throw Error.missingManagedObjectContext }

        let postID: String = await post.onOwnContext { $0.postID }
        let (data, response) = try await fetch(method: .get, urlString: "showthread.php", parameters: [
            "action": "showpost",
            "postid": postID,
        ])
        let (document, url) = try parseHTML(data: data, response: response)
        let result = try ShowPostScrapeResult(document, url: url)
        try await backgroundContext.perform {
            _ = try result.upsert(into: backgroundContext)
            try backgroundContext.save()
        }
        await post.onOwnContext { post, context in
            context.refresh(post, mergeChanges: true)
        }
    }

    public enum ReplyLocation {
        case lastPostInThread
        case post(Post)
    }

    /// Errors shared by posting a reply and posting a new thread.
    public enum SubmissionError: LocalizedError {
        public enum Kind {
            case reply
            case thread
        }

        /**
         The post was sent but no usable response came back, so the Forums may or may not have it.

         Raised when the connection drops or times out during the `POST`, or when a response arrives that can't be read. Nothing is raised for failures before the `POST` (fetching the form), since those can't have created anything and are safe to retry.
         */
        case unconfirmedSubmission(Kind, underlying: Swift.Error)

        public var errorDescription: String? {
            switch self {
            case .unconfirmedSubmission(.reply, _):
                return String(localized: "Couldn't Confirm Reply", bundle: .module)
            case .unconfirmedSubmission(.thread, _):
                return String(localized: "Couldn't Confirm Thread", bundle: .module)
            }
        }

        public var failureReason: String? {
            switch self {
            case .unconfirmedSubmission(.reply, _):
                return String(localized: "The connection dropped while posting. Your reply may already be in the thread.", bundle: .module)
            case .unconfirmedSubmission(.thread, _):
                return String(localized: "The connection dropped while posting. Your thread may already exist in the forum.", bundle: .module)
            }
        }

        /// Whether a failure of the `POST` leaves it unknown if the Forums received the post.
        static func isUnconfirmed(_ error: Swift.Error) -> Bool {
            if let urlError = error as? URLError {
                switch urlError.code {
                case .networkConnectionLost, .timedOut:
                    return true
                default:
                    return false
                }
            }
            // A response arrived but couldn't be parsed: the post most likely exists.
            if case AwfulCoreError.parseError = error {
                return true
            }
            return false
        }

        /// Rethrows `error` as `.unconfirmedSubmission` when it's one of the ambiguous ones, otherwise as itself.
        static func rethrow(_ error: Swift.Error, kind: Kind, logging logger: Logger, what: String) -> Swift.Error {
            guard isUnconfirmed(error) else { return error }
            logger.warning("\(what, privacy: .public) failed without a usable response: \(error, privacy: .public)")
            return unconfirmedSubmission(kind, underlying: error)
        }
    }

    /**
     Posts a new reply to a thread.

     - Parameters:
        - thread: The thread to reply to.
        - bbcode: The BBCode content of the reply.
        - attachment: Optional attachment data including the file data, filename, and MIME type.

     - Returns: A tuple containing:
        - location: The location of the posted reply (either a specific post or the last post in the thread).
        - attachmentLimits: The parsed attachment size and dimension limits from the server, if available.

     - Throws: An error if the reply fails to post or if the thread is closed.
     */
    public func reply(
        to thread: AwfulThread,
        bbcode: String,
        attachment: (data: Data, filename: String, mimeType: String)? = nil
    ) async throws -> (location: ReplyLocation, attachmentLimits: (maxFileSize: Int, maxDimension: Int)?) {
        guard let mainContext = managedObjectContext else {
            throw Error.missingManagedObjectContext
        }

        let (wasThreadClosed, threadID) = await thread.onOwnContext { thread, _ in
            (thread.closed, thread.threadID)
        }

        // Fetch and prepare the reply form
        let (formParams, parsedLimits) = try await fetchAndPrepareReplyForm(
            threadID: threadID,
            bbcode: bbcode,
            wasThreadClosed: wasThreadClosed
        )

        // Submit the reply. Past this point a failure doesn't mean the post wasn't made, so flag the ambiguous ones for the caller rather than inviting a retry that could double post.
        let postID: String?
        do {
            postID = try await submitReply(
                formParams: formParams,
                attachment: attachment
            )
        } catch {
            throw SubmissionError.rethrow(error, kind: .reply, logging: logger, what: "Reply POST to thread \(threadID)")
        }

        // Determine reply location
        let location = await determineReplyLocation(postID: postID, in: mainContext)

        return (location: location, attachmentLimits: parsedLimits)
    }

    /// Fetches the reply form and prepares form parameters
    private func fetchAndPrepareReplyForm(
        threadID: String,
        bbcode: String,
        wasThreadClosed: Bool
    ) async throws -> (formParams: [KeyValuePairs<String, Any>.Element], limits: (maxFileSize: Int, maxDimension: Int)?) {
        let (data, response) = try await fetch(method: .get, urlString: "newreply.php", parameters: [
            "action": "newreply",
            "threadid": threadID,
        ])
        let (document, url) = try parseHTML(data: data, response: response)

        let parsedLimits = parseAttachmentLimits(from: document)

        guard let htmlForm = document.firstNode(matchingParsedSelector: .cached("form[name='vbform']")) else {
            let description = if wasThreadClosed {
                "Could not reply; the thread may be closed."
            } else {
                "Could not reply; failed to find the form."
            }
            throw AwfulCoreError.parseError(description: description)
        }

        let parsedForm = try Form(htmlForm, url: url)
        let form = SubmittableForm(parsedForm)
        try form.clearText(for: "message")
        try form.enter(text: bbcode, for: "message")
        let submission = form.submit(button: parsedForm.submitButton(named: "submit"))
        let formParams = prepareFormEntries(submission)

        return (formParams: formParams, limits: parsedLimits)
    }

    /// Submits the reply with or without attachment
    private func submitReply(
        formParams: [KeyValuePairs<String, Any>.Element],
        attachment: (data: Data, filename: String, mimeType: String)?
    ) async throws -> String? {
        let (data, response): (Data, URLResponse)

        if let attachment = attachment {
            (data, response) = try await submitMultipart(
                to: "newreply.php",
                formParams: formParams,
                attachment: attachment
            )
        } else {
            (data, response) = try await fetch(method: .post, urlString: "newreply.php", parameters: formParams)
        }

        return try parseReplyResponse(data: data, response: response)
    }

    /// Submits a reply or new thread form as multipart form data, with an attachment.
    private func submitMultipart(
        to urlString: String,
        formParams: [KeyValuePairs<String, Any>.Element],
        attachment: (data: Data, filename: String, mimeType: String)
    ) async throws -> (Data, URLResponse) {
        guard let urlSession else {
            throw Error.missingURLSession
        }
        guard let url = URL(string: urlString, relativeTo: baseURL) else {
            throw Error.invalidBaseURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        let escapedParams = formParams.lazy.map(win1252Escaped(_:))
        try request.setMultipartFormData(escapedParams, encoding: .windowsCP1252)
        try request.appendFileData(
            attachment.data,
            withName: "attachment",
            filename: attachment.filename,
            mimeType: attachment.mimeType
        )

        return try await send(request, using: urlSession)
    }

    /// Parses the reply response to extract post ID
    private func parseReplyResponse(data: Data, response: URLResponse) throws -> String? {
        let (document, _) = try parseHTML(data: data, response: response)

        let link = document.firstNode(matchingParsedSelector: .cached("a[href *= 'goto=post']"))
            ?? document.firstNode(matchingParsedSelector: .cached("a[href *= 'goto=lastpost']"))

        let queryItems = link
            .flatMap { $0["href"] }
            .flatMap { URLComponents(string: $0) }
            .flatMap { $0.queryItems }

        if let goto = queryItems?.first(where: { $0.name == "goto" }), goto.value == "post" {
            return queryItems?.first(where: { $0.name == "postid" })?.value
        }

        return nil
    }

    /// Determines the reply location from post ID
    private func determineReplyLocation(
        postID: String?,
        in context: NSManagedObjectContext
    ) async -> ReplyLocation {
        await context.perform {
            if let postID {
                ReplyLocation.post(Post.objectForKey(objectKey: PostKey(postID: postID), in: context))
            } else {
                ReplyLocation.lastPostInThread
            }
        }
    }

    /**
     Fetches the attachment size and dimension limits for a thread.

     - Parameter thread: The thread to fetch attachment limits for.

     - Returns: A tuple containing the maximum file size (in bytes) and maximum dimension (in pixels).
                Falls back to SA default limits (2 MB, 4096px) if parsing fails.

     - Throws: An error if the request fails.
     */
    public func fetchAttachmentLimits(for thread: AwfulThread) async throws -> (maxFileSize: Int, maxDimension: Int) {
        let threadID: String = await thread.onOwnContext { $0.threadID }
        let (data, response) = try await fetch(method: .get, urlString: "newreply.php", parameters: [
            "action": "newreply",
            "threadid": threadID,
        ])
        let (document, _) = try parseHTML(data: data, response: response)

        if let limits = parseAttachmentLimits(from: document) {
            return limits
        }

        // Fallback to SA default attachment limits (2 MB file size, 4096px max dimension)
        // These values match ForumAttachment.maxFileSize and ForumAttachment.maxDimension
        return (maxFileSize: ForumAttachment.maxFileSize, maxDimension: ForumAttachment.maxDimension)
    }

    private func parseAttachmentLimits(from document: HTMLDocument) -> (maxFileSize: Int, maxDimension: Int)? {
        guard let maxFileSizeString = document.firstNode(matchingParsedSelector: .cached("input[name='MAX_FILE_SIZE']"))?["value"],
              let maxFileSize = Int(maxFileSizeString) else {
            logger.warning("Could not parse MAX_FILE_SIZE from HTML, falling back to defaults")
            return nil
        }

        var maxDimension = ForumAttachment.maxDimension
        // Search only within form table cells to avoid processing unrelated page content
        for td in document.nodes(matchingParsedSelector: .cached("form[name='vbform'] td")) {
            let text = td.textContent
            if text.contains("Attach file:") {
                if let nextSibling = td.nextSiblingElement {
                    let limitsText = nextSibling.textContent
                    let pattern = #"dimensions:\s*(\d+)x(\d+)"#
                    do {
                        let regex = try NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
                        if let match = regex.firstMatch(in: limitsText, range: NSRange(limitsText.startIndex..., in: limitsText)),
                           let dimensionRange = Range(match.range(at: 1), in: limitsText),
                           let parsedDimension = Int(limitsText[dimensionRange]) {
                            maxDimension = parsedDimension
                        } else {
                            logger.debug("Could not parse dimension limits from text: '\(limitsText)', using default")
                        }
                    } catch {
                        logger.error("Failed to create regex for dimension parsing: \(error)")
                    }
                }
                break
            }
        }

        return (maxFileSize: maxFileSize, maxDimension: maxDimension)
    }

    public func previewReply(
        to thread: AwfulThread,
        bbcode: String
    ) async throws -> String {
        let params: [KeyValuePairs<String, Any>.Element]
        do {
            let threadID: String = await thread.onOwnContext { $0.threadID }
            let (data, response) = try await fetch(method: .get, urlString: "newreply.php", parameters: [
                "action": "newreply",
                "threadid": threadID,
            ])
            let (document, url) = try parseHTML(data: data, response: response)
            let htmlForm = try document.requiredNode(matchingSelector: "form[name = 'vbform']")
            let scrapedForm = try Form(htmlForm, url: url)
            let form = SubmittableForm(scrapedForm)
            try form.clearText(for: "message")
            try form.enter(text: bbcode, for: "message")
            let submission = form.submit(button: scrapedForm.submitButton(named: "preview"))
            params = prepareFormEntries(submission)
        }

        try Task.checkCancellation()

        do {
            let (data, response) = try await fetch(method: .post, urlString: "newreply.php", parameters: params)
            let (document, _) = try parseHTML(data: data, response: response)
            guard let postbody = document.firstNode(matchingParsedSelector: .cached(".postbody")) else {
                throw AwfulCoreError.parseError(description: "Could not find previewed post")
            }
            workAroundAnnoyingImageBBcodeTagNotMatching(in: postbody)
            return postbody.innerHTML
        }
    }

    public func findBBcodeContents(
        of post: Post
    ) async throws -> String {
        let postID: String = await post.onOwnContext { $0.postID }
        let (data, response) = try await fetch(method: .get, urlString: "editpost.php", parameters: [
            "action": "editpost",
            "postid": postID,
        ])
        let document = try parseHTML(data: data, response: response)
        return try findMessageText(in: document)
    }

    public func quoteBBcodeContents(of post: Post) async throws -> String {
        let postID: String = await post.onOwnContext { $0.postID }
        let (data, response) = try await fetch(method: .get, urlString: "newreply.php", parameters: [
            "action": "newreply",
            "postid": postID,
        ])
        let parsed = try parseHTML(data: data, response: response)
        return try findMessageText(in: parsed)
    }

    public enum AttachmentAction {
        case keep
        case delete
        /// Upload a new attachment (replacing any existing one, or adding to a post without one).
        case upload(data: Data, filename: String, mimeType: String)
    }

    public func edit(
        _ post: Post,
        bbcode: String,
        attachmentAction: AttachmentAction = .keep
    ) async throws {
        let parsedForm = try await editForm(for: post)
        let form = SubmittableForm(parsedForm)

        let hasAttachmentActionControl = parsedForm.controls.contains(where: { $0.name == "attachmentaction" })

        // Determine which attachmentaction values the form supports
        let hasDeleteValue = parsedForm.controls.contains(where: { $0.name == "attachmentaction" && $0.value == "delete" })
        let hasNewValue = parsedForm.controls.contains(where: { $0.name == "attachmentaction" && $0.value == "new" })

        switch attachmentAction {
        case .keep:
            if hasAttachmentActionControl {
                try form.select(value: "keep", for: "attachmentaction")
            }

        case .delete:
            if hasDeleteValue {
                try form.select(value: "delete", for: "attachmentaction")
            }

        case .upload:
            if hasNewValue {
                // "new" is used for both adding and replacing attachments
                try form.select(value: "new", for: "attachmentaction")
            }
        }

        try form.clearText(for: "message")
        try form.enter(text: bbcode, for: "message")
        let submission = form.submit(button: parsedForm.submitButton(named: "submit"))
        let params = prepareFormEntries(submission)

        if case .upload(let data, let filename, let mimeType) = attachmentAction {
            _ = try await submitEditWithAttachment(
                formParams: params,
                attachment: (data: data, filename: filename, mimeType: mimeType)
            )
        } else {
            _ = try await fetch(method: .post, urlString: "editpost.php", parameters: params)
        }
    }

    /// Submits edit with multipart form data for attachment upload
    private func submitEditWithAttachment(
        formParams: [KeyValuePairs<String, Any>.Element],
        attachment: (data: Data, filename: String, mimeType: String)
    ) async throws -> (Data, URLResponse) {
        guard let urlSession else {
            throw Error.missingURLSession
        }
        guard let url = URL(string: "editpost.php", relativeTo: baseURL) else {
            throw Error.invalidBaseURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        let escapedParams = formParams.lazy.map(win1252Escaped(_:))
        try request.setMultipartFormData(escapedParams, encoding: .windowsCP1252)
        try request.appendFileData(
            attachment.data,
            withName: "attachment",
            filename: attachment.filename,
            mimeType: attachment.mimeType
        )

        return try await send(request, using: urlSession)
    }

    private func editForm(
        for post: Post
    ) async throws -> Form {
        let postID: String = await post.onOwnContext { $0.postID }
        let (data, response) = try await fetch(method: .get, urlString: "editpost.php", parameters: [
            "action": "editpost",
            "postid": postID,
        ])
        let (document, url) = try parseHTML(data: data, response: response)

        guard let htmlForm = document.firstNode(matchingParsedSelector: .cached("form[name='vbform']")) else {
            if let specialMessage = document.firstNode(matchingParsedSelector: .cached("#content center div.standard")),
               specialMessage.textContent.contains("permission")
            {
                throw AwfulCoreError.forbidden(description: "You're not allowed to edit posts in this thread")
            } else {
                throw AwfulCoreError.parseError(description: "Failed to edit post; could not find form")
            }
        }
        return try Form(htmlForm, url: url)
    }

    public struct EditAttachmentCapabilities {
        /// Existing attachment on the post, if any.
        public let existingAttachment: (id: String, filename: String)?
        /// Whether the edit form supports adding/uploading a new attachment.
        public let canAddAttachment: Bool
    }

    public func findEditAttachmentCapabilities(for post: Post) async throws -> EditAttachmentCapabilities {
        let (data, response) = try await fetch(method: .get, urlString: "editpost.php", parameters: [
            "action": "editpost",
            "postid": await post.onOwnContext { $0.postID },
        ])
        let (document, _) = try parseHTML(data: data, response: response)

        let existingAttachment = parseAttachmentInfo(from: document)

        // Check if the form has an attachment file input (indicating the server supports attachment uploads for this post)
        let hasFileInput = document.firstNode(matchingParsedSelector: .cached("input[type='file'][name='attachment']")) != nil
        let hasAttachmentAction = document.firstNode(matchingParsedSelector: .cached("input[name='attachmentaction']")) != nil

        return EditAttachmentCapabilities(
            existingAttachment: existingAttachment,
            canAddAttachment: hasFileInput || hasAttachmentAction
        )
    }

    private func parseAttachmentInfo(from document: HTMLDocument) -> (id: String, filename: String)? {
        guard let attachmentLink = document.firstNode(matchingParsedSelector: .cached("a[href*='attachment.php']")),
              let href = attachmentLink["href"] else {
            return nil
        }

        let rawFilename = attachmentLink.textContent.trimmingCharacters(in: .whitespacesAndNewlines)
        let filename = sanitizeFilename(rawFilename)
        guard !filename.isEmpty,
              let components = URLComponents(string: href),
              let queryItems = components.queryItems,
              let attachmentID = queryItems.first(where: { $0.name == "attachmentid" })?.value else {
            return nil
        }

        return (id: attachmentID, filename: filename)
    }

    /// Fetches attachment bytes plus the server-reported MIME type.
    public func fetchAttachment(id: String) async throws -> (data: Data, mimeType: String?) {
        guard let attachmentSession else { throw Error.missingURLSession }

        guard let attachmentURL = URL(string: "attachment.php?attachmentid=\(id)", relativeTo: baseURL) else {
            throw Error.invalidBaseURL
        }

        let (data, response) = try await send(URLRequest(url: attachmentURL), using: attachmentSession)
        return (data: data, mimeType: response.mimeType)
    }

    /// Fetches a user's profile picture (`userpic.php`) bytes plus the server-reported MIME type. Like attachments, it's only served to logged-in users.
    public func fetchProfilePicture(userID: String) async throws -> (data: Data, mimeType: String?) {
        guard let attachmentSession else { throw Error.missingURLSession }

        guard let pictureURL = URL(string: "userpic.php?userid=\(userID)", relativeTo: baseURL) else {
            throw Error.invalidBaseURL
        }

        let (data, response) = try await send(URLRequest(url: pictureURL), using: attachmentSession)
        return (data: data, mimeType: response.mimeType)
    }

    /// Fetches attachment image data directly by attachment ID.
    public func fetchAttachmentImageByID(attachmentID: String) async throws -> Data {
        guard let attachmentSession else { throw Error.missingURLSession }

        guard let attachmentURL = URL(string: "attachment.php?attachmentid=\(attachmentID)", relativeTo: baseURL) else {
            throw Error.invalidBaseURL
        }

        var request = URLRequest(url: attachmentURL)
        request.httpMethod = "GET"

        let (imageData, _) = try await send(request, using: attachmentSession)
        return imageData
    }

    /**
     - Parameter postID: The post's ID. Specified directly in case no such post exists, which would make for a useless `Post`.
     - Returns: The promise of a post (with its `thread` set) and the page containing the post (may be `AwfulThreadPage.last`).
     */
    public func locatePost(
        id postID: String,
        updateLastReadPost: Bool
    ) async throws -> (post: Post, page: ThreadPage) {
        guard let mainContext = managedObjectContext else {
            throw Error.missingManagedObjectContext
        }

        // The SA Forums redirects to a URL with the info we need, so we'll watch for that and then cancel the load (we don't actually want the content).
        var result: (threadID: String, page: ThreadPage)?
        func redirect(response: HTTPURLResponse, newRequest: URLRequest) -> URLRequest? {
            guard let url = newRequest.url,
                  let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
                  let threadID = components.queryItems?.first(where: { $0.name == "threadid" })?.value,
                  !threadID.isEmpty,
                  let rawPagenumber = components.queryItems?.first(where: { $0.name == "pagenumber" })?.value,
                  let pageNumber = Int(rawPagenumber)
            else { return newRequest }

            result = (threadID: threadID, page: .specific(pageNumber))
            return nil
        }
        do {
            // `perpage` as on every other posts request: the page number in the redirect is relative to the posts-per-page it's asked for, and the app always shows 40 (`Post.page` assumes as much), whatever the account's Forums setting says.
            _ = try await fetch(method: .get, urlString: "showthread.php", parameters: [
                "goto": "post",
                "postid": postID,
                "noseen": updateLastReadPost ? "0" : "1",
                "perpage": "40",
            ], willRedirect: redirect)
        } catch URLError.cancelled {
            // ok so long as we got the info.
        }
        guard let (threadID, page) = result else {
            throw AwfulCoreError.parseError(description: "The thread ID or page number could not be found")
        }

        return try await mainContext.perform {
            let post = Post.objectForKey(objectKey: PostKey(postID: postID), in: mainContext)
            let thread = AwfulThread.objectForKey(objectKey: ThreadKey(threadID: threadID), in: mainContext)

            post.thread = thread
            try mainContext.save()

            return (post: post, page: page)
        }
    }

    public func previewEdit(
        to post: Post,
        bbcode: String
    ) async throws -> String {
        let params: [KeyValuePairs<String, Any>.Element]
        do {
            let parsedForm = try await editForm(for: post)
            let form = SubmittableForm(parsedForm)
            try form.clearText(for: "message")
            try form.enter(text: bbcode, for: "message")
            let submission = form.submit(button: parsedForm.submitButton(named: "preview"))
            params = prepareFormEntries(submission)
        }

        do {
            let (data, response) = try await fetch(method: .post, urlString: "editpost.php", parameters: params)
            let (document, _) = try parseHTML(data: data, response: response)
            guard let postbody = document.firstNode(matchingParsedSelector: .cached(".postbody")) else {
                throw AwfulCoreError.parseError(description: "Could not find previewed post")
            }
            workAroundAnnoyingImageBBcodeTagNotMatching(in: postbody)
            return postbody.innerHTML
        }
    }

    public struct ReportFormContents: Sendable {
        public let instructionText: String
        public let nwsLabelText: String
        public let maxCharacters: Int
    }

    /**
     Fetches the report form page for a post. If the post has already been reported, this will throw a `ServerError.standard` with the server's message.
     */
    public func fetchReportForm(for post: Post) async throws -> ReportFormContents {
        let postID: String = await post.onOwnContext { $0.postID }
        let (data, response) = try await fetch(method: .get, urlString: "modalert.php", parameters: [
            ("postid", postID),
        ])
        let (document, _) = try parseHTML(data: data, response: response)

        let instructionText = document
            .firstNode(matchingParsedSelector: .cached("tr.altcolor2 td span.smalltext"))?
            .textContent
            .trimmingCharacters(in: .whitespacesAndNewlines)
            ?? "Did this post break the forum rules? If so, please report it."

        let nwsLabelText = document
            .firstNode(matchingParsedSelector: .cached("label[for='nwscheckbox']"))?
            .textContent
            .trimmingCharacters(in: .whitespacesAndNewlines)
            ?? "Reported post contains NWS content"

        let maxCharacters: Int = document
            .firstNode(matchingParsedSelector: .cached(".character-count[data-maxchars]"))
            .flatMap { Int($0["data-maxchars"] ?? "") }
            ?? 1000

        return ReportFormContents(
            instructionText: instructionText,
            nwsLabelText: nwsLabelText,
            maxCharacters: maxCharacters
        )
    }

    /**
     - Parameter reason: A further explanation of what's wrong with the post.
     */
    public func report(
        _ post: Post,
        nws: Bool,
        reason: String,
        maxCharacters: Int = 1000
    ) async throws {
        let postID: String = await post.onOwnContext { $0.postID }
        var parameters: [String: Any] = [
            "action": "submit",
            "postid": postID,
            "message": String(reason.prefix(maxCharacters)),
        ]
        if nws {
            parameters["nws"] = "yes"
        }
        _ = try await fetch(method: .post, urlString: "modalert.php", parameters: parameters)
    }

    // MARK: Users

    /// Fetches and upserts a profile on the background context, returning its object ID so the
    /// caller can look it up in whichever context it needs.
    private func profile(
        parameters: some Sequence<KeyValuePairs<String, Any>.Element>
    ) async throws -> NSManagedObjectID {
        guard let backgroundContext = backgroundManagedObjectContext else {
            throw Error.missingManagedObjectContext
        }

        let (data, response) = try await fetch(method: .get, urlString: "member.php", parameters: parameters)
        let (document, url) = try parseHTML(data: data, response: response)
        let result = try ProfileScrapeResult(document, url: url)
        return try await backgroundContext.perform {
            let profile = try result.upsert(into: backgroundContext)
            try backgroundContext.save()
            return profile.objectID
        }
    }

    public func profileLoggedInUser() async throws -> User {
        guard let mainContext = managedObjectContext else {
            throw Error.missingManagedObjectContext
        }

        let profileID = try await profile(parameters: ["action": "getinfo"])
        return try await mainContext.perform {
            guard let profile = mainContext.object(with: profileID) as? Profile else {
                throw AwfulCoreError.parseError(description: "Could not save profile")
            }

            return profile.user
        }
    }

    public func profileUser(
        _ request: UserProfileSearchRequest
    ) async throws -> Profile {
        guard let mainContext = managedObjectContext else {
            throw Error.missingManagedObjectContext
        }

        var parameters = ["action": "getinfo"]
        switch request {
        case let .userID(userID, username: username):
            parameters["userid"] = userID
            if let username {
                parameters["username"] = username
            }
        case .username(let username):
            parameters["username"] = username
        }

        let profileID = try await profile(parameters: parameters)
        return try await mainContext.perform {
            guard let profile = mainContext.object(with: profileID) as? Profile else {
                throw AwfulCoreError.parseError(description: "Could not save profile")
            }
            return profile
        }
    }

    public enum UserProfileSearchRequest {
        case userID(String, username: String? = nil)
        case username(String)
    }

    private func lepersColony(
        page: Int,
        userID: String?,
        filter: LepersColonyFilter
    ) async throws -> LepersColonyScrapeResult {
        // Always send every filter, using the site's base defaults (adminid=0, actfilt=-1, ban_month=0,
        // ban_year=0) for the "any/all" cases, so results match the website's unfiltered view.
        let adminid = filter.adminID?.rawValue ?? "0"
        let actfilt = "\(filter.type.rawValue)"
        let banMonth = filter.month.map { "\($0)" } ?? "0"
        let banYear = filter.year.map { "\($0)" } ?? "0"

        let parameters: KeyValuePairs<String, Any>
        if let userID {
            parameters = [
                "pagenumber": "\(page)",
                "userid": userID,
                "adminid": adminid,
                "actfilt": actfilt,
                "ban_month": banMonth,
                "ban_year": banYear,
            ]
        } else {
            parameters = [
                "pagenumber": "\(page)",
                "adminid": adminid,
                "actfilt": actfilt,
                "ban_month": banMonth,
                "ban_year": banYear,
            ]
        }

        let (data, response) = try await fetch(method: .get, urlString: "banlist.php", parameters: parameters)
        let (document, url) = try parseHTML(data: data, response: response)
        return try LepersColonyScrapeResult(document, url: url)
    }

    public func listPunishments(
        of user: User?,
        page: Int,
        filter: LepersColonyFilter = .init()
    ) async throws -> LepersColonyScrapeResult {
        guard let user else {
            return try await lepersColony(page: page, userID: nil, filter: filter)
        }

        let maybe: (userID: String, username: String?) = await user.onOwnContext { user, _ in
            (userID: user.userID, username: user.username)
        }
        let userID: String
        if !maybe.userID.isEmpty {
            userID = maybe.userID
        } else {
            guard let username = maybe.username else {
                assertionFailure("need user ID or username")
                return try await lepersColony(page: page, userID: nil, filter: filter)
            }
            let profile = try await profileUser(.username(username))
            userID = await profile.onOwnContext { $0.user.userID }
        }

        return try await lepersColony(page: page, userID: userID, filter: filter)
    }

    // MARK: Private Messages

    public func listPrivateMessagesInInbox() async throws -> [PrivateMessage] {
        return try await listPrivateMessagesInFolder(folderID: "0")
    }

    public func listPrivateMessagesInFolder(folderID: String, page: Int = 1) async throws -> [PrivateMessage] {
        guard let mainContext = managedObjectContext,
            let backgroundContext = backgroundManagedObjectContext
        else { throw Error.missingManagedObjectContext }

        var parameters: [String: Any] = ["folderid": folderID]
        if page > 1 {
            parameters["pagenumber"] = "\(page)"
        }

        let (data, response) = try await fetch(method: .get, urlString: "private.php", parameters: parameters)
        let (document, url) = try parseHTML(data: data, response: response)
        let result = try PrivateMessageFolderScrapeResult(document, url: url)
        let messageIDs = try await backgroundContext.perform {
            let messages = try result.upsert(into: backgroundContext, folderID: folderID)
            do {
                try backgroundContext.save()
            } catch let error as NSError {
                // Core Data validation errors bury the per-attribute details inside NSDetailedErrorsKey.
                let detailed = (error.userInfo[NSDetailedErrorsKey] as? [NSError])?.map { detail -> String in
                    let entity = (detail.userInfo[NSValidationObjectErrorKey] as? NSManagedObject)?.entity.name ?? "?"
                    let key = detail.userInfo[NSValidationKeyErrorKey] as? String ?? "?"
                    return "\(entity).\(key): \(detail.localizedDescription)"
                }.joined(separator: "; ")
                logger.error("Failed to save folder \(folderID): \(error) [\(detailed ?? "")]")
                throw error
            }
            return messages.map(\.objectID)
        }
        return await mainContext.perform {
            messageIDs.compactMap { mainContext.object(with: $0) as? PrivateMessage }
        }
    }

    public func listPrivateMessageFolders() async throws -> [PrivateMessageFolder] {
        guard let mainContext = managedObjectContext,
            let backgroundContext = backgroundManagedObjectContext
        else { throw Error.missingManagedObjectContext }

        let (data, response) = try await fetch(method: .get, urlString: "private.php", parameters: [:])
        let (document, url) = try parseHTML(data: data, response: response)
        let result = try PrivateMessageFolderScrapeResult(document, url: url)

        let folderIDs = try await backgroundContext.perform {
            var folders: [PrivateMessageFolder] = []

            for folderInfo in result.allFolders {
                let folder = PrivateMessageFolder.findOrCreate(in: backgroundContext, matching: .init("\(\PrivateMessageFolder.folderID) = \(folderInfo.id.rawValue)")) {
                    $0.folderID = folderInfo.id.rawValue
                }
                folder.name = folderInfo.name

                switch folderInfo.id.rawValue {
                case "0":
                    folder.folderType = "inbox"
                case "-1":
                    folder.folderType = "sent"
                default:
                    folder.folderType = "custom"
                }

                folders.append(folder)
            }

            try backgroundContext.save()
            return folders.map(\.objectID)
        }

        return await mainContext.perform {
            folderIDs.compactMap { mainContext.object(with: $0) as? PrivateMessageFolder }
        }
    }

    public func createPrivateMessageFolder(name: String) async throws {
        // First, get the edit folders page to retrieve current folder structure
        let (getPageData, getPageResponse) = try await fetch(method: .get, urlString: "private.php", parameters: ["action": "editfolders"])
        let (getPageDoc, _) = try parseHTML(data: getPageData, response: getPageResponse)

        // Parse existing folders and their IDs from the form
        var folderListParams: [String: String] = [:]
        var highestID = 0

        // Find all existing folder inputs
        let inputs = getPageDoc.nodes(matchingSelector: "input[name^='folderlist[']")

        for input in inputs {
            guard let nameAttr = input["name"],
                  let value = input["value"] else { continue }

            // Keep existing folders with their values
            if !value.isEmpty {
                folderListParams[nameAttr] = value
            }

            // Extract the ID number from folderlist[N]
            if let startIndex = nameAttr.firstIndex(of: "["),
               let endIndex = nameAttr.firstIndex(of: "]"),
               startIndex < endIndex {
                let idStr = String(nameAttr[nameAttr.index(after: startIndex)..<endIndex])
                if let id = Int(idStr) {
                    highestID = max(highestID, id)
                }
            }
        }

        // Find the highest value from the hidden field
        if let highestInput = getPageDoc.firstNode(matchingSelector: "input[name='highest']"),
           let highestValue = highestInput["value"],
           let highestInt = Int(highestValue) {
            highestID = max(highestID, highestInt)
        }

        // Add the new folder
        let newFolderID = highestID + 1
        folderListParams["folderlist[\(newFolderID)]"] = name

        // Prepare POST parameters
        var parameters = folderListParams
        parameters["action"] = "doeditfolders"
        parameters["highest"] = String(newFolderID)
        parameters["submit"] = "Edit Folders"

        let (data, response) = try await fetch(method: .post, urlString: "private.php", parameters: parameters)
        _ = try parseHTML(data: data, response: response)
    }

    public func deletePrivateMessageFolder(folderID: String, folderName: String? = nil) async throws {
        // First, get the edit folders page to retrieve current folder structure
        let (getPageData, getPageResponse) = try await fetch(method: .get, urlString: "private.php", parameters: ["action": "editfolders"])
        let (getPageDoc, _) = try parseHTML(data: getPageData, response: getPageResponse)

        // Parse existing folders and their IDs from the form
        var folderListParams: [String: String] = [:]
        var highestID = 0
        var folderDeleted = false

        // Find all existing folder inputs
        let inputs = getPageDoc.nodes(matchingSelector: "input[name^='folderlist[']")

        for input in inputs {
            guard let nameAttr = input["name"],
                  let value = input["value"] else { continue }

            // Extract the ID number from folderlist[N]
            if let startIndex = nameAttr.firstIndex(of: "["),
               let endIndex = nameAttr.firstIndex(of: "]"),
               startIndex < endIndex {
                let idStr = String(nameAttr[nameAttr.index(after: startIndex)..<endIndex])
                if let id = Int(idStr) {
                    highestID = max(highestID, id)

                    // Match by folder name if provided, otherwise try to match by position
                    let shouldDelete: Bool
                    if let name = folderName, !name.isEmpty {
                        // Match by name (case-insensitive)
                        shouldDelete = value.lowercased() == name.lowercased()
                    } else {
                        // Fallback: try to match by ID mapping (less reliable)
                        let targetFormID = (Int(folderID) ?? 0) + 1
                        shouldDelete = id == targetFormID
                    }

                    if shouldDelete && !value.isEmpty {
                        // Delete by leaving it empty
                        folderListParams[nameAttr] = ""
                        folderDeleted = true
                    } else if !value.isEmpty {
                        // Keep other folders
                        folderListParams[nameAttr] = value
                    }
                }
            }
        }

        if !folderDeleted {
            throw AwfulCoreError.parseError(description: "Folder not found")
        }

        // Find the highest value from the hidden field
        if let highestInput = getPageDoc.firstNode(matchingSelector: "input[name='highest']"),
           let highestValue = highestInput["value"],
           let highestInt = Int(highestValue) {
            highestID = max(highestID, highestInt)
        }

        // Prepare POST parameters
        var parameters = folderListParams
        parameters["action"] = "doeditfolders"
        parameters["highest"] = String(highestID)
        parameters["submit"] = "Edit Folders"

        let (data, response) = try await fetch(method: .post, urlString: "private.php", parameters: parameters)
        _ = try parseHTML(data: data, response: response)
    }

    public func deletePrivateMessage(
        _ message: PrivateMessage
    ) async throws {
        let messageID: String = await message.onOwnContext { $0.messageID }
        let (data, response) = try await fetch(method: .post, urlString: "private.php", parameters: [
            "action": "dodelete",
            "privatemessageid": messageID,
            "delete": "yes",
        ])
        _ = try parseHTML(data: data, response: response)
    }

    public func movePrivateMessage(
        _ message: PrivateMessage,
        toFolderID folderID: String
    ) async throws {
        guard let backgroundContext = backgroundManagedObjectContext,
              message.managedObjectContext != nil
        else { throw Error.missingManagedObjectContext }

        let (messageID, currentFolderID) = await message.onOwnContext { message, _ in
            (message.messageID, message.folder?.folderID ?? "0")
        }

        let parameters = [
            "action": "dostuff",
            "thisfolder": currentFolderID,
            "folderid": folderID,
            "privatemessage[\(messageID)]": "yes",
            "move": "Move",
        ]

        let (data, response) = try await fetch(method: .post, urlString: "private.php", parameters: parameters)
        _ = try parseHTML(data: data, response: response)

        try await backgroundContext.perform {
            let messages = PrivateMessage.fetch(in: backgroundContext) {
                $0.predicate = NSPredicate(format: "%K = %@", #keyPath(PrivateMessage.messageID), messageID)
                $0.fetchLimit = 1
            }
            let folders = PrivateMessageFolder.fetch(in: backgroundContext) {
                $0.predicate = NSPredicate(format: "%K = %@", #keyPath(PrivateMessageFolder.folderID), folderID)
                $0.fetchLimit = 1
            }
            guard let bgMessage = messages.first, let bgFolder = folders.first else { return }

            if bgMessage.folder != bgFolder { bgMessage.folder = bgFolder }
            let isSent = folderID == "-1"
            if bgMessage.isSent != isSent { bgMessage.isSent = isSent }
            bgMessage.lastModifiedDate = Date()

            try backgroundContext.save()
        }
    }

    public func readPrivateMessage(
        identifiedBy messageKey: PrivateMessageKey
    ) async throws -> PrivateMessage {
        guard let mainContext = managedObjectContext,
            let backgroundContext = backgroundManagedObjectContext
        else { throw Error.missingManagedObjectContext }

        let (data, response) = try await fetch(method: .get, urlString: "private.php", parameters: [
            "action": "show",
            "privatemessageid": messageKey.messageID,
        ])
        let (document, url) = try parseHTML(data: data, response: response)
        let result = try PrivateMessageScrapeResult(document, url: url)
        let messageID = try await backgroundContext.perform {
            let message = try result.upsert(into: backgroundContext)
            try backgroundContext.save()
            return message.objectID
        }
        return try await mainContext.perform {
            guard let privateMessage = mainContext.object(with: messageID) as? PrivateMessage else {
                throw AwfulCoreError.parseError(description: "Could not save message")
            }
            return privateMessage
        }
    }

    public func quoteBBcodeContents(
        of message: PrivateMessage
    ) async throws -> String {
        let messageID: String = await message.onOwnContext { $0.messageID }
        let (data, response) = try await fetch(method: .get, urlString: "private.php", parameters: [
            "action": "newmessage",
            "privatemessageid": messageID,
        ])
        let parsed = try parseHTML(data: data, response: response)
        return try findMessageText(in: parsed)
    }

    public func listAvailablePrivateMessageThreadTags() async throws -> [ThreadTag] {
        guard let mainContext = managedObjectContext,
            let backgroundContext = backgroundManagedObjectContext
        else { throw Error.missingManagedObjectContext }

        let (data, response) = try await fetch(method: .get, urlString: "private.php", parameters: ["action": "newmessage"])
        let (document, url) = try parseHTML(data: data, response: response)
        let result = try PostIconListScrapeResult(document, url: url)
        let tagIDs = try await backgroundContext.perform {
            let managed = try result.upsert(into: backgroundContext)
            try backgroundContext.save()
            return managed.primary.map(\.objectID)
        }
        return await mainContext.perform {
            tagIDs.compactMap { mainContext.object(with: $0) as? ThreadTag }
        }
    }

    /**
     - Parameters:
        - to: The intended recipient's username. (Requiring a `User` would be unhelpful as the username is typed in and may not actually exist.)
        - subject: Smart punctuation is replaced with plain equivalents, as it is for thread titles.
        - regarding: Should be `nil` if `forwarding` parameter is non-`nil`.
        - forwarding: Should be `nil` if `regarding` is non-`nil`.
     */
    public func sendPrivateMessage(
        to username: String,
        subject: String,
        threadTag: ThreadTag?,
        bbcode: String,
        about relevantMessage: RelevantMessage
    ) async throws {
        let threadTagID: String = await threadTag?.onOwnContext { $0.threadTagID } ?? "0"
        var parameters: Dictionary<String, Any> = [
            "touser": username,
            "title": subject.replacingSmartPunctuation(),
            "iconid": threadTagID,
            "message": bbcode,
            "action": "dosend",
            "savecopy": "yes",
            "submit": "Send Message",
        ]
        switch relevantMessage {
        case .none:
            break
        case .forwarding(let relevant):
            parameters["forward"] = "true"
            let messageID: String = await relevant.onOwnContext { $0.messageID }
            parameters["prevmessageid"] = messageID
        case .replyingTo(let relevant):
            parameters["forward"] = ""
            let messageID: String = await relevant.onOwnContext { $0.messageID }
            parameters["prevmessageid"] = messageID
        }

        _ = try await fetch(method: .post, urlString: "private.php", parameters: parameters)
    }

    public enum RelevantMessage {
        case none
        case forwarding(PrivateMessage)
        case replyingTo(PrivateMessage)
    }

    // MARK: Ignore List
    
    /// - Returns: The promise of a form submittable to `updateIgnoredUsers()`.
    public func listIgnoredUsers() async throws -> IgnoreListForm {
        let (data, response) = try await fetch(method: .get, urlString: "member2.php", parameters: [
            "action": "viewlist",
            "userlist": "ignore",
        ])
        let (document, url) = try parseHTML(data: data, response: response)
        let el = try document.requiredNode(matchingSelector: "form[action = 'member2.php']")
        let form = try Form(el, url: url)
        return try IgnoreListForm(form)
    }
    
    /**
     - Parameter form: An `IgnoreListForm` that originated from a call to `listIgnoredUsers()`.
     - Note: The promise can fail with an `IgnoreListChangeError`, which may be useful to consider separately from the usual network-related errors and `ScrapingError`.
     */
    public func updateIgnoredUsers(
        _ form: IgnoreListForm
    ) async throws {
        let submittable = try form.makeSubmittableForm()
        let parameters = prepareFormEntries(submittable.submit(button: form.submitButton))
        let (data, response) = try await fetch(method: .post, urlString: "member2.php", parameters: parameters)
        let (html, url) = try parseHTML(data: data, response: response)
        switch try IgnoreListChangeScrapeResult(html, url: url) {
        case .success:
            break
        case .failure(let error):
            throw error
        }
    }
    
    /// Attempts to parse the `formkey` string value from a user's profile page (`member.php`)
    /// This page has two formkey elements, one for the buddy list and one for the ignorelist, so we parse using `findIgnoreFormkey`
    /**
     - Parameters:
     - userid: The user we're ignoring's userid
     - action:: Will be `getinfo` while using the profile page (`member.php`) method
     */
    private func getProfilePageIgnoreFormkey(
        userid: String
    ) async throws -> String {
        let (data, response) = try await fetch(method: .get, urlString: "member.php", parameters: [
            "userid": userid,
            "action": "getinfo",
        ])
        let parsed = try parseHTML(data: data, response: response)
        return try findIgnoreFormkey(in: parsed)
    }
    
    /**
     Attempts to add a user to the ignore list using the profile page ignore form.
    
     This allows addition of new ignore list entries without the error caused by a potential preexisting ignore list containing a moderator, so long as this new entry attempt is not themselves a moderator (in which case an error is correct).

     - Parameters:
        - userid: The ignored user's userid
        - action: `addlist` is the action used by the SA profile page (`member.php`) ignore button
        - formkey: Scraped key from profile page (`member.php`) and required for the subsequent member2.php action
        - userlist: Always `ignore` for the ignore list
     */
    public func addUserToIgnoreList(
        userid: String
    ) async throws {
        let formkey = try await getProfilePageIgnoreFormkey(userid: userid)
        let (data, response) = try await fetch(method: .post, urlString: "member2.php", parameters: [
            "userid": userid,
            "action": "addlist",
            "formkey": formkey,
            "userlist": "ignore",
        ])
        let (document, url) = try parseHTML(data: data, response: response)
        switch try IgnoreListChangeScrapeResult(document, url: url) {
        case .success:
            break
        case .failure(let error):
            throw error
        }
    }
    
    /// Attempts to remove a user from the ignore list. This can fail for many reasons, including having a moderator or admin on your ignore list.
    public func removeUserFromIgnoreList(
        username: String
    ) async throws {
        var form = try await listIgnoredUsers()
        guard let i = form.usernames.firstIndex(of: username) else { return }
        form.usernames.remove(at: i)
        try await updateIgnoredUsers(form)
    }
}


/// A (typically network) operation that can be cancelled.
public protocol Cancellable: AnyObject {

    /// Idempotent.
    func cancel()
}

extension Operation: Cancellable {}
extension URLSessionTask: Cancellable {}


/// Where a refused redirect pointed, handed from the URLSession delegate callback back to the request that installed it.
private final class OffsiteRedirect: @unchecked Sendable {
    private let lock = NSLock()
    private var _url: URL?

    var url: URL? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _url
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _url = newValue
        }
    }
}

private typealias ParsedDocument = (document: HTMLDocument, url: URL?)

private func parseHTML(data: Data, response: URLResponse) throws -> ParsedDocument {
    let contentType = (response as? HTTPURLResponse)?.allHeaderFields["Content-Type"] as? String
    let document = HTMLDocument(data: data, contentTypeHeader: contentType)
    try checkServerErrors(document)
    try checkHTTPStatus(response, document: document)
    return (document: document, url: response.url)
}

/**
 Turns an error status on a page that isn't a Forums page (Cloudflare's 52x origin errors, gateway errors, rate limiting, WAF blocks) into a `ServerError` that names the status, instead of letting it surface as a scraping failure.

 Runs after `checkServerErrors` so the Forums' own error pages keep their more specific messages. A page that still has the Forums' `#content` element is left to the scrapers regardless of status, so a Forums page that happens to arrive with an error status behaves exactly as it did before this check existed.
 */
private func checkHTTPStatus(_ response: URLResponse, document: HTMLDocument) throws {
    guard let http = response as? HTTPURLResponse, http.statusCode >= 400,
          document.firstNode(matchingParsedSelector: .cached("#content")) == nil
    else { return }
    throw ServerError.httpStatus(code: http.statusCode, cloudflareRayID: http.value(forHTTPHeaderField: "cf-ray"))
}


private func workAroundAnnoyingImageBBcodeTagNotMatching(in postbody: HTMLElement) {
    for img in postbody.nodes(matchingParsedSelector: .cached("img[src^='http://awful-image']")) {
        if let src = img["src"] {
            let suffix = src.dropFirst("http://".count)
            img["src"] = String(suffix)
        }
    }
}

public enum ServerError: LocalizedError {
    case banned(reason: URL?, help: URL?)
    /// Cloudflare answered with a challenge that wasn't cleared (the user cancelled, or it didn't stick).
    case cloudflareChallenge(url: URL)
    case databaseUnavailable(title: String, message: String)
    /// The Forums redirected the request to another host, which is how they announce downtime. The URL is the status page they sent us to, shown to the user as-is since its contents change with every outage.
    case forumsUnavailable(statusPageURL: URL)
    /// An error status with a page none of the scrapers recognise. The Ray ID is present when Cloudflare served the response, which is what the Forums' staff need to trace it.
    case httpStatus(code: Int, cloudflareRayID: String?)
    case standard(title: String, message: String)

    public var errorDescription: String? {
        switch self {
        case .banned:
            return String(localized: "You've Been Banned", bundle: .module)
        case .cloudflareChallenge:
            return String(localized: "Cloudflare wants to verify your browser before the Forums will respond.", bundle: .module)
        case .databaseUnavailable(title: _, message: let message),
             .standard(title: _, message: let message):
            return message
        case .forumsUnavailable(statusPageURL: let url):
            let host = url.host ?? url.absoluteString
            return String(localized: "The Forums are down right now. They sent us to \(host) instead.", bundle: .module)
        case .httpStatus(code: let code, cloudflareRayID: let rayID):
            let reason = HTTPURLResponse.localizedString(forStatusCode: code)
            var message = String(localized: "The Forums answered with HTTP \(code) (\(reason)).", bundle: .module)
            if let rayID {
                message += " " + String(localized: "Cloudflare Ray ID: \(rayID)", bundle: .module)
            }
            return message
        }
    }

    public var failureReason: String? {
        switch self {
        case .banned:
            String(localized: "Congratulations! Please visit the Something Awful Forums website to learn why you were banned, to contact a mod or admin, to read the rules, or to reactivate your account.")
        case .cloudflareChallenge:
            String(localized: "Complete the verification when it appears, then try again.", bundle: .module)
        case .databaseUnavailable, .forumsUnavailable, .httpStatus, .standard:
            nil
        }
    }
}

private func checkServerErrors(_ document: HTMLDocument) throws {
    if let result = try? DatabaseUnavailableScrapeResult(document, url: nil) {
        throw ServerError.databaseUnavailable(title: result.title, message: result.message)
    } else if let result = try? StandardErrorScrapeResult(document, url: nil) {
        throw ServerError.standard(title: result.title, message: result.message)
    } else if let result = try? BannedScrapeResult(document, url: nil) {
        throw ServerError.banned(reason: result.reason, help: result.help)
    }
}


private func prepareFormEntries(_ submission: SubmittableForm.PreparedSubmission) -> [Dictionary<String, Any>.Element] {
    return submission.entries.map { ($0.name, $0.value ) }
}


private func findMessageText(in parsed: ParsedDocument) throws -> String {
    let form = try Form(parsed.document.requiredNode(matchingSelector: "form[name='vbform']"), url: parsed.url)
    guard let message = form.controls.first(where: { $0.name == "message" }) else {
        throw ScrapingError.missingExpectedElement("textarea[name = 'message']")
    }
    return (message.value as NSString).html_stringByUnescapingHTML
}

private func findIgnoreFormkey(in parsed: ParsedDocument) throws -> String {
    return parsed.document.firstNode(matchingParsedSelector: .cached("input[value='ignore']"))
        .flatMap { $0.parent?.firstNode(matchingParsedSelector: .cached("input[name = 'formkey']")) }
        .map { $0["value"] }
    ?? ""
}

private func sanitizeFilename(_ filename: String) -> String {
    // Remove path traversal attempts and dangerous characters
    var sanitized = filename
        .replacingOccurrences(of: "../", with: "")
        .replacingOccurrences(of: "..\\", with: "")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "\\", with: "_")
        .replacingOccurrences(of: "\0", with: "")

    // Remove leading/trailing dots and spaces which can cause issues on some filesystems
    sanitized = sanitized.trimmingCharacters(in: CharacterSet(charactersIn: ". "))

    // Limit length to reasonable maximum (most filesystems support 255 bytes)
    if sanitized.utf8.count > 255 {
        sanitized = String(sanitized.prefix(255))
    }

    return sanitized
}
