import Foundation

/// Подставляет в профиль настоящие секреты из `SecretStore`.
///
/// Отдельным сценарием, потому что это единственное место, где секреты покидают
/// хранилище, — и его хочется видеть целиком.
public struct MaterializeProfile: Sendable {
    private let secrets: SecretStore

    public init(secrets: SecretStore) {
        self.secrets = secrets
    }

    public func callAsFunction(_ profile: Profile) throws(SpecBuildError) -> AwgConfig {
        var cfg = profile.config

        if cfg.interface.privateKey == Profile.secretPlaceholder {
            let stored: String?
            do { stored = try secrets.privateKey(profileID: profile.id) }
            catch { throw .secretStoreUnavailable(detail: "\(error)") }
            guard let key = stored else { throw .privateKeyMissing(profileName: profile.name) }
            cfg.interface.privateKey = key
        }

        for i in cfg.peers.indices where cfg.peers[i].presharedKey == Profile.secretPlaceholder {
            // Отсутствие PSK — такая же явная ошибка, как отсутствие приватного ключа.
            // Молчаливый nil давал туннель без preshared key, висящий без хендшейка.
            let stored: String?
            do { stored = try secrets.presharedKey(profileID: profile.id, peerIndex: i) }
            catch { throw .secretStoreUnavailable(detail: "\(error)") }
            guard let psk = stored else {
                throw .presharedKeyMissing(profileName: profile.name, peerIndex: i)
            }
            cfg.peers[i].presharedKey = psk
        }
        return cfg
    }
}
