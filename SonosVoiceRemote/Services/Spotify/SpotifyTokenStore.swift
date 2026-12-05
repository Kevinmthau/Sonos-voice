import Foundation

protocol SpotifyTokenStoring: Sendable {
    func load() -> SpotifyStoredAuthTokens?
    func save(_ tokens: SpotifyStoredAuthTokens)
    func delete()
}

struct SpotifyTokenStore: SpotifyTokenStoring {
    private let store: KeychainCredentialStore
    private let account = "oauth-tokens"

    init(store: KeychainCredentialStore = KeychainCredentialStore(service: "com.kevinthau.SonosVoiceRemote.spotify")) {
        self.store = store
    }

    func load() -> SpotifyStoredAuthTokens? {
        guard let data = store.loadData(account: account) else { return nil }
        return try? JSONDecoder().decode(SpotifyStoredAuthTokens.self, from: data)
    }

    func save(_ tokens: SpotifyStoredAuthTokens) {
        guard let data = try? JSONEncoder().encode(tokens) else { return }
        store.saveData(data, account: account)
    }

    func delete() {
        store.delete(account: account)
    }
}
