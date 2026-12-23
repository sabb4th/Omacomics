import CoreGraphics
import Foundation
import ImageIO
#if os(iOS) || os(tvOS)
import os
#endif
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Cache of already-processed page images (crop, upscaling, tint), with prefetch around
/// an index.
///
/// It exists to solve a specific problem with the pager: without a cache, every page
/// change recreates the view and re-decodes from disk (a spinner on every page), because
/// `provider.image(atPage:)` has no memory of its own — every call re-extracts and re-decodes.
/// With the cache, prefetch around the current page almost always finishes before
/// the user turns the page, so the next request finds the result already ready.
///
/// The actor itself only guards cache metadata (LRU, byte budget, in-flight deduplication):
/// heavy extraction, decoding, and GPU/Core Image filtering run outside the actor so a
/// background prefetch never stalls an urgent visible-page request.
///
/// `PlatformImage` (`UIImage`/`NSImage`) isn't `Sendable`; crossing the actor
/// boundary is nonetheless safe because there's no shared mutation (each image is created
/// once and never modified again), but the compiler can't know that on its own.
actor PageImageCache {
    struct ProcessingOptions: Equatable {
        var autoCrop: Bool
        var autoTintContrast: Bool
        var upscaleTargetSize: CGSize?
        /// Optional upper bound on the decoded image's long edge in pixels (hardware
        /// downsampled via ImageIO / adaptive PDF render). `nil` decodes at full resolution.
        var maxPixelSize: Int?

        init(
            autoCrop: Bool,
            autoTintContrast: Bool,
            upscaleTargetSize: CGSize?,
            maxPixelSize: Int? = nil
        ) {
            self.autoCrop = autoCrop
            self.autoTintContrast = autoTintContrast
            self.upscaleTargetSize = upscaleTargetSize
            self.maxPixelSize = maxPixelSize
        }

        static func == (lhs: ProcessingOptions, rhs: ProcessingOptions) -> Bool {
            lhs.autoCrop == rhs.autoCrop
                && lhs.autoTintContrast == rhs.autoTintContrast
                && lhs.upscaleTargetSize == rhs.upscaleTargetSize
                && lhs.maxPixelSize == rhs.maxPixelSize
        }
    }

    private struct Entry {
        let image: PlatformImage
        let options: ProcessingOptions
        /// Bytes occupied by the decoded bitmap, measured only once here: on macOS
        /// `cgImageRepresentation` re-renders on every access, so it shouldn't be called
        /// repeatedly.
        let cost: Int
    }

    private struct InFlightEntry {
        let token: Int
        let options: ProcessingOptions
        let generation: Int
        let task: Task<PlatformImage?, Never>
    }

    private let provider: ComicPageProvider
    private var entries: [Int: Entry] = [:]
    private var inFlight: [Int: InFlightEntry] = [:]
    private var accessOrder: [Int] = []
    /// Per-page cached normalized crop rect (0...1, top-left origin) so evicted pages in
    /// vertical scroll or back-navigation never redo white-border scanning on A12 iPads.
    private let cropRectStore = CropRectStore()

    private final class CropRectStore: @unchecked Sendable {
        enum Entry {
            case noCrop
            case rect(CGRect)
        }
        private let lock = NSLock()
        private var rects: [Int: Entry] = [:]

        func cached(for index: Int) -> CGRect?? {
            lock.lock()
            defer { lock.unlock() }
            guard let entry = rects[index] else { return nil }
            switch entry {
            case .noCrop: return .some(nil)
            case .rect(let rect): return .some(rect)
            }
        }

        func store(_ rect: CGRect?, for index: Int) {
            lock.lock()
            defer { lock.unlock() }
            rects[index] = rect.map(Entry.rect) ?? .noCrop
        }
    }
    /// Bumped on `purge()` and full background drops so in-flight decodes from before the
    /// invalidation cannot repopulate the cache with stale images.
    private var generation = 0
    private var nextLoadToken = 0
    /// A cap in bytes, not in page count: a decoded page occupies
    /// width × height × 4, so 8 full-res pages are ~100 MB on iPhone and more than double that
    /// on an iPad. Counting them says nothing about the memory actually committed.
    private let costLimit: Int
    /// Below this threshold nothing is evicted regardless: with huge pages the byte cap
    /// would shrink the cache to a single entry, causing constant re-reading.
    private let minimumEntries: Int
    /// Safety limit on the number of entries, so the dictionary doesn't grow unbounded
    /// when pages are tiny.
    private let maximumEntries: Int
    private var totalCost = 0
    private var memoryWarningObserver: (any NSObjectProtocol)?
    private var backgroundObserver: (any NSObjectProtocol)?

    #if os(macOS) || os(iOS)
    /// A synchronous, main-thread-readable mirror of the pages already processed, so a
    /// freshly created `PageView` / `SpreadPairView` can show a prefetched page on its very
    /// first frame instead of flashing a spinner while it waits for an `await` hop into this
    /// actor. `NSCache` is thread-safe; entries are only ever written/evicted by the actor
    /// and only ever read elsewhere.
    nonisolated let readyImages = ReadyImageStore()

    final class ReadyImageStore: @unchecked Sendable {
        private final class Box {
            let image: PlatformImage
            let options: ProcessingOptions
            init(image: PlatformImage, options: ProcessingOptions) {
                self.image = image
                self.options = options
            }
        }

        private let cache: NSCache<NSNumber, Box> = {
            let cache = NSCache<NSNumber, Box>()
            // Small on purpose: the actor's own LRU is the real budget, this only needs to
            // cover the prefetch window around the current page.
            #if os(iOS)
            cache.countLimit = 10
            #else
            cache.countLimit = 12
            #endif
            return cache
        }()

        func image(at index: Int, options: ProcessingOptions) -> PlatformImage? {
            guard let box = cache.object(forKey: NSNumber(value: index)), box.options == options else { return nil }
            return box.image
        }

        fileprivate func set(_ image: PlatformImage, at index: Int, options: ProcessingOptions) {
            cache.setObject(Box(image: image, options: options), forKey: NSNumber(value: index))
        }

        fileprivate func remove(_ index: Int) {
            cache.removeObject(forKey: NSNumber(value: index))
        }

        fileprivate func removeAll() {
            cache.removeAllObjects()
        }
    }
    #endif

    /// Registered on the first request and not in `init`: `init` isn't isolated on the actor, so
    /// it can't touch its properties (in Swift 6 this is an error). Here we're already inside the actor.
    private func startObservingMemoryWarningsIfNeeded() {
        #if canImport(UIKit)
        guard memoryWarningObserver == nil else { return }
        // The byte cap is an estimate: if the system asks for memory, everything is dropped except the
        // page in use, instead of waiting for iOS to kill the app.
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { await self?.dropAllButMostRecent() }
        }
        // In the background a suspended app gets no memory warning before iOS ends it, and it
        // ends the largest ones first: keeping up to `defaultCostLimit` of decoded pages there
        // made the open comic disappear after a while with the screen locked. Everything goes:
        // the visible page is still held by its own view, so coming back shows it at once,
        // and the others are decoded again on demand.
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { await self?.dropAllButMostRecent(0) }
        }
        #endif
    }

    init(
        provider: ComicPageProvider,
        costLimit: Int = PageImageCache.defaultCostLimit(),
        minimumEntries: Int = 3,
        maximumEntries: Int = 64
    ) {
        self.provider = provider
        self.costLimit = costLimit
        self.minimumEntries = minimumEntries
        self.maximumEntries = maximumEntries
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
        if let backgroundObserver {
            NotificationCenter.default.removeObserver(backgroundObserver)
        }
    }

    /// A cautious fraction of the device's RAM. On iOS/iPadOS this also respects the
    /// process's *available* memory headroom (`os_proc_available_memory`) so 3 GB devices
    /// (e.g. iPad 8 / A12) stay well clear of jetsam kills while holding plenty of
    /// downsampled pages.
    static func defaultCostLimit() -> Int {
        let physical = ProcessInfo.processInfo.physicalMemory
        let isLowRAM = physical <= 3_500_000_000
        let physicalCap = isLowRAM ? (96 * 1024 * 1024) : (192 * 1024 * 1024)
        let share = Int(min(physical / 24, UInt64(Int.max)))
        var limit = min(max(share, 64 * 1024 * 1024), physicalCap)

        #if os(iOS) || os(tvOS)
        let available = os_proc_available_memory()
        if available > 0 {
            let availableBudget = available / 5
            limit = min(limit, max(availableBudget, 48 * 1024 * 1024))
        }
        #endif
        return limit
    }

    /// Recommended ImageIO/PDF decode cap (long edge in pixels) for a page displayed in
    /// `viewportSize`. Balances crispness during light zoom with low RAM and fast decode
    /// on 3 GB A12 iPads.
    static func recommendedMaxPixelSize(
        viewportSize: CGSize,
        screenScale: CGFloat,
        isPaired: Bool
    ) -> Int? {
        let maxPoint = max(viewportSize.width, viewportSize.height)
        guard maxPoint > 0, screenScale > 0 else { return nil }
        let displayLongEdge = maxPoint * screenScale
        let physical = ProcessInfo.processInfo.physicalMemory
        let isLowRAM = physical <= 3_500_000_000
        // Paired pages share the landscape screen, so each only needs the display height
        // plus modest zoom headroom. Single pages get extra headroom for pinch-to-zoom.
        let multiplier: CGFloat = isLowRAM ? (isPaired ? 1.35 : 1.5) : (isPaired ? 1.6 : 2.0)
        let ceiling = isLowRAM ? (isPaired ? 2200 : 2880) : (isPaired ? 3072 : 4096)
        let floor = 1280
        let target = Int((displayLongEdge * multiplier).rounded())
        return min(max(target, floor), ceiling)
    }

    /// Decode cap tuned for continuous vertical scroll on iOS/iPadOS: pages fill the viewport
    /// width without per-page pinch zoom, so matching the screen width in pixels (with a
    /// gentle 1.35x height allowance for 2:3 comic pages) keeps Retina sharpness while cutting
    /// decoded bitmap RAM by ~55-65% on 3 GB A12 iPads (holding 8-12 pages instead of 3-4).
    static func recommendedVerticalMaxPixelSize(
        viewportWidth: CGFloat,
        screenScale: CGFloat
    ) -> Int? {
        guard viewportWidth > 0, screenScale > 0 else { return nil }
        let physical = ProcessInfo.processInfo.physicalMemory
        let isLowRAM = physical <= 3_500_000_000
        let widthPixels = viewportWidth * screenScale
        // For a 2:3 comic page filling `widthPixels`, its long edge (height) is ~1.5x width;
        // on 3 GB iPad 8 (1536 px portrait width) cap at 2048 px so each page stays ~10-12 MB.
        let target = Int((widthPixels * 1.45).rounded())
        let ceiling = isLowRAM ? 2048 : 2880
        let floor = 1024
        return min(max(target, floor), ceiling)
    }

    /// The options are part of the key, not just the index: `prefetchAroundCurrentPage` and
    /// `PageView.loadImage` compute `upscaleTargetSize` from two different sizes (the whole
    /// viewport versus the single page's frame, which in double-page mode is about half).
    /// Without this comparison, a cache hit could return an image processed for a
    /// different size than the one requested — wrong, not just stale.
    func image(at index: Int, options: ProcessingOptions) async -> PlatformImage? {
        startObservingMemoryWarningsIfNeeded()
        if let cached = entries[index], cached.options == options {
            touch(index)
            #if os(macOS) || os(iOS)
            readyImages.set(cached.image, at: index, options: options)
            #endif
            return cached.image
        }

        // Reuse a matching decode already in flight (typically started by prefetch) instead of
        // decoding the same archive entry twice.
        if let pending = inFlight[index], pending.options == options, pending.generation == generation {
            let result = await pending.task.value
            if let result, entries[index]?.options == options {
                touch(index)
                #if os(macOS) || os(iOS)
                readyImages.set(result, at: index, options: options)
                #endif
            }
            return result
        }

        return await startAndAwaitLoad(index: index, options: options, priority: .userInitiated)
    }

    /// Processes ahead of time the pages within `radius` of `index`, skipping those already in cache
    /// with the same options.
    func prefetch(around index: Int, radius: Int, pageCount: Int, options: ProcessingOptions) async {
        startObservingMemoryWarningsIfNeeded()
        guard pageCount > 0 else { return }
        let lower = max(0, index - radius)
        let upper = min(pageCount - 1, index + radius)
        guard lower <= upper else { return }
        for candidate in lower...upper {
            guard !Task.isCancelled else { return }
            if let existing = entries[candidate], existing.options == options { continue }
            if let pending = inFlight[candidate], pending.options == options, pending.generation == generation { continue }
            _ = await startAndAwaitLoad(index: candidate, options: options, priority: .utility)
            await Task.yield()
        }
    }

    #if os(macOS) || os(iOS)
    /// Processes ahead of time exactly the given pages, in the given order (the caller
    /// sorts them by distance from the current page, forward first), each with its own
    /// options — in double page a paired page and a lone one are laid out at different sizes,
    /// so their upscaling target and decode cap (part of the cache key) differ too.
    func prefetch(_ requests: [(index: Int, options: ProcessingOptions)]) async {
        startObservingMemoryWarningsIfNeeded()
        for request in requests {
            guard !Task.isCancelled else { return }
            if let existing = entries[request.index], existing.options == request.options {
                // Keep it warm in the synchronous mirror too (it may have been evicted there).
                readyImages.set(existing.image, at: request.index, options: request.options)
                continue
            }
            if let pending = inFlight[request.index], pending.options == request.options, pending.generation == generation {
                continue
            }
            // Sequential at `.utility` priority: keeps transient decode memory to a single page
            // on 3 GB iPads while leaving performance cores free for urgent visible-page loads.
            _ = await startAndAwaitLoad(index: request.index, options: request.options, priority: .utility)
            await Task.yield()
        }
    }
    #endif

    /// Starts a low-priority prefetch for a single page if not already cached or in flight.
    /// Used by `ReaderVerticalScrollView`'s `UICollectionViewDataSourcePrefetching`.
    func prefetchPage(_ index: Int, options: ProcessingOptions) async {
        startObservingMemoryWarningsIfNeeded()
        if let existing = entries[index], existing.options == options {
            #if os(macOS) || os(iOS)
            readyImages.set(existing.image, at: index, options: options)
            #endif
            return
        }
        if let pending = inFlight[index], pending.options == options, pending.generation == generation {
            return
        }
        _ = await startAndAwaitLoad(index: index, options: options, priority: .utility)
    }

    /// Cancels an in-flight load (e.g. a vertical-scroll prefetch that scrolled out of range).
    func cancelInFlight(_ index: Int) {
        if let pending = inFlight.removeValue(forKey: index) {
            pending.task.cancel()
        }
    }

    /// To be called when the processing settings change (crop, tint, upscaling):
    /// the entries in cache were processed with the previous options.
    func purge() {
        generation &+= 1
        for (_, entry) in inFlight { entry.task.cancel() }
        inFlight.removeAll()
        entries.removeAll()
        accessOrder.removeAll()
        totalCost = 0
        #if os(macOS) || os(iOS)
        readyImages.removeAll()
        #endif
    }

    /// Response to a memory warning: only the most recently used page is kept, which is
    /// the one on screen, and the prefetch is left to rebuild the rest.
    func dropAllButMostRecent(_ keep: Int = 1) {
        if keep <= 0 {
            generation &+= 1
            for (_, entry) in inFlight { entry.task.cancel() }
            inFlight.removeAll()
        }
        guard accessOrder.count > keep else {
            if keep <= 0 {
                #if os(macOS) || os(iOS)
                readyImages.removeAll()
                #endif
            }
            return
        }
        for index in accessOrder.dropLast(keep) {
            if let removed = entries.removeValue(forKey: index) { totalCost -= removed.cost }
            #if os(macOS) || os(iOS)
            readyImages.remove(index)
            #endif
        }
        accessOrder = Array(accessOrder.suffix(keep))
        #if os(macOS) || os(iOS)
        if keep <= 0 { readyImages.removeAll() }
        #endif
    }

    /// To be called before retrying a page whose read has failed: it removes nothing if
    /// there's nothing in cache (a failure never reaches `store`), but a second attempt
    /// after a partial failure — e.g. the archive was temporarily unreachable from
    /// iCloud — must not find some stale entry and return it without retrying.
    func invalidate(_ index: Int) {
        if let pending = inFlight.removeValue(forKey: index) { pending.task.cancel() }
        if let removed = entries.removeValue(forKey: index) { totalCost -= removed.cost }
        accessOrder.removeAll { $0 == index }
        #if os(macOS) || os(iOS)
        readyImages.remove(index)
        #endif
    }

    private func startAndAwaitLoad(
        index: Int,
        options: ProcessingOptions,
        priority: TaskPriority
    ) async -> PlatformImage? {
        let currentGeneration = generation
        nextLoadToken &+= 1
        let token = nextLoadToken
        let provider = self.provider
        let cropRectStore = self.cropRectStore
        let task = Task.detached(priority: priority) { () -> PlatformImage? in
            guard !Task.isCancelled else { return nil }
            return Self.decodeAndProcess(
                provider: provider,
                index: index,
                options: options,
                cropRectStore: cropRectStore
            )
        }
        inFlight[index] = InFlightEntry(token: token, options: options, generation: currentGeneration, task: task)

        let result = await task.value

        // If a newer request for this index replaced ours (e.g. orientation changed mid-decode),
        // don't remove the newer entry or overwrite the cache with stale options.
        var isSuperseded = false
        if let active = inFlight[index] {
            if active.token == token {
                inFlight.removeValue(forKey: index)
            } else {
                isSuperseded = active.options != options
            }
        }
        guard currentGeneration == generation, let result else { return nil }
        if !isSuperseded {
            store(index: index, image: result, options: options)
        }
        return result
    }

    private func store(index: Int, image: PlatformImage, options: ProcessingOptions) {
        if let previous = entries[index] { totalCost -= previous.cost }
        let cost = Self.cost(of: image)
        entries[index] = Entry(image: image, options: options, cost: cost)
        totalCost += cost
        touch(index)
        #if os(macOS) || os(iOS)
        readyImages.set(image, at: index, options: options)
        #endif
        evictIfNeeded()
    }

    private func evictIfNeeded() {
        while totalCost > costLimit || entries.count > maximumEntries {
            guard entries.count > minimumEntries, let oldest = accessOrder.first else { return }
            if let removed = entries.removeValue(forKey: oldest) { totalCost -= removed.cost }
            accessOrder.removeFirst()
            #if os(macOS) || os(iOS)
            readyImages.remove(oldest)
            #endif
        }
    }

    /// Runs off the actor so multiple urgent requests (e.g. a double-page spread on A12's
    /// two performance cores) execute in parallel and a background prefetch never blocks them.
    private static func decodeAndProcess(
        provider: ComicPageProvider,
        index: Int,
        options: ProcessingOptions,
        cropRectStore: CropRectStore
    ) -> PlatformImage? {
        let decoded = decodedPage(provider: provider, index: index, maxPixelSize: options.maxPixelSize)
        guard let initial = decoded.image else { return nil }

        let cachedCrop = options.autoCrop ? cropRectStore.cached(for: index) : nil
        let result = ImageProcessing.applyDetailed(
            to: initial,
            autoCrop: options.autoCrop,
            autoTintContrast: options.autoTintContrast,
            upscaleTargetSize: options.upscaleTargetSize,
            cachedNormalizedCrop: cachedCrop
        )
        if options.autoCrop, cachedCrop == nil {
            cropRectStore.store(result.normalizedCropRect, for: index)
        }

        #if os(iOS) || os(tvOS)
        // `UIImage(data:)` decodes lazily, at first draw — on the main thread, mid page-turn.
        // Skip `preparingForDisplay()` when ImageIO already decoded eagerly with
        // `ShouldCacheImmediately` and no Core Image filter replaced the bitmap (including
        // zero-copy `CGImage.cropping(to:)`, which shares the already-decoded backing store).
        let alreadyEager = decoded.isEagerlyDecoded && !result.usedCoreImage
        if !alreadyEager, let prepared = result.image.preparingForDisplay() {
            return prepared
        }
        #endif
        return result.image
    }

    /// Uses ImageIO with `ShouldCacheImmediately` (and optional hardware downsampling via
    /// `maxPixelSize`) to decode off the main thread with EXIF orientation applied.
    /// Formats without raw bytes (PDF) call `pageImage(atPage:maxDimension:)` so they can
    /// render directly at the target resolution instead of allocating a huge fixed-scale bitmap.
    private static func decodedPage(
        provider: ComicPageProvider,
        index: Int,
        maxPixelSize: Int?
    ) -> (image: PlatformImage?, isEagerlyDecoded: Bool) {
        if let data = try? provider.rawData(atPage: index),
           let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let pixelWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
           let pixelHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
           pixelWidth > 0, pixelHeight > 0 {
            let sourceLongEdge = max(pixelWidth, pixelHeight)
            let targetLongEdge = maxPixelSize.map { min(sourceLongEdge, max($0, 1)) } ?? sourceLongEdge
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: targetLongEdge
            ] as CFDictionary) {
                #if os(macOS)
                // Real size, not `.zero`: `Image(nsImage:)` derives the aspect ratio from it.
                return (PlatformImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height)), true)
                #else
                return (PlatformImage(cgImage: cgImage), true)
                #endif
            }
        }
        if let maxPixelSize, maxPixelSize > 0 {
            return (try? provider.pageImage(atPage: index, maxDimension: CGFloat(maxPixelSize)), true)
        }
        return (try? provider.image(atPage: index), false)
    }

    /// `bytesPerRow * height` and not `width * height * 4`: it's the actual allocation, row
    /// alignment included. If the bitmap isn't reachable a large page is assumed, so
    /// a wrong estimate errs on the side of caution instead of inflating the cache.
    private static func cost(of image: PlatformImage) -> Int {
        guard let bitmap = image.cgImageRepresentation else { return 16 * 1024 * 1024 }
        return max(bitmap.bytesPerRow * bitmap.height, 1)
    }

    private func touch(_ index: Int) {
        accessOrder.removeAll { $0 == index }
        accessOrder.append(index)
    }
}
