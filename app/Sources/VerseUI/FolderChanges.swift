import Foundation

/// Tells when a file in a folder was added, removed or replaced: a prep that finished, a note that was imported from outside the app.
/// Writing on into a file that is there (a running call's logs) says nothing.
enum FolderChanges {
    /// One element for the changes since the last one was taken. Ends at once when the folder cannot be opened.
    static func stream(_ dir: URL) -> AsyncStream<Void> {
        let (stream, changes) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let fd = open(dir.path, O_EVTONLY)
        guard fd >= 0 else {
            changes.finish()
            return stream
        }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .global(qos: .utility))
        source.setEventHandler { changes.yield() }
        source.setCancelHandler { close(fd) }
        changes.onTermination = { _ in source.cancel() }
        source.resume()
        return stream
    }
}
