import Foundation
import UIKit

/// Persists multi-wall Gallery Rooms (`GallerySpace`) and high-res artwork textures locally.
final class GalleryRoomStore {
    private let rootDirectory: URL
    private let manifestURL: URL
    private let fileManager = FileManager.default

    init(baseDirectory: URL? = nil) {
        if let baseDirectory {
            self.rootDirectory = baseDirectory
        } else {
            let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? fileManager.temporaryDirectory
            self.rootDirectory = appSupport
                .appendingPathComponent("LumaScan", isDirectory: true)
                .appendingPathComponent("GalleryRooms", isDirectory: true)
        }
        self.manifestURL = self.rootDirectory.appendingPathComponent("spaces.json")
        try? fileManager.createDirectory(at: self.rootDirectory, withIntermediateDirectories: true)
    }

    func loadSpaces() -> [GallerySpace] {
        guard let data = try? Data(contentsOf: manifestURL),
              let spaces = try? JSONDecoder().decode([GallerySpace].self, from: data) else {
            return []
        }
        return spaces.sorted { $0.createdAt > $1.createdAt }
    }

    func saveSpaces(_ spaces: [GallerySpace]) {
        try? fileManager.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(spaces) {
            try? data.write(to: manifestURL, options: [.atomic])
        }

        // Remove orphaned art JPEGs no longer used by any saved space
        let activeIDs = Set(spaces.flatMap { $0.artworks.map(\.photoID) })
        if let files = try? fileManager.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: nil) {
            for url in files where url.pathExtension.lowercased() == "jpg" {
                let stem = url.deletingPathExtension().lastPathComponent
                if let uuid = UUID(uuidString: stem), !activeIDs.contains(uuid) {
                    try? fileManager.removeItem(at: url)
                }
            }
        }
    }

    func saveArtImage(_ image: UIImage, for photoID: UUID) {
        try? fileManager.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        let url = imageURL(for: photoID)
        guard !fileManager.fileExists(atPath: url.path) else { return }
        if let data = downsampledJPEGData(for: image) {
            try? data.write(to: url, options: [.atomic])
        }
    }

    func loadArtImage(for photoID: UUID) -> UIImage? {
        let url = imageURL(for: photoID)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return UIImage(data: data)
    }

    func deleteSpace(_ spaceID: UUID) {
        var current = loadSpaces()
        current.removeAll { $0.id == spaceID }
        saveSpaces(current)
    }

    private func imageURL(for photoID: UUID) -> URL {
        rootDirectory.appendingPathComponent("\(photoID.uuidString).jpg")
    }

    private func downsampledJPEGData(for image: UIImage) -> Data? {
        let maxDim: CGFloat = 1600
        let w = image.size.width
        let h = image.size.height
        guard w > 0, h > 0 else { return image.jpegData(compressionQuality: 0.86) }

        let scale = min(1.0, maxDim / max(w, h))
        if scale >= 0.999 {
            return image.jpegData(compressionQuality: 0.86)
        }
        let target = CGSize(width: (w * scale).rounded(), height: (h * scale).rounded())
        let renderer = UIGraphicsImageRenderer(size: target)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return resized.jpegData(compressionQuality: 0.86)
    }
}
