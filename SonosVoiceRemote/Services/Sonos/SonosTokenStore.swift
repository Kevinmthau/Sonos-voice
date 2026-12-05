import Foundation

struct SonosTokenStore: Sendable {
    private let store: KeychainCredentialStore
    private let account = "oauth-tokens"

    init(store: KeychainCredentialStore = KeychainCredentialStore(service: "com.kevinthau.SonosVoiceRemote.sonos")) {
        self.store = store
    }

    func load() -> StoredAuthTokens? {
        guard let data = store.loadData(account: account) else { return nil }
        return try? JSONDecoder().decode(StoredAuthTokens.self, from: data)
    }

    func save(_ tokens: StoredAuthTokens) {
        guard let data = try? JSONEncoder().encode(tokens) else { return }
        store.saveData(data, account: account)
    }

    func delete() {
        store.delete(account: account)
    }
}
