import Foundation

/// The jailbreak build's automation backend: pokiautod listens on 127.0.0.1:8100 and answers the runner's
/// WebDriverAgent routes through icli. When it answers, Poki needs no pairing file, developer disk image
/// or loopback VPN. Read once per launch, so setup, Home and the transport always agree.
enum PokiJailbreak {
    static let port: UInt16 = 8100

    static let active: Bool = {
        #if targetEnvironment(simulator)
        return false
        #else
        return daemonAnswers()
        #endif
    }()

    private static func daemonAnswers() -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var watch = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&watch, 1, 400) > 0 else { return false }
        var failure: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &failure, &size)
        return failure == 0
    }
}
