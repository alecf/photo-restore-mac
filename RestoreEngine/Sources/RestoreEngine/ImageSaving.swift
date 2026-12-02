import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum ImageSavingError: UserFacingError {
    case encodeFailed(URL)
    public var description: String {
        switch self {
        case .encodeFailed(let url): return "could not save image: \(url.lastPathComponent)"
        }
    }
}

/// Writes an `RGBImage` to disk as PNG or JPEG (type inferred from the destination extension),
/// creating intermediate directories. The image is encoded to a hidden file beside the
/// destination and swapped in only once complete, so a failed save never leaves a truncated
/// file in place of an earlier result. EXIF carry-over is a later refinement.
public enum ImageSaving {
    public static func save(_ image: RGBImage, to url: URL, quality: Int = 95) throws {
        guard let cg = image.makeCGImage() else { throw ImageSavingError.encodeFailed(url) }
        let ext = url.pathExtension.lowercased()
        let isJPEG = (ext == "jpg" || ext == "jpeg")
        let type = (isJPEG ? UTType.jpeg : UTType.png).identifier as CFString
        let fm = FileManager.default

        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        let partial = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).partial")
        defer { try? fm.removeItem(at: partial) }
        guard let dest = CGImageDestinationCreateWithURL(partial as CFURL, type, 1, nil) else {
            throw ImageSavingError.encodeFailed(url)
        }
        var options: [CFString: Any] = [:]
        if isJPEG { options[kCGImageDestinationLossyCompressionQuality] = Double(quality) / 100.0 }
        CGImageDestinationAddImage(dest, cg, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ImageSavingError.encodeFailed(url) }

        if fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: partial)
        } else {
            try fm.moveItem(at: partial, to: url)
        }
    }
}
