import Photos
import UIKit

/// Tier 2: the glasses' photos land in the camera roll via the Meta AI app's auto-import.
/// While SightLine is open, this notices each new photo and hands it over for analysis.
final class PhotoWatcher: NSObject, PHPhotoLibraryChangeObserver {
    private var fetch: PHFetchResult<PHAsset>?
    private let onNewImage: @MainActor (UIImage) -> Void

    init(onNewImage: @escaping @MainActor (UIImage) -> Void) {
        self.onNewImage = onNewImage
    }

    /// Returns false if the user didn't grant full photo access (limited access can't see new photos).
    func start() async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized else { return false }
        fetch = Self.fetchImages()
        PHPhotoLibrary.shared().register(self)
        return true
    }

    func stop() {
        PHPhotoLibrary.shared().unregisterChangeObserver(self)
        fetch = nil
    }

    private static func fetchImages() -> PHFetchResult<PHAsset> {
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        return PHAsset.fetchAssets(with: .image, options: opts)
    }

    func photoLibraryDidChange(_ change: PHChange) {
        // Photos calls this on a background queue; `fetch` is otherwise touched on the main thread.
        DispatchQueue.main.async { [weak self] in self?.handle(change) }
    }

    private func handle(_ change: PHChange) {
        guard let current = fetch, let details = change.changeDetails(for: current) else { return }
        fetch = details.fetchResultAfterChanges
        let inserted = details.insertedObjects
        guard let newest = inserted.max(by: { ($0.creationDate ?? .distantPast) < ($1.creationDate ?? .distantPast) })
        else { return }

        let opts = PHImageRequestOptions()
        opts.isNetworkAccessAllowed = true
        opts.deliveryMode = .highQualityFormat
        PHImageManager.default().requestImageDataAndOrientation(for: newest, options: opts) { [onNewImage] data, _, _, _ in
            guard let data, let image = UIImage(data: data) else { return }
            Task { @MainActor in onNewImage(image) }
        }
    }
}
