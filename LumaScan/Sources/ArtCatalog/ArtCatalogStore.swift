import Foundation
import UIKit

/// Persistent local store for the user's multi-session Building / House Art Catalog.
final class ArtCatalogStore {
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
                .appendingPathComponent("ArtCatalog", isDirectory: true)
        }
        self.manifestURL = self.rootDirectory.appendingPathComponent("catalog.json")
        try? fileManager.createDirectory(at: self.rootDirectory, withIntermediateDirectories: true)
    }

    func loadDocument() -> ArtCatalogDocument {
        guard let data = try? Data(contentsOf: manifestURL),
              let doc = try? JSONDecoder().decode(ArtCatalogDocument.self, from: data) else {
            return ArtCatalogDocument()
        }
        return ArtCatalogDocument(
            items: doc.items.sorted { $0.createdAt > $1.createdAt },
            walls: doc.walls
        )
    }

    func saveDocument(_ doc: ArtCatalogDocument) {
        try? fileManager.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(doc) {
            try? data.write(to: manifestURL, options: [.atomic])
        }

        // Remove orphaned artwork JPEGs no longer referenced in catalog
        let activeIDs = Set(doc.items.map(\.id))
        if let files = try? fileManager.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: nil) {
            for url in files where url.pathExtension.lowercased() == "jpg" {
                let stem = url.deletingPathExtension().lastPathComponent
                if let uuid = UUID(uuidString: stem), !activeIDs.contains(uuid) {
                    try? fileManager.removeItem(at: url)
                }
            }
        }
    }

    func saveImage(_ image: UIImage, for id: UUID, overwrite: Bool = true) {
        try? fileManager.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        let url = imageURL(for: id)
        if !overwrite && fileManager.fileExists(atPath: url.path) {
            return
        }
        if let data = downsampledJPEGData(for: image) {
            try? data.write(to: url, options: [.atomic])
        }
    }

    func loadImage(for id: UUID) -> UIImage? {
        let url = imageURL(for: id)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return UIImage(data: data)
    }

    func deleteItem(_ id: UUID) {
        var doc = loadDocument()
        doc.items.removeAll { $0.id == id }
        saveDocument(doc)
    }

    func deleteRoom(_ roomName: String) {
        var doc = loadDocument()
        doc.items.removeAll { $0.roomName == roomName }
        doc.walls.removeAll { $0.roomName == roomName }
        saveDocument(doc)
    }

    @discardableResult
    func mergeSession(
        items: [CatalogArtworkItem],
        images: [UUID: UIImage],
        walls: [CatalogWallSegment]
    ) -> ArtCatalogDocument {
        var doc = loadDocument()
        for item in items {
            if let existingIdx = doc.items.firstIndex(where: { $0.id == item.id }) {
                doc.items[existingIdx] = item
            } else {
                doc.items.insert(item, at: 0)
            }
            if let img = images[item.id] {
                saveImage(img, for: item.id, overwrite: true)
            }
        }
        for wall in walls {
            if let wIdx = doc.walls.firstIndex(where: { $0.roomName == wall.roomName && $0.label == wall.label }) {
                doc.walls[wIdx] = wall
            } else {
                doc.walls.append(wall)
            }
        }
        saveDocument(doc)
        return loadDocument()
    }

    private func imageURL(for id: UUID) -> URL {
        rootDirectory.appendingPathComponent("\(id.uuidString).jpg")
    }

    private func downsampledJPEGData(for image: UIImage) -> Data? {
        let maxDim: CGFloat = 2400
        let w = image.size.width
        let h = image.size.height
        guard w > 0, h > 0 else { return image.jpegData(compressionQuality: 0.92) }
        let scale = min(1.0, maxDim / max(w, h))
        if scale >= 0.999 {
            return image.jpegData(compressionQuality: 0.92)
        }
        let target = CGSize(width: (w * scale).rounded(), height: (h * scale).rounded())
        let renderer = UIGraphicsImageRenderer(size: target)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return resized.jpegData(compressionQuality: 0.92)
    }
}
