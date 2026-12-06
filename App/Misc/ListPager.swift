//  ListPager.swift
//
//  Copyright 2026 Awful Contributors. CC BY-NC-SA 3.0 US https://github.com/Awful/Awful.app

import ScrollViewDelegateMultiplexer
import UIKit

/// Supplies the pages for a `ListPager` and reacts to its progress.
@MainActor
protocol ListPagerDelegate: AnyObject {
    /// Fetches a page and saves it to the cache that backs the list.
    ///
    /// - Returns: Whether there may be another page after this one.
    func listPager(_ pager: ListPager, fetchPage page: Int) async throws -> Bool

    /// The last page already in the cache, or 0 if nothing is cached.
    func lastCachedPage(for pager: ListPager) -> Int

    func listPagerDidBeginRefreshing(_ pager: ListPager)
    func listPager(_ pager: ListPager, didLoadPage page: Int)
    func listPager(_ pager: ListPager, didFailToLoadPageWithError error: Error)

    /// Called after every load, whether it succeeded or failed.
    func listPagerDidFinishLoading(_ pager: ListPager)
}

/// Loads a collection view's list one page at a time: page 1 on `refresh()`, then the next page each time the user scrolls near the end. A spinner in the section footer shows while a next page loads.
///
/// To adopt it, give the list layout an unpinned supplementary footer (`footerMode = .supplementary`, `pinSectionFooters: false`) and return `dequeueFooter(for:)` from the data source's supplementary view provider. The footer is always part of the layout, even when nothing is loading, so that showing the spinner never changes the layout: a layout change discards every measured cell height and shifts the list under the user.
@MainActor
final class ListPager: NSObject {

    /// How close to the end of the content, in points, the user must scroll before the next page is loaded.
    private static let loadThreshold: CGFloat = 200

    weak var delegate: ListPagerDelegate?

    private let collectionView: UICollectionView
    private let footerRegistration: UICollectionView.SupplementaryRegistration<LoadingFooterView>
    private var hasMorePages = false
    private var latestPage = 0
    private var loadTask: Task<Void, Never>?

    private enum State {
        /// Nothing is loading and the user hasn't started a drag since the last load. Requiring a new drag means momentum left over from one drag starts at most one load (and a failing load can't retry itself in a loop).
        case idle

        /// The user is scrolling and the next page loads once they get near the end.
        case awaitingScrollToEnd

        case loadingNextPage
        case refreshing
    }

    private var state: State = .idle {
        didSet {
            for case let footer as LoadingFooterView in collectionView.visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionFooter) {
                footer.isAnimating = state == .loadingNextPage
            }
        }
    }

    init(collectionView: UICollectionView, multiplexer: ScrollViewDelegateMultiplexer) {
        self.collectionView = collectionView
        footerRegistration = .init(elementKind: UICollectionView.elementKindSectionFooter) { _, _, _ in }
        super.init()

        multiplexer.addDelegate(self)
    }

    func dequeueFooter(for indexPath: IndexPath) -> UICollectionReusableView {
        let footer = collectionView.dequeueConfiguredReusableSupplementary(using: footerRegistration, for: indexPath)
        footer.isAnimating = state == .loadingNextPage
        return footer
    }

    /// Reloads the list from page 1. Does nothing if a refresh is already under way.
    func refresh() {
        guard state != .refreshing else { return }

        state = .refreshing
        delegate?.listPagerDidBeginRefreshing(self)
        load(page: 1)
    }

    /// Lets a list that is showing cached pages carry on from the last of them, instead of from page 1. Fetching page 1 drops every later page from the cache, and so out from under the user.
    func continueFromCachedPages() {
        if latestPage == 0 {
            latestPage = delegate?.lastCachedPage(for: self) ?? 0
        }
        hasMorePages = true
    }

    private func load(page: Int) {
        // Fetching page 1 drops later pages from the cache, so a load finishing out of order would remove rows another load just added. Only the newest load gets to finish.
        loadTask?.cancel()
        loadTask = Task {
            guard let delegate else { return }

            do {
                let hasMorePages = try await delegate.listPager(self, fetchPage: page)
                guard !Task.isCancelled else { return }

                latestPage = page
                self.hasMorePages = hasMorePages
                delegate.listPager(self, didLoadPage: page)
            } catch {
                guard !Task.isCancelled else { return }

                delegate.listPager(self, didFailToLoadPageWithError: error)
            }

            state = .idle
            delegate.listPagerDidFinishLoading(self)
        }
    }

    private func loadNextPageIfNearEnd(offsetY: CGFloat) {
        guard state == .awaitingScrollToEnd else { return }

        let distanceToEnd = collectionView.contentSize.height - (offsetY + collectionView.bounds.height)
        if distanceToEnd < Self.loadThreshold {
            state = .loadingNextPage
            load(page: latestPage + 1)
        }
    }
}

extension ListPager: UICollectionViewDelegate {
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        if state == .idle, hasMorePages {
            state = .awaitingScrollToEnd
        }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // Layout passes and programmatic scrolls (such as pull-to-refresh returning to the top) also end up here, and must not start a load.
        guard scrollView.isTracking || scrollView.isDecelerating else { return }

        loadNextPageIfNearEnd(offsetY: scrollView.contentOffset.y)
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        // Start loading as soon as a fling is known to land near the end, rather than when it gets there.
        loadNextPageIfNearEnd(offsetY: targetContentOffset.pointee.y)
    }
}

/// A section footer that reserves room for a spinner and shows it while `isAnimating`.
private final class LoadingFooterView: UICollectionReusableView {

    private let spinner = NigglyRefreshView()

    var isAnimating = false {
        didSet {
            guard isAnimating != oldValue else { return }

            spinner.isHidden = !isAnimating
            if isAnimating {
                spinner.startAnimating()
            } else {
                spinner.stopAnimating()
            }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)

        spinner.isHidden = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.leadingAnchor.constraint(equalTo: leadingAnchor),
            spinner.trailingAnchor.constraint(equalTo: trailingAnchor),
            spinner.topAnchor.constraint(equalTo: topAnchor),
            spinner.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}
