import Dispatch
import Foundation
import FiglessCore

/// Watches one file for changes, so editing `settings.json` by hand takes
/// effect without restarting the app.
///
/// Watches the containing directory rather than the file: editors write a
/// temporary file and rename it over the original, which invalidates a
/// file-descriptor watch on the first save.
public final class FileWatcher {
    private let url: URL
    private let onChange: () -> Void
    private let queue = DispatchQueue(label: "com.figless.filewatcher", qos: .utility)
    private var source: DispatchSourceFileSystemObject?
    private var descriptor: Int32 = -1
    private var pendingWork: DispatchWorkItem?

    public init(url: URL, onChange: @escaping () -> Void) {
        self.url = url
        self.onChange = onChange
    }

    public func start() {
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        descriptor = open(directory.path, O_EVTONLY)
        guard descriptor >= 0 else {
            Log.debug("could not watch \(directory.path)")
            return
        }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete, .extend],
            queue: queue
        )
        source.setEventHandler { [weak self] in self?.debounce() }
        source.setCancelHandler { [descriptor] in close(descriptor) }
        self.source = source
        source.resume()
    }

    /// An atomic save produces several events in quick succession; coalesce
    /// them so the settings file is parsed once.
    private func debounce() {
        pendingWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            DispatchQueue.main.async { self.onChange() }
        }
        pendingWork = work
        queue.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    public func stop() {
        pendingWork?.cancel()
        source?.cancel()
        source = nil
        descriptor = -1
    }

    deinit { stop() }
}
