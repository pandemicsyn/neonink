import NeonInkDesktop

// Preserve the server library’s public token API while sharing the Keychain
// implementation with the small desktop helper.
public typealias MCPTokenStore = NeonInkDesktop.MCPTokenStore
public typealias MCPTokenStoreError = NeonInkDesktop.MCPTokenStoreError
public typealias KeychainMCPTokenStore = NeonInkDesktop.KeychainMCPTokenStore
