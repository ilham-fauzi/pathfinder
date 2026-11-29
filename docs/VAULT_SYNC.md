# Vault Sync (v0.3.0)

Vault Sync sends video and audio files from this Mac to an encrypted [vaultvid](https://github.com/ilham-fauzi/vaultvid) server. One direction only: Mac → vault. Pathfinder never deletes anything in the vault.

## Server setup (vaultvid ≥ 0.5.0)

```sh
vaultvid init ~/vault                                     # once
vaultvid token create ~/vault --name my-mac --role uploader   # prints vvt_… once; paste it in Pathfinder
vaultvid serve ~/vault --addr 127.0.0.1:8765 \
    --enable-upload --require-session --no-ephemeral-token
```

`--enable-upload` is required (without it every upload route answers 404 `uploads_disabled`). The vault folder must be writable by the server process. Useful limits: `--upload-max-size`, `--upload-quota`, `--upload-min-free`, `--upload-max-parallel`.

## Connection modes

| Mode | Use when | How |
|---|---|---|
| **SSH tunnel** | The server listens on its own loopback (`--addr 127.0.0.1:8765`), reachable by SSH | Pathfinder runs `ssh -N -L 127.0.0.1:<local>:127.0.0.1:<remote>` (its own process, separate from the VPN) and talks plain HTTP to `127.0.0.1:<local>` inside it |
| **HTTPS** | The server listens on the LAN with TLS (`--tls-cert/--tls-key` or `--tls-self-signed`) | Direct HTTPS. For a certificate not signed by a known authority, confirm its SHA-256 fingerprint once (trust on first use); it is pinned and any other certificate is refused |

Plain `http://` is accepted **only** for `127.0.0.1`, `localhost` and `::1`. Any other `http://` address is rejected with an explanation.

The tunnel reuses the VPN feature's `SSHTunnelManager` (host-key confirmation, key/agent/Keychain handling, orphan cleanup). It is a second instance with its own settings, Keychain entries and local port, so the VPN and Vault Sync never share a tunnel. The tunnel opens on demand and closes about two minutes after the last use.

### Settings > Vault

Name, connection mode, token (Keychain), **Test connection** (SSH tunnel → server reachable → token accepted → role → uploads enabled, each step reported), copy/move, delete options, concurrency (1–3), speed limit, filters, watched folders, "send after download", notifications, log privacy. "Disconnect" removes the token, session and SSH secrets from the Keychain.

## How uploads work

1. The file is read once to compute its BLAKE3 hash (4 MiB at a time), then declared: `POST /api/v1/uploads {name,size,hash}`.
2. Pieces (default 4 MiB, a multiple of the server's `chunk_size`, never above `max_piece_bytes`) are sent with `PATCH` and `Upload-Offset`. Memory stays at about one piece however large the file is.
3. `POST …/finish` seals it (`202` is polled until done). Duplicate content is answered `200 duplicate:true`.
4. The server's offset is always the truth: after a dropped connection, a `409 offset_mismatch`, or an app restart, the client asks `GET /uploads/{id}` and continues from there.

Failure handling: network errors retry with exponential backoff (1, 2, 4 … 30 s, six attempts); then the file goes back to the queue as *waiting* and a background check polls the server (5 s growing to 60 s). A dead or locked server never fails files permanently. `429` waits for `Retry-After`; `413`, `415`, `422` fail only that file; token/role/uploads-off/certificate problems stop the queue and say why. The file is checked at every piece: if its size or modification time changes it is marked **changed** (the half upload is cancelled on the server and the original is never deleted).

Sessions follow the native flow of the vaultvid API: device token → access + refresh pair (Keychain), silent refresh before expiry, one refresh at a time (a second concurrent refresh would reuse a rotated token and make the server revoke the session), `session_revoked`/`session_expired` → sign in again with the device token.

### BLAKE3

A small portable implementation lives in `Pathfinder/Vault/Blake3.swift` (no dependency), verified against the official test vectors and cross-checked with the reference implementation and with the vaultvid server itself (hash mismatches are refused by the server). It runs at roughly disk speed on Apple silicon in release builds.

## Move mode and deleting originals

Default is **copy**. **Move** must be switched on, and "delete the original after a verified upload" is a second switch. The original is removed only if **all** hold (`VaultDeletionPolicy`):

1. `finish` returned `state: done` with an `item_id` (201), or `200 duplicate` (which additionally requires the client hash to have been sent);
2. the size reported by the server equals the local size;
3. a hash was sent and the server accepted it (the server refuses `hash_mismatch` and discards the upload); if the server ever reports a hash, it must equal the local one;
4. the file is unchanged (size and modification time) since the upload began, checked again immediately before removal;
5. the option is on.

Then it goes to the **Trash** (default), or is deleted permanently (separate option, with a warning), immediately or after 1 h / 24 h / 7 days. Files waiting to be deleted are listed and can be kept; they are re-checked when due. Every removal is logged and recorded in the ledger. Note: the vault protocol does not report the stored hash, so rule 3 relies on the server verifying the hash we declared.

## Ledger

`~/Library/Application Support/Pathfinder/vault-ledger.sqlite` (SQLite, WAL, `synchronous=FULL`, mode 0600): per file the source path, size, mtime, hash, status, upload id, vault `item_id`, times and last error. It stores no tokens. It prevents re-uploading the same path+size+mtime, detects changed files, restores the queue after a quit or crash, and feeds the History view. "Forget history" clears finished entries; it does not touch the vault.

## Sources

- **One-off**: Add files… or drag-and-drop → recursive scan → **Preview** (count, size, skipped by reason) → Send.
- **Watch**: FSEvents on chosen folders; a file is queued after its size and mtime stay unchanged for N seconds (default 10), and never while it looks like a partial download (`.part`, `.crdownload`, `.download`, `.tmp`, `.ytdl`, yt-dlp `name.f137.mp4` pieces, …). New files only: enabling the watch does not upload what is already there (use Add files for that).
- **After download**: Settings > Output or Vault. Uses the file the download finished with (and its real extension for disguised files). Does nothing to downloads when off.
- **Filters**: extensions (default: common video and audio), exclude globs, minimum size, hidden/system files. Symbolic links are never followed; nothing outside the chosen items is read.

## Info.plist and entitlements

- `NSAppTransportSecurity` exceptions for **`localhost` and `127.0.0.1` only** (`NSExceptionAllowsInsecureHTTPLoads`), for the plain-HTTP end of the SSH tunnel. No `NSAllowsArbitraryLoads`, no local-networking blanket exception.
- Entitlements are unchanged: the app is not sandboxed (it already runs user-installed binaries), so no security-scoped bookmarks and no extra network entitlement are needed. If the app is ever sandboxed, add `com.apple.security.network.client` and persist chosen folders as security-scoped bookmarks.

## Security: what is and is not protected

Protected: the token and session pair live only in the Keychain (not in UserDefaults, files, logs or the ledger); the SSH tunnel or TLS encrypts the transfer; HTTPS certificates are pinned or CA-validated; plain HTTP is refused except to loopback; the server encrypts every chunk before it touches its disk (no plaintext staging); the app's URLSession has no cookies or cache and shares nothing with the in-app browser.

Not protected / limits:
- Files leave the Mac **unencrypted inside** the encrypted channel; the server (and anyone with the vault password and server access) sees them in the clear while receiving.
- A compromised Mac can use the stored token to upload.
- **Delete-after-upload is not a secure erase.** Trash is recoverable; permanent deletion on an SSD does not guarantee the bytes are gone (TRIM, snapshots, Time Machine).
- File names and paths are in the local ledger and (names only, optionally masked) in the log.
- Mode "HTTPS without a pin" trusts the system certificate store.

## Troubleshooting

| Message | Meaning / fix |
|---|---|
| "Uploads are switched off on the server" | Start vaultvid with `--enable-upload` |
| "This token has the role …" | Create a token with `--role uploader` (or admin) |
| "The token was refused" | Wrong or revoked token: create a new one and paste it |
| "The server cannot be reached" | Server stopped or tunnel failed; files wait and continue by themselves |
| "locked for maintenance or busy" | The vault was released (`admin/reload?window_s=`) or another process holds it; files wait |
| Certificate does not match | The server's certificate changed. If you did not change it, do not continue. Otherwise clear the pin and trust the new fingerprint |
| "larger than the server accepts" / quota | Raise `--upload-max-size` / `--upload-quota`, or finish other uploads |
| "does not accept this file type" | The server checks the first bytes of the file, not the extension |
| SSH: "Port … is already in use" | Pick another local port in Settings > Vault |

## Not done (future work)

- Folder structure → vault collections (names are the file name; a title from the name is optional).
- Starting watching at login (the app has no login item today).
- Bidirectional sync or deleting in the vault: out of scope by design.
- Public domain/VPS specifics: the client accepts any base address, nothing is VPS-specific.
