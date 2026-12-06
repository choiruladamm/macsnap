import Foundation

/// A reference to a file or folder held on the floating shelf.
nonisolated struct ShelfItem: Identifiable, Equatable, Hashable, Sendable {
    let url: URL
    let fileName: String
    let isDirectory: Bool
    let fileSize: Int64?
    let modificationDate: Date?
    let addedAt: Date
    var isMissing: Bool

    init(
        url: URL,
        fileName: String? = nil,
        isDirectory: Bool = false,
        fileSize: Int64? = nil,
        modificationDate: Date? = nil,
        addedAt: Date = .now,
        isMissing: Bool = false
    ) {
        let standardized = url.standardizedFileURL
        self.url = standardized
        self.fileName = fileName ?? standardized.lastPathComponent
        self.isDirectory = isDirectory
        self.fileSize = fileSize
        self.modificationDate = modificationDate
        self.addedAt = addedAt
        self.isMissing = isMissing
    }

    var id: URL { url }

    /// Stable cache key that invalidates when the file is modified on disk.
    var cacheKey: String {
        "\(url.path)|\(modificationDate?.timeIntervalSinceReferenceDate ?? 0)"
    }

    var fileExtensionLabel: String? {
        guard !isDirectory else { return nil }
        let ext = url.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
        return ext.isEmpty ? nil : ext.uppercased()
    }

    var subtitleText: String {
        if isMissing {
            return "File not found"
        }
        if isDirectory {
            return "Folder"
        }
        let sizeText = fileSize.map { $0.formatted(.byteCount(style: .file)) }
        switch (fileExtensionLabel, sizeText) {
        case let (ext?, size?):
            return "\(ext) · \(size)"
        case let (ext?, nil):
            return ext
        case let (nil, size?):
            return size
        case (nil, nil):
            return "File"
        }
    }

    /// Reads lightweight filesystem metadata for an existing local file URL without copying or moving it.
    static func make(from url: URL, addedAt: Date = .now) -> ShelfItem {
        let standardized = url.standardizedFileURL
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey,
            .isPackageKey,
            .fileSizeKey,
            .contentModificationDateKey,
        ]
        let values = try? standardized.resourceValues(forKeys: keys)
        let isDirectory = (values?.isDirectory ?? false) && !(values?.isPackage ?? false)
        let fileSize = isDirectory ? nil : values?.fileSize.map(Int64.init)
        return ShelfItem(
            url: standardized,
            fileName: standardized.lastPathComponent,
            isDirectory: isDirectory,
            fileSize: fileSize,
            modificationDate: values?.contentModificationDate,
            addedAt: addedAt,
            isMissing: false
        )
    }
}
