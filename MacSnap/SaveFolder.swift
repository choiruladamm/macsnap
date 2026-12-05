import Foundation

enum SaveFolder {
    static let url = URL.picturesDirectory.appending(path: "MacSnap", directoryHint: .isDirectory)

    static func ensureExists() {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            print("MacSnap: could not create save folder at \(url.path): \(error)")
        }
    }
}
