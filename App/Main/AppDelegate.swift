//  AppDelegate.swift
//
//  Copyright 2016 Awful Contributors. CC BY-NC-SA 3.0 US https://github.com/Awful/Awful.app

import AVFoundation
import AwfulCore
import AwfulSearch
import AwfulSettings
import AwfulTheming
import Combine
import Nuke
import os
import Smilies
import UIKit
import WebKit

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier!, category: "AppDelegate")

final class AppDelegate: UIResponder, UIApplicationDelegate {
    private(set) static var instance: AppDelegate!

    private var accountFeaturesRefresher: AccountFeaturesRefresher?
    private var announcementListRefresher: AnnouncementListRefresher?
    @FoilDefaultStorage(Settings.autoDarkTheme) private var automaticDarkTheme
    private var cancellables: Set<AnyCancellable> = []
    private lazy var cloudflareChallengePresenter = CloudflareChallengePresenter(window: { [weak self] in self?.window })
    @FoilDefaultStorage(Settings.darkMode) private var darkMode
    private lazy var forumsStatusPagePresenter = ForumsStatusPagePresenter(window: { [weak self] in self?.window })
    private var dataStore: DataStore!
    @FoilDefaultStorage(Settings.defaultDarkThemeName) private var defaultDarkTheme
    @FoilDefaultStorage(Settings.defaultLightThemeName) private var defaultLightTheme
    @FoilDefaultStorage(Settings.disableLiquidGlass) private var disableLiquidGlass
    private var inboxRefresher: PrivateMessageInboxRefresher?
    var managedObjectContext: NSManagedObjectContext { return dataStore.mainManagedObjectContext }
    @FoilDefaultStorage(Settings.showAvatars) private var showAvatars
    @FoilDefaultStorage(Settings.enableCustomTitlePostLayout) private var showCustomTitles
    /// Owned by `SceneDelegate`; set here so the existing AppDelegate-side helpers (theming snapshots, login flow, etc.) keep working without each having to walk `connectedScenes`.
    var window: UIWindow?
    
    func application(_ application: UIApplication, willFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        AppDelegate.instance = self

        UserDefaults.standard.register(defaults: Theme.forumSpecificDefaults)
        SettingsMigration.migrate(.standard)

        let appSupport = try! FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let storeURL = appSupport.appendingPathComponent("CachedForumData", isDirectory: true)
        dataStore = DataStore(storeDirectoryURL: storeURL)
        
        DispatchQueue.global(qos: .background).async(execute: removeOldDataStores)
        
        ForumsClient.shared.managedObjectContext = managedObjectContext
        ForumsClient.shared.baseURL = URL(string: "https://forums.somethingawful.com/")!
        ForumsClient.shared.didRemotelyLogOut = { [weak self] in
            self?.logOut()
        }
        ForumsClient.shared.cloudflareChallengeHandler = { [weak self] challenge in
            await self?.cloudflareChallengePresenter.resolve(challenge) ?? false
        }
        ForumsClient.shared.forumsUnavailableHandler = { [weak self] statusPageURL in
            await self?.forumsStatusPagePresenter.present(statusPageURL: statusPageURL) ?? false
        }
#if DEBUG
        // Uncomment to fake Cloudflare challenges until the stand-in sheet is verified (`.always` exercises the give-up path). See FixtureURLProtocol.
        // FixtureURLProtocol.simulatedCloudflareChallenge = .untilVerified
        // Uncomment to fake a Forums outage, as a redirect to the maintenance page or as the Database Unavailable page. See FixtureURLProtocol.
        // FixtureURLProtocol.simulatedForumsOutage = .redirectToStatusPage
#endif

        URLCache.shared = {
            #if targetEnvironment(macCatalyst)
            return URLCache(memoryCapacity: megabytes(5), diskCapacity: megabytes(50), directory: nil)
            #else
            return URLCache(memoryCapacity: megabytes(5), diskCapacity: megabytes(50), diskPath: nil)
            #endif
        }()

        return true
    }

    /// Called by `SceneDelegate` once its window exists. Installs either the logged-in root view controller stack or the login screen as the window's root view controller.
    func installInitialRootViewController(in window: UIWindow) {
        if ForumsClient.shared.isLoggedIn {
            window.rootViewController = rootViewControllerStack.rootViewController
        } else {
            window.rootViewController = loginViewController.enclosingNavigationController
        }
    }
    
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        ignoreSilentSwitchWhenPlayingEmbeddedVideo()
        #if DEBUG
        PostsPerformance.performLaunchSetup()
        #endif

        accountFeaturesRefresher = AccountFeaturesRefresher(client: ForumsClient.shared, minder: RefreshMinder.sharedMinder)
        announcementListRefresher = AnnouncementListRefresher(client: ForumsClient.shared, minder: RefreshMinder.sharedMinder)
        inboxRefresher = PrivateMessageInboxRefresher(client: ForumsClient.shared, minder: RefreshMinder.sharedMinder)
        PostsViewExternalStylesheetLoader.shared.refreshIfNecessary()
        PostsViewExternalStylesheetLoader.platinumIcons.refreshIfNecessary()
        
        do {
            NotificationCenter.default.addObserver(self, selector: #selector(forumSpecificThemeDidChange), name: Theme.themeForForumDidChangeNotification, object: Theme.self)
            NotificationCenter.default.addObserver(self, selector: #selector(preferredContentSizeDidChange), name: UIContentSizeCategory.didChangeNotification, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(archivesTimeframeDidChange), name: ForumsClient.archivesTimeframeDidChange, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(probationNoticeDidUpdate), name: ForumsClient.probationNoticeDidUpdate, object: nil)
        }

        do {
            $automaticDarkTheme
                .dropFirst()
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.automaticallyUpdateDarkModeEnabledIfNecessary() }
                .store(in: &cancellables)

            $darkMode
                .dropFirst()
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.showSnapshotDuringThemeDidChange() }
                .store(in: &cancellables)

            // if darkMode changes,
            // or if defaultDarkTheme changes while in dark mode,
            // or if defaultLightTheme changes while in light mode:
            // snapshot!
            
            let darkDefaultChange = $defaultDarkTheme
                .dropFirst()
                .filter { [weak self] _ in self?.darkMode == true }
            let lightDefaultChange = $defaultLightTheme
                .dropFirst()
                .filter { [weak self] _ in self?.darkMode == false }
            Publishers.Merge(darkDefaultChange, lightDefaultChange)
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.showSnapshotDuringThemeDidChange() }
                .store(in: &cancellables)

            $disableLiquidGlass
                .dropFirst()
                .removeDuplicates()
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.showSnapshotDuringThemeDidChange() }
                .store(in: &cancellables)

            $showCustomTitles
                .dropFirst()
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.setShowAvatarsSetting() }
                .store(in: &cancellables)
        }

        return true
    }

    /// Called by `SceneDelegate`, as UIKit doesn't send `applicationWillResignActive` to an app using the scene lifecycle.
    func sceneWillResignActive() {
        SmilieKeyboardSetIsAwfulAppActive(false)

        updateShortcutItems()
    }

    /// Called by `SceneDelegate`, as UIKit doesn't send `applicationDidBecomeActive` to an app using the scene lifecycle.
    func sceneDidBecomeActive() {
        SmilieKeyboardSetIsAwfulAppActive(true)

        // The system appearance may have changed while the app wasn't paying attention.
        automaticallyUpdateDarkModeEnabledIfNecessary()
    }
    
    func logOut() {
        let cookieJar = HTTPCookieStorage.shared
        // Cloudflare's clearance is tied to this device, not the account; keeping it spares the login screen an immediate re-challenge.
        for cookie in cookieJar.cookies ?? [] where !CloudflareChallenge.isCloudflareCookie(cookie) {
            cookieJar.deleteCookie(cookie)
        }
        UserDefaults.standard.removeSessionObjects()
        // The scene-restoration fallback captured a location in the session we're ending; clearing it keeps the next login from launching into this one's last screen.
        clearFallbackRestorationActivity()
        // A search query ID belongs to the session that made it, so it's dead weight now.
        LastSearchStore.clear()
        Task { await emptyCache() }
        
        let loginVC = LoginViewController.newFromStoryboard()
        loginVC.completionBlock = { [weak self] (login) in
            guard let self = self else { return }
            self.setRootViewController(self.rootViewControllerStack.rootViewController, animated: true, completion: { [weak self] in
                guard let self = self else { return }
                self.rootViewControllerStack.didAppear()
                self.loginViewController = nil
            })
        }
        
        setRootViewController(loginVC.enclosingNavigationController, animated: true) { [weak self] in
            self?._rootViewControllerStack = nil
            self?.urlRouter = nil
        }
    }
    
    func emptyCache() async {
        URLCache.shared.removeAllCachedResponses()
        ImagePipeline.shared.cache.removeAll()

        // Clear WKWebView data (cache, localStorage, etc.) — but NOT cookies, which hold the forums login session.
        let webDataStore = WKWebsiteDataStore.default()
        var dataTypes = WKWebsiteDataStore.allWebsiteDataTypes()
        dataTypes.remove(WKWebsiteDataTypeCookies)
        await webDataStore.removeData(ofTypes: dataTypes, modifiedSince: .distantPast)

        // Clear external stylesheet cache
        PostsViewExternalStylesheetLoader.shared.clearCache()
        PostsViewExternalStylesheetLoader.platinumIcons.clearCache()
    }

    /// Clears all caches *and* deletes the Core Data store (cached forums, threads, posts). Used by the Settings "Clear Cache" button; logout intentionally does not call this.
    func emptyCacheAndResetStore() async {
        await emptyCache()
        OfferedPollToastStore.shared.removeAll()

        // ForumsClient's background MOC retains objects tied to the old persistent store, so cycle its MOC around the reset — otherwise a subsequent save-notification merge tries to reach the deleted store and crashes.
        ForumsClient.shared.managedObjectContext = nil
        dataStore.deleteStoreAndReset()
        ForumsClient.shared.managedObjectContext = managedObjectContext

        // These timestamps live in UserDefaults, so without this they outlive the data they describe and suppress refreshes of a now-empty store.
        RefreshMinder.sharedMinder.forgetEverything()

        // Clearing the cache is what people reach for when a thread looks stuck, and endless scroll (switched on from the page picker, and not in Settings) hides the paging controls, so put paging back.
        UserDefaults.standard.removeObject(forKey: Settings.endlessScrollPosts.key)
    }

    func calculateCacheSize() async -> Int64 {
        let storeDirectoryURL = dataStore.storeDirectoryURL
        return await Task.detached(priority: .utility) {
            var totalSize: Int64 = 0
            let fileManager = FileManager.default

            // Caches directory (includes URLCache, Nuke disk cache, external stylesheet, etc.)
            if let cachesURL = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first {
                totalSize += Self.directorySize(at: cachesURL)
            }

            // WKWebView data is typically stored in Library/WebKit
            if let libraryURL = fileManager.urls(for: .libraryDirectory, in: .userDomainMask).first {
                let webKitDir = libraryURL.appendingPathComponent("WebKit", isDirectory: true)
                totalSize += Self.directorySize(at: webKitDir)
            }

            // Core Data store (cached forums, threads, posts)
            totalSize += Self.directorySize(at: storeDirectoryURL)

            return totalSize
        }.value
    }

    nonisolated static func directorySize(at url: URL) -> Int64 {
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var size: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard
                let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey]),
                values.isDirectory != true,
                let fileSize = values.fileSize
            else { continue }
            size += Int64(fileSize)
        }
        return size
    }

    /// - parameter restoration: Pass when replaying scene restoration: the route is shown without animation, and any staged payload lets a freshly-constructed `PostsPageViewController` / `MessageViewController` apply its restored scroll position (and hidden-posts count) before its first render. User-initiated navigation leaves this nil so it keeps its animations.
    func open(route: AwfulRoute, restoration: RouteRestoration? = nil) {
        guard let urlRouter else { return }
        if let restoration, let stack = rootViewControllerStackIfLoaded {
            stack.performRestorationReplay {
                urlRouter.route(route, restoration: restoration)
            }
        } else {
            urlRouter.route(route, restoration: restoration)
        }
    }
    
    private func updateShortcutItems() {
        guard urlRouter != nil else {
            UIApplication.shared.shortcutItems = []
            return
        }
        
        var shortcutItems: [UIApplicationShortcutItem] = []
        
        // Add a shortcut to quick-open to bookmarks.
        // For whatever reason, the first shortcut item is the one closest to the bottom.
        let bookmarksImage = UIApplicationShortcutIcon(templateImageName: "bookmarks")
        shortcutItems.append(UIApplicationShortcutItem(type: "awful://bookmarks", localizedTitle: "Bookmarks", localizedSubtitle: nil, icon: bookmarksImage, userInfo: nil))
        
        // Add a shortcut for favorited forums, in the order they appear in the list.
        let fetchRequest = ForumMetadata.makeFetchRequest()
        // Skip favorites the site no longer lists: their shortcut would deep-link nowhere, and they'd eat one of the three slots below.
        fetchRequest.predicate = NSPredicate(
            format: "favorite = YES AND %K >= 0", #keyPath(ForumMetadata.forum.index))
        fetchRequest.sortDescriptors = [NSSortDescriptor(key: "favoriteIndex", ascending: true)]
        fetchRequest.fetchLimit = 3
        let favourites: [ForumMetadata]
        do {
            favourites = try managedObjectContext.fetch(fetchRequest)
        } catch {
            logger.warning("favorites fetch failed: \(error)")
            return
        }
        let favouritesIcon = UIApplicationShortcutIcon(templateImageName: "star-off")
        for metadata in favourites.lazy.reversed() {
            let urlString = "awful://forums/\(metadata.forum.forumID)"
            // I wish we could get the forum's alt-text sanely somehow :(
            shortcutItems.append(UIApplicationShortcutItem(type: urlString, localizedTitle: metadata.forum.name ?? "", localizedSubtitle: nil, icon: favouritesIcon, userInfo: nil))
        }
        
        UIApplication.shared.shortcutItems = shortcutItems
    }
    
    private var _rootViewControllerStack: RootViewControllerStack?
    var rootViewControllerStackIfLoaded: RootViewControllerStack? { _rootViewControllerStack }
    private var urlRouter: AwfulURLRouter?
    private var rootViewControllerStack: RootViewControllerStack {
        if let stack = _rootViewControllerStack { return stack }
        let stack = RootViewControllerStack(managedObjectContext: managedObjectContext)
        urlRouter = AwfulURLRouter(rootViewController: stack.rootViewController, managedObjectContext: managedObjectContext)
        stack.userInterfaceStyleDidChange = { [weak self] in self?.automaticallyUpdateDarkModeEnabledIfNecessary() }
        _rootViewControllerStack = stack
        return stack
    }
    
    private lazy var loginViewController: LoginViewController! = {
        let loginVC = LoginViewController.newFromStoryboard()
        loginVC.completionBlock = { [weak self] (login) in
            guard let self = self else { return }
            self.setRootViewController(self.rootViewControllerStack.rootViewController, animated: true, completion: { [weak self] in
                guard let self = self else { return }
                self.rootViewControllerStack.didAppear()
                self.loginViewController = nil
            })
        }
        return loginVC
    }()
}

extension AppDelegate {
    func setRootViewController(_ rootViewController: UIViewController, animated: Bool, completion: (() -> Void)?) {
        guard let window = window else { return }
        UIView.transition(with: window, duration: animated ? 0.3 : 0, options: .transitionCrossDissolve, animations: { 
            window.rootViewController = rootViewController
            }) { (completed) in
                completion?()
        }
    }
    
    func themeDidChange() {
        guard let window = window else { return }

        window.tintColor = Theme.defaultTheme()["tintColor"]

        if let root = window.rootViewController {
            for vc in root.subtree {
                if vc.isViewLoaded, let themeable = vc as? Themeable {
                    themeable.themeDidChange()
                }
            }
        }
    }
    
    @objc private func forumSpecificThemeDidChange(_ notification: Notification) {
        showSnapshotDuringThemeDidChange()
    }

    @objc private func archivesTimeframeDidChange(_ notification: Notification) {
        // The archived timeframe changed, so every forum's cached threads are now for the wrong period. Forget them all so each reloads on next view (the visible list reloads itself).
        RefreshMinder.sharedMinder.forgetAllForums(in: managedObjectContext)
    }

    @objc private func probationNoticeDidUpdate(_ notification: Notification) {
        ProbationNoticeStore.record(ForumsClient.shared.probationNotice)
    }

    private func showSnapshotDuringThemeDidChange() {
        if let window = window, let snapshot = window.snapshotView(afterScreenUpdates: false) {
            window.addSubview(snapshot)
            themeDidChange()
            
            UIView.transition(from: snapshot, to: window, duration: 0.2, options: [.transitionCrossDissolve, .showHideTransitionViews], completion: { completed in
                snapshot.removeFromSuperview()
            })
        } else {
            themeDidChange()
        }
    }
    
    private func setShowAvatarsSetting() {
        if showCustomTitles {
            showAvatars = true
        }
    }

    func automaticallyUpdateDarkModeEnabledIfNecessary() {
        guard automaticDarkTheme else { return }

        let shouldDarkModeBeEnabled = window?.traitCollection.userInterfaceStyle == .dark
        if shouldDarkModeBeEnabled != darkMode {
            darkMode.toggle()
        }
    }
    
    @objc func preferredContentSizeDidChange(_ notification: Notification) {
        themeDidChange()
    }

    func showPromptIfLoginCookieExpiresSoon() {
        guard
            let expiryDate = ForumsClient.shared.loginCookieExpiryDate,
            expiryDate.timeIntervalSinceNow < loginCookieExpiringSoonThreshold
            else { return }
        let lastPromptDate = UserDefaults.standard.object(forKey: loginCookieLastExpiryPromptDateKey) as? Date ?? .distantFuture
        guard lastPromptDate.timeIntervalSinceNow < -loginCookieExpiryPromptFrequency else { return }
        
        let alert = UIAlertController(
            title: LocalizedString("session-expiry-imminent.title"),
            message: String(format: LocalizedString("session-expiry-imminent.message"), DateFormatter.localizedString(from: expiryDate, dateStyle: .short, timeStyle: .none)),
            alertActions: [.default(title: LocalizedString("ok"), handler: {
                UserDefaults.standard.set(Date(), forKey: loginCookieLastExpiryPromptDateKey)
            })]
        )
        window?.rootViewController?.present(alert, animated: true, completion: nil)
    }
}

private func removeOldDataStores() {
    // Obsolete data stores should be cleaned up so we're not wasting space.
    let fm = FileManager.default
    var pendingDeletions: [URL] = []
    
    // The Documents directory is pre-Awful 3.0. It was unsuitable because it was not user-managed data.
    // The Caches directory was used through Awful 3.1. It was unsuitable once user data was stored in addition to cached presentation data.
    // Both stores were under the same filename.
    let documents = try! fm.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    let caches = try! fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    for directory in [documents, caches] {
        guard let enumerator = fm.enumerator(at: directory, includingPropertiesForKeys: nil, options: .skipsSubdirectoryDescendants, errorHandler: { (url, error) -> Bool in
            logger.info("error enumerating \(url.absoluteString)")
            return true
        }) else { continue }
        for url in enumerator {
            // Check for prefix, not equality, as there could be associated files (SQLite indexes or logs) that should also disappear.
            if
                let url = url as? URL,
                url.lastPathComponent.hasPrefix("AwfulData.sqlite")
            {
                pendingDeletions.append(url)
            }
        }
    }

    // The user's avatar (for showing in Settings) and any thread tags not included in the app bundle used to get downloaded to a couple Caches subdirectories. Now Nuke handles everything, so let's clean up the old caches.
    pendingDeletions += [
        caches.appendingPathComponent("Avatars", isDirectory: true),
        caches.appendingPathComponent("Thread Tags", isDirectory: true)]
    
    for url in pendingDeletions {
        do {
            try fm.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // nop
        } catch {
            logger.info("error deleting file at \(url.absoluteString): \(error)")
        }
    }
}

/// Returns the number of bytes in the passed-in number of megabytes.
private func megabytes(_ mb: Int) -> Int {
    return mb * 1024 * 1024
}

private func days(_ days: Int) -> TimeInterval {
    return TimeInterval(days) * 24 * 60 * 60
}

private func ignoreSilentSwitchWhenPlayingEmbeddedVideo() {
    do {
        try AVAudioSession.sharedInstance().setCategory(AVAudioSession.Category.playback, mode: .default)
    } catch {
        logger.debug("error setting audio session category: \(error)")
    }
}

private let loginCookieExpiringSoonThreshold = days(7)
private let loginCookieLastExpiryPromptDateKey = "com.awfulapp.Awful.LastCookieExpiringPromptDate"
private let loginCookieExpiryPromptFrequency = days(2)
