import CLibvirt
import Foundation

/// A live serial/paravirt console attached to a domain's PTY over the libvirt
/// stream API. A dedicated thread does blocking receives (the stream rides the
/// existing qemu+ssh transport); writes are small and synchronous.
public final class SerialConsoleHandle: @unchecked Sendable {
    private let stream: OpaquePointer
    private var receiveThread: Thread?
    private let onData: @Sendable (Data) -> Void
    private let onClose: @Sendable (String?) -> Void
    private var closed = false
    private let lock = NSLock()

    init(stream: OpaquePointer,
         onData: @escaping @Sendable (Data) -> Void,
         onClose: @escaping @Sendable (String?) -> Void) {
        self.stream = stream
        self.onData = onData
        self.onClose = onClose
        let t = Thread { [weak self] in self?.receiveLoop() }
        t.name = "vmm-serial-console"
        t.start()
        receiveThread = t
    }

    private func receiveLoop() {
        var buf = [CChar](repeating: 0, count: 16 * 1024)
        while true {
            let n = virStreamRecv(stream, &buf, buf.count)
            if n > 0 {
                onData(Data(bytes: buf, count: Int(n)))
            } else if n == 0 {
                finish(error: nil, endOfStream: true)
                return
            } else {
                lock.lock(); let wasClosed = closed; lock.unlock()
                finish(error: wasClosed ? nil : LibvirtError.lastError(
                    fallback: "Console stream error").message, endOfStream: false)
                return
            }
        }
    }

    /// Frees the stream exactly once. Runs on the receive thread, under the
    /// same lock as `send`/`close`, and marks the handle closed — previously a
    /// guest-side close (VM shutdown, another client forcing the console) freed
    /// the stream and the next keystroke or tab switch used it after free.
    private var finished = false
    private func finish(error: String?, endOfStream: Bool) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        closed = true
        if endOfStream { _ = virStreamFinish(stream) }
        virStreamFree(stream)
        lock.unlock()
        onClose(error)
    }

    /// Sends keystrokes to the guest.
    public func send(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, !finished else { return }
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            var off = 0
            while off < raw.count {
                let n = virStreamSend(stream, base.advanced(by: off)
                    .assumingMemoryBound(to: CChar.self), raw.count - off)
                if n <= 0 { return }
                off += Int(n)
            }
        }
    }

    /// Aborts the stream; the blocked receive unblocks, and the receive
    /// thread (the stream's single owner) frees it and reports the close.
    public func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, !finished else { return }
        closed = true
        virStreamAbort(stream)
    }

    deinit { close() }
}

extension LibvirtConnection {
    /// Opens the domain's primary console device (serial or paravirt).
    public func openSerialConsole(
        uuid: String,
        onData: @escaping @Sendable (Data) -> Void,
        onClose: @escaping @Sendable (String?) -> Void
    ) async throws -> SerialConsoleHandle {
        return try await run { conn in
            try Self.withDomain(conn, uuid: uuid) { dom in
                guard let stream = virStreamNew(conn, 0) else {
                    throw LibvirtError.lastError(fallback: "Failed to create stream")
                }
                guard virDomainOpenConsole(dom, nil, stream,
                                           UInt32(VIR_DOMAIN_CONSOLE_FORCE.rawValue)) == 0 else {
                    virStreamFree(stream)
                    throw LibvirtError.lastError(fallback: "Failed to open the console")
                }
                return SerialConsoleHandle(stream: stream, onData: onData, onClose: onClose)
            }
        }
    }
}
