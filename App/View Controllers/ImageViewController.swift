//  ImageViewController.swift
//
//  Copyright 2014 Awful Contributors. CC BY-NC-SA 3.0 US https://github.com/Awful/Awful.app

import AwfulSettings
import AwfulTheming
import FLAnimatedImage
import MRProgress
import os
import ScrollViewDelegateMultiplexer
import UIKit

private let Log = Logger(subsystem: Bundle.main.bundleIdentifier!, category: "ImageViewController")

/// Downloads an image and shows it in a zoomable scroll view.
final class ImageViewController: UIViewController {
    private let imageURL: URL
    private var doneAction: (() -> Void)?
    private var downloadProgress: Progress?
    private var image: DecodedImage?
    private var rootView: RootView { return view as! RootView }

    @FoilDefaultStorage(Settings.imageViewerFullScreen) private var prefersFullScreen

    private static let sheetCornerRadius: CGFloat = 20

    init(imageURL: URL) {
        self.imageURL = imageURL
        super.init(nibName: nil, bundle: nil)

        modalPresentationCapturesStatusBarAppearance = true
        configurePresentation(fullScreen: prefersFullScreen)

        downloadProgress = downloadImage(imageURL, completion: didDownloadImage)
    }

    private func configurePresentation(fullScreen: Bool) {
        modalPresentationStyle = fullScreen ? .fullScreen : .pageSheet
        if !fullScreen, let sheet = sheetPresentationController {
            // Pin the corner radius so the layout's corner clearance is deterministic; there's no public getter for the system radius.
            sheet.preferredCornerRadius = Self.sheetCornerRadius
        }
        if isViewLoaded {
            rootView.isSheetPresentation = !fullScreen
        }
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    fileprivate func didDownloadImage(_ image: DecodedImage) {
        self.image = image
        if isViewLoaded {
            applyImage(image)
        }
    }
    
    fileprivate func applyImage(_ image: DecodedImage) {
        switch image {
        case .animated, .static:
            rootView.image = image
        case let .error(error):
            let alert = UIAlertController(networkError: error, handler: self.dismiss)
            present(alert, animated: true, completion: nil)
        }
    }
    
    fileprivate func dismiss() {
        downloadProgress?.cancel()
        rootView.cancelHideOverlayAfterDelay()
        
        if let action = doneAction {
            action()
        } else {
            self.dismiss(animated: true, completion: nil)
        }
    }
    
    override var prefersStatusBarHidden: Bool {
        image != nil && rootView.overlayHidden
    }
    
    override var preferredStatusBarStyle : UIStatusBarStyle { .lightContent }
    
    @IBAction private func didTapDone() {
        dismiss()
    }
    
    @IBAction private func didTapAction(_ sender: UIButton) {
        rootView.cancelHideOverlayAfterDelay()

        var activityItems: [Any] = [CopyURLActivity.Box(imageURL)]
        if let data = image?.data {
            activityItems.append(data)
        }
        // The Mac share sheet (NSSharingServicePicker) doesn't recognize raw Data as an image, so without a UIImage it offers almost no services. iOS sniffs the Data fine and would list everything twice if given both.
        if ProcessInfo.processInfo.isiOSAppOnMac, let uiImage = image?.uiImage {
            activityItems.append(uiImage)
        }

        let activityViewController = UIActivityViewController(
            activityItems: activityItems,
            applicationActivities: [CopyImageActivity(), CopyURLActivity()])
   
        // Only use our copy buttons
        activityViewController.excludedActivityTypes = [.copyToPasteboard]

        activityViewController.completionWithItemsHandler = { [weak self] activityType, completed, _, _ in
            guard completed, let self else { return }
            switch activityType {
            case CopyImageActivity.activityType:
                MRProgressOverlayView.flashConfirmation(LocalizedString("copy-action.copied-image"), in: self.view, from: self)
            case CopyURLActivity.activityType:
                MRProgressOverlayView.flashConfirmation(LocalizedString("copy-action.copied-url"), in: self.view, from: self)
            default:
                break
            }
        }

        // The Mac reads the anchor when presentation starts, so this has to come before present().
        if let popover = activityViewController.popoverPresentationController {
            popover.sourceView = sender
            popover.sourceRect = sender.bounds
        }
        present(activityViewController, animated: true)
    }

    @objc private func didTapTogglePresentation() {
        rootView.cancelHideOverlayAfterDelay()

        // A presented view controller's modalPresentationStyle can't change in place, so dismiss and immediately re-present the same instance in the new style. Note this must not go through our dismiss() helper, which would cancel the download.
        guard let presenter = presentingViewController else { return }
        prefersFullScreen.toggle()
        let fullScreen = prefersFullScreen
        presenter.dismiss(animated: false) { [self] in
            configurePresentation(fullScreen: fullScreen)
            presenter.present(self, animated: false)
        }
    }

    // MARK: View lifecycle
    
    private class RootView: UIView, UIGestureRecognizerDelegate, UIScrollViewDelegate {
        let scrollView = UIScrollView()
        let imageView = FLAnimatedImageView()
        let statusBarBackground = UIView()
        let doneButton = SlopButton()
        let actionButton = SlopButton()
        let presentationToggleButton = SlopButton()
        var overlayViews: [UIView] { return [statusBarBackground, doneButton, actionButton, presentationToggleButton] }
        var overlayButtons: [UIButton] { return [doneButton, actionButton, presentationToggleButton] }

        /// Whether we're being shown in a sheet (as opposed to full screen), so layout can keep content clear of the sheet's rounded corners.
        var isSheetPresentation = false {
            didSet {
                guard isSheetPresentation != oldValue else { return }
                updatePresentationToggleIcon()
                setNeedsLayout()
            }
        }

        /// Vertical clearance that keeps content out of the sheet's rounded corners.
        static let cornerClearance: CGFloat = ImageViewController.sheetCornerRadius + 4
        var overlayHidden = false
        var hideOverlayTimer: Timer?
        let spinner = UIActivityIndicatorView(style: .large)
        let tap = UITapGestureRecognizer()
        let panToDismiss = UIPanGestureRecognizer()
        var panToDismissAction: (() -> Void)?
        let doubleTap = UITapGestureRecognizer()
        
        private lazy var multiplexer: ScrollViewDelegateMultiplexer = {
            return ScrollViewDelegateMultiplexer(scrollView: scrollView)
        }()
        
        override init(frame: CGRect) {
            super.init(frame: frame)
            
            tap.addTarget(self, action: #selector(didTapImage))
            tap.require(toFail: doubleTap)
            addGestureRecognizer(tap)
            
            panToDismiss.addTarget(self, action: #selector(didPanToDismiss))
            panToDismiss.delegate = self
            addGestureRecognizer(panToDismiss)
            
            backgroundColor = UIColor.black
            
            scrollView.indicatorStyle = .white
            multiplexer.addDelegate(self)
            addSubview(scrollView)
            
            doubleTap.numberOfTapsRequired = 2
            doubleTap.addTarget(self, action: #selector(didDoubleTap))
            scrollView.addGestureRecognizer(doubleTap)
            
            // Many images include transparent regions that are assumed to reveal a vaguely white background.
            imageView.backgroundColor = UIColor.white
            imageView.isOpaque = true
            scrollView.addSubview(imageView)
            
            let overlaidForegroundColor = UIColor.white
            let overlaidBackgroundColor = UIColor.black.withAlphaComponent(0.7)
            let buttonCornerRadius: CGFloat = 8
            
            statusBarBackground.backgroundColor = overlaidBackgroundColor
            addSubview(statusBarBackground)
            
            doneButton.configuration = {
                var config = UIButton.Configuration.plain()
                config.attributedTitle = .init("Done", attributes: .init([
                    .foregroundColor: overlaidForegroundColor,
                    .font: UIFont.preferredFontForTextStyle(.body, weight: .bold),
                ]))
                var background = UIBackgroundConfiguration.clear()
                background.backgroundColor = overlaidBackgroundColor
                background.cornerRadius = buttonCornerRadius
                config.background = background
                config.contentInsets = .init(top: 4, leading: 6, bottom: 4, trailing: 6)
                config.cornerStyle = .fixed
                return config
            }()
            doneButton.horizontalSlop = 10
            doneButton.verticalSlop = 20
            addSubview(doneButton)

            actionButton.configuration = {
                var config = UIButton.Configuration.plain()
                config.contentInsets = .init(top: 5, leading: 7, bottom: 7, trailing: 7)
                config.image = UIImage(named: "share")?.withRenderingMode(.alwaysTemplate)
                var background = UIBackgroundConfiguration.clear()
                background.backgroundColor = overlaidBackgroundColor
                background.cornerRadius = buttonCornerRadius
                config.background = background
                config.cornerStyle = .fixed
                return config
            }()
            actionButton.horizontalSlop = 10
            actionButton.verticalSlop = 20
            actionButton.tintColor = overlaidForegroundColor
            addSubview(actionButton)

            presentationToggleButton.configuration = {
                var config = UIButton.Configuration.plain()
                config.contentInsets = .init(top: 5, leading: 7, bottom: 7, trailing: 7)
                var background = UIBackgroundConfiguration.clear()
                background.backgroundColor = overlaidBackgroundColor
                background.cornerRadius = buttonCornerRadius
                config.background = background
                config.cornerStyle = .fixed
                return config
            }()
            presentationToggleButton.horizontalSlop = 10
            presentationToggleButton.verticalSlop = 20
            presentationToggleButton.tintColor = overlaidForegroundColor
            addSubview(presentationToggleButton)
            updatePresentationToggleIcon()

            spinner.startAnimating()
            addSubview(spinner)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        deinit {
            multiplexer.removeDelegate(self)
        }

        func updatePresentationToggleIcon() {
            let symbolName = isSheetPresentation
                ? "arrow.up.left.and.arrow.down.right"    // tap to go full screen
                : "arrow.down.right.and.arrow.up.left"    // tap to go back to a sheet
            presentationToggleButton.configuration?.image = UIImage(
                systemName: symbolName,
                withConfiguration: UIImage.SymbolConfiguration(textStyle: .body)
            )
            presentationToggleButton.accessibilityLabel = isSheetPresentation
                ? "Enter Full Screen"
                : "Exit Full Screen"
        }
        
        var image: DecodedImage? {
            didSet {
                if let image = image {
                    switch image {
                    case let .animated(animatedImage):
                        imageView.animatedImage = animatedImage
                    case let .static(image: image, data: _):
                        imageView.image = image
                    case .error:
                        imageView.image = nil
                    }
                } else {
                    imageView.image = nil
                }
                
                if image != nil {
                    actionButton.isEnabled = true
                    actionButton.isHidden = false
                    
                    hideOverlayAfterDelay()
                }
                
                spinner.stopAnimating()
                
                setNeedsLayout()
            }
        }
        
        /// The scroll view size we last computed the fit scale for; nil until the first layout with an image.
        private var configuredSize: CGSize?
        fileprivate var didConfigureScrollView: Bool { configuredSize != nil }

        override func layoutSubviews() {
            if isSheetPresentation {
                // Keep the image out of the sheet's rounded corners. Vertical clearance alone is enough: the corner curves only intrude within the corner radius of the top and bottom edges, so content that stays clear vertically can't intersect them at any width.
                var insets = safeAreaInsets
                insets.top = max(insets.top, Self.cornerClearance)
                insets.bottom = max(insets.bottom, Self.cornerClearance)
                scrollView.frame = bounds.inset(by: insets)
            } else {
                scrollView.frame = bounds
            }

            let scrollViewSize = scrollView.bounds.size
            if scrollViewSize.width > 0, scrollViewSize.height > 0,
               let imageSize = image?.size,
               configuredSize != scrollViewSize
            {
                // Setting the zoom scale below notifies scrollViewDidZoom, which hides the overlay unless it sees an unconfigured scroll view, so stay "unconfigured" until we're done.
                configuredSize = nil

                // Zooming applies a scale transform to the image view, and setting a frame under a non-identity transform corrupts the bounds, so clear any zoom first. The image re-fits whenever the size changes (rotation, sheet/full-screen switch).
                scrollView.minimumZoomScale = 1
                scrollView.maximumZoomScale = 1
                scrollView.zoomScale = 1

                scrollView.contentSize = imageSize
                // FLAnimatedImageView.sizeToFit() sometimes doesn't change the size?
                imageView.frame = CGRect(origin: CGPoint.zero, size: imageSize)

                let fitsOnScreenZoomScale = min(scrollViewSize.width / imageSize.width, scrollViewSize.height / imageSize.height, 1)
                scrollView.minimumZoomScale = fitsOnScreenZoomScale
                scrollView.maximumZoomScale = 25 * fitsOnScreenZoomScale
                scrollView.zoomScale = fitsOnScreenZoomScale

                configuredSize = scrollViewSize
            }

            centerImageInScrollView()

            spinner.center = CGPoint(x: bounds.midX, y: bounds.midY)

            layoutOverlay()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            setNeedsLayout()
        }
        
        private func layoutOverlay() {
            if isSheetPresentation {
                // The sheet never underlaps the status bar, so there's nothing for the background strip to do.
                statusBarBackground.isHidden = true
                statusBarBackground.frame = .zero
            } else {
                statusBarBackground.isHidden = false
                statusBarBackground.frame = CGRect(x: 0, y: 0, width: bounds.width, height: safeAreaInsets.top)
            }

            let leadingX = max(10, safeAreaInsets.left + 10)
            let trailingX = bounds.maxX - max(10, safeAreaInsets.right + 10)

            doneButton.sizeToFit()
            let doneButtonSize = doneButton.bounds.size
            let doneButtonY = isSheetPresentation
                ? Self.cornerClearance
                : statusBarBackground.frame.maxY + 20
            doneButton.frame = CGRect(origin: CGPoint(x: leadingX, y: doneButtonY), size: doneButtonSize)

            let bottomInset = isSheetPresentation
                ? max(safeAreaInsets.bottom, Self.cornerClearance)
                : max(20, safeAreaInsets.bottom + 8)

            actionButton.sizeToFit()
            let actionButtonSize = actionButton.bounds.size
            actionButton.frame = CGRect(origin: CGPoint(
                x: trailingX - actionButtonSize.width,
                y: bounds.maxY - bottomInset - actionButtonSize.height),
                size: actionButtonSize)

            presentationToggleButton.sizeToFit()
            let toggleButtonSize = presentationToggleButton.bounds.size
            presentationToggleButton.frame = CGRect(origin: CGPoint(
                x: leadingX,
                y: bounds.maxY - bottomInset - toggleButtonSize.height),
                size: toggleButtonSize)
        }
        
        func centerImageInScrollView() {
            // Thanks for the idea to use contentInset! http://petersteinberger.com/blog/2013/how-to-center-uiscrollview/
            let contentSize = scrollView.contentSize
            let scrollViewSize = scrollView.bounds.size

            var horizontal: CGFloat = 0
            if contentSize.width < scrollViewSize.width {
                horizontal = (scrollViewSize.width - contentSize.width) / 2
            }

            var vertical: CGFloat = 0
            if contentSize.height < scrollViewSize.height {
                vertical = (scrollViewSize.height - contentSize.height) / 2
            }

            scrollView.contentInset = UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
        }
        
        func setOverlayHidden(_ hidden: Bool, animated: Bool) {
            overlayHidden = hidden
            
            for button in overlayButtons {
                button.isEnabled = !hidden
            }
            
            cancelHideOverlayAfterDelay()
            
            let duration = animated ? 0.3 : 0
            UIView.animate(withDuration: duration, delay: 0, usingSpringWithDamping: 1, initialSpringVelocity: 0, options: .beginFromCurrentState, animations: {
                UIView.performWithoutAnimation {
                    self.layoutOverlay()
                }
                
                for view in self.overlayViews {
                    view.alpha = hidden ? 0 : 1
                }
                
                self.nearestViewController?.setNeedsStatusBarAppearanceUpdate()

                })
        }
        
        func hideOverlayAfterDelay() {
            if hideOverlayTimer == nil {
                hideOverlayTimer = Timer.scheduledTimer(timeInterval: 3, target: self, selector: #selector(RootView.hideOverlayTimerDidFire(_:)), userInfo: nil, repeats: false)
            }
        }
        
        @objc fileprivate func hideOverlayTimerDidFire(_ timer: Timer) {
            setOverlayHidden(true, animated: true)
        }
        
        func cancelHideOverlayAfterDelay() {
            hideOverlayTimer?.invalidate()
            hideOverlayTimer = nil
        }
        
        // MARK: Gesture recognizers
        
        @IBAction @objc fileprivate func didTapImage(_ sender: UITapGestureRecognizer) {
            if sender.state == .ended {
                setOverlayHidden(!overlayHidden, animated: true)
            }
        }
        
        fileprivate var panStart: TimeInterval = 0
        
        @IBAction @objc fileprivate func didPanToDismiss(_ sender: UIPanGestureRecognizer) {
            switch sender.state {
            case .began:
                panStart = CACurrentMediaTime()

            case .changed:
                let velocity = sender.velocity(in: self)
                if velocity.y < 0 || abs(velocity.x) > abs(velocity.y) {
                    sender.isEnabled = false
                    sender.isEnabled = true
                }
                
            case .ended:
                let translation = sender.translation(in: self)
                if abs(translation.x) < 30 {
                    if translation.y > 60 {
                        if CACurrentMediaTime() - panStart < 0.5 {
                            panToDismissAction?()
                        }
                    }
                }
                
            default:
                break
            }
        }
        
        @IBAction @objc fileprivate func didDoubleTap(_ sender: UITapGestureRecognizer) {
            cancelHideOverlayAfterDelay()
            
            if scrollView.zoomScale == scrollView.minimumZoomScale {
                let midpoint = sender.location(in: scrollView)
                let halfSize = CGSize(width: scrollView.contentSize.width / 2, height: scrollView.contentSize.height / 2)
                let quarterImageCenteredAtMidpoint = CGRect(origin: midpoint, size: .zero).insetBy(dx: -halfSize.width / 2, dy: -halfSize.height / 2)
                scrollView.zoom(to: quarterImageCenteredAtMidpoint, animated: true)
            } else {
                scrollView.setZoomScale(1, animated: true)
            }
        }
        
        // MARK: UIGestureRecognizerDelegate
        
        @objc fileprivate func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer == panToDismiss {
                return otherGestureRecognizer is UIPanGestureRecognizer
            }
            
            return false
        }
        
        // MARK: UIScrollViewDelegate
        
        @objc func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            return imageView
        }
        
        @objc func scrollViewDidZoom(_ scrollView: UIScrollView) {
            centerImageInScrollView()
            
            // Setting the scroll view zoom scale can trigger a didZoom delegate call, which can cause us to hide the overlay almost immediately after becoming visible. So check for a completed scroll view configuration too.
            if !overlayHidden && didConfigureScrollView {
                setOverlayHidden(true, animated: true)
            }
        }
    }
    
    override func loadView() {
        view = RootView()

        rootView.isSheetPresentation = modalPresentationStyle != .fullScreen

        rootView.doneButton.addTarget(self, action: #selector(didTapDone), for: .touchUpInside)
        rootView.actionButton.addTarget(self, action: #selector(didTapAction), for: .touchUpInside)
        rootView.presentationToggleButton.addTarget(self, action: #selector(didTapTogglePresentation), for: .touchUpInside)

        rootView.panToDismissAction = { [weak self] in self?.dismiss(); return }
    }
    
    override func viewDidLoad() {
        super.viewDidLoad()
        
        if let image = self.image {
            applyImage(image)
        } else {
            rootView.spinner.startAnimating()
        }
    }
    
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        
        if image != nil {
            rootView.hideOverlayAfterDelay()
        }
    }
}

private enum DecodedImage {
    case animated(FLAnimatedImage)
    case `static`(image: UIImage, data: Data)
    case error(Error)
    
    var data: Data? {
        switch self {
        case let .animated(animatedImage): return animatedImage.data
        case let .static(_, data: data): return data
        case .error: return nil
        }
    }
    
    var size: CGSize? {
        switch self {
        case let .animated(animatedImage): return animatedImage.size
        case let .static(image: image, _): return image.size
        case .error: return nil
        }
    }

    /// A still image: the poster frame for an animated image.
    var uiImage: UIImage? {
        switch self {
        case let .animated(animatedImage): return animatedImage.posterImage
        case let .static(image: image, _): return image
        case .error: return nil
        }
    }
}

private func decodeImage(
    url: URL,
    data: Data,
    progress: Progress,
    done: (DecodedImage) -> Void
) {
    if let animatedImage = FLAnimatedImage(animatedGIFData: data) {
        progress.completedUnitCount += 1
        
        return done(.animated(animatedImage))
    }
    
    if let image = UIImage(data: data) {
        // Force decoding in the background.
        
        UIGraphicsBeginImageContextWithOptions(image.size, false, 1)
        
        image.draw(in: CGRect(origin: CGPoint.zero, size: image.size))
        
        if progress.isCancelled {
            UIGraphicsEndImageContext()
            
            let error = NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError, userInfo: nil)
            return done(.error(error))
        }
        
        let decodedImage = UIGraphicsGetImageFromCurrentImageContext()!
        
        UIGraphicsEndImageContext()
        
        progress.completedUnitCount += 1
        
        return done(.static(image: decodedImage, data: data))
    }
    
    let error = NSError(
        domain: URLError.errorDomain,
        code: NSURLErrorBadServerResponse,
        userInfo: [
            NSLocalizedDescriptionKey: "Request failed (no image data)",
            NSURLErrorFailingURLErrorKey: url,
        ]
    )
    return done(.error(error))
}

/// Downloads and decodes the image at the URL. Completion is called on the main thread.
private func downloadImage(_ url: URL, completion: @escaping (DecodedImage) -> Void) -> Progress {
    let done: (DecodedImage) -> Void = { image in
        DispatchQueue.main.async {
            completion(image)
        }
    }
    
    let progress = Progress(totalUnitCount: 2)
    
    var request = URLRequest(url: url)
    request.addValue("image/*", forHTTPHeaderField: "Accept")
    
    // Handle special case of attachment which may be already cached and may require login
    if url.scheme == AttachmentSchemeHandler.scheme {
        let task = Task {
            let attachment: AttachmentSchemeHandler.CachedAttachment
            do {
                attachment = try await AttachmentSchemeHandler.attachment(url: url)
            } catch {
                return done(.error(error))
            }
            progress.completedUnitCount += 1
            
            DispatchQueue.global(qos: DispatchQoS.QoSClass.default).async {
                decodeImage(url: url, data: attachment.data, progress: progress, done: done)
            }
        }
    
        progress.cancellationHandler = { task.cancel() }
        return progress
    }
    
    let task = URLSession.shared.dataTask(with: request, completionHandler: { (data: Data?, response: URLResponse?, error: Error?) in
        progress.completedUnitCount += 1
        
        if let error = error {
            return done(.error(error))
        }
        
        if let response = response as? HTTPURLResponse {
            if !(200...299).contains(response.statusCode) {
                let error = NSError(
                    domain: URLError.errorDomain,
                    code: NSURLErrorBadServerResponse,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Request failed (\(response.statusCode))",
                        NSURLErrorFailingURLErrorKey: url,
                    ]
                )
                return done(.error(error))
            }
        }
        
        if let data = data {
            DispatchQueue.global(qos: DispatchQoS.QoSClass.default).async {
                decodeImage(url: url, data: data, progress: progress, done: done)
            }
        } else {
            fatalError("No data and no error in data task callback")
        }
    })
    task.resume()
    
    progress.cancellationHandler = { task.cancel() }
    return progress
}
