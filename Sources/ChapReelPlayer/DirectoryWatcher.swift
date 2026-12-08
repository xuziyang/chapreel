import ChapReelCore
import CoreServices
import Foundation

/// Recursively watches one or more directories with FSEvents and reports
/// debounced change notifications on a private queue.
public final class DirectoryWatcher: @unchecked Sendable {
    private static let queueKey = DispatchSpecificKey<UInt8>()
    private let queue = DispatchQueue(label: "com.chapreel.directory-watcher")
    private var stream: FSEventStreamRef?
    private var pendingNotification: DispatchWorkItem?
    private var onChange: (@Sendable () -> Void)?

    public init() {
        queue.setSpecific(key: Self.queueKey, value: 1)
    }

    public func start(paths: [String], onChange: @escaping @Sendable () -> Void) {
        let canonical = Array(Set(paths.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path })).sorted()
        runOnQueue {
            self.stopOnQueue()
            guard !canonical.isEmpty else { return }
            self.onChange = onChange

            var context = FSEventStreamContext(
                version: 0,
                info: Unmanaged.passUnretained(self).toOpaque(),
                retain: nil,
                release: nil,
                copyDescription: nil
            )
            let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot)
            guard let created = FSEventStreamCreate(
                kCFAllocatorDefault,
                chapreelDirectoryWatcherCallback,
                &context,
                canonical as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                0.5,
                flags
            ) else {
                AppLog.library.error("FSEventStreamCreate failed for \(canonical.count) directories")
                return
            }

            self.stream = created
            FSEventStreamSetDispatchQueue(created, self.queue)
            FSEventStreamStart(created)
            AppLog.library.info("Started directory watcher for \(canonical.count) folders")
        }
    }

    public func stop() {
        runOnQueue { self.stopOnQueue() }
    }

    deinit {
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            stopOnQueue()
        } else {
            queue.sync { self.stopOnQueue() }
        }
    }

    private func runOnQueue(_ work: @escaping () -> Void) {
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            work()
        } else {
            queue.sync(execute: work)
        }
    }

    private func stopOnQueue() {
        if let stream {
            AppLog.library.info("Stopped directory watcher")
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        stream = nil
        pendingNotification?.cancel()
        pendingNotification = nil
        onChange = nil
    }

    fileprivate func scheduleNotification() {
        queue.async { [weak self] in
            guard let self, self.stream != nil else { return }
            self.pendingNotification?.cancel()
            let work = DispatchWorkItem { [weak self] in
                AppLog.library.debug("Directory watcher debounced change fired")
                self?.onChange?()
            }
            self.pendingNotification = work
            self.queue.asyncAfter(deadline: .now() + 1.0, execute: work)
        }
    }
}

/// Top-level nonisolated C callback: it must not inherit actor isolation.
private nonisolated func chapreelDirectoryWatcherCallback(
    _ streamRef: ConstFSEventStreamRef,
    _ clientCallBackInfo: UnsafeMutableRawPointer?,
    _ numEvents: Int,
    _ eventPaths: UnsafeMutableRawPointer,
    _ eventFlags: UnsafePointer<FSEventStreamEventFlags>,
    _ eventIds: UnsafePointer<FSEventStreamEventId>
) {
    guard let clientCallBackInfo else { return }
    Unmanaged<DirectoryWatcher>.fromOpaque(clientCallBackInfo).takeUnretainedValue().scheduleNotification()
}
