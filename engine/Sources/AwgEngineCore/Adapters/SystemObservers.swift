import Foundation
import Network
import IOKit
import IOKit.pwr_mgt

// Сообщения питания — макросы `IOMessage.h`, в Swift они не импортируются.
// iokit_common_msg(x) = 0xE0000000 | x.
private let messageCanSystemSleep: UInt32 = 0xE000_0270
private let messageSystemWillSleep: UInt32 = 0xE000_0280
private let messageSystemHasPoweredOn: UInt32 = 0xE000_0300

/// Пригодность сетевого пути — на `NWPathMonitor`.
///
/// Наблюдает движок, а не приложение: восстановление сети должно поднимать туннель
/// и тогда, когда окна нет и никто не смотрит.
final class SystemNetworkObserver: NetworkObserving, @unchecked Sendable {

    private let queue = DispatchQueue(label: "dev.awgroute.engine.network", qos: .utility)

    func pathUpdates() -> AsyncStream<Bool> {
        AsyncStream { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                continuation.yield(path.status == .satisfied)
            }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: queue)
        }
    }
}

/// Сон и пробуждение — через IOKit.
///
/// Именно IOKit, а не уведомления NSWorkspace: те приходят в пользовательскую
/// сессию, а демон живёт вне её. И главное — на `kIOMessageSystemWillSleep` система
/// ЖДЁТ подтверждения (до тридцати секунд), поэтому остановить backend можно
/// спокойно. Раньше приложение выпрашивало трёхсекундную отсрочку через
/// `beginActivity`, а остановка занимала до пяти с половиной секунд, и машина
/// засыпала в середине — ответ на команду приходил уже после пробуждения.
final class SystemPowerObserver: PowerObserving, @unchecked Sendable {

    func events() -> AsyncStream<PowerEvent> {
        AsyncStream { continuation in
            let box = Box(continuation: continuation)
            let unmanaged = Unmanaged.passRetained(box)

            let thread = Thread {
                var notifyPort: IONotificationPortRef?
                var notifier: io_object_t = 0
                let rootPort = IORegisterForSystemPower(
                    unmanaged.toOpaque(), &notifyPort, powerCallback, &notifier)

                guard rootPort != MACH_PORT_NULL, let notifyPort else {
                    continuation.finish()
                    unmanaged.release()
                    return
                }
                box.rootPort = rootPort

                CFRunLoopAddSource(CFRunLoopGetCurrent(),
                                   IONotificationPortGetRunLoopSource(notifyPort).takeUnretainedValue(),
                                   .commonModes)
                box.runLoop = CFRunLoopGetCurrent()
                CFRunLoopRun()

                IODeregisterForSystemPower(&notifier)
                IOServiceClose(rootPort)
                IONotificationPortDestroy(notifyPort)
                unmanaged.release()
            }
            thread.name = "dev.awgroute.engine.power"
            thread.start()

            continuation.onTermination = { _ in
                if let loop = box.runLoop { CFRunLoopStop(loop) }
            }
        }
    }

    /// Общий контекст для C-колбэка: он не умеет захватывать замыкания, поэтому
    /// адрес этой коробки уезжает через refcon.
    fileprivate final class Box: @unchecked Sendable {
        let continuation: AsyncStream<PowerEvent>.Continuation
        var rootPort: io_connect_t = 0
        var runLoop: CFRunLoop?

        init(continuation: AsyncStream<PowerEvent>.Continuation) {
            self.continuation = continuation
        }
    }
}

private func powerCallback(refcon: UnsafeMutableRawPointer?,
                           service: io_service_t,
                           messageType: UInt32,
                           messageArgument: UnsafeMutableRawPointer?) {
    guard let refcon else { return }
    let box = Unmanaged<SystemPowerObserver.Box>.fromOpaque(refcon).takeUnretainedValue()
    let rootPort = box.rootPort
    let argument = Int(bitPattern: messageArgument)

    switch messageType {
    case messageCanSystemSleep:
        // Запрос на сон по бездействию. Возражать незачем.
        IOAllowPowerChange(rootPort, argument)

    case messageSystemWillSleep:
        // Система ждёт подтверждения. Отдаём его только когда туннель снят.
        box.continuation.yield(.willSleep(acknowledge: {
            IOAllowPowerChange(rootPort, argument)
        }))

    case messageSystemHasPoweredOn:
        box.continuation.yield(.didWake)

    default:
        break
    }
}
