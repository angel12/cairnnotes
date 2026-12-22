# Phase 7.2 · Account identity

Cairn apps can sign in to the accounts that already exist in the [web console](server-admin.md#web-console). An account is for managing devices. It never authorizes the sync protocol, and the server never receives folder keys or vault keys. Each device still syncs with its own share credential from pairing or an invitation.

The account API is only available when the web console is enabled (`CAIRN_WEB_ORIGIN`). It listens on the same address as sync.

## In the app

1. Open **Private sync → Cairn account**. Use the current connection’s server or enter its HTTPS address.
2. Sign in with your console email and password, and name the device.
3. Choose **Link connections to this account**. After you pair or accept an invitation while signed in, Cairn links the new connection automatically.

When you are signed in you can see:

- **Shares in your account**: every share with a credential linked to your account, its role, and whether it is on this device. To add a share to a new device, pair it or accept an invitation. Discovery cannot hand out keys.
- **Signed-in devices**: your app sessions. **Revoke** signs a device out at once.

**Sign out, keep syncing** ends the session but leaves sync credentials working. **Sign out and stop linked sync access** also stops this device's linked credentials.

Account tokens stay in this device's Keychain (`WhenUnlockedThisDeviceOnly`). They are never logged or included in a backup.

## Revocation

Revoking a session from another device, or from **Sign-ins** in the web console, takes effect on the next request:

- The session's access and refresh tokens stop working.
- Member and private-device credentials linked to that session are denied for sync, members and live editing. The check runs in the same path as blocked accounts.
- **Owner credentials are kept.** This matches the console's refusal to lock an owner out of a folder. The response lists these folders under `retained`. To replace one, transfer ownership or rotate the folder.
- Browser keys and sealed owner envelopes are not touched, so [ownership transfer and recovery](server-admin.md#web-console) still work.

A thief holding a copied credential cannot undo a revocation by linking it again (HTTP 409). To restore that device, an administrator reassigns it from the share page.

Account changes affect sessions as follows:

| Console change | App sessions | Linked credentials |
|---|---|---|
| Password, profile or block change | Signed out | Unchanged (blocked accounts are already denied) |
| Account deletion | Revoked | Denied, and owner folders transfer as before |
| Session revoked | Revoked | Denied, except owner credentials |

## Tokens

- Access tokens last 15 minutes. Refresh tokens last 30 days and **rotate on every use**.
- If a spent refresh token is presented again, the server revokes the whole session and its linked credentials. Two holders of one refresh token means the token leaked. The app serializes refreshes per server.
- If the reply to a refresh is lost, the app presents the same token again. The server accepts this, and replaces the lost pair, only until the lost pair is used. Once either of its tokens has been used, the earlier refresh token counts as spent.
- The server stores only SHA-256 digests of either token. Spent digests are discarded after 30 days.
- Unknown, expired and revoked tokens are refused with 401. After 30 such refusals per minute from one client address, or 300 across the instance, further ones are not audited and write nothing. Valid tokens are not counted or limited.
- One account can have up to 50 live sessions. Sign-in shares the console's [sign-in limits](server-admin.md#manage-access): per client address, per email address and across the instance.

## API

`POST /v1/account` with a JSON body `{"action": ...}` and the header `X-Cairn-Account: 1`. If the request sends an `Origin`, it must match `CAIRN_WEB_ORIGIN`. Browsers cannot complete this request from another site. Authenticated actions send `Authorization: Bearer <access>`. Every response is `no-store`.

| Action | Fields | Result |
|---|---|---|
| `signin` | `email`, `password`, `label`, `platform` | `session`, `access`, `refresh`, `access_expires`, `refresh_expires`, `user` |
| `refresh` | `refresh` | A new token pair. A replayed token returns 401 and revokes the session, unless the pair that replaced it was never used |
| `me` | | `user`, `session` |
| `sessions` | | This account's sessions, plus those revoked in the last 7 days |
| `revoke` | `id` | `sessions`, `denied`, `retained` share lists |
| `signout` | `credentials` (bool) | Same as `revoke` for the current session |
| `shares` | | Shares reachable through this account's linked credentials |
| `link` | `share`, `token` | Links a credential this device proves it holds |

In the web console, the `sessions` and `revokeSession` actions list and revoke app sessions. Members see their own. Administrators see everyone's.

## Audit

Account events go to `audit_v1(at, action, actor, share, status)`. The actions are `account.signin`, `account.refresh`, `account.refresh_reuse`, `account.revoke`, `account.signout`, `account.link` and `console.revokeSession`. `actor` is the account ID, never an email address. Tokens, digests and passwords are never recorded. Read-only listings are not audited.

## Verification

```sh
cargo build -p cairn-server
python3 tests/identity_server.py
```

The server test covers browser rejection, sign-in failures, linking, rotation, lost replies, reuse detection, remote and console revocation, the owner exception, administrator restoration, password resets, audit rows, and a scan for leaked secrets in logs and storage. `AccountTests` in the Apple test targets cover origin handling, request headers, single-flight refresh and sign-out after a rejected refresh.
