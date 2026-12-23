import SwiftUI

#if os(iOS)
import UIKit

/// "Scorrimento verticale": pages stacked continuously at full width like a webtoon,
/// backed by a native `UICollectionView` with cell reuse and `UICollectionViewDataSourcePrefetching`.
///
/// Why UIKit instead of SwiftUI `ScrollView + LazyVStack`:
/// - Mutating per-page aspect ratios in SwiftUI `@State` invalidated the whole stack mid-scroll
///   (especially noticeable with Auto-Crop enabled, where every cropped page changes aspect ratio).
/// - `UICollectionView` reuses a handful of `UIImageView` cells, reads `PageImageCache.readyImages`
///   synchronously on first frame (no spinner flash), and prefetches in the scroll direction
///   without cancelling in-flight work on every page boundary.
struct ReaderVerticalScrollView: UIViewRepresentable {
    let provider: ComicPageProvider
    let pageCache: PageImageCache?
    let options: (Int) -> PageImageCache.ProcessingOptions
    @Binding var currentPage: Int
    let onToggleControls: () -> Void
    let onReachedEnd: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UICollectionView {
        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .vertical
        layout.minimumLineSpacing = 0
        layout.minimumInteritemSpacing = 0
        layout.sectionInset = .zero

        let collectionView = VerticalCollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.backgroundColor = .clear
        collectionView.showsVerticalScrollIndicator = false
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.alwaysBounceVertical = true
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.isPrefetchingEnabled = true
        collectionView.accessibilityIdentifier = "reader.verticalScroll"

        collectionView.register(VerticalPageCell.self, forCellWithReuseIdentifier: VerticalPageCell.reuseID)
        collectionView.register(VerticalEndCell.self, forCellWithReuseIdentifier: VerticalEndCell.reuseID)

        let coordinator = context.coordinator
        collectionView.dataSource = coordinator
        collectionView.delegate = coordinator
        collectionView.prefetchDataSource = coordinator
        collectionView.onLayoutWidthChanged = { [weak coordinator] in
            coordinator?.ensureInitialPositionIfNeeded()
        }
        coordinator.collectionView = collectionView
        coordinator.lastOptionsSignature = options(0)

        let tap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = coordinator
        collectionView.addGestureRecognizer(tap)

        return collectionView
    }

    func updateUIView(_ collectionView: UICollectionView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self

        let currentSignature = options(0)
        if coordinator.lastOptionsSignature != currentSignature {
            coordinator.lastOptionsSignature = currentSignature
            coordinator.handleOptionsChanged()
        }

        if coordinator.isPositioned,
           currentPage != coordinator.reportedPage,
           currentPage >= 0,
           currentPage < provider.pageCount {
            coordinator.scrollToPage(currentPage, animated: false)
        }
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject,
        UICollectionViewDataSource,
        UICollectionViewDelegateFlowLayout,
        UICollectionViewDataSourcePrefetching,
        UIGestureRecognizerDelegate {

        var parent: ReaderVerticalScrollView
        weak var collectionView: UICollectionView?
        var lastOptionsSignature: PageImageCache.ProcessingOptions?

        /// Cached width / height ratio per page, updated without touching SwiftUI state.
        private var aspects: [Int: CGFloat] = [:]
        /// Tracks active prefetch tasks started by UIKit prefetching.
        private var prefetchTasks: [Int: Task<Void, Never>] = [:]
        private var lastBoundsWidth: CGFloat = 0
        var isPositioned = false
        var reportedPage: Int = 0
        private var isProgrammaticScroll = false

        init(parent: ReaderVerticalScrollView) {
            self.parent = parent
            self.reportedPage = parent.currentPage
        }

        deinit {
            for (_, task) in prefetchTasks { task.cancel() }
        }

        private var pageCount: Int { parent.provider.pageCount }

        // MARK: - Initial & External Positioning

        func ensureInitialPositionIfNeeded() {
            guard !isPositioned, let collectionView, collectionView.bounds.width > 0 else { return }
            isPositioned = true
            let target = min(max(parent.currentPage, 0), max(pageCount - 1, 0))
            reportedPage = target
            if target > 0 {
                scrollToPage(target, animated: false)
            }
        }

        func scrollToPage(_ page: Int, animated: Bool) {
            guard let collectionView, page >= 0, page < pageCount else { return }
            isProgrammaticScroll = true
            reportedPage = page
            let indexPath = IndexPath(item: page, section: 0)
            collectionView.scrollToItem(at: indexPath, at: .top, animated: animated)
            DispatchQueue.main.async { [weak self] in
                self?.isProgrammaticScroll = false
            }
        }

        func handleOptionsChanged() {
            for (_, task) in prefetchTasks { task.cancel() }
            prefetchTasks.removeAll()
            aspects.removeAll()
            guard let collectionView else { return }
            let anchor = reportedPage
            UIView.performWithoutAnimation {
                collectionView.reloadData()
                collectionView.layoutIfNeeded()
                if anchor >= 0, anchor < pageCount {
                    collectionView.scrollToItem(at: IndexPath(item: anchor, section: 0), at: .top, animated: false)
                }
            }
        }

        // MARK: - Tap Gesture

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended else { return }
            parent.onToggleControls()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            // Let the "Fine del fumetto" button receive taps without toggling controls.
            if touch.view is UIControl { return false }
            return true
        }

        // MARK: - DataSource

        func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
            pageCount + 1
        }

        func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
            ensureInitialPositionIfNeeded()
            let index = indexPath.item
            if index == pageCount {
                guard let cell = collectionView.dequeueReusableCell(
                    withReuseIdentifier: VerticalEndCell.reuseID,
                    for: indexPath
                ) as? VerticalEndCell else {
                    return UICollectionViewCell()
                }
                cell.onTap = { [weak self] in self?.parent.onReachedEnd() }
                return cell
            }

            guard let cell = collectionView.dequeueReusableCell(
                withReuseIdentifier: VerticalPageCell.reuseID,
                for: indexPath
            ) as? VerticalPageCell else {
                return UICollectionViewCell()
            }

            let opts = parent.options(index)
            cell.configure(
                index: index,
                pageCount: pageCount,
                provider: parent.provider,
                pageCache: parent.pageCache,
                options: opts
            ) { [weak self] loadedIndex, size in
                self?.recordAspectIfNeeded(for: loadedIndex, imageSize: size)
            }
            return cell
        }

        // MARK: - Layout & Jump-Free Aspect Updates

        func collectionView(
            _ collectionView: UICollectionView,
            layout collectionViewLayout: UICollectionViewLayout,
            sizeForItemAt indexPath: IndexPath
        ) -> CGSize {
            let width = collectionView.bounds.width
            guard width > 0 else { return CGSize(width: 320, height: 480) }
            if lastBoundsWidth != width {
                lastBoundsWidth = width
            }
            if indexPath.item == pageCount {
                return CGSize(width: width, height: 260)
            }
            let aspect = aspects[indexPath.item] ?? (2.0 / 3.0)
            let height = max((width / max(aspect, 0.1)).rounded(), 120)
            return CGSize(width: width, height: height)
        }

        private func recordAspectIfNeeded(for index: Int, imageSize: CGSize) {
            guard imageSize.height > 0, imageSize.width > 0 else { return }
            let newAspect = imageSize.width / imageSize.height
            let previousAspect = aspects[index] ?? (2.0 / 3.0)
            guard abs(newAspect - previousAspect) > 0.008 else { return }

            guard let collectionView, collectionView.bounds.width > 0 else {
                aspects[index] = newAspect
                return
            }

            let width = collectionView.bounds.width
            let oldHeight = max((width / max(previousAspect, 0.1)).rounded(), 120)
            let newHeight = max((width / max(newAspect, 0.1)).rounded(), 120)
            let deltaY = newHeight - oldHeight
            aspects[index] = newAspect

            guard abs(deltaY) >= 1 else { return }

            // If this cell sits above the top of the viewport, compensate `contentOffset.y`
            // so the currently read page stays pinned under the user's eyes.
            let indexPath = IndexPath(item: index, section: 0)
            let isAboveViewport: Bool
            if let attrs = collectionView.layoutAttributesForItem(at: indexPath) {
                isAboveViewport = attrs.frame.maxY <= collectionView.contentOffset.y + 1
            } else {
                isAboveViewport = index < reportedPage
            }

            UIView.performWithoutAnimation {
                collectionView.collectionViewLayout.invalidateLayout()
                if isAboveViewport {
                    var offset = collectionView.contentOffset
                    offset.y = max(0, offset.y + deltaY)
                    collectionView.contentOffset = offset
                }
            }
        }

        // MARK: - Native Prefetching

        func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
            guard let pageCache = parent.pageCache else { return }
            for indexPath in indexPaths {
                let index = indexPath.item
                guard index >= 0, index < pageCount, prefetchTasks[index] == nil else { continue }
                let opts = parent.options(index)
                if pageCache.readyImages.image(at: index, options: opts) != nil { continue }
                prefetchTasks[index] = Task(priority: .utility) { [weak self] in
                    await pageCache.prefetchPage(index, options: opts)
                    await MainActor.run {
                        self?.prefetchTasks.removeValue(forKey: index)
                    }
                }
            }
        }

        func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
            guard let pageCache = parent.pageCache else { return }
            for indexPath in indexPaths {
                let index = indexPath.item
                if let task = prefetchTasks.removeValue(forKey: index) {
                    task.cancel()
                }
                Task(priority: .utility) {
                    await pageCache.cancelInFlight(index)
                }
            }
        }

        // MARK: - Scroll Progress Tracking

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            ensureInitialPositionIfNeeded()
            guard isPositioned, !isProgrammaticScroll, let collectionView else { return }
            let probePoint = CGPoint(x: collectionView.bounds.midX, y: collectionView.contentOffset.y + 24)
            guard let indexPath = collectionView.indexPathForItem(at: probePoint),
                  indexPath.item < pageCount,
                  indexPath.item != reportedPage else {
                return
            }
            let newPage = indexPath.item
            reportedPage = newPage
            DispatchQueue.main.async { [weak self] in
                guard let self, self.parent.currentPage != newPage else { return }
                self.parent.currentPage = newPage
            }
        }
    }
}

private final class VerticalCollectionView: UICollectionView {
    var onLayoutWidthChanged: (() -> Void)?
    private var previousWidth: CGFloat = 0

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.width > 0, abs(bounds.width - previousWidth) > 0.5 {
            previousWidth = bounds.width
            collectionViewLayout.invalidateLayout()
            onLayoutWidthChanged?()
        }
    }
}

// MARK: - Page Cell

private final class VerticalPageCell: UICollectionViewCell {
    static let reuseID = "VerticalPageCell"

    private let imageView: UIImageView = {
        let view = UIImageView()
        view.contentMode = .scaleAspectFit
        view.clipsToBounds = true
        view.backgroundColor = .clear
        return view
    }()

    private let spinner: UIActivityIndicatorView = {
        let indicator = UIActivityIndicatorView(style: .medium)
        indicator.color = .white
        indicator.hidesWhenStopped = true
        return indicator
    }()

    private var loadTask: Task<Void, Never>?
    private var displayedIndex: Int = -1

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .clear
        contentView.addSubview(imageView)
        contentView.addSubview(spinner)
        isAccessibilityElement = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.frame = contentView.bounds
        spinner.center = CGPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        loadTask?.cancel()
        loadTask = nil
        displayedIndex = -1
        imageView.image = nil
        spinner.stopAnimating()
    }

    func configure(
        index: Int,
        pageCount: Int,
        provider: ComicPageProvider,
        pageCache: PageImageCache?,
        options: PageImageCache.ProcessingOptions,
        onImageLoaded: @escaping (Int, CGSize) -> Void
    ) {
        loadTask?.cancel()
        loadTask = nil
        displayedIndex = index
        accessibilityLabel = "Pagina \(index + 1) di \(pageCount)"

        // Synchronous fast path: prefetched pages draw on the very first frame without flashing.
        if let ready = pageCache?.readyImages.image(at: index, options: options) {
            imageView.image = ready
            spinner.stopAnimating()
            onImageLoaded(index, ready.size)
            return
        }

        imageView.image = nil
        spinner.startAnimating()

        loadTask = Task { [weak self] in
            let loaded: UIImage?
            if let pageCache {
                loaded = await pageCache.image(at: index, options: options)
            } else {
                loaded = await Task.detached(priority: .userInitiated) {
                    try? provider.image(atPage: index)
                }.value
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.displayedIndex == index else { return }
                self.spinner.stopAnimating()
                if let loaded {
                    self.imageView.image = loaded
                    onImageLoaded(index, loaded.size)
                }
            }
        }
    }
}

// MARK: - End-of-Comic Cell

private final class VerticalEndCell: UICollectionViewCell {
    static let reuseID = "VerticalEndCell"
    var onTap: (() -> Void)?

    private let button: UIButton = {
        var config = UIButton.Configuration.bordered()
        config.title = NSLocalizedString("Fine del fumetto", comment: "End of comic button")
        config.image = UIImage(systemName: "checkmark.circle")
        config.imagePadding = 8
        config.cornerStyle = .capsule
        config.baseForegroundColor = .white
        config.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 20, bottom: 12, trailing: 20)
        let btn = UIButton(configuration: config)
        btn.translatesAutoresizingMaskIntoConstraints = false
        return btn
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .clear
        contentView.addSubview(button)
        button.addTarget(self, action: #selector(didTap), for: .touchUpInside)
        NSLayoutConstraint.activate([
            button.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            button.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 48)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func didTap() {
        onTap?()
    }
}
#endif
