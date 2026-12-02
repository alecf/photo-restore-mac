import Foundation

/// An engine error whose `description` is written for people. Conforming makes that same text
/// its `localizedDescription`, so the app can show any error, the engine's or the system's,
/// through `localizedDescription` rather than a raw `NSError` dump.
public protocol UserFacingError: LocalizedError, CustomStringConvertible {}

extension UserFacingError {
    public var errorDescription: String? { description }
}
