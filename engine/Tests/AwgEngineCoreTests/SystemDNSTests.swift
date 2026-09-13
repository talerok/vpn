import XCTest
import AwgDomain
@testable import AwgEngineCore

/// Проверки машины системного DNS.
///
/// Самая баговая часть проекта за всю его историю: подменённый резолвер,
/// оставшийся после падения; пропавшие домены поиска; потерянное исходное
/// состояние; примерзший override на старом сетевом сервисе после перехода с
/// Wi-Fi на Ethernet. Раньше её нельзя было проверить, не будучи root, поэтому
/// каждая из этих ошибок находилась в бою.
///
/// Подделка `scutil` теперь с состоянием и ведёт себя как живая утилита —
/// в частности, отказывает с **нулевым** кодом возврата.
final class SystemDNSTests: XCTestCase {

    private var scutil: FakeSCUtil!
    private var backupPath: String!
    private var dns: SystemDNS!

    private let service = "SVC-A"

    override func setUp() {
        super.setUp()
        scutil = FakeSCUtil()
        backupPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("awgroute-dns-\(UUID().uuidString).json").path
        dns = SystemDNS(backupPath: backupPath, runner: scutil, log: SilentLogger())
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: backupPath)
        super.tearDown()
    }

    private var backupExists: Bool { FileManager.default.fileExists(atPath: backupPath) }

    private func key(_ id: String) -> String { "Setup:/Network/Service/\(id)/DNS" }

    // MARK: - Применение

    func testApplyWritesToSetupNamespace() async throws {
        // Именно Setup: DHCP-клиент периодически перезаписывает State:/.../DNS
        // ответом сервера, и override тихо протухал через минуту.
        try await dns.apply(servers: ["1.1.1.1", "8.8.8.8"])

        XCTAssertEqual(scutil.entry(service)?.servers, ["1.1.1.1", "8.8.8.8"])
        XCTAssertTrue(scutil.scripts.contains { $0.contains("set \(key(service))") })
    }

    func testApplyRejectsAddressesThatCouldInjectCommands() async {
        // Адрес попадает в DSL scutil аргументом, а профили приходят из .conf, то
        // есть извне. Перевод строки внутри значения стал бы отдельной командой.
        do {
            try await dns.apply(servers: ["1.1.1.1\nd.add Foo Bar", "not-an-address"])
            XCTFail("ожидался отказ")
        } catch {
            guard case .dnsOverrideFailed = error else { return XCTFail("неожиданно: \(error)") }
        }
        XCTAssertNil(scutil.entry(service), "ничего не должно быть записано")
    }

    func testApplyKeepsSearchDomains() async throws {
        // Раньше сохранялись только адреса, и настроенные пользователем домены
        // пропадали после первого же подключения.
        scutil.seed(service, .init(servers: ["192.168.1.1"], domains: ["lan", "corp.example"]))
        try await dns.apply(servers: ["1.1.1.1"])

        XCTAssertEqual(scutil.entry(service)?.domains, ["lan", "corp.example"])
    }

    func testRepeatedApplyDoesNotRememberOurOwnValuesAsOriginal() async throws {
        scutil.seed(service, .init(servers: ["192.168.1.1"]))
        try await dns.apply(servers: ["1.1.1.1"])
        try await dns.apply(servers: ["9.9.9.9"])
        await dns.restore()

        XCTAssertEqual(scutil.entry(service)?.servers, ["192.168.1.1"],
                       "исходным должен остаться резолвер до первой подмены")
    }

    func testChangingPrimaryServiceRestoresTheOldOne() async throws {
        // Wi-Fi → Ethernet: без этого наш DNS остаётся на прежнем сервисе.
        scutil.seed(service, .init(servers: ["192.168.1.1"]))
        try await dns.apply(servers: ["1.1.1.1"])

        scutil.primaryIPv4 = "SVC-B"
        try await dns.apply(servers: ["1.1.1.1"])

        XCTAssertEqual(scutil.entry("SVC-A")?.servers, ["192.168.1.1"], "прежний сервис восстановлен")
        XCTAssertEqual(scutil.entry("SVC-B")?.servers, ["1.1.1.1"])
    }

    func testFailedRestoreOfThePreviousServiceDoesNotLoseItsBackup() async throws {
        // Раньше результат отката при смене primary выбрасывался, и резерв
        // перезаписывался идентификатором нового сервиса. На прежнем интерфейсе
        // оставался наш DNS без единой записи о том, что там было: чинится только
        // перезагрузкой.
        scutil.seed(service, .init(servers: ["192.168.1.1"]))
        try await dns.apply(servers: ["1.1.1.1"])

        scutil.refusedKeys = [key(service)]
        scutil.primaryIPv4 = "SVC-B"
        do {
            try await dns.apply(servers: ["1.1.1.1"])
            XCTFail("подмена на новом сервисе не должна пройти, пока прежний не восстановлен")
        } catch {
            guard case .dnsOverrideFailed = error else { return XCTFail("неожиданно: \(error)") }
        }

        XCTAssertNil(scutil.entry("SVC-B"), "на новом сервисе ничего не записано")
        // Резерв всё ещё указывает на прежний сервис, значит починка возможна.
        scutil.refusedKeys = []
        await dns.restore()
        XCTAssertEqual(scutil.entry(service)?.servers, ["192.168.1.1"])
    }

    func testIPv6OnlyNetworkStillGetsAnOverride() async throws {
        // В словаре IPv4 PrimaryService нет — раньше это молча оставляло
        // пользователя на резолвере провайдера.
        scutil.primaryIPv4 = nil
        scutil.primaryIPv6 = "SVC-V6"
        try await dns.apply(servers: ["2606:4700:4700::1111"])

        XCTAssertEqual(scutil.entry("SVC-V6")?.servers, ["2606:4700:4700::1111"])
    }

    func testUnexpectedServiceIdIsIgnored() async {
        // Идентификатор подставляется в путь команды. Он приходит от configd, но
        // это единственное значение в DSL, которое иначе не проверялось бы вовсе.
        scutil.primaryIPv4 = "oops; d.add Evil 1"
        do {
            try await dns.apply(servers: ["1.1.1.1"])
            XCTFail("ожидался отказ")
        } catch {
            guard case .dnsOverrideFailed = error else { return XCTFail("неожиданно: \(error)") }
        }
        XCTAssertFalse(scutil.scripts.contains { $0.contains("Evil") })
    }

    // MARK: - Отказ с нулевым кодом возврата

    func testRefusedWriteIsDetectedDespiteZeroExitCode() async {
        // Живой scutil печатает «Permission denied» в stdout и завершается нулём.
        // По коду возврата отказ невидим, поэтому запись проверяется чтением
        // обратно. Без этого подмена считалась бы применённой.
        scutil.refusedKeys = [key(service)]
        do {
            try await dns.apply(servers: ["1.1.1.1"])
            XCTFail("отказ записи обязан быть замечен")
        } catch {
            guard case .dnsOverrideFailed = error else { return XCTFail("неожиданно: \(error)") }
        }
    }

    func testRefusedRestoreKeepsTheBackupForARetry() async throws {
        // Иначе исходное состояние теряется навсегда, и следующая подмена запомнит
        // как «исходный» уже наш VPN-резолвер.
        scutil.seed(service, .init(servers: ["192.168.1.1"]))
        try await dns.apply(servers: ["1.1.1.1"])

        scutil.refusedKeys = [key(service)]
        await dns.restore()

        XCTAssertTrue(backupExists, "резерв нужен для следующей попытки")
        XCTAssertEqual(scutil.entry(service)?.servers, ["1.1.1.1"], "откат не применился")
    }

    func testTimedOutScutilDoesNotPretendToSucceed() async {
        // Подвисший configd — обычное дело при переключении сетей.
        scutil.timeoutKeys = ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"]
        do {
            try await dns.apply(servers: ["1.1.1.1"])
            XCTFail("ожидался отказ")
        } catch {
            guard case .dnsOverrideFailed = error else { return XCTFail("неожиданно: \(error)") }
        }
    }

    func testAChangedPrimaryServiceIsNoticed() async throws {
        scutil.seed(service, .init(servers: ["192.168.1.1"]))
        try await dns.apply(servers: ["1.1.1.1"])

        var changed = await dns.primaryServiceChanged()
        XCTAssertFalse(changed)

        scutil.primaryIPv4 = "SVC-B"
        changed = await dns.primaryServiceChanged()
        XCTAssertTrue(changed, "Wi-Fi → Ethernet под живым туннелем надо заметить")
    }

    // MARK: - Восстановление

    func testRestoreRemovesTheKeyWhenThereWasNoOverride() async throws {
        try await dns.apply(servers: ["1.1.1.1"])   // DNS приходил от DHCP
        await dns.restore()

        XCTAssertNil(scutil.entry(service), "ключа быть не должно")
        XCTAssertFalse(backupExists, "успешное восстановление снимает резерв")
    }

    func testRefusedRemovalIsNotMistakenForASuccessfulRestore() async throws {
        // Вторая половина того же инцидента, и более ходовая: когда DNS приходил
        // от DHCP (обычный случай), восстановление идёт через `remove`, а не через
        // `set`. `scutil` печатает «Permission denied» и выходит с кодом 0 —
        // без сверки чтением отказ выглядел удачей, резерв удалялся, а
        // VPN-резолвер оставался в системе до перезагрузки. Следующая подмена
        // запоминала его как «исходный».
        try await dns.apply(servers: ["1.1.1.1"])   // DNS приходил от DHCP

        scutil.refusedKeys = [key(service)]
        await dns.restore()

        XCTAssertEqual(scutil.entry(service)?.servers, ["1.1.1.1"], "ключ никуда не делся")
        XCTAssertTrue(backupExists, "резерв нужен для следующей попытки")
    }

    func testOtherKeysOfTheDictionarySurviveTheOverride() async throws {
        // `d.init` собирает словарь с нуля, поэтому всё незаписанное исчезает. Тот
        // же дефект однажды чинили для доменов поиска — на оставшихся ключах он
        // остался: `SupplementalMatchDomains` и `ServerPort` пропадали при первом
        // же подключении и не возвращались при откате.
        scutil.seed(service, .init(servers: ["192.168.1.1"],
                                   other: ["SupplementalMatchDomains": ["corp.example", "vpn.example"],
                                           "ServerPort": ["53"]]))
        try await dns.apply(servers: ["1.1.1.1"])

        XCTAssertEqual(scutil.entry(service)?.servers, ["1.1.1.1"])
        XCTAssertEqual(scutil.entry(service)?.other["SupplementalMatchDomains"],
                       ["corp.example", "vpn.example"], "чужие ключи обязаны пережить подмену")
        XCTAssertEqual(scutil.entry(service)?.other["ServerPort"], ["53"])

        await dns.restore()
        XCTAssertEqual(scutil.entry(service)?.servers, ["192.168.1.1"])
        XCTAssertEqual(scutil.entry(service)?.other["ServerPort"], ["53"])
    }

    func testAValueThatCouldInjectACommandIsDroppedRatherThanWritten() async throws {
        // Прочие ключи приходят от configd, но уезжают тем же DSL. Исключений
        // «доверенных» вызовов здесь нет: держать в голове, какой путь безопасен,
        // уже однажды стоило повышения привилегий.
        //
        // Пробел, а не перевод строки: в DSL пробел разделяет элементы массива, и
        // такое значение перевело бы `d.add` на другой ключ. Перевод строки до
        // проверки не доживает — его отсекает разбор, — то есть проверял бы этот
        // тест разбор, а не проверку.
        scutil.seed(service, .init(servers: ["192.168.1.1"],
                                   other: ["Evil": ["ok Pwned"]]))
        try await dns.apply(servers: ["1.1.1.1"])

        XCTAssertFalse(scutil.scripts.contains { $0.contains("Evil") },
                       scutil.scripts.joined(separator: "\n---\n"))
        XCTAssertNil(scutil.entry(service)?.other["Evil"])
    }

    func testRestoreKeepsDomainsWhenOnlyDomainsWereConfigured() async throws {
        // `remove` снёс бы словарь целиком вместе с доменами — этот подслучай
        // однажды уже стоил пользователю коротких имён в локальной сети.
        scutil.seed(service, .init(domains: ["lan"]))
        try await dns.apply(servers: ["1.1.1.1"])
        await dns.restore()

        XCTAssertEqual(scutil.entry(service)?.domains, ["lan"])
        XCTAssertEqual(scutil.entry(service)?.servers, [])
    }

    func testNothingWorthWritingMeansRemovingTheKey() async throws {
        // Пустой словарь — не отсутствие записи: configd продолжает считать его
        // override'ом. Домены здесь отфильтруются как невалидные, серверов нет.
        scutil.seed(service, .init(domains: ["bad domain with spaces"]))
        try await dns.apply(servers: ["1.1.1.1"])
        await dns.restore()

        XCTAssertNil(scutil.entry(service), "писать нечего — ключ надо снимать")
    }

    func testRestoredServersAreValidatedToo() async throws {
        // Адреса из резерва пришли от configd, но путь до записи один, и
        // исключений в нём быть не должно.
        scutil.seed(service, .init(servers: ["192.168.1.1", "not-an-address"]))
        try await dns.apply(servers: ["1.1.1.1"])
        await dns.restore()

        XCTAssertEqual(scutil.entry(service)?.servers, ["192.168.1.1"])
    }

    // MARK: - Осиротевший override

    func testOrphanOverrideIsClearedWhenBackendIsGone() async throws {
        try await dns.apply(servers: ["1.1.1.1"])
        await dns.cleanupOrphan(backendIsAlive: false)

        XCTAssertFalse(backupExists)
        XCTAssertNil(scutil.entry(service))
    }

    func testOrphanCleanupLeavesALiveTunnelAlone() async throws {
        try await dns.apply(servers: ["1.1.1.1"])
        await dns.cleanupOrphan(backendIsAlive: true)

        XCTAssertTrue(backupExists)
        XCTAssertEqual(scutil.entry(service)?.servers, ["1.1.1.1"])
    }
}
