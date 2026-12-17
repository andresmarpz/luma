import Foundation
import Darwin

final class Hardware {
    enum HardwareError: Error, LocalizedError, CustomStringConvertible {
        case libraryUnavailable(String)
        case librarySymbolUnavailable(String)
        case initializationFailed(code: Int32, name: String)
        case deviceNotFound(vendorID: UInt16, productID: UInt16)
        case transferFailed(operation: String, key: String, code: Int32, name: String)
        case shortTransfer(operation: String, key: String, expected: Int, actual: Int)
        case unknownKey(String)
        case valueOutOfRange(key: String, value: Int, allowed: ClosedRange<Int>)
        case readbackMismatch(key: String, expected: Int, actual: Int)

        var errorDescription: String? { description }

        var description: String {
            switch self {
            case .libraryUnavailable(let message):
                return "Hardware: libusb is unavailable: \(message)"
            case .librarySymbolUnavailable(let name):
                return "Hardware: libusb symbol unavailable: \(name)"
            case .initializationFailed(let code, let name):
                return "Hardware: libusb initialization failed (\(name), code \(code))"
            case .deviceNotFound(let vendorID, let productID):
                return String(format: "Hardware: USB device %04x:%04x not found", vendorID, productID)
            case .transferFailed(let operation, let key, let code, let name):
                return "Hardware: \(operation) \(key) failed (\(name), code \(code))"
            case .shortTransfer(let operation, let key, let expected, let actual):
                return "Hardware: \(operation) \(key) transferred \(actual) of \(expected) bytes"
            case .unknownKey(let key):
                return "Hardware: unknown control '\(key)'"
            case .valueOutOfRange(let key, let value, let allowed):
                return "Hardware: value \(value) for '\(key)' is outside \(allowed.lowerBound)...\(allowed.upperBound)"
            case .readbackMismatch(let key, let expected, let actual):
                return "Hardware: readback for '\(key)' returned \(actual), expected \(expected)"
            }
        }
    }

    private static let vendorID: UInt16 = 11802
    private static let productID: UInt16 = 19459
    private static let interfaceNumber: UInt16 = 0
    private static let processingUnitID: UInt16 = 5
    private static let terminalID: UInt16 = 1

    private static let requestTypeGet: UInt8 = 0xA1
    private static let requestTypeSet: UInt8 = 0x21
    private static let requestSetCurrent: UInt8 = 0x01
    private static let requestGetCurrent: UInt8 = 0x81
    private static let timeoutMilliseconds: UInt32 = 1000

    private struct Control {
        let key: String
        let entity: UInt16
        let selector: UInt8
        let size: Int
        let allowed: ClosedRange<Int>
        let signed: Bool

        func encode(_ value: Int) -> [UInt8] {
            if size == 1 {
                return [UInt8(value)]
            }
            let word: UInt16
            if signed {
                word = UInt16(bitPattern: Int16(value))
            } else {
                word = UInt16(value)
            }
            return [UInt8(word & 0xFF), UInt8((word >> 8) & 0xFF)]
        }

        func decode(_ bytes: [UInt8]) -> Int {
            if size == 1 {
                return Int(bytes[0])
            }
            let word = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
            if signed {
                return Int(Int16(bitPattern: word))
            }
            return Int(word)
        }
    }

    // Link 2C extension unit FAF1672D-B71B-4793-8C91-7B1C9B7F95F8, interface 0.
    private static let controls: [Control] = [
        Control(key: "hdr", entity: 9, selector: 27, size: 2, allowed: 0...1, signed: false),
        Control(key: "mode", entity: 9, selector: 30, size: 1, allowed: 1...2, signed: false),
        Control(key: "iso", entity: 9, selector: 25, size: 2, allowed: 100...3200, signed: false),
        Control(key: "shutter", entity: 9, selector: 29, size: 2, allowed: 30...2000, signed: false),
        Control(key: "ev", entity: 9, selector: 9, size: 2, allowed: -300...300, signed: true),
        Control(key: "brightness", entity: processingUnitID, selector: 2, size: 2, allowed: 0...100, signed: false),
        Control(key: "contrast", entity: processingUnitID, selector: 3, size: 2, allowed: 0...100, signed: false),
        Control(key: "saturation", entity: processingUnitID, selector: 7, size: 2, allowed: 0...100, signed: false),
        Control(key: "sharpness", entity: processingUnitID, selector: 8, size: 2, allowed: 0...100, signed: false),
        Control(key: "hue", entity: processingUnitID, selector: 6, size: 2, allowed: -15...15, signed: true),
        Control(key: "whiteBalance", entity: processingUnitID, selector: 10, size: 2, allowed: 2000...10000, signed: false),
        Control(key: "autoWhiteBalance", entity: processingUnitID, selector: 11, size: 1, allowed: 0...1, signed: false),
        Control(key: "antiFlicker", entity: processingUnitID, selector: 5, size: 1, allowed: 0...3, signed: false),
        Control(key: "focus", entity: terminalID, selector: 6, size: 2, allowed: 0...100, signed: false),
        Control(key: "autoFocus", entity: terminalID, selector: 8, size: 1, allowed: 0...1, signed: false)
    ]

    private static let controlsByKey: [String: Control] = {
        var map: [String: Control] = [:]
        for control in controls {
            map[control.key] = control
        }
        return map
    }()

    private typealias InitFunction = @convention(c) (UnsafeMutablePointer<OpaquePointer?>?) -> Int32
    private typealias ExitFunction = @convention(c) (OpaquePointer?) -> Void
    private typealias OpenFunction = @convention(c) (OpaquePointer?, UInt16, UInt16) -> OpaquePointer?
    private typealias CloseFunction = @convention(c) (OpaquePointer?) -> Void
    private typealias ControlFunction = @convention(c) (
        OpaquePointer?, UInt8, UInt8, UInt16, UInt16, UnsafeMutablePointer<UInt8>?, UInt16, UInt32
    ) -> Int32
    private typealias ErrorNameFunction = @convention(c) (Int32) -> UnsafePointer<CChar>?

    private struct Runtime {
        let library: UnsafeMutableRawPointer
        let initialize: InitFunction
        let exit: ExitFunction
        let open: OpenFunction
        let close: CloseFunction
        let control: ControlFunction
        let errorName: ErrorNameFunction

        static func load() throws -> Runtime {
            let paths = [
                Bundle.main.bundlePath + "/Contents/Frameworks/libusb-1.0.dylib",
                "/opt/homebrew/lib/libusb-1.0.dylib",
                "/usr/local/lib/libusb-1.0.dylib"
            ]
            var library: UnsafeMutableRawPointer?
            var lastError = "no library path found"
            for path in paths {
                if let loaded = dlopen(path, RTLD_NOW | RTLD_LOCAL) {
                    library = loaded
                    break
                }
                if let error = dlerror() {
                    lastError = String(cString: error)
                }
            }
            guard let handle = library else {
                throw HardwareError.libraryUnavailable(lastError)
            }

            func symbol<T>(_ name: String, _ type: T.Type) throws -> T {
                guard let pointer = dlsym(handle, name) else {
                    let message = dlerror().map { String(cString: $0) } ?? "symbol not found"
                    dlclose(handle)
                    throw HardwareError.librarySymbolUnavailable("\(name): \(message)")
                }
                return unsafeBitCast(pointer, to: type)
            }

            do {
                let initialize: InitFunction = try symbol("libusb_init", InitFunction.self)
                let exit: ExitFunction = try symbol("libusb_exit", ExitFunction.self)
                let open: OpenFunction = try symbol("libusb_open_device_with_vid_pid", OpenFunction.self)
                let close: CloseFunction = try symbol("libusb_close", CloseFunction.self)
                let control: ControlFunction = try symbol("libusb_control_transfer", ControlFunction.self)
                let errorName: ErrorNameFunction = try symbol("libusb_error_name", ErrorNameFunction.self)
                return Runtime(
                    library: handle,
                    initialize: initialize,
                    exit: exit,
                    open: open,
                    close: close,
                    control: control,
                    errorName: errorName
                )
            } catch {
                throw error
            }
        }

        func describe(_ code: Int32) -> String {
            if let pointer = errorName(code) {
                return String(cString: pointer)
            }
            return "LIBUSB_ERROR_\(code)"
        }
    }

    init() {}

    // Skip vendor controls on firmware that maps extension unit 9 differently.
    private func hasLinkExposure(_ runtime: Runtime, _ device: OpaquePointer) -> Bool {
        var desc = [UInt8](repeating: 0, count: 4096)
        let length = Int(runtime.control(device, 0x80, 6, 0x0200, 0, &desc, 4096, 750))
        let guid: [UInt8] = [0x2d,0x67,0xf1,0xfa,0x1b,0xb7,0x93,0x47,0x8c,0x91,0x7b,0x1c,0x9b,0x7f,0x95,0xf8]
        var offset = 0
        while offset+2 <= length {
            let n = Int(desc[offset])
            guard n >= 2, offset+n <= length else { break }
            if n >= 20, desc[offset+1] == 0x24, desc[offset+2] == 6, desc[offset+3] == 9,
               desc[(offset+4)..<(offset+20)].elementsEqual(guid) { return true }
            offset += n
        }
        return false
    }

    func read() throws -> [String:Int] {
        try withDevice { runtime, device in
            var values: [String:Int] = [:]
            let hasVendor = hasLinkExposure(runtime, device)
            for control in Self.controls {
                if control.entity == 9 && !hasVendor { continue }
                do {
                    let bytes = try getCurrent(control, runtime: runtime, device: device)
                    let value = control.decode(bytes)
                    values[control.key] = control.key == "hdr" ? (value >> 2) & 1 : value
                } catch {
                    if control.entity != 9 { throw error }
                }
            }
            return values
        }
    }

    private var lastWrite = -1.0

    func set(_ key: String, _ value: Int) throws {
        guard let control = Self.controlsByKey[key] else {
            throw HardwareError.unknownKey(key)
        }
        guard control.allowed.contains(value) else {
            throw HardwareError.valueOutOfRange(key: key, value: value, allowed: control.allowed)
        }
        let gap = 0.35 - (ProcessInfo.processInfo.systemUptime - lastWrite)
        if gap > 0 { Thread.sleep(forTimeInterval: gap) }
        lastWrite = ProcessInfo.processInfo.systemUptime
        try withDevice { runtime, device in
            if control.entity == 9 && !hasLinkExposure(runtime, device) {
                throw HardwareError.unknownKey(key)
            }
            // The Link 2C ignores 50 but accepts its native 49 code for 1/50 s.
            var expected = control.encode(key == "shutter" && value == 50 ? 49 : value)
            if key == "hdr" {
                // HDR shares a vendor word with unrelated camera features.
                expected = try getCurrent(control, runtime: runtime, device: device)
                expected[0] = (expected[0] & ~4) | UInt8(value << 2)
            }
            try setCurrent(control, bytes: expected, runtime: runtime, device: device)

            var lastBytes: [UInt8] = []
            // ISO can take most of a second to read back on the Link.
            for attempt in 0..<10 {
                let bytes = try self.getCurrent(control, runtime: runtime, device: device)
                if bytes == expected || (key == "shutter" && abs(control.decode(bytes)-value) <= 1) {
                    return
                }
                lastBytes = bytes
                if attempt < 9 {
                    usleep(80_000)
                }
            }
            throw HardwareError.readbackMismatch(
                key: key,
                expected: value,
                actual: control.decode(lastBytes)
            )
        }
    }

    private func withDevice<T>(
        _ body: (Runtime, OpaquePointer) throws -> T
    ) throws -> T {
        let runtime = try Runtime.load()
        defer { _ = dlclose(runtime.library) }

        var context: OpaquePointer?
        let initCode = runtime.initialize(&context)
        guard initCode == 0, let context = context else {
            if initCode == 0 {
                throw HardwareError.initializationFailed(code: 0, name: "null context")
            }
            throw HardwareError.initializationFailed(code: initCode, name: runtime.describe(initCode))
        }
        defer { runtime.exit(context) }

        guard let device = runtime.open(context, Self.vendorID, Self.productID) else {
            throw HardwareError.deviceNotFound(vendorID: Self.vendorID, productID: Self.productID)
        }
        defer { runtime.close(device) }

        return try body(runtime, device)
    }

    private func requestValue(for control: Control) -> UInt16 {
        UInt16(control.selector) << 8
    }

    private func requestIndex(for control: Control) -> UInt16 {
        (control.entity << 8) | Self.interfaceNumber
    }

    private func getCurrent(
        _ control: Control,
        runtime: Runtime,
        device: OpaquePointer
    ) throws -> [UInt8] {
        try transfer(
            operation: "read",
            control: control,
            requestType: Self.requestTypeGet,
            request: Self.requestGetCurrent,
            runtime: runtime,
            device: device,
            payload: [UInt8](repeating: 0, count: control.size)
        )
    }

    private func setCurrent(
        _ control: Control,
        bytes: [UInt8],
        runtime: Runtime,
        device: OpaquePointer
    ) throws {
        _ = try transfer(
            operation: "write",
            control: control,
            requestType: Self.requestTypeSet,
            request: Self.requestSetCurrent,
            runtime: runtime,
            device: device,
            payload: bytes
        )
    }

    private func transfer(
        operation: String,
        control: Control,
        requestType: UInt8,
        request: UInt8,
        runtime: Runtime,
        device: OpaquePointer,
        payload: [UInt8]
    ) throws -> [UInt8] {
        var buffer = payload
        let length = UInt16(buffer.count)
        let result: Int32 = buffer.withUnsafeMutableBufferPointer { pointer in
            runtime.control(
                device,
                requestType,
                request,
                self.requestValue(for: control),
                self.requestIndex(for: control),
                pointer.baseAddress,
                length,
                Self.timeoutMilliseconds
            )
        }
        if result < 0 {
            throw HardwareError.transferFailed(
                operation: operation,
                key: control.key,
                code: result,
                name: runtime.describe(result)
            )
        }
        guard result == Int32(payload.count) else {
            throw HardwareError.shortTransfer(
                operation: operation,
                key: control.key,
                expected: payload.count,
                actual: Int(result)
            )
        }
        return buffer
    }
}
