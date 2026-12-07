import ARKit
import Foundation
import UIKit

@MainActor
final class ScanStore: ObservableObject {
    @Published private(set) var scans: [ScanMetadata] = []

    private let fileManager = FileManager.default
    private let rootDirectory: URL
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    init(baseDirectory: URL? = nil) {
        if let baseDirectory {
            self.rootDirectory = baseDirectory
        } else {
            let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? fileManager.temporaryDirectory
            self.rootDirectory = docs.appendingPathComponent("LumaScans", isDirectory: true)
        }
        try? fileManager.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        loadAllScans()
    }

    func scanDirectory(for id: UUID) -> URL {
        rootDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    func loadAllScans() {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            scans = []
            return
        }

        var loaded: [ScanMetadata] = []
        for dir in entries {
            let metaURL = dir.appendingPathComponent("metadata.json")
            guard let data = try? Data(contentsOf: metaURL),
                  let meta = try? decoder.decode(ScanMetadata.self, from: data) else {
                continue
            }
            loaded.append(meta)
        }
        scans = loaded.sorted { $0.updatedAt > $1.updatedAt }
    }

    func saveNewScan(
        metadata: ScanMetadata,
        mesh: ScanMesh,
        pointCloud: PointCloudData,
        keyframes: [KeyframeRecord],
        keyframeImages: [UUID: Data],
        keyframeDepths: [UUID: Data] = [:],
        worldMap: ARWorldMap?,
        textureData: Data? = nil,
        thumbnailData: Data?
    ) throws {
        let dir = scanDirectory(for: metadata.id)
        let kfDir = dir.appendingPathComponent("keyframes", isDirectory: true)
        try fileManager.createDirectory(at: kfDir, withIntermediateDirectories: true)

        let meshData = mesh.encodeBinary()
        try meshData.write(to: dir.appendingPathComponent("mesh.bin"), options: .atomic)
        try meshData.write(to: dir.appendingPathComponent("original_mesh.bin"), options: .atomic)

        let cloudData = pointCloud.encodeBinary()
        try cloudData.write(to: dir.appendingPathComponent("pointcloud.bin"), options: .atomic)

        let kfData = try encoder.encode(keyframes)
        try kfData.write(to: dir.appendingPathComponent("keyframes.json"), options: .atomic)

        for kf in keyframes {
            if let imgData = keyframeImages[kf.id] {
                try imgData.write(to: kfDir.appendingPathComponent(kf.imageFilename), options: .atomic)
            }
            if let dFilename = kf.depthFilename, let dData = keyframeDepths[kf.id] {
                try dData.write(to: kfDir.appendingPathComponent(dFilename), options: .atomic)
            }
        }

        var finalMeta = metadata
        if let textureData {
            try textureData.write(to: dir.appendingPathComponent("texture.jpg"), options: .atomic)
            finalMeta.hasTextureAtlas = true
        }
        if let worldMap {
            let wmData = try NSKeyedArchiver.archivedData(
                withRootObject: worldMap,
                requiringSecureCoding: true
            )
            try wmData.write(to: dir.appendingPathComponent("worldmap.arworldmap"), options: .atomic)
            finalMeta.hasWorldMap = true
        }

        if let thumbnailData {
            try thumbnailData.write(to: dir.appendingPathComponent("thumbnail.jpg"), options: .atomic)
        }

        let metaData = try encoder.encode(finalMeta)
        try metaData.write(to: dir.appendingPathComponent("metadata.json"), options: .atomic)

        loadAllScans()
    }

    func nativeUSDZURL(for scanID: UUID) -> URL? {
        let url = scanDirectory(for: scanID).appendingPathComponent("model.usdz")
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }

    @discardableResult
    func savePhotogrammetryScan(
        scanID: UUID,
        name: String,
        usdzSourceURL: URL,
        mesh: ScanMesh,
        thumbnailData: Data?,
        textureData: Data?
    ) throws -> ScanMetadata {
        let dir = scanDirectory(for: scanID)
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)

        let destUSDZ = dir.appendingPathComponent("model.usdz")
        if fileManager.fileExists(atPath: destUSDZ.path) {
            try fileManager.removeItem(at: destUSDZ)
        }
        try fileManager.copyItem(at: usdzSourceURL, to: destUSDZ)

        let meshData = mesh.encodeBinary()
        try meshData.write(to: dir.appendingPathComponent("mesh.bin"), options: .atomic)
        try meshData.write(to: dir.appendingPathComponent("original_mesh.bin"), options: .atomic)
        try PointCloudData().encodeBinary().write(to: dir.appendingPathComponent("pointcloud.bin"), options: .atomic)
        try encoder.encode([KeyframeRecord]()).write(to: dir.appendingPathComponent("keyframes.json"), options: .atomic)

        if let textureData {
            try textureData.write(to: dir.appendingPathComponent("texture.jpg"), options: .atomic)
        }
        if let thumbnailData {
            try thumbnailData.write(to: dir.appendingPathComponent("thumbnail.jpg"), options: .atomic)
        }

        let bounds = mesh.boundingBox()
        let now = Date()
        let meta = ScanMetadata(
            id: scanID,
            name: name,
            createdAt: now,
            updatedAt: now,
            mode: .object,
            vertexCount: mesh.vertices.count,
            triangleCount: mesh.triangles.count,
            pointCount: mesh.vertices.count,
            coverageScore: 1.0,
            boundingBoxMin: bounds.min,
            boundingBoxMax: bounds.max,
            targetAnchorPosition: mesh.isEmpty ? nil : mesh.centroid(),
            isIsolated: true,
            hasHealedCuts: true,
            healPassCount: 0,
            hasWorldMap: false,
            hasTextureAtlas: textureData != nil,
            isDarkScan: false,
            hasNativeUSDZ: true,
            captureEngine: "Studio 3D"
        )

        try encoder.encode(meta).write(to: dir.appendingPathComponent("metadata.json"), options: .atomic)
        loadAllScans()
        return meta
    }

    func updateMesh(
        for scanID: UUID,
        mesh: ScanMesh,
        pointCloud: PointCloudData? = nil,
        isIsolated: Bool? = nil,
        hasHealedCuts: Bool? = nil,
        incrementHealPass: Bool = false,
        additionalKeyframes: [KeyframeRecord] = [],
        additionalKeyframeImages: [UUID: Data] = [:],
        additionalKeyframeDepths: [UUID: Data] = [:],
        updatedWorldMap: ARWorldMap? = nil,
        textureData: Data? = nil,
        thumbnailData: Data? = nil
    ) throws -> ScanMetadata {
        let dir = scanDirectory(for: scanID)
        let metaURL = dir.appendingPathComponent("metadata.json")
        let oldMetaData = try Data(contentsOf: metaURL)
        var meta = try decoder.decode(ScanMetadata.self, from: oldMetaData)

        let meshData = mesh.encodeBinary()
        try meshData.write(to: dir.appendingPathComponent("mesh.bin"), options: .atomic)

        if let pointCloud {
            try pointCloud.encodeBinary().write(
                to: dir.appendingPathComponent("pointcloud.bin"),
                options: .atomic
            )
            meta.pointCount = pointCloud.count
        }

        if !additionalKeyframes.isEmpty {
            let kfDir = dir.appendingPathComponent("keyframes", isDirectory: true)
            try fileManager.createDirectory(at: kfDir, withIntermediateDirectories: true)
            var existing = loadKeyframes(for: scanID)
            existing.append(contentsOf: additionalKeyframes)
            let encodedKF = try encoder.encode(existing)
            try encodedKF.write(to: dir.appendingPathComponent("keyframes.json"), options: .atomic)
            for kf in additionalKeyframes {
                if let img = additionalKeyframeImages[kf.id] {
                    try img.write(to: kfDir.appendingPathComponent(kf.imageFilename), options: .atomic)
                }
                if let dFile = kf.depthFilename, let dData = additionalKeyframeDepths[kf.id] {
                    try dData.write(to: kfDir.appendingPathComponent(dFile), options: .atomic)
                }
            }
        }

        if let textureData {
            try textureData.write(to: dir.appendingPathComponent("texture.jpg"), options: .atomic)
            meta.hasTextureAtlas = true
        }

        if let updatedWorldMap {
            let wmData = try NSKeyedArchiver.archivedData(
                withRootObject: updatedWorldMap,
                requiringSecureCoding: true
            )
            try wmData.write(to: dir.appendingPathComponent("worldmap.arworldmap"), options: .atomic)
            meta.hasWorldMap = true
        }

        if let thumbnailData {
            try thumbnailData.write(to: dir.appendingPathComponent("thumbnail.jpg"), options: .atomic)
        }

        let nativeUSDZ = dir.appendingPathComponent("model.usdz")
        if fileManager.fileExists(atPath: nativeUSDZ.path) {
            try? fileManager.removeItem(at: nativeUSDZ)
        }
        meta.hasNativeUSDZ = false

        let bounds = mesh.boundingBox()
        meta.updatedAt = Date()
        meta.vertexCount = mesh.vertices.count
        meta.triangleCount = mesh.triangles.count
        meta.boundingBoxMin = bounds.min
        meta.boundingBoxMax = bounds.max
        if let isIsolated { meta.isIsolated = isIsolated }
        if let hasHealedCuts { meta.hasHealedCuts = hasHealedCuts }
        if incrementHealPass { meta.healPassCount += 1 }

        try encoder.encode(meta).write(to: metaURL, options: .atomic)
        loadAllScans()
        return meta
    }

    func restoreOriginalMesh(for scanID: UUID) throws -> ScanMesh {
        let dir = scanDirectory(for: scanID)
        let origURL = dir.appendingPathComponent("original_mesh.bin")
        let data = try Data(contentsOf: origURL)
        return try ScanMesh.decodeBinary(data)
    }

    func loadMesh(for scanID: UUID) throws -> ScanMesh {
        let data = try Data(contentsOf: scanDirectory(for: scanID).appendingPathComponent("mesh.bin"))
        return try ScanMesh.decodeBinary(data)
    }

    func loadTextureImage(for scanID: UUID) -> UIImage? {
        let url = scanDirectory(for: scanID).appendingPathComponent("texture.jpg")
        return UIImage(contentsOfFile: url.path)
    }

    func loadPointCloud(for scanID: UUID) -> PointCloudData {
        let url = scanDirectory(for: scanID).appendingPathComponent("pointcloud.bin")
        guard let data = try? Data(contentsOf: url),
              let cloud = try? PointCloudData.decodeBinary(data) else {
            return PointCloudData()
        }
        return cloud
    }

    func loadKeyframes(for scanID: UUID) -> [KeyframeRecord] {
        let url = scanDirectory(for: scanID).appendingPathComponent("keyframes.json")
        guard let data = try? Data(contentsOf: url),
              let records = try? decoder.decode([KeyframeRecord].self, from: data) else {
            return []
        }
        return records
    }

    func loadKeyframeImage(scanID: UUID, filename: String) -> UIImage? {
        let url = scanDirectory(for: scanID)
            .appendingPathComponent("keyframes", isDirectory: true)
            .appendingPathComponent(filename)
        return UIImage(contentsOfFile: url.path)
    }

    func loadKeyframeDepths(for scanID: UUID, keyframes: [KeyframeRecord]) -> [UUID: KeyframeDepthMap] {
        let kfDir = scanDirectory(for: scanID).appendingPathComponent("keyframes", isDirectory: true)
        var map: [UUID: KeyframeDepthMap] = [:]
        for kf in keyframes {
            guard let filename = kf.depthFilename,
                  let data = try? Data(contentsOf: kfDir.appendingPathComponent(filename)),
                  let depth = KeyframeDepthMap.decodeBinary(data) else {
                continue
            }
            map[kf.id] = depth
        }
        return map
    }

    func loadThumbnail(for scanID: UUID) -> UIImage? {
        let url = scanDirectory(for: scanID).appendingPathComponent("thumbnail.jpg")
        return UIImage(contentsOfFile: url.path)
    }

    func loadWorldMap(for scanID: UUID) -> ARWorldMap? {
        let url = scanDirectory(for: scanID).appendingPathComponent("worldmap.arworldmap")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(ofClass: ARWorldMap.self, from: data)
    }

    func renameScan(_ scanID: UUID, to newName: String) throws {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let metaURL = scanDirectory(for: scanID).appendingPathComponent("metadata.json")
        var meta = try decoder.decode(ScanMetadata.self, from: Data(contentsOf: metaURL))
        meta.name = trimmed
        meta.updatedAt = Date()
        try encoder.encode(meta).write(to: metaURL, options: .atomic)
        loadAllScans()
    }

    func deleteScan(_ scanID: UUID) {
        let dir = scanDirectory(for: scanID)
        try? fileManager.removeItem(at: dir)
        loadAllScans()
    }

    func deleteScans(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for id in ids {
            let dir = scanDirectory(for: id)
            try? fileManager.removeItem(at: dir)
        }
        loadAllScans()
    }

    func deleteAllScans() {
        for scan in scans {
            let dir = scanDirectory(for: scan.id)
            try? fileManager.removeItem(at: dir)
        }
        loadAllScans()
    }

    func totalStorageBytes() -> Int64 {
        guard let enumerator = fileManager.enumerator(
            at: rootDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               values.isRegularFile == true,
               let size = values.fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    var formattedStorageUsage: String {
        ByteCountFormatter.string(fromByteCount: totalStorageBytes(), countStyle: .file)
    }
}
