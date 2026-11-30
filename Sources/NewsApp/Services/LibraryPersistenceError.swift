import Foundation

enum LibraryPersistenceError: LocalizedError {
    case writeFailed

    var errorDescription: String? {
        "Changes couldn't be saved. Check available storage and try again."
    }
}
