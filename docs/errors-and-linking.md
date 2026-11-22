# Errors and linking

Failures return `FirebaseError::AuthException { code, message }` with Firebase-style wire codes such as:

- `invalid-credential`
- `email-already-in-use`
- `invalid-email`
- `weak-password`
- `user-disabled`
- `too-many-requests`
- `network-request-failed`
- `account-exists-with-different-credential`
- `credential-already-in-use`
- `provider-already-linked`
- `no-such-provider` (unlink of a provider that is not linked)
- `no-current-user` (link, unlink, delete, or profile update while signed out)
- `requires-recent-login` (sensitive op needs a fresh sign-in)
- `user-mismatch` (`delete_current_user` reauth picked a different account; nothing is deleted)
- `operation-not-allowed` (a second iOS Apple sign-in or link while a sheet is already up)
- `canceled` (user dismissed the Google sheet, or the iOS Apple sheet)
- `web-context-canceled` (user dismissed the Android Apple Custom Tab)
- `web-context-already-presented` (Android Apple Custom Tab closed early; often `android:taskAffinity=""`)
- `unavailable` (missing client ID / Activity / presentation context)

Map codes to user-facing strings in the app (anti-enumeration on login, etc.).

## Link / unlink (no switch API)

- `link_with_google` — link Google to the current user
- `link_with_apple` — link Apple to the current user
- `unlink` — pass a provider id (`"google.com"`, `"apple.com"`, `"password"`, …)

Firebase allows one login per provider, so the client cannot link a second Google or Apple identity next to the first. `unlink("google.com")` then `link_with_google()` attaches a different identity to the same uid, but a dismissed sheet or a failed link leaves the user without that login (and with no login at all when it was the only one).

To switch without that gap, call `pick_google_credential()` or `pick_apple_credential()` (iOS only). They open the same sheets and return the ID token without touching Firebase, so a dismiss changes nothing. Send the token to your backend, verify it, and swap the provider there with Identity Toolkit `accounts:update` (`deleteProvider` plus `linkProviderUserInfo`). Then call `reload_current_user()` so the client sees the new `providerData`.

Signing in with that provider after unlink (without linking) creates a **new** Firebase user (Firebase Auth behavior).

## Delete

`delete_current_user("google.com")` deletes right away when the sign-in is recent. If Firebase answers `requires-recent-login`, it reauthenticates the signed-in Google account instead of asking for any account: Android reuses a stored Google session without a sheet, and otherwise offers only accounts already authorized for this app and auto-selects when there is one. iOS reuses the matching Google session silently or opens the sheet with that email as the hint. `delete_current_user("apple.com")` always opens the Apple sheet first. A dismiss (`canceled`, or `web-context-canceled` for Apple on Android) keeps the account. For Apple it then revokes the token: `revokeToken(withAuthorizationCode:)` on iOS, which App Review requires, and `revokeAccessToken` on Android. A failed revoke still deletes. A failed reauth or delete returns its wire code and keeps the user. On success, auth-state subscribers receive `None`.

Google Console and platform setup: [Google sign-in](google-sign-in.md). Apple, including the same uid on Android and iOS: [Apple sign-in](apple-sign-in.md).
