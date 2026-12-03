import Foundation
import Testing

@testable import Bydev

// 명세 2절(1.2.2) — 잠금을 보유한 채 포트를 부르지 않는다. 로거 · 난수가 `state`를 읽어도 호출이 끝나야 한다. 예전에는 `start`가
// `random.uuid()`를, 지문 계산이 `logger.warn` · `random.uuid()`를 세션 잠금(`NSLock` — 다시 들어갈 수 없다) 안에서 불러 그 포트가
// `state`를 읽으면 멈췄다.

/// 부를 때마다 세션 상태를 읽는 로거 · 난수다.
private final class StateReader: LogSink, RandomSource, @unchecked Sendable {
    private let lock = NSLock()
    private var session: LicenseSession?
    private var warnCount = 0
    private var uuidCount = 0

    func attach(_ session: LicenseSession) { lock.withLock { self.session = session } }

    var warns: Int { lock.withLock { warnCount } }

    private func read() {
        if let session = lock.withLock({ self.session }) { _ = session.state }
    }

    func debug(_ message: String) {}
    func info(_ message: String) {}
    func warn(_ message: String) {
        read()
        lock.withLock { warnCount += 1 }
    }

    func nextDouble() -> Double {
        read()
        return 0.5
    }

    func uuid() -> String {
        read()
        let n = lock.withLock { () -> Int in
            uuidCount += 1
            return uuidCount
        }
        return String(format: "00000000-0000-4000-8000-%012d", n)
    }
}

/// 기기 식별자를 주지 못한다 — SDK가 실행 동안만 쓰는 ID로 물러난다(명세 10절).
private struct EmptyFingerprint: FingerprintSource {
    func read() throws -> String? { nil }
}

/// 예약을 받기만 하고 돌리지 않는다 — 시작한 획득이 네트워크로 나가지 않게.
private struct IdleScheduler: TaskScheduler {
    func schedule(afterMs delay: Int64, _ work: @escaping @Sendable () async -> Void) -> ScheduleHandle {
        ScheduleHandle(cancel: {})
    }
    func sleep(ms: Int64) async {}
    func wait(for signal: Signal) async {}
}

private func stateReadingSession() throws -> (LicenseSession, StateReader) {
    let reader = StateReader()
    let client = try LicenseClient(
        .init(
            baseURL: "http://127.0.0.1:1", clientId: "cli_01J9M0Y6X4N3Q8ZD5R2KT7VCPW",
            productId: "prod_01J9KZ3F7W2X8YQ4N6M5R1TBCD", scopes: ["session.write"],
            device: DeviceInfo(name: "TEST-PC", platform: "WINDOWS"),
            ports: Ports(
                store: MemoryCredentialStore(), scheduler: IdleScheduler(), random: reader,
                fingerprint: EmptyFingerprint(), logger: reader)))
    let session = try client.session()
    reader.attach(session)
    return (session, reader)
}

/// `run`이 끝나기를 기다린다 — 멈추면(교착) 거짓. 멈춘 스레드가 잠금을 쥐고 있으니 거짓이면 그 세션을 더 부르지 않는다.
private func within(_ what: String, _ run: @escaping @Sendable () -> Void) -> Bool {
    let done = DispatchSemaphore(value: 0)
    Thread {
        run()
        done.signal()
    }.start()
    let finished = done.wait(timeout: .now() + 5) == .success
    #expect(finished, "\(what): 5초 안에 끝나지 않았다 — 잠금을 보유한 채 포트를 불렀다")
    return finished
}

@Test func portsReadingStateDoNotDeadlock() throws {
    let (session, reader) = try stateReadingSession()
    try #require(within("start") { session.start() })
    guard case .starting = session.state else {
        Issue.record("상태 \(session.state), want starting")
        return
    }
    try #require(within("지문 계산(물러남)") { _ = session.fingerprintHash() })
    #expect(reader.warns == 1)
}

@Test func fallbackFingerprintAdoptedOnce() throws {
    let (session, reader) = try stateReadingSession()
    let hashes = Locked<[String]>([])
    try #require(
        within("동시 지문 계산") {
            DispatchQueue.concurrentPerform(iterations: 16) { _ in
                let hash = session.fingerprintHash()
                hashes.withLock { $0.append(hash) }
            }
        })
    #expect(hashes.current.count == 16)
    #expect(Set(hashes.current).count == 1, "동시에 물러나도 ID는 하나다")
    #expect(reader.warns == 1)
}
