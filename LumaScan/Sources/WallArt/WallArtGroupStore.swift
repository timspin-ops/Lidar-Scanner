import Foundation
import UIKit

/// Persists up to 3 Wall Art photo groups (each holding up to 5 photos) locally on device.
final class WallArtGroupStore {
    static let groupCount = 3
    static let maxPhotosPerGroup = 10

    private struct StoredGroupManifest: Codable {
        let index: Int
        let name: String
        let photoIDs: [UUID]
    }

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
                .appendingPathComponent("WallArtGroups", isDirectory: true)
        }
        self.manifestURL = self.rootDirectory.appendingPathComponent("groups.json")
        try? fileManager.createDirectory(at: self.rootDirectory, withIntermediateDirectories: true)
    }

    func loadGroups() -> [ArtPhotoGroup] {
        var result = (0..<Self.groupCount).map { idx in
            ArtPhotoGroup(index: idx, name: "Group \(idx + 1)", photos: [])
        }

        guard let data = try? Data(contentsOf: manifestURL),
              let manifests = try? JSONDecoder().decode([StoredGroupManifest].self, from: data) else {
            return result
        }

        for entry in manifests where (0..<Self.groupCount).contains(entry.index) {
            let cleanName = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            var loadedPhotos: [TrayPhoto] = []
            for pid in entry.photoIDs.prefix(Self.maxPhotosPerGroup) {
                let fileURL = photoURL(for: pid)
                if let imgData = try? Data(contentsOf: fileURL),
                   let image = UIImage(data: imgData) {
                    loadedPhotos.append(TrayPhoto(id: pid, image: image))
                }
            }
            result[entry.index] = ArtPhotoGroup(
                index: entry.index,
                name: cleanName.isEmpty ? "Group \(entry.index + 1)" : cleanName,
                photos: loadedPhotos
            )
        }
        return result
    }

    func saveGroups(_ groups: [ArtPhotoGroup]) {
        try? fileManager.createDirectory(at: rootDirectory, withIntermediateDirectories: true)

        var activePhotoIDs: Set<UUID> = []
        var manifests: [StoredGroupManifest] = []

        for idx in 0..<Self.groupCount {
            let group = groups.first(where: { $0.index == idx })
                ?? ArtPhotoGroup(index: idx, name: "Group \(idx + 1)", photos: [])
            let cappedPhotos = Array(group.photos.prefix(Self.maxPhotosPerGroup))
            var ids: [UUID] = []

            for photo in cappedPhotos {
                ids.append(photo.id)
                activePhotoIDs.insert(photo.id)
                let fileURL = photoURL(for: photo.id)
                if !fileManager.fileExists(atPath: fileURL.path) {
                    if let jpegData = downsampledJPEGData(for: photo.image) {
                        try? jpegData.write(to: fileURL, options: [.atomic])
                    }
                }
            }

            let cleanName = group.name.trimmingCharacters(in: .whitespacesAndNewlines)
            manifests.append(
                StoredGroupManifest(
                    index: idx,
                    name: cleanName.isEmpty ? "Group \(idx + 1)" : cleanName,
                    photoIDs: ids
                )
            )
        }

        if let encoded = try? JSONEncoder().encode(manifests) {
            try? encoded.write(to: manifestURL, options: [.atomic])
        }

        // Remove orphaned image files no longer referenced by any group
        if let files = try? fileManager.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: nil) {
            for url in files where url.pathExtension.lowercased() == "jpg" {
                let stem = url.deletingPathExtension().lastPathComponent
                if let uuid = UUID(uuidString: stem), !activePhotoIDs.contains(uuid) {
                    try? fileManager.removeItem(at: url)
                }
            }
        }
    }

    private func photoURL(for id: UUID) -> URL {
        rootDirectory.appendingPathComponent("\(id.uuidString).jpg")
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

        let targetSize = CGSize(width: (w * scale).rounded(), height: (h * scale).rounded())
        let renderer = UIGraphicsImageRenderer(size: targetSize)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        return resized.jpegData(compressionQuality: 0.86)
    }
}
