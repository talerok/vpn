import Foundation
import AwgInfrastructure
import AwgPresentation
import AwgDomain
import AwgConfig

/// Корень композиции — единственное место, где конкретные реализации встречаются
/// с портами домена.
///
/// Живёт в собственном модуле, а не в Xcode-таргете приложения. Раньше он не
/// входил ни в один пакет SwiftPM: `swift build` его не компилировал вовсе, и
/// единственная точка, где презентация встречается с инфраструктурой, проверялась
/// только полной сборкой приложения.
///
/// Стало заметно короче, и это главный признак того, что перестройка удалась.
/// Раньше здесь же собирался супервизор, который переводил системные события в
/// команды туннеля, и проводка телеметрии к состоянию. И то и другое было политикой,
/// то есть решением «что делать, когда», — а политика переехала в движок, который
/// один переживает и сон, и закрытие окна.
@MainActor
public final class AppContainer {

    public let profiles: ProfileStore
    public let rules: RulesStore
    public let tunnel: TunnelStore
    public let logs: LogViewModel
    public let telemetry: Telemetry
    public let engine: EngineStore

    public init() {
        let paths = AppPaths.shared
        // До перехода на движок собранный конфиг с распакованным приватным ключом
        // лежал в пользовательском Caches. Удалять его стало некому — убираем сами.
        paths.removeLegacyCache()

        let preferences = UserDefaultsPreferences()

        // ── Адаптеры ──
        let secrets = KeychainSecretStore()
        let session = EngineSessionClient()
        let lifecycle = SystemEngineInstaller(preferences: preferences)
        let profileRepository = FileProfileRepository(directory: paths.profilesDir)
        let rulesRepository = FileRulesRepository(file: paths.rulesFile)
        // Та же проверка правил, что применит движок: расхождение «редактор принял,
        // движок отверг» было бы худшим из вариантов.
        let rulesValidator = SanitizingRulesValidator()

        // ── Наблюдаемое состояние ──
        // Профили нужны туннелю только для переприменения подхваченного
        // соединения, поэтому создаются раньше и передаются замыканием.
        let profileStore = ProfileStore(
            repository: profileRepository,
            importProfile: ImportProfile(parser: AwgConfigFileParser(),
                                         repository: profileRepository,
                                         secrets: secrets),
            deleteProfile: DeleteProfile(repository: profileRepository, secrets: secrets),
            preferences: preferences
        )
        self.profiles = profileStore

        let tunnel = TunnelStore(
            session: session,
            buildSpec: BuildTunnelSpec(materialize: MaterializeProfile(secrets: secrets),
                                       // Сценарий читает СОХРАНЁННЫЕ правила, а не текст
                                       // из редактора: домену незачем знать про
                                       // несохранённые правки.
                                       rules: rulesRepository,
                                       validator: rulesValidator),
            activeProfile: { [weak profileStore] in profileStore?.activeProfile }
        )
        self.tunnel = tunnel

        self.engine = EngineStore(session: session, lifecycle: lifecycle, preferences: preferences)

        self.rules = RulesStore(repository: rulesRepository,
                                validator: rulesValidator,
                                catalog: BundledPresetCatalog())

        // Панель логов сама решает, когда следить за файлом: пока туннель поднят,
        // плюс пауза на предсмертный залп backend'а. Правило целиком внутри неё,
        // здесь только связывание.
        self.logs = LogViewModel(
            source: FileLogSource(fileURL: paths.backendLog),
            fileURL: paths.backendLog,
            phaseUpdates: { [weak tunnel] in tunnel?.phaseUpdates() ?? .finished }
        )

        self.telemetry = Telemetry(
            source: PublicAddressProbe(),
            links: { [weak tunnel] in tunnel?.connectionUpdates() ?? .finished }
        )
    }
}

private extension AsyncStream {
    /// Пустой поток для случая, когда источника уже нет.
    static var finished: AsyncStream<Element> {
        AsyncStream { $0.finish() }
    }
}
