# Integration with the Bitwarden desktop app

The app depends on two internal interfaces of the Bitwarden desktop app. Neither is documented or
stable, so this file records what is relied on and where it lives upstream
([bitwarden/clients](https://github.com/bitwarden/clients)), to make adapting to a desktop app
update quick. Verified against Bitwarden desktop 2026.11.1.

## State file

`~/Library/Application Support/Bitwarden/data.json` (Mac App Store build:
`~/Library/Containers/com.bitwarden.desktop/Data/Library/Application Support/Bitwarden/data.json`).

A flat JSON object. Keys are `global_<group>_<name>` and `user_<user id>_<group>_<name>`.
`DesktopState` reads:

| Key                                               | Content                                                     |
| ------------------------------------------------- | ----------------------------------------------------------- |
| `global_account_activeAccountId`                  | User id of the account active in the desktop app            |
| `user_<id>_ciphers_ciphers`                       | Vault items by id, text values as encrypted strings         |
| `user_<id>_crypto_accountCryptographicState`      | `{"V1": {"private_key": …}}`, the encrypted RSA private key |
| `user_<id>_crypto_organizationKeys`               | Organization keys by organization id, RSA-wrapped           |
| `user_<id>_vaultTimeoutSettings_vaultTimeout`     | `never`, `onRestart`, `onLocked`, `onSleep`, `onIdle` or a number of minutes |
| `user_<id>_autofillSettingsLocal_clearClipboardDelay` | `never`, `tenSeconds`, … `fiveMinutes`                  |
| `user_<id>_biometricSettings_biometricUnlockEnabled`  | Whether Touch ID unlock is on                           |
| `global_domainSettings_showFavicons`              | "Show website icons"; on when absent                        |
| `global_translation_locale`                       | The desktop app's language, such as `sk`; absent when it follows the system |
| `user_<id>_environment_environment`               | `{"region", "urls": {"base", "icons", "webVault", …}}`, the account's server |

Values that are absent take the desktop app's defaults, which upstream defines in:

- vault timeout `onRestart`: `apps/desktop/src/app/services/services.module.ts`
  (`DEFAULT_VAULT_TIMEOUT`); the names in
  `libs/common/src/key-management/vault-timeout/types/vault-timeout.type.ts`
- clear clipboard `fiveMinutes`: `libs/common/src/autofill/services/autofill-settings.service.ts`;
  the names in `libs/common/src/autofill/constants/index.ts`
- "idle" means five minutes without input: `apps/desktop/src/main/power-monitor.main.ts`

### Website icons

The icon of a login is `<icon service>/<host name of its first website>/icon.png`
(`libs/common/src/vault/icon/build-cipher-icon.ts`). The icon service is `urls.icons` if set, else
`/icons` on `urls.base` or `urls.webVault`, else the service of the cloud region `US` or `EU`
(`libs/common/src/platform/services/default-environment.service.ts`). Where the desktop app would
fall back to the US cloud for an environment that names no server, this app shows no icons.

### Encryption

Encrypted strings are `<type>.<base64 parts joined by |>`. Supported: type 2 (AES-256-CBC with
HMAC-SHA256, `iv|ciphertext|mac`) and types 3 and 4 (RSA-2048-OAEP with SHA-256 and SHA-1). Every
other type, and an account state other than `V1`, is rejected.

Key hierarchy: the user key (64 bytes: AES key, then HMAC key) decrypts the private key (PKCS#8)
and personal items; the private key unwraps organization keys; an item with a `key` of its own has
that key wrapped by the user key or its organization's key.

## Biometric unlock over IPC

The desktop app serves its browser extension and its command line tool through a local socket.
`desktop_proxy`, inside the app bundle, relays native messaging frames (32 bit length in native
byte order, then JSON) between its standard input and output and that socket. This app starts the
proxy with `--client=cli`, so the proxy announces the connection as the command line tool
(`{"clientType": "cli"}`). The desktop app then addresses it as `{"Cli": {"id": {"Id": <connection
number>}}}` and leaves it out of its broadcasts to browsers; without the argument it would count as
a browser.

The protocol is the IPC of the Bitwarden SDK
([bitwarden/sdk-internal](https://github.com/bitwarden/sdk-internal), crate `bitwarden-ipc`), in
four layers:

1. **Messages.** The proxy sends `{"command": "connected"}` once it has reached the desktop app.
   The client sends `{"type": "bitwarden-ipc-message", "message": {"destination":
   "DesktopRenderer", "payload": [bytes as numbers], "topic"}}`, without `topic` when there is
   none. The desktop app's main process forwards it to its renderer process and relays the
   renderer's answers as `{"type": "forwarded-bitwarden-ipc-message", "message": {…},
   "originalSource": "DesktopRenderer"}`.
2. **Frames.** The payload is a CBOR `Frame` in serde's encoding (ciborium):
   `{"HandshakeStart": {"ciphersuite", "noise_frame"}}`, `{"HandshakeFinish": noise_frame}`,
   `{"TransportFrame": {"payload", "nonce"}}` or `"CryptoInvalidated"`. `noise_frame` is an array
   of integers, `payload` a byte string.
3. **Encryption.** The client starts a Noise NN handshake in the SDK's default suite
   `Noise_NN_P256_AESGCM_SHA256`, with an empty prologue, empty payloads and uncompressed P-256
   keys. The split keys encrypt the transport frames with AES-256-GCM. Unlike plain Noise, every
   frame carries its nonce, nonces start at 1, and a receiver accepts only a nonce higher than all
   before. A side without a session for a transport frame answers `CryptoInvalidated`. The desktop
   app keeps a session per connection, so every conversation starts with a handshake.
4. **Requests.** A request is the JSON `{"request": {"user_id"}, "request_id", "request_type",
   "response_topic": "RpcResponseMessage:<request_id>"}` on the topic `RpcRequestMessage`; the
   answer `{"result": {"Ok": …} or {"Err": …}, "request_id", "request_type"}` comes on the response
   topic. `GetBiometricsStatus` answers `"Available"`, `"UnlockNeeded"`, `"HardwareUnavailable"` or
   `"NotEnabled"`; `UnlockBiometrics` answers `{"user_key": <Base64 of the 64 byte key> or null}`.
   An error is a variant name such as `"NoHandlerFound"`, or an object with the name as its one
   key.

Messages carry no timestamps: the nonces and a new session for every connection keep a recorded
message from being accepted twice.

Upstream sources, as of desktop 2026.11.1 and sdk-internal `42c83915`, the commit of the
`@bitwarden/sdk-internal` npm package that this desktop version pins:

- proxy: `apps/desktop/desktop_native/proxy/src/main.rs`; its announcement:
  `apps/desktop/desktop_native/core/src/ipc/announcement.rs`
- routing in the main process: `apps/desktop/src/platform/services/ipc.main.service.ts`
- the handlers in the renderer: `apps/desktop/src/key-management/biometrics/renderer-biometrics.service.ts`
- the command line tool, the model for this client: `apps/cli/src/platform/services/cli-desktop-ipc.transport.ts`,
  `apps/cli/src/key-management/cli-biometrics-service.ts`
- SDK: `crates/bitwarden-ipc/src/crypto_provider/noise/`, `crates/bitwarden-ipc/src/rpc/`,
  `crates/bitwarden-shared-unlock/src/wasm/biometrics.rs`
- the Touch ID prompt: `apps/desktop/src/key-management/biometrics/os-biometrics-mac.service.ts`

`scripts/noise-vectors` prints the test vectors that `Tests/QuickAccessCoreTests/NoiseVectors.swift`
holds, made with snow, ciborium and serde_json in the versions that sdk-internal pins. When upstream changes
the suite or a frame, update its versions and types and run it again:
`nix shell nixpkgs#cargo nixpkgs#rustc -c cargo run --manifest-path scripts/noise-vectors/Cargo.toml`.

Desktop 2026.11.1 removed the previous protocol, an RSA handshake followed by `setupEncryption`
and `unlockWithBiometricsForUser` messages (bitwarden/clients#24587).

The Touch ID prompt is a system dialog owned by the desktop app. No reply comes until the user
acts on it, and macOS fails it at once while the screen is locked.

The socket is in the desktop app's app group container
(`~/Library/Group Containers/LTZ2PFU5D6.com.bitwarden.desktop/s.bw`, see
`apps/desktop/desktop_native/core/src/ipc/mod.rs`). Only a process that is not sandboxed, or the
desktop app's own proxy, can reach it, which is why this app cannot be sandboxed and so cannot be
distributed through the Mac App Store. The proxy is expected at `Contents/MacOS/desktop_proxy` in
the desktop app's bundle; `InstalledDesktopApp.locateProxyExecutable` has to follow if upstream
moves it.

## When it stops working

- `just diagnose` reads the state file and asks the desktop app for the biometrics status, with no
  Touch ID prompt. `just diagnose --unlock` also requests an unlock and decrypts the vault. Both
  print counts and settings only.
- The desktop app logs its side to `~/Library/Application Support/Bitwarden/app.log`. A line
  `Native messaging client <n> has connected as cli` shows that the proxy reached it. The
  handshake and the requests leave no line there, even when they succeed.
