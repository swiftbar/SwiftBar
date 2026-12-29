import Foundation

#if !MAC_APP_STORE

    struct DirectoryObserverError: LocalizedError {
        let url: URL
        let errorCode: CInt

        var errorDescription: String? {
            "Failed to open directory \(url.path): \(String(cString: strerror(errorCode))) (\(errorCode))"
        }
    }

    /// Reports changes anywhere below a folder, and in additional linked folders.
    final class DirectoryObserver {
        /// Owned by the event stream, so a callback in flight never outlives it.
        private final class Handler {
            let action: ([String]) -> Void

            init(action: @escaping ([String]) -> Void) {
                self.action = action
            }
        }

        private static let latency: CFTimeInterval = 0.3
        private let stream: FSEventStreamRef
        public let url: URL

        deinit {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }

        convenience init(url: URL, block: @escaping () -> Void) throws {
            try self.init(url: url, linkedURLs: []) { _ in block() }
        }

        /// - Parameter onChange: Receives the changed folders on a background queue.
        init(url: URL, linkedURLs: [URL], onChange: @escaping ([String]) -> Void) throws {
            // Event streams accept missing paths; report an unusable folder here.
            let fileDescriptor = open(url.path, O_EVTONLY)
            guard fileDescriptor >= 0 else {
                throw DirectoryObserverError(url: url, errorCode: errno)
            }
            close(fileDescriptor)

            let handler = Unmanaged.passRetained(Handler(action: onChange))
            defer { handler.release() }
            var context = FSEventStreamContext(
                version: 0,
                info: handler.toOpaque(),
                retain: { info in
                    guard let info else { return nil }
                    return UnsafeRawPointer(Unmanaged<Handler>.fromOpaque(info).retain().toOpaque())
                },
                release: { info in
                    guard let info else { return }
                    Unmanaged<Handler>.fromOpaque(info).release()
                },
                copyDescription: nil
            )
            let callback: FSEventStreamCallback = { _, info, _, eventPaths, _, _ in
                guard let info else { return }
                let paths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String] ?? []
                Unmanaged<Handler>.fromOpaque(info).takeUnretainedValue().action(paths)
            }
            guard let stream = FSEventStreamCreate(
                nil,
                callback,
                &context,
                ([url] + linkedURLs).map(\.path) as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                Self.latency,
                FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot)
            ) else {
                throw DirectoryObserverError(url: url, errorCode: ENOMEM)
            }

            self.url = url
            self.stream = stream
            FSEventStreamSetDispatchQueue(stream, DispatchQueue.global())
            FSEventStreamStart(stream)
        }
    }
#endif
