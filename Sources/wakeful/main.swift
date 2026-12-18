import Foundation
import IOKit
import IOKit.pwr_mgt

// MARK: - Constants

private enum Constants {
    static let assertionIdentifier = "com.sunknudsen.wakeful"
    static let kIOMessageCanSystemSleep: UInt32 = 0xE0000270
    static let kIOMessageSystemWillSleep: UInt32 = 0xE0000280
    static let kIOMessageSystemHasPoweredOn: UInt32 = 0xE0000300
    static let ioBufferSize = 8192
    static let drainDelay: useconds_t = 100_000
    static let version = "1.2.0"
    static let defaultGracePeriod: TimeInterval = 15.0
    static let maximumGracePeriod: TimeInterval = 25.0
    // macOS forces sleep 30 seconds after sleep notification unless acknowledged
    static let sleepAcknowledgementTimeout: TimeInterval = 28.0
}

// MARK: - Type Aliases

private typealias FileDescriptor = Int32
private typealias SignalNumber = Int32

// MARK: - Process Status

private enum ProcessStatus {
    case exited(code: Int32)
    case signaled(signal: Int32)
    
    init(status: Int32) {
        if (status & 0x7f) == 0 {
            self = .exited(code: (status >> 8) & 0xff)
        } else {
            self = .signaled(signal: status & 0x7f)
        }
    }
    
    var exitCode: Int32 {
        switch self {
        case .exited(let code):
            return code
        case .signaled(let signal):
            return 128 + signal
        }
    }
}

// MARK: - Signal Escalation

private enum SignalEscalation {
    case initial
    case interrupt
    case terminate
    case kill
    
    mutating func escalate() {
        self = switch self {
        case .initial: .interrupt
        case .interrupt: .terminate
        case .terminate, .kill: .kill
        }
    }
    
    var signal: SignalNumber {
        switch self {
        case .initial, .interrupt: SIGINT
        case .terminate: SIGTERM
        case .kill: SIGKILL
        }
    }
    
    var message: String {
        switch self {
        case .initial, .interrupt: 
            "Sending interrupt signal (SIGINT) to child process…"
        case .terminate: 
            "Sending termination signal (SIGTERM) to child process…"
        case .kill: 
            "Forcefully killing child process (SIGKILL)…"
        }
    }
}

// MARK: - Errors

enum WakefulError: LocalizedError {
    case assertionFailed(String)
    case ptyFailed(String)
    
    var errorDescription: String? {
        switch self {
        case .assertionFailed(let reason):
            return "Failed to create power assertion: \(reason)"
        case .ptyFailed(let reason):
            return "PTY error: \(reason)"
        }
    }
}

// MARK: - Standard Error Output

private enum StandardError {
    static func error(_ message: String) {
        FileHandle.standardError.write(Data("Error: \(message)\n".utf8))
    }
    
    static func warning(_ message: String) {
        FileHandle.standardError.write(Data("Warning: \(message)\n".utf8))
    }
    
    static func usage(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }
}

// MARK: - File Descriptor Extensions

extension FileDescriptor {
    var isValid: Bool { self != -1 }
    
    func readData(count: Int) -> Data? {
        var buffer = [UInt8](repeating: 0, count: count)
        let bytesRead = read(self, &buffer, count)
        guard bytesRead > 0 else { return nil }
        return Data(buffer[..<bytesRead])
    }
    
    @discardableResult
    func writeData(_ data: Data) -> Bool {
        data.withUnsafeBytes { buffer in
            guard let baseAddress = buffer.baseAddress else { return false }
            var totalWritten = 0
            while totalWritten < data.count {
                let written = write(self, baseAddress + totalWritten, data.count - totalWritten)
                if written <= 0 { return false }
                totalWritten += written
            }
            return true
        }
    }
    
    func setNonBlocking() throws {
        let flags = fcntl(self, F_GETFL, 0)
        guard flags != -1 else {
            throw WakefulError.ptyFailed("Failed to get flags: \(String(cString: strerror(errno)))")
        }
        guard fcntl(self, F_SETFL, flags | O_NONBLOCK) != -1 else {
            throw WakefulError.ptyFailed("Failed to set non-blocking: \(String(cString: strerror(errno)))")
        }
    }
}

// MARK: - Terminal State

private struct TerminalState {
    private var original: termios?
    
    mutating func enterRawMode() {
        guard isatty(STDIN_FILENO) != 0 else { return }
        
        var termiosStruct = termios()
        guard tcgetattr(STDIN_FILENO, &termiosStruct) == 0 else { return }
        
        original = termiosStruct
        
        var raw = termiosStruct
        cfmakeraw(&raw)
        raw.c_lflag |= tcflag_t(ISIG)
        raw.c_lflag &= ~tcflag_t(ECHO)
        tcsetattr(STDIN_FILENO, TCSANOW, &raw)
    }
    
    func restore() {
        guard var termios = original else { return }
        tcsetattr(STDIN_FILENO, TCSANOW, &termios)
    }
}

// MARK: - Wait Helper

private func waitpidRetrying(_ pid: pid_t, _ status: inout Int32, _ options: Int32) -> Int32 {
    var result: Int32
    repeat {
        result = waitpid(pid, &status, options)
    } while result == -1 && errno == EINTR
    return result
}

// MARK: - WakefulRunner

final class WakefulRunner: @unchecked Sendable {
    private var assertionID: IOPMAssertionID = 0
    private var displayAssertionID: IOPMAssertionID = 0
    private var childPID: pid_t = 0
    private let preventDisplaySleep: Bool
    private let gracePeriod: TimeInterval
    private let verbose: Bool
    
    private var hupSource: DispatchSourceSignal?
    private var signalSource: DispatchSourceSignal?
    private var termSource: DispatchSourceSignal?
    private var winchSource: DispatchSourceSignal?
    private var childSource: DispatchSourceSignal?
    
    private var notifierPort: IONotificationPortRef?
    private var notifierObject: io_object_t = 0
    private var rootPort: io_connect_t = 0
    private var signalEscalation: SignalEscalation = .initial
    private var escalationTimer: DispatchSourceTimer?
    private var pendingSleepNotification: Int?
    private var sleepDeadline: DispatchSourceTimer?
    private var childStatus: Int32 = 0
    
    private var masterFD: FileDescriptor = -1
    private var terminalState = TerminalState()
    private var stdinSource: DispatchSourceRead?
    private var masterSource: DispatchSourceRead?
    
    init(preventDisplaySleep: Bool, gracePeriod: TimeInterval, verbose: Bool) {
        self.preventDisplaySleep = preventDisplaySleep
        self.gracePeriod = gracePeriod
        self.verbose = verbose
    }
    
    deinit {
        cleanup()
    }
    
    // MARK: - Main Entry Point
    
    fileprivate func run(command: String, arguments: [String]) throws -> Int32 {
        try createPowerAssertions()
        registerForPowerNotifications()
        
        defer {
            cleanup()
        }
        
        return try spawnWithPTY(command: command, arguments: arguments)
    }
    
    // MARK: - Power Assertions
    
    private func createPowerAssertions() throws {
        let systemResult = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "\(Constants.assertionIdentifier).preventuseridlesystemsleep" as CFString,
            &assertionID
        )
        
        guard systemResult == kIOReturnSuccess else {
            throw WakefulError.assertionFailed("system sleep")
        }
        
        if preventDisplaySleep {
            let displayResult = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "\(Constants.assertionIdentifier).preventuseridledisplaysleep" as CFString,
                &displayAssertionID
            )
            
            if displayResult != kIOReturnSuccess {
                StandardError.warning("Failed to create display sleep assertion")
            }
        }
    }
    
    private func registerForPowerNotifications() {
        rootPort = IORegisterForSystemPower(
            Unmanaged.passUnretained(self).toOpaque(),
            &notifierPort,
            { refcon, _, messageType, messageArgument in
                guard let refcon else { return }
                let runner = Unmanaged<WakefulRunner>.fromOpaque(refcon).takeUnretainedValue()
                runner.handlePowerNotification(messageType: messageType, messageArgument: messageArgument)
            },
            &notifierObject
        )
        
        guard rootPort != 0, let port = notifierPort else {
            StandardError.warning("Failed to register for power notifications")
            return
        }
        
        CFRunLoopAddSource(
            CFRunLoopGetMain(),
            IONotificationPortGetRunLoopSource(port).takeUnretainedValue(),
            .defaultMode
        )
    }
    
    private func handlePowerNotification(messageType: natural_t, messageArgument: UnsafeMutableRawPointer?) {
        switch messageType {
        case Constants.kIOMessageCanSystemSleep:
            if verbose {
                print("\rIdle sleep detected, denying sleep…\r\n", terminator: "")
            }
            IOCancelPowerChange(rootPort, Int(bitPattern: messageArgument))
            
        case Constants.kIOMessageSystemWillSleep:
            handleSystemWillSleep(messageArgument: messageArgument)
            
        case Constants.kIOMessageSystemHasPoweredOn:
            if verbose {
                print("\rSystem has woken up\r\n", terminator: "")
            }
            
        default:
            break
        }
    }
    
    private func handleSystemWillSleep(messageArgument: UnsafeMutableRawPointer?) {
        let notificationID = Int(bitPattern: messageArgument)

        // If no child process is running, allow sleep
        guard childPID > 0 else {
            IOAllowPowerChange(rootPort, notificationID)
            return
        }

        if verbose {
            print("\rForced sleep detected…\r\n", terminator: "")
        }

        // Acknowledge earlier sleep notification (if any) before holding new one
        acknowledgeSleep()
        pendingSleepNotification = notificationID

        requestShutdown()

        // Sleep is acknowledged when child process exits (see reapChild) or, given macOS forces sleep
        // 30 seconds after notification, slightly before that if child process is still running
        sleepDeadline = makeTimer(after: Constants.sleepAcknowledgementTimeout) { [weak self] in
            guard let self, self.pendingSleepNotification == notificationID else { return }

            if self.verbose {
                print("\rChild process still running, allowing sleep…\r\n", terminator: "")
            }

            self.acknowledgeSleep()
        }
    }

    private func makeTimer(after seconds: TimeInterval, handler: @escaping () -> Void) -> DispatchSourceTimer {
        // Strict timer is used given asyncAfter can fire up to 10% late, which would miss 30-second sleep deadline
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.schedule(deadline: .now() + seconds, leeway: .milliseconds(100))
        timer.setEventHandler(handler: handler)
        timer.resume()
        return timer
    }

    private func acknowledgeSleep() {
        sleepDeadline?.cancel()
        sleepDeadline = nil

        guard let notificationID = pendingSleepNotification else { return }

        pendingSleepNotification = nil
        IOAllowPowerChange(rootPort, notificationID)
    }

    // MARK: - Shutdown

    /// Sends interrupt signal (SIGINT) to child process group (unless already sent) and schedules
    /// termination signal (SIGTERM) for when grace period has elapsed and child process is still running.
    private func requestShutdown() {
        guard childPID > 0 else { return }

        if signalEscalation == .initial {
            signalEscalation.escalate()
            sendSignalToChildProcessGroup()
        }

        guard signalEscalation == .interrupt, escalationTimer == nil else { return }

        // Dispatch time does not advance while computer sleeps, so grace period only counts time awake
        escalationTimer = makeTimer(after: gracePeriod) { [weak self] in
            guard let self, self.childPID > 0, self.signalEscalation == .interrupt else { return }

            self.signalEscalation.escalate()
            self.sendSignalToChildProcessGroup()
        }
    }

    /// Reaps child process (only place where child process is waited for) and stops run loop so
    /// Wakeful exits using child process status.
    private func reapChild() {
        guard childPID > 0 else { return }

        var status: Int32 = 0
        guard waitpidRetrying(childPID, &status, WNOHANG) > 0 else { return }

        childStatus = status
        childPID = 0

        if pendingSleepNotification != nil {
            if verbose {
                print("\rChild process terminated, allowing sleep…\r\n", terminator: "")
            }

            acknowledgeSleep()
        }

        CFRunLoopStop(CFRunLoopGetMain())
    }
    
    // MARK: - Process Spawning
    
    private func spawnWithPTY(command: String, arguments: [String]) throws -> Int32 {
        var master: FileDescriptor = -1
        var windowSize = winsize()
        
        if isatty(STDIN_FILENO) != 0 {
            _ = ioctl(STDIN_FILENO, UInt(TIOCGWINSZ), &windowSize)
        }
        
        let pid = forkpty(&master, nil, nil, &windowSize)
        
        if pid == -1 {
            throw WakefulError.ptyFailed("Failed to fork with PTY: \(String(cString: strerror(errno)))")
        }
        
        if pid == 0 {
            setpgid(0, 0)
            
            var sigset = sigset_t()
            sigemptyset(&sigset)
            sigprocmask(SIG_SETMASK, &sigset, nil)
            
            let args = [command] + arguments
            let cArgs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) } + [nil]
            execvp(command, cArgs)
            
            // Note: Can’t use StandardError here as we’re in a forked child process
            let errorMsg = "Error: failed to execute '\(command)': \(String(cString: strerror(errno)))\n"
            errorMsg.utf8CString.withUnsafeBufferPointer { buffer in
                _ = write(STDERR_FILENO, buffer.baseAddress!, buffer.count - 1) // -1 to exclude null terminator
            }
            Darwin._exit(127)
        }
        
        self.childPID = pid
        self.masterFD = master
        
        terminalState.enterRawMode()
        try masterFD.setNonBlocking()
        setupSignalHandling()
        
        return try forwardIO()
    }
    
    // MARK: - Signal Handling
    
    private func setupSignalHandling() {
        blockSignal(SIGHUP)
        hupSource = makeSignalSource(for: SIGHUP) { [weak self] in
            self?.handleHangup()
        }
        
        blockSignal(SIGINT)
        signalSource = makeSignalSource(for: SIGINT) { [weak self] in
            self?.handleInterruption()
        }
        
        blockSignal(SIGTERM)
        termSource = makeSignalSource(for: SIGTERM) { [weak self] in
            self?.handleTermination()
        }
        
        blockSignal(SIGWINCH)
        winchSource = makeSignalSource(for: SIGWINCH) { [weak self] in
            self?.handleWindowSizeChange()
        }

        // Ignore signals that would otherwise stop or kill Wakeful without cleanup
        // (Ctrl+\, Ctrl+Z and writing to closed pipe)
        signal(SIGQUIT, SIG_IGN)
        signal(SIGTSTP, SIG_IGN)
        signal(SIGPIPE, SIG_IGN)
    }
    
    private func blockSignal(_ signal: SignalNumber) {
        var sigset = sigset_t()
        sigemptyset(&sigset)
        sigaddset(&sigset, signal)
        sigprocmask(SIG_BLOCK, &sigset, nil)
    }
    
    private func makeSignalSource(for signal: SignalNumber, handler: @escaping () -> Void) -> DispatchSourceSignal {
        // Handlers run on main queue so child process state is only ever touched by one thread
        let source = DispatchSource.makeSignalSource(signal: signal, queue: .main)
        source.setEventHandler(handler: handler)
        source.resume()
        return source
    }
    
    private func handleHangup() {
        if verbose {
            print("\rReceived hangup signal…\r\n", terminator: "")
        }

        requestShutdown()
    }

    private func handleInterruption() {
        guard childPID > 0 else { return }

        // Each Ctrl+C escalates (SIGINT, then SIGTERM, then SIGKILL)
        signalEscalation.escalate()
        sendSignalToChildProcessGroup()
    }

    private func handleTermination() {
        if verbose {
            print("\rReceived termination signal…\r\n", terminator: "")
        }

        requestShutdown()
    }

    private func sendSignalToChildProcessGroup() {
        guard childPID > 0 else { return }

        print("\r\(signalEscalation.message)\r\n", terminator: "")
        kill(-childPID, signalEscalation.signal)
    }
    
    private func handleWindowSizeChange() {
        guard masterFD.isValid, isatty(STDIN_FILENO) != 0 else { return }
        
        var windowSize = winsize()
        guard ioctl(STDIN_FILENO, UInt(TIOCGWINSZ), &windowSize) == 0 else { return }
        
        _ = ioctl(masterFD, UInt(TIOCSWINSZ), &windowSize)
        
        if childPID > 0 {
            kill(childPID, SIGWINCH)
        }
    }
    
    // MARK: - I/O Forwarding
    
    private func forwardIO() throws -> Int32 {
        if isatty(STDIN_FILENO) != 0 {
            stdinSource = makeReadSource(from: STDIN_FILENO, to: masterFD)
        }
        
        masterSource = makeReadSource(from: masterFD, to: STDOUT_FILENO)
        
        blockSignal(SIGCHLD)
        
        childSource = makeSignalSource(for: SIGCHLD) { [weak self] in
            self?.reapChild()
        }

        // Child process may have exited before signal source was installed
        DispatchQueue.main.async { [weak self] in
            self?.reapChild()
        }

        CFRunLoopRun()
        
        stdinSource?.cancel()
        masterSource?.cancel()
        
        var sigset = sigset_t()
        sigemptyset(&sigset)
        sigprocmask(SIG_UNBLOCK, &sigset, nil)
        
        usleep(Constants.drainDelay)
        drainRemainingPTYData()
        
        return ProcessStatus(status: childStatus).exitCode
    }
    
    private func makeReadSource(from source: FileDescriptor, to destination: FileDescriptor) -> DispatchSourceRead {
        let readSource = DispatchSource.makeReadSource(fileDescriptor: source, queue: .global())
        readSource.setEventHandler { [weak self] in
            self?.forwardData(from: source, to: destination)
        }
        readSource.resume()
        return readSource
    }
    
    private func forwardData(from source: FileDescriptor, to destination: FileDescriptor) {
        guard source.isValid, destination.isValid else { return }

        var buffer = [UInt8](repeating: 0, count: Constants.ioBufferSize)
        let bytesRead = read(source, &buffer, Constants.ioBufferSize)

        if bytesRead > 0 {
            destination.writeData(Data(buffer[..<bytesRead]))
        } else if bytesRead == 0 || (errno != EAGAIN && errno != EINTR) {
            // Stop watching source at end of file or on error (source would otherwise fire continuously)
            (source == STDIN_FILENO ? stdinSource : masterSource)?.cancel()
        }
    }
    
    private func drainRemainingPTYData() {
        while let data = masterFD.readData(count: Constants.ioBufferSize) {
            STDOUT_FILENO.writeData(data)
        }
    }
    
    // MARK: - Cleanup
    
    private func cleanup() {
        escalationTimer?.cancel()
        escalationTimer = nil
        acknowledgeSleep()
        cleanupDispatchSources()
        terminalState.restore()
        closePTY()
        releasePowerAssertions()
        deregisterPowerNotifications()
    }
    
    private func cleanupDispatchSources() {
        stdinSource?.cancel()
        stdinSource = nil
        masterSource?.cancel()
        masterSource = nil
        hupSource?.cancel()
        hupSource = nil
        signalSource?.cancel()
        signalSource = nil
        termSource?.cancel()
        termSource = nil
        winchSource?.cancel()
        winchSource = nil
        childSource?.cancel()
        childSource = nil

        signal(SIGHUP, SIG_DFL)
        signal(SIGINT, SIG_DFL)
        signal(SIGTERM, SIG_DFL)
        signal(SIGWINCH, SIG_DFL)
        signal(SIGQUIT, SIG_DFL)
        signal(SIGTSTP, SIG_DFL)
        signal(SIGPIPE, SIG_DFL)
    }
    
    private func closePTY() {
        guard masterFD.isValid else { return }
        close(masterFD)
        masterFD = -1
    }
    
    private func releasePowerAssertions() {
        if assertionID != 0 {
            IOPMAssertionRelease(assertionID)
            assertionID = 0
        }
        if displayAssertionID != 0 {
            IOPMAssertionRelease(displayAssertionID)
            displayAssertionID = 0
        }
    }
    
    private func deregisterPowerNotifications() {
        guard rootPort != 0 else { return }
        IODeregisterForSystemPower(&notifierObject)
        IOServiceClose(rootPort)
        if let port = notifierPort {
            IONotificationPortDestroy(port)
        }
        rootPort = 0
    }
}

// MARK: - Command Line Parsing

struct CommandLineOptions {
    var preventDisplaySleep: Bool = false
    var gracePeriod: TimeInterval = Constants.defaultGracePeriod
    var verbose: Bool = false
    var command: String?
    var arguments: [String] = []
}

func parseCommandLine() -> CommandLineOptions? {
    var options = CommandLineOptions()
    var args = Array(CommandLine.arguments.dropFirst())
    
    while let arg = args.first, arg.hasPrefix("-") {
        args.removeFirst()
        
        switch arg {
        case "-d", "--display":
            options.preventDisplaySleep = true
            
        case "-g", "--grace-period":
            guard let gracePeriodStr = args.first,
                  let gracePeriod = TimeInterval(gracePeriodStr),
                  gracePeriod > 0 else {
                StandardError.error("-g/--grace-period requires a positive number of seconds")
                return nil
            }
            if gracePeriod > Constants.maximumGracePeriod {
                StandardError.warning("-g/--grace-period is limited to \(Int(Constants.maximumGracePeriod)) seconds (macOS forces sleep 30 seconds after sleep is requested)")
                options.gracePeriod = Constants.maximumGracePeriod
            } else {
                options.gracePeriod = gracePeriod
            }
            args.removeFirst()

        case "-h", "--help":
            printUsage()
            exit(0)
            
        case "-v", "--verbose":
            options.verbose = true
            
        case "-V", "--version":
            print("Wakeful \(Constants.version)")
            exit(0)
            
        default:
            StandardError.error("Unknown option '\(arg)'")
            printUsage()
            exit(1)
        }
    }
    
    guard let command = args.first else {
        printUsage()
        exit(1)
    }
    
    options.command = command
    options.arguments = Array(args.dropFirst())
    
    return options
}

func printUsage() {
    StandardError.usage("""
    Usage: wakeful [options] <command> [arguments...]
    
    Options:
      -d, --display                 Prevent computer and display from sleeping
      -g, --grace-period <seconds>  Seconds between interrupt and termination signals (default: \(Int(Constants.defaultGracePeriod)), maximum: \(Int(Constants.maximumGracePeriod)))
      -h, --help                    Show this help message and exit
      -v, --verbose                 Make operation more talkative
      -V, --version                 Show version number and exit
    
    Example: wakeful watch ls -la
    
    """)
}

// MARK: - Main Entry Point

guard let options = parseCommandLine(), let command = options.command else {
    exit(1)
}

let runner = WakefulRunner(
    preventDisplaySleep: options.preventDisplaySleep,
    gracePeriod: options.gracePeriod,
    verbose: options.verbose
)

do {
    let exitCode = try runner.run(command: command, arguments: options.arguments)
    exit(exitCode)
} catch {
    StandardError.error(error.localizedDescription)
    exit(1)
}