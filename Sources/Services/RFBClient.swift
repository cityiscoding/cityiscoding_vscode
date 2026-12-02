import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A minimal RFB (VNC) 3.8 client for QEMU's display on a local unix socket: raw and copy-rect rectangles (the
/// cheapest to decode when nothing crosses a network), screen size changes, pointer and key events.
/// A reader thread owns the protocol; the framebuffer is read under `lock`.
public final class RFBClient: @unchecked Sendable {
    /// Called on the reader thread after a framebuffer update (or a size change).
    public var onUpdate: (@Sendable () -> Void)?
    /// Called once, on the reader thread, when the connection ends.
    public var onDisconnect: (@Sendable (String) -> Void)?

    private let lock = NSLock()
    private let writeLock = NSLock()
    private var fd: Int32 = -1
    private var closed = false
    /// 32-bit pixels, byte order B, G, R, X; `width * height * 4` bytes.
    private var pixels: [UInt8] = []
    private var screenWidth = 0
    private var screenHeight = 0
    private var buttons: UInt8 = 0

    public init() {}

    public var size: (width: Int, height: Int) {
        lock.lock(); defer { lock.unlock() }
        return (screenWidth, screenHeight)
    }

    /// A consistent copy of the screen (empty before the first update).
    public func snapshot() -> (data: Data, width: Int, height: Int) {
        lock.lock(); defer { lock.unlock() }
        return (Data(pixels), screenWidth, screenHeight)
    }

    // MARK: - Connection

    /// Connects (retrying while QEMU is still creating the socket) and starts the reader thread.
    public func connect(unixPath: String, attempts: Int = 100) {
        let thread = Thread { [weak self] in
            guard let self else { return }
            var lastError = "Không kết nối được màn hình máy ảo."
            for _ in 0..<max(1, attempts) {
                if self.isClosed { return }
                if self.openSocket(unixPath) {
                    do {
                        try self.session()
                    } catch let error as RFBError {
                        lastError = error.message
                    } catch {
                        lastError = error.localizedDescription
                    }
                    break
                }
                Thread.sleep(forTimeInterval: 0.2)
            }
            let wasClosed = self.isClosed
            self.close()
            self.releaseSocket()
            if !wasClosed { self.onDisconnect?(lastError) }
        }
        thread.name = "3012.rfb"
        thread.start()
    }

    public func close() {
        writeLock.lock()
        closed = true
        if fd >= 0 { shutdown(fd, Int32(SHUT_RDWR)) }
        writeLock.unlock()
    }

    // The reader owns the descriptor until it has stopped reading, preventing fd reuse races.
    private func releaseSocket() {
        lock.lock()
        pixels = []
        screenWidth = 0
        screenHeight = 0
        lock.unlock()
        writeLock.lock(); defer { writeLock.unlock() }
        if fd >= 0 {
            #if canImport(Darwin)
            _ = Darwin.close(fd)
            #else
            _ = Glibc.close(fd)
            #endif
            fd = -1
        }
    }

    private var isClosed: Bool {
        writeLock.lock(); defer { writeLock.unlock() }
        return closed
    }

    private func openSocket(_ path: String) -> Bool {
        #if canImport(Darwin)
        let type = SOCK_STREAM
        #else
        let type = Int32(SOCK_STREAM.rawValue)
        #endif
        let s = socket(AF_UNIX, type, 0)
        guard s >= 0 else { return false }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < capacity else {
            #if canImport(Darwin)
            _ = Darwin.close(s)
            #else
            _ = Glibc.close(s)
            #endif
            return false
        }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (i, byte) in path.utf8.enumerated() { buffer[i] = byte }
        }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                #if canImport(Darwin)
                Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                #else
                Glibc.connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                #endif
            }
        }
        writeLock.lock(); defer { writeLock.unlock() }
        guard result == 0, !closed else {
            #if canImport(Darwin)
            _ = Darwin.close(s)
            #else
            _ = Glibc.close(s)
            #endif
            return false
        }
        #if canImport(Darwin)
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif
        fd = s
        return true
    }

    // MARK: - Protocol

    struct RFBError: Error { let message: String }

    private func session() throws {
        let version = try read(12)
        guard version.starts(with: Array("RFB ".utf8)) else { throw RFBError(message: "Máy chủ màn hình không phải RFB.") }
        write(Array("RFB 003.008\n".utf8))
        let count = Int(try read(1)[0])
        guard count > 0 else { throw RFBError(message: "Máy chủ màn hình từ chối kết nối.") }
        guard try read(count).contains(1) else { throw RFBError(message: "Màn hình yêu cầu mật khẩu.") }
        write([1])
        guard try readUInt32() == 0 else { throw RFBError(message: "Xác thực màn hình thất bại.") }
        write([1]) // shared
        let width = Int(try readUInt16())
        let height = Int(try readUInt16())
        _ = try read(16)
        let nameLength = Int(try readUInt32())
        guard nameLength <= 1024 * 1024 else { throw RFBError(message: "Tên màn hình quá dài.") }
        _ = try read(nameLength)
        try resize(width, height)
        // 32 bpp, depth 24, little endian, true colour, max 255, shifts R=16 G=8 B=0.
        write([0, 0, 0, 0, 32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0])
        var encodings: [UInt8] = [2, 0, 0, 3]
        for encoding in [Int32(1), 0, -223] { encodings += Self.bytes(UInt32(bitPattern: encoding)) }
        write(encodings)
        requestUpdate(incremental: false)

        while true {
            let message = try read(1)[0]
            switch message {
            case 0: try framebufferUpdate()
            case 1:
                _ = try read(3)
                let entries = Int(try readUInt16())
                _ = try read(entries * 6)
            case 2: break // bell
            case 3:
                _ = try read(3)
                let length = Int(try readUInt32())
                guard length <= 1024 * 1024 else { throw RFBError(message: "Dữ liệu clipboard quá dài.") }
                _ = try read(length)
            default:
                throw RFBError(message: "Thông điệp màn hình không hỗ trợ (\(message)).")
            }
        }
    }

    private func framebufferUpdate() throws {
        _ = try read(1)
        let count = Int(try readUInt16())
        var resized = false
        for _ in 0..<count {
            let x = Int(try readUInt16()), y = Int(try readUInt16())
            let w = Int(try readUInt16()), h = Int(try readUInt16())
            let encoding = Int32(bitPattern: try readUInt32())
            switch encoding {
            case 0:
                try validateRect(x: x, y: y, w: w, h: h)
                let data = try read(w * h * 4)
                blit(data, x: x, y: y, w: w, h: h)
            case 1:
                let sx = Int(try readUInt16()), sy = Int(try readUInt16())
                try validateRect(x: x, y: y, w: w, h: h)
                try validateRect(x: sx, y: sy, w: w, h: h)
                copy(fromX: sx, fromY: sy, x: x, y: y, w: w, h: h)
            case -223:
                try resize(w, h)
                resized = true
            default:
                throw RFBError(message: "Kiểu mã hoá không hỗ trợ (\(encoding)).")
            }
        }
        onUpdate?()
        requestUpdate(incremental: !resized)
    }

    private func validateRect(x: Int, y: Int, w: Int, h: Int) throws {
        let current = size
        guard w > 0, h > 0, x <= current.width, y <= current.height,
              w <= current.width - x, h <= current.height - y else {
            throw RFBError(message: "Hình chữ nhật màn hình không hợp lệ.")
        }
    }

    private func resize(_ width: Int, _ height: Int) throws {
        guard width > 0, height > 0, width <= 4096, height <= 4096,
              width <= (16 * 1024 * 1024 / 4) / height else {
            throw RFBError(message: "Kích thước màn hình không hợp lệ.")
        }
        lock.lock(); defer { lock.unlock() }
        screenWidth = width
        screenHeight = height
        pixels = [UInt8](repeating: 0, count: width * height * 4)
    }

    private func blit(_ data: [UInt8], x: Int, y: Int, w: Int, h: Int) {
        lock.lock(); defer { lock.unlock() }
        guard x >= 0, y >= 0, x < screenWidth, y < screenHeight else { return }
        let columns = min(w, screenWidth - x)
        let rows = min(h, screenHeight - y)
        let stride = screenWidth * 4
        pixels.withUnsafeMutableBytes { target in
            data.withUnsafeBytes { source in
                for row in 0..<rows {
                    memcpy(target.baseAddress! + (y + row) * stride + x * 4, source.baseAddress! + row * w * 4, columns * 4)
                }
            }
        }
    }

    private func copy(fromX sx: Int, fromY sy: Int, x: Int, y: Int, w: Int, h: Int) {
        lock.lock(); defer { lock.unlock() }
        guard sx >= 0, sy >= 0, x >= 0, y >= 0, sx + w <= screenWidth, x + w <= screenWidth,
              sy + h <= screenHeight, y + h <= screenHeight else { return }
        let stride = screenWidth * 4
        pixels.withUnsafeMutableBytes { buffer in
            let base = buffer.baseAddress!
            // Walk rows away from the overlap so nothing is read after it was overwritten.
            let order = y > sy ? Array((0..<h).reversed()) : Array(0..<h)
            for row in order {
                memmove(base + (y + row) * stride + x * 4, base + (sy + row) * stride + sx * 4, w * 4)
            }
        }
    }

    private func requestUpdate(incremental: Bool) {
        let current = size
        write([3, incremental ? 1 : 0, 0, 0, 0, 0] + Self.bytes(UInt16(current.width)) + Self.bytes(UInt16(current.height)))
    }

    // MARK: - Input

    /// Absolute pointer position and buttons (1 left, 2 middle, 4 right, 8 wheel up, 16 wheel down).
    public func sendPointer(x: Int, y: Int, buttons mask: UInt8) {
        let current = size
        guard current.width > 0, current.height > 0 else { return }
        buttons = mask
        let px = UInt16(max(0, min(x, current.width - 1)))
        let py = UInt16(max(0, min(y, current.height - 1)))
        write([5, mask] + Self.bytes(px) + Self.bytes(py))
    }

    public func sendKey(_ keysym: UInt32, down: Bool) {
        write([4, down ? 1 : 0, 0, 0] + Self.bytes(keysym))
    }

    /// Press and release `keysym` while `modifiers` are held.
    public func tap(_ keysym: UInt32, modifiers: [UInt32] = []) {
        for modifier in modifiers { sendKey(modifier, down: true) }
        sendKey(keysym, down: true)
        sendKey(keysym, down: false)
        for modifier in modifiers.reversed() { sendKey(modifier, down: false) }
    }

    /// Types text as key presses (US layout: shifted characters hold Shift).
    public func type(_ text: String) {
        for scalar in text.unicodeScalars {
            let keysym = RFBKeys.keysym(for: scalar)
            tap(keysym, modifiers: RFBKeys.needsShift(scalar) ? [RFBKeys.shift] : [])
        }
    }

    // MARK: - IO

    private func read(_ count: Int) throws -> [UInt8] {
        guard count >= 0, count <= 64 * 1024 * 1024 else { throw RFBError(message: "Dữ liệu màn hình không hợp lệ.") }
        var buffer = [UInt8](repeating: 0, count: count)
        var offset = 0
        let socket = currentSocket()
        while offset < count {
            let n = buffer.withUnsafeMutableBytes { raw in
                #if canImport(Darwin)
                Darwin.read(socket, raw.baseAddress! + offset, count - offset)
                #else
                Glibc.read(socket, raw.baseAddress! + offset, count - offset)
                #endif
            }
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                throw RFBError(message: "Màn hình máy ảo đã đóng.")
            }
            offset += n
        }
        return buffer
    }

    private func currentSocket() -> Int32 {
        writeLock.lock(); defer { writeLock.unlock() }
        return fd
    }

    private func readUInt16() throws -> UInt16 {
        let b = try read(2)
        return UInt16(b[0]) << 8 | UInt16(b[1])
    }

    private func readUInt32() throws -> UInt32 {
        let b = try read(4)
        return UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])
    }

    private func write(_ bytes: [UInt8]) {
        writeLock.lock(); defer { writeLock.unlock() }
        guard fd >= 0 else { return }
        var offset = 0
        while offset < bytes.count {
            let n = bytes.withUnsafeBytes { raw -> Int in
                #if canImport(Darwin)
                return Darwin.write(fd, raw.baseAddress! + offset, bytes.count - offset)
                #else
                return Glibc.send(fd, raw.baseAddress! + offset, bytes.count - offset, Int32(MSG_NOSIGNAL))
                #endif
            }
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                return
            }
            offset += n
        }
    }

    static func bytes(_ value: UInt16) -> [UInt8] { [UInt8(value >> 8), UInt8(value & 0xFF)] }
    static func bytes(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
    }
}

/// X11 keysyms used by the display's keyboard and shortcut bar.
public enum RFBKeys {
    public static let backspace: UInt32 = 0xFF08
    public static let tab: UInt32 = 0xFF09
    public static let enter: UInt32 = 0xFF0D
    public static let escape: UInt32 = 0xFF1B
    public static let insert: UInt32 = 0xFF63
    public static let delete: UInt32 = 0xFFFF
    public static let home: UInt32 = 0xFF50
    public static let end: UInt32 = 0xFF57
    public static let pageUp: UInt32 = 0xFF55
    public static let pageDown: UInt32 = 0xFF56
    public static let left: UInt32 = 0xFF51
    public static let up: UInt32 = 0xFF52
    public static let right: UInt32 = 0xFF53
    public static let down: UInt32 = 0xFF54
    public static let shift: UInt32 = 0xFFE1
    public static let control: UInt32 = 0xFFE3
    public static let alt: UInt32 = 0xFFE9
    public static let meta: UInt32 = 0xFFEB
    public static let capsLock: UInt32 = 0xFFE5
    public static let printScreen: UInt32 = 0xFF61
    public static let menu: UInt32 = 0xFF67

    public static func function(_ n: Int) -> UInt32 { 0xFFBE + UInt32(max(1, min(n, 12)) - 1) }

    public static func keysym(for scalar: Unicode.Scalar) -> UInt32 {
        switch scalar {
        case "\n", "\r": return enter
        case "\t": return tab
        case "\u{8}", "\u{7F}": return backspace
        case "\u{1B}": return escape
        default:
            let value = scalar.value
            return value < 0x100 ? value : 0x0100_0000 + value
        }
    }

    public static func needsShift(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.value >= 65 && scalar.value <= 90 { return true }
        return "~!@#$%^&*()_+{}|:\"<>?".unicodeScalars.contains(scalar)
    }
}
