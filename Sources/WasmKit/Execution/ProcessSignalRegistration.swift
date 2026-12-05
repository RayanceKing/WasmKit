@preconcurrency import _CWasmKit

/// An explicit, process-wide registration of WasmKit's guard-page handlers.
public final class ProcessSignalRegistration: @unchecked Sendable, Equatable {
    public enum RegistrationError: Swift.Error, Equatable {
        case unsupportedPlatform
        case alreadyInstalled
        case inUse
        case inactive
        case handlerReplaced(signal: Int32)
        case systemCallFailed(signal: Int32, errno: Int32)
    }

    private enum Phase {
        case installed
        case uninstalling
        case uninstalled
    }

    private struct State {
        var engineCount = 0
        var phase = Phase.installed
    }

    nonisolated(unsafe) private var state = PlatformMutex(State())

    private init() {}

    public static func == (lhs: ProcessSignalRegistration, rhs: ProcessSignalRegistration) -> Bool {
        lhs === rhs
    }

    /// Installs the process handlers for SIGSEGV and SIGBUS. Coordinate this
    /// operation with other libraries that register handlers for those signals.
    /// Use explicit guard-page configurations while this handle is installed.
    /// The implicit mprotect policy installs a handler for the process lifetime
    /// and cannot be used while an explicit registration exists.
    /// Keep this handle to uninstall later. Dropping it leaves the handlers installed.
    public static func install() throws(RegistrationError) -> ProcessSignalRegistration {
        guard EngineConfiguration.MemoryBoundsChecking.canUseMprotectMemoryBoundsChecking,
            !Engine.isAddressSanitizerEnabled
        else {
            throw RegistrationError.unsupportedPlatform
        }
        var signal: CInt = 0
        let error = wasmkit_install_trap_handlers(false, &signal)
        guard error == 0 else {
            if signal == 0 { throw RegistrationError.alreadyInstalled }
            throw RegistrationError.systemCallFailed(signal: signal, errno: error)
        }
        return ProcessSignalRegistration()
    }

    /// Restores the previous handlers after all engines using this registration are gone.
    ///
    /// The host must serialize this operation with other libraries' changes to
    /// SIGSEGV and SIGBUS. It must also ensure no thread is still executing or
    /// forwarding to the installed handler before unloading WasmKit's code or
    /// installing another registration.
    public func uninstall() throws(RegistrationError) {
        try state.withLock { state throws(RegistrationError) in
            if state.phase == .uninstalled { return }
            guard state.engineCount == 0 else { throw RegistrationError.inUse }
            // Keep teardown retryable while preventing use after lost ownership
            // or a system call failure that only restored one signal.
            state.phase = .uninstalling
            var signal: CInt = 0
            var replaced = false
            let error = wasmkit_uninstall_trap_handlers(&signal, &replaced)
            if replaced { throw RegistrationError.handlerReplaced(signal: signal) }
            guard error == 0 else {
                throw RegistrationError.systemCallFailed(signal: signal, errno: error)
            }
            state.phase = .uninstalled
        }
    }

    func acquire() throws(RegistrationError) {
        try state.withLock { state throws(RegistrationError) in
            guard state.phase == .installed else { throw RegistrationError.inactive }
            state.engineCount += 1
        }
    }

    func release() {
        state.withLock { $0.engineCount -= 1 }
    }

    static func ensureImplicitInstallation() throws(RegistrationError) {
        var signal: CInt = 0
        let error = wasmkit_install_trap_handlers(true, &signal)
        guard error == 0 else {
            if signal == 0 { throw RegistrationError.alreadyInstalled }
            throw RegistrationError.systemCallFailed(signal: signal, errno: error)
        }
    }
}

/// Runs a callback with any enclosing guest guard parked on its own stack.
@inline(__always)
func withSuspendedTrapGuard<Result, Failure: Swift.Error>(
    _ body: () throws(Failure) -> Result
) throws(Failure) -> Result {
    let guardToResume = wasmkit_trap_guard_suspend()
    defer { wasmkit_trap_guard_resume(guardToResume) }
    return try body()
}

extension Engine {
    /// Tries to handle a fault from an active Wasm invocation. Pass the arguments
    /// received by the host's POSIX SA_SIGINFO signal handler. Return normally
    /// from that handler on true so the OS resumes the redirected context.
    /// On false, continue the host's signal handling.
    @inline(__always)
    public static func tryHandleWasmMemoryFault(
        signal: CInt, info: UnsafeRawPointer?, context: UnsafeMutableRawPointer?
    ) -> Bool {
        wasmkit_try_handle_memory_fault(signal, info, context)
    }
}
