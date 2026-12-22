import Foundation
import UIKit
import AuthenticationServices
import CryptoKit
import FirebaseCore
import FirebaseAuth
import GoogleSignIn

/// Thin ObjC-visible host so Rust can call Firebase Auth via `objc`.
///
/// Dioxus CLI 0.7+ compiles this Swift package into the iOS app. The package
/// depends on FirebaseAuth, FirebaseCore, and GoogleSignIn. Apps do not copy
/// this file.
///
/// Reply protocol (matches Rust `host_protocol`):
/// - success void: `OK`
/// - success user: `OK\u{1f}uid\u{1f}email\u{1f}displayName\u{1f}photoURL\u{1f}N`
///   then N times `providerId\u{1f}uid\u{1f}email\u{1f}displayName\u{1f}photoURL`
/// - success optional string: `OK` or `OK\u{1f}value`
/// - error: `ERR\u{1f}<code>\u{1f}<message>` with Firebase Auth wire codes
///
/// Top-level fields are Firebase user values as-is. Every `providerData` row is
/// serialized (including `firebase` when present). No Google/Apple merge.
@objc(DioxusFirebaseAuthHost)
public class DioxusFirebaseAuthHost: NSObject {
    private static let unit: Character = "\u{1f}"
    /// Only for `runOnMainSync` (app init hops to the main thread).
    private static let mainThreadTimeout: TimeInterval = 30
    private static let timeoutLock = NSLock()
    /// Custom Tabs / Apple sheets need longer than email password ops.
    private static var interactionTimeout: TimeInterval = 120
    /// Firebase calls without a sheet.
    private static var networkTimeout: TimeInterval = 30

    private static func interactionTimeoutValue() -> TimeInterval {
        timeoutLock.lock(); defer { timeoutLock.unlock() }
        return interactionTimeout
    }

    private static func networkTimeoutValue() -> TimeInterval {
        timeoutLock.lock(); defer { timeoutLock.unlock() }
        return networkTimeout
    }

    private static let subscribeLock = NSLock()
    private static var authListenerHandle: AuthStateDidChangeListenerHandle?
    private static var rustCallback: (@convention(c) (UnsafePointer<CChar>?) -> Void)?
    private static var googleWebClientId: String = ""
    private static let appleLock = NSLock()
    private static var appleSignInRequestInFlight = false
    private static var appleCoordinator: AppleSignInCoordinator?

    /// Default Firebase app (re-read each time; do not cache).
    private static var app: FirebaseApp? { FirebaseApp.app() }

    /// Auth for the default app (re-read each time; do not cache).
    private static var auth: Auth { Auth.auth() }

    /// Initialize default `FirebaseApp` when missing, using app-supplied options.
    @objc(initializeAppWithApiKey:appId:projectId:messagingSenderId:storageBucket:databaseURL:googleWebClientId:)
    public static func initializeApp(
        apiKey: String,
        appId: String,
        projectId: String,
        messagingSenderId: String,
        storageBucket: String,
        databaseURL: String,
        googleWebClientId: String
    ) -> String {
        do {
            return try runOnMainSync {
                self.googleWebClientId = googleWebClientId.trimmingCharacters(in: .whitespacesAndNewlines)
                if app == nil {
                    let trimmedAppId = appId.trimmingCharacters(in: .whitespacesAndNewlines)
                    // FIRApp.configure raises NSException for a non-iOS GOOGLE_APP_ID.
                    // do/catch does not catch that, and the process aborts.
                    guard isIosAppId(trimmedAppId) else {
                        return err(
                            "invalid-app-id",
                            "GOOGLE_APP_ID must be version:number:ios:<hex>"
                        )
                    }
                    let trimmedSender = messagingSenderId.trimmingCharacters(in: .whitespacesAndNewlines)
                    let trimmedBucket = storageBucket.trimmingCharacters(in: .whitespacesAndNewlines)
                    let trimmedDatabaseURL = databaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    let options = FirebaseOptions(
                        googleAppID: trimmedAppId,
                        gcmSenderID: trimmedSender.isEmpty ? "0" : trimmedSender
                    )
                    options.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    options.projectID = projectId.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedBucket.isEmpty {
                        options.storageBucket = trimmedBucket
                    }
                    if !trimmedDatabaseURL.isEmpty {
                        options.databaseURL = trimmedDatabaseURL
                    }
                    FirebaseApp.configure(options: options)
                }
                _ = auth // Ensure Auth is created against the configured app
                configureGoogleSignInIfNeeded()
                return ok()
            }
        } catch {
            return mapError(error)
        }
    }

    /// Wait limits in whole seconds: `interaction` covers the system sheet,
    /// `network` covers Firebase calls without a sheet. Both are clamped to 1...600.
    @objc(setAuthTimeoutsWithInteraction:network:)
    public static func setAuthTimeouts(interaction: UInt32, network: UInt32) -> String {
        timeoutLock.lock()
        interactionTimeout = TimeInterval(min(max(interaction, 1), 600))
        networkTimeout = TimeInterval(min(max(network, 1), 600))
        timeoutLock.unlock()
        return ok()
    }

    @objc(signInWithEmailAndPassword:password:)
    public static func signInWithEmailAndPassword(email: String, password: String) -> String {
        return awaitAuth { completion in
            auth.signIn(withEmail: email.trimmingCharacters(in: .whitespacesAndNewlines),
                        password: password,
                        completion: completion)
        }
    }

    @objc(createUserWithEmailAndPassword:password:)
    public static func createUserWithEmailAndPassword(email: String, password: String) -> String {
        return awaitAuth { completion in
            auth.createUser(withEmail: email.trimmingCharacters(in: .whitespacesAndNewlines),
                            password: password,
                            completion: completion)
        }
    }

    @objc(updateDisplayName:)
    public static func updateDisplayName(_ displayName: String) -> String {
        updateProfile(displayName: displayName, photoURL: nil)
    }

    @objc(updatePhotoURL:)
    public static func updatePhotoURL(_ photoURL: String) -> String {
        updateProfile(displayName: nil, photoURL: photoURL)
    }

    @objc(sendPasswordResetEmail:)
    public static func sendPasswordResetEmail(_ email: String) -> String {
        return awaitVoid { completion in
            auth.sendPasswordReset(withEmail: email.trimmingCharacters(in: .whitespacesAndNewlines),
                                   completion: completion)
        }
    }

    @objc(signOut)
    public static func signOut() -> String {
        do {
            try auth.signOut()
            // Best-effort: clear Google Sign-In session so the next sheet is not sticky.
            GIDSignIn.sharedInstance.signOut()
            return ok()
        } catch {
            return mapError(error)
        }
    }

    @objc(currentUser)
    public static func currentUser() -> String {
        return okUser(auth.currentUser)
    }

    @objc(getIdTokenWithForceRefresh:)
    public static func getIdToken(forceRefresh: Bool) -> String {
        guard let user = auth.currentUser else {
            return ok()
        }
        return awaitReply { finish in
            user.getIDTokenForcingRefresh(forceRefresh) { token, error in
                if let error = error {
                    finish(mapError(error))
                } else if let token = token, !token.isEmpty {
                    finish("OK\(unit)\(token)")
                } else {
                    finish(ok())
                }
            }
        }
    }

    @objc(useAuthEmulatorWithHost:port:)
    public static func useAuthEmulator(host: String, port: UInt32) -> String {
        auth.useEmulator(withHost: host.trimmingCharacters(in: .whitespacesAndNewlines),
                         port: Int(port))
        return ok()
    }

    /// `callback` is a function pointer to `dioxus_firebase_auth_state_changed`.
    @objc(authStateChangesWithCallback:)
    public static func authStateChanges(callback: UnsafeRawPointer) -> String {
        let fn = unsafeBitCast(callback, to: (@convention(c) (UnsafePointer<CChar>?) -> Void).self)
        let alreadySubscribed: Bool
        subscribeLock.lock()
        rustCallback = fn
        if authListenerHandle == nil {
            authListenerHandle = auth.addStateDidChangeListener { _, user in
                notifyRust(user)
            }
            alreadySubscribed = false
        } else {
            alreadySubscribed = true
        }
        subscribeLock.unlock()

        if alreadySubscribed {
            notifyRust(auth.currentUser)
        }
        return ok()
    }

    @objc(signInWithGoogle)
    public static func signInWithGoogle() -> String {
        googleFlow(.signIn)
    }

    @objc(linkWithGoogle)
    public static func linkWithGoogle() -> String {
        googleFlow(.link)
    }

    /// Google sheet only: replies `OK␟idToken␟` without touching Firebase.
    @objc(pickGoogleCredential)
    public static func pickGoogleCredential() -> String {
        googleFlow(.pick)
    }

    @objc(signInWithApple)
    public static func signInWithApple() -> String {
        appleFlow(.signIn)
    }

    @objc(linkWithApple)
    public static func linkWithApple() -> String {
        appleFlow(.link)
    }

    /// Apple sheet only: replies `OK␟idToken␟rawNonce` without touching Firebase.
    @objc(pickAppleCredential)
    public static func pickAppleCredential() -> String {
        appleFlow(.pick)
    }

    /// Reload the current user and force a fresh ID token (server-side provider changes).
    @objc(reloadCurrentUser)
    public static func reloadCurrentUser() -> String {
        guard let user = auth.currentUser else {
            return ok()
        }
        return awaitReply { finish in
            user.reload { error in
                if let error = error {
                    finish(mapError(error))
                    return
                }
                user.getIDTokenForcingRefresh(true) { _, error in
                    if let error = error {
                        finish(mapError(error))
                    } else {
                        finish(okUser(auth.currentUser))
                    }
                }
            }
        }
    }

    /// Unlink a provider id (e.g. `google.com`).
    @objc(unlink:)
    public static func unlink(_ providerId: String) -> String {
        guard let user = auth.currentUser else {
            return err("no-current-user", "No user currently signed in.")
        }
        let id = providerId.trimmingCharacters(in: .whitespacesAndNewlines)
        if id.isEmpty {
            return err("invalid-argument", "provider_id must not be empty")
        }
        return awaitReply { finish in
            user.unlink(fromProvider: id) { unlinked, error in
                if let error = error {
                    finish(mapError(error))
                } else {
                    finish(okUser(unlinked))
                }
            }
        }
    }

    /// Reauthenticate with the `google.com` or `apple.com` sheet, then delete the
    /// current user. A dismissed sheet replies before Firebase is touched.
    @objc(deleteCurrentUser:)
    public static func deleteCurrentUser(_ providerId: String) -> String {
        guard auth.currentUser != nil else {
            return err("no-current-user", "No user currently signed in.")
        }
        switch providerId.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "google.com":
            return googleDelete()
        case "apple.com":
            return appleDelete()
        default:
            return err("invalid-argument", "provider_id must be google.com or apple.com")
        }
    }

    // MARK: - Social

    /// OAuth iOS client from Info.plist. A web client cannot own the custom URL
    /// scheme (`invalid_request`: custom scheme URIs are not allowed for WEB).
    private static func plistGoogleClientId() -> String? {
        guard let plist = Bundle.main.object(forInfoDictionaryKey: "GIDClientID") as? String else {
            return nil
        }
        let trimmed = plist.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// `GIDClientID` is the iOS client. The web client id is `serverClientID` so
    /// Firebase still receives that audience. Without `GIDClientID`, the web
    /// client id stays `clientID` for apps that have not split the two.
    private static func configureGoogleSignInIfNeeded() {
        if let iosClientId = plistGoogleClientId() {
            if googleWebClientId.isEmpty {
                GIDSignIn.sharedInstance.configuration = GIDConfiguration(clientID: iosClientId)
            } else {
                GIDSignIn.sharedInstance.configuration = GIDConfiguration(
                    clientID: iosClientId,
                    serverClientID: googleWebClientId
                )
            }
            return
        }
        if !googleWebClientId.isEmpty {
            GIDSignIn.sharedInstance.configuration = GIDConfiguration(clientID: googleWebClientId)
        }
    }

    private static func resolvedGoogleClientId() -> String? {
        if let iosClientId = plistGoogleClientId() {
            return iosClientId
        }
        if !googleWebClientId.isEmpty {
            return googleWebClientId
        }
        return nil
    }

    /// `pick` returns the sheet's token instead of signing in or linking.
    /// `reauthDelete` reauthenticates the current user, then deletes it.
    private enum SocialMode {
        case signIn
        case link
        case pick
        case reauthDelete
    }

    /// Not a wire reply: the silent Google reauth found no matching session.
    private static let silentGoogleMiss = "SILENT_GOOGLE_MISS"

    /// Delete right away; reauthenticate only when Firebase wants a recent
    /// sign-in. The signed-in Google session is reused silently when its email
    /// matches, otherwise the sheet opens with that email as the hint.
    private static func googleDelete() -> String {
        if Thread.isMainThread {
            return err("native", "Firebase Auth waits must not run on the main thread; use spawn_blocking")
        }
        guard let user = auth.currentUser else {
            return err("no-current-user", "No user currently signed in.")
        }
        let first = awaitReply { finish in
            user.delete { error in
                finish(error.map(mapError) ?? ok())
            }
        }
        guard first.hasPrefix("ERR\(unit)requires-recent-login\(unit)") else {
            return first
        }
        let email = user.providerData.first { $0.providerID == "google.com" }?.email
        let silent = silentGoogleReauthDelete(email: email)
        if silent != silentGoogleMiss {
            return silent
        }
        return googleFlow(.reauthDelete, hint: email)
    }

    private static func silentGoogleReauthDelete(email: String?) -> String {
        guard let email = email, !email.isEmpty, resolvedGoogleClientId() != nil else {
            return silentGoogleMiss
        }
        configureGoogleSignInIfNeeded()
        return awaitReply { finish in
            DispatchQueue.main.async {
                let attempt: (GIDGoogleUser) -> Void = { googleUser in
                    guard googleUser.profile?.email.lowercased() == email.lowercased() else {
                        finish(silentGoogleMiss)
                        return
                    }
                    googleUser.refreshTokensIfNeeded { refreshed, error in
                        guard error == nil,
                              let refreshed = refreshed,
                              let idToken = refreshed.idToken?.tokenString,
                              !idToken.isEmpty
                        else {
                            finish(silentGoogleMiss)
                            return
                        }
                        let credential = GoogleAuthProvider.credential(
                            withIDToken: idToken,
                            accessToken: refreshed.accessToken.tokenString
                        )
                        reauthenticateAndDelete(credential, finish: finish)
                    }
                }
                if let current = GIDSignIn.sharedInstance.currentUser {
                    attempt(current)
                } else if GIDSignIn.sharedInstance.hasPreviousSignIn() {
                    GIDSignIn.sharedInstance.restorePreviousSignIn { restored, _ in
                        if let restored = restored {
                            attempt(restored)
                        } else {
                            finish(silentGoogleMiss)
                        }
                    }
                } else {
                    finish(silentGoogleMiss)
                }
            }
        }
    }

    private static func googleFlow(_ mode: SocialMode, hint: String? = nil) -> String {
        if Thread.isMainThread {
            return err("native", "Firebase Auth waits must not run on the main thread; use spawn_blocking")
        }
        guard resolvedGoogleClientId() != nil else {
            return err("unavailable", "google_web_client_id (or GIDClientID) is required for Google sign-in")
        }
        configureGoogleSignInIfNeeded()
        guard let presenter = presentationViewController() else {
            return err("unavailable", "no presentation view controller for Google sign-in")
        }

        let abandoned = AbandonFlag()
        return awaitReplyTimed(
            timeout: interactionTimeoutValue(),
            onTimeout: { abandoned.set() }
        ) { finish in
            DispatchQueue.main.async {
                GIDSignIn.sharedInstance.signIn(withPresenting: presenter, hint: hint) { result, error in
                    // After a timeout the app already showed the error: do not
                    // sign anyone in behind it.
                    if abandoned.isSet { return }
                    if let error = error as NSError? {
                        if error.code == GIDSignInError.canceled.rawValue {
                            finish(err("canceled", error.localizedDescription))
                        } else {
                            finish(err("unavailable", error.localizedDescription))
                        }
                        return
                    }
                    guard let idToken = result?.user.idToken?.tokenString, !idToken.isEmpty else {
                        finish(err("invalid-credential", "Google ID token missing"))
                        return
                    }
                    if mode == .pick {
                        finish("OK\(unit)\(idToken)\(unit)")
                        return
                    }
                    guard let accessToken = result?.user.accessToken.tokenString, !accessToken.isEmpty else {
                        finish(err("invalid-credential", "Google access token missing"))
                        return
                    }
                    let credential = GoogleAuthProvider.credential(
                        withIDToken: idToken,
                        accessToken: accessToken
                    )
                    if mode == .reauthDelete {
                        reauthenticateAndDelete(credential, finish: finish)
                        return
                    }
                    applyCredential(credential, link: mode == .link, finish: finish)
                }
            }
        }
    }

    /// Delete right away. The Apple sheet opens only when Firebase wants a
    /// recent sign-in, because that sheet is another Sign in with Apple.
    private static func appleDelete() -> String {
        if Thread.isMainThread {
            return err("native", "Firebase Auth waits must not run on the main thread; use spawn_blocking")
        }
        guard let user = auth.currentUser else {
            return err("no-current-user", "No user currently signed in.")
        }
        let first = awaitReply { finish in
            user.delete { error in
                finish(error.map(mapError) ?? ok())
            }
        }
        guard first.hasPrefix("ERR\(unit)requires-recent-login\(unit)") else {
            return first
        }
        return appleFlow(.reauthDelete)
    }

    /// FlutterFire iOS `signInWithProvider(AppleAuthProvider)` is this path, not
    /// `OAuthProvider(providerID: "apple.com")`. Firebase Auth 11.15 fatalErrors
    /// that initializer unless the Auth emulator is set, and tells you to use
    /// the Apple SDK. Scopes are `email` and `name`, matching FlutterFire.
    private static func appleFlow(_ mode: SocialMode) -> String {
        if Thread.isMainThread {
            return err("native", "Firebase Auth waits must not run on the main thread; use spawn_blocking")
        }
        if (mode == .link || mode == .reauthDelete) && auth.currentUser == nil {
            return err("no-current-user", "No user currently signed in.")
        }
        appleLock.lock()
        if appleSignInRequestInFlight {
            appleLock.unlock()
            return err(
                "operation-not-allowed",
                "A Sign in with Apple request is already in progress."
            )
        }
        appleSignInRequestInFlight = true
        appleLock.unlock()

        let abandoned = AbandonFlag()
        let box = CoordinatorBox()
        return awaitReplyTimed(
            timeout: interactionTimeoutValue(),
            onTimeout: {
                abandoned.set()
                // Free the in-flight flag now, or every retry returns
                // operation-not-allowed.
                clearAppleInFlight()
                DispatchQueue.main.async {
                    box.coordinator?.cancel()
                    if appleCoordinator === box.coordinator {
                        appleCoordinator = nil
                    }
                }
            }
        ) { finish in
            DispatchQueue.main.async {
                guard let rawNonce = randomNonceString() else {
                    clearAppleInFlight()
                    finish(err("native", "failed to generate Apple sign-in nonce"))
                    return
                }
                let hashed = sha256(rawNonce)
                let coordinator = AppleSignInCoordinator { outcome in
                    // Late callback after a timeout: the timeout already cleaned
                    // up. Do not touch globals a newer attempt may own.
                    if abandoned.isSet { return }
                    appleCoordinator = nil
                    switch outcome {
                    case .canceled:
                        clearAppleInFlight()
                        finish(err("canceled", "user canceled Apple sign-in"))
                    case .failed(let message):
                        clearAppleInFlight()
                        finish(err("unavailable", message))
                    case .success(let appleIdToken, let fullName, let authorizationCode):
                        if mode == .pick {
                            clearAppleInFlight()
                            finish("OK\(unit)\(appleIdToken)\(unit)\(rawNonce)")
                            return
                        }
                        let credential = OAuthProvider.appleCredential(
                            withIDToken: appleIdToken,
                            rawNonce: rawNonce,
                            fullName: fullName
                        )
                        if mode == .reauthDelete {
                            reauthenticateAndDelete(
                                credential,
                                appleAuthorizationCode: authorizationCode
                            ) { reply in
                                if !abandoned.isSet { clearAppleInFlight() }
                                finish(reply)
                            }
                            return
                        }
                        applyCredential(credential, link: mode == .link) { reply in
                            if !abandoned.isSet { clearAppleInFlight() }
                            finish(reply)
                        }
                    }
                }
                box.coordinator = coordinator
                appleCoordinator = coordinator
                coordinator.start(hashedNonce: hashed)
            }
        }
    }

    /// Clears the in-flight flag. Call after the coordinator is released so a
    /// second sheet cannot start against the coordinator that just finished.
    private static func clearAppleInFlight() {
        appleLock.lock()
        appleSignInRequestInFlight = false
        appleLock.unlock()
    }

    private static func applyCredential(
        _ credential: AuthCredential,
        link: Bool,
        finish: @escaping (String) -> Void
    ) {
        if link {
            guard let user = auth.currentUser else {
                finish(err("no-current-user", "No user currently signed in."))
                return
            }
            user.link(with: credential) { result, error in
                if let error = error {
                    finish(mapError(error))
                } else {
                    finish(okUser(result?.user ?? auth.currentUser))
                }
            }
        } else {
            auth.signIn(with: credential) { result, error in
                if let error = error {
                    finish(mapError(error))
                } else {
                    finish(okUser(result?.user ?? auth.currentUser))
                }
            }
        }
    }

    /// `revokeToken` authenticates with the current user's ID token, so it must
    /// run after reauth and before `delete`.
    private static func reauthenticateAndDelete(
        _ credential: AuthCredential,
        appleAuthorizationCode: String? = nil,
        finish: @escaping (String) -> Void
    ) {
        guard let user = auth.currentUser else {
            finish(err("no-current-user", "No user currently signed in."))
            return
        }
        user.reauthenticate(with: credential) { _, error in
            if let error = error {
                finish(mapError(error))
                return
            }
            let deleteUser = {
                user.delete { error in
                    if let error = error {
                        finish(mapError(error))
                    } else {
                        finish(ok())
                    }
                }
            }
            guard let code = appleAuthorizationCode, !code.isEmpty else {
                deleteUser()
                return
            }
            // A failed revoke must not keep an account the user asked to delete.
            auth.revokeToken(withAuthorizationCode: code) { _ in
                deleteUser()
            }
        }
    }

    private static func presentationViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let window = scenes
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
            ?? scenes.flatMap { $0.windows }.first
        return window?.rootViewController?.topMostViewController()
    }

    private static func notifyRust(_ user: User?) {
        guard let rustCallback = rustCallback else { return }
        if let user = user {
            userFields(user).withCString { rustCallback($0) }
        } else {
            rustCallback(nil)
        }
    }

    private static func awaitAuth(
        _ body: (@escaping (AuthDataResult?, Error?) -> Void) -> Void
    ) -> String {
        return awaitReply { finish in
            body { result, error in
                if let error = error {
                    finish(mapError(error))
                } else {
                    finish(okUser(result?.user ?? auth.currentUser))
                }
            }
        }
    }

    private static func awaitVoid(
        _ body: (@escaping (Error?) -> Void) -> Void
    ) -> String {
        return awaitReply { finish in
            body { error in
                if let error = error {
                    finish(mapError(error))
                } else {
                    finish(ok())
                }
            }
        }
    }

    /// Firebase calls without a sheet: waits up to the network timeout.
    private static func awaitReply(_ body: (@escaping (String) -> Void) -> Void) -> String {
        awaitReplyTimed(timeout: networkTimeoutValue(), onTimeout: nil, body)
    }

    /// Waits up to `timeout`, then answers with the wire code `timeout`.
    /// `onTimeout` runs once, after the wait ended, so a flow can clean up.
    /// A reply that arrives after the timeout is dropped.
    private static func awaitReplyTimed(
        timeout: TimeInterval,
        onTimeout: (() -> Void)?,
        _ body: (@escaping (String) -> Void) -> Void
    ) -> String {
        if Thread.isMainThread {
            return err("native", "Firebase Auth waits must not run on the main thread; use spawn_blocking")
        }
        let semaphore = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var reply: String?
        var timedOut = false
        body { value in
            lock.lock(); defer { lock.unlock() }
            if timedOut || reply != nil { return }
            reply = value
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
            lock.lock()
            if let late = reply {
                lock.unlock()
                return late
            }
            timedOut = true
            lock.unlock()
            onTimeout?()
            return err("timeout", "Auth operation timed out")
        }
        lock.lock(); let value = reply; lock.unlock()
        return value ?? err("native", "host returned null")
    }

    private static func ok() -> String { "OK" }

    /// Top-level Firebase fields + every `providerData` row (no preference merge).
    private static func userFields(_ user: User) -> String {
        let providerData = user.providerData
        var parts: [String] = [
            user.uid,
            user.email ?? "",
            user.displayName ?? "",
            user.photoURL?.absoluteString ?? "",
            String(providerData.count),
        ]
        for info in providerData {
            parts.append(info.providerID)
            parts.append(info.uid ?? "")
            parts.append(info.email ?? "")
            parts.append(info.displayName ?? "")
            parts.append(info.photoURL?.absoluteString ?? "")
        }
        return parts.joined(separator: String(unit))
    }

    private static func updateProfile(displayName: String?, photoURL: String?) -> String {
        guard let user = auth.currentUser else {
            return err("no-current-user", "No user currently signed in.")
        }
        let change = user.createProfileChangeRequest()
        if let displayName = displayName {
            change.displayName = displayName
        }
        if let photoURL = photoURL {
            let trimmed = photoURL.trimmingCharacters(in: .whitespacesAndNewlines)
            change.photoURL = trimmed.isEmpty ? nil : URL(string: trimmed)
        }
        // Profile writes do not refresh the cached user.
        return awaitVoid { completion in
            change.commitChanges { error in
                if let error = error {
                    completion(error)
                } else {
                    user.reload(completion: completion)
                }
            }
        }
    }

    private static func okUser(_ user: User?) -> String {
        guard let user = user else { return ok() }
        return "OK\(unit)\(userFields(user))"
    }

    private static func err(_ code: String, _ message: String) -> String {
        "ERR\(unit)\(code)\(unit)\(message)"
    }

    /// `version:number:ios:<hex>`, with no empty segment.
    private static func isIosAppId(_ appId: String) -> Bool {
        let parts = appId.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return !parts[0].isEmpty
            && !parts[1].isEmpty
            && parts[2] == "ios"
            && !parts[3].isEmpty
            && parts[3].allSatisfy(\.isHexDigit)
    }

    private static func mapError(_ error: Error) -> String {
        if let host = error as? HostError {
            switch host {
            case .mainThreadTimeout:
                return err("native", "timed out waiting for main thread")
            }
        }
        var cur: NSError? = error as NSError
        while let ns = cur {
            if ns.domain == AuthErrorDomain {
                let code = toWireCode(from: ns)
                let message = authErrorMessage(ns)
                return err(code, message)
            }
            cur = ns.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        let ns = error as NSError
        return err("native", ns.localizedDescription)
    }

    /// Prefer the user-facing failure reason (e.g. weak-password detail).
    private static func authErrorMessage(_ ns: NSError) -> String {
        if let reason = ns.userInfo[NSLocalizedFailureReasonErrorKey] as? String,
           !reason.isEmpty {
            return reason
        }
        return ns.localizedDescription
    }

    /// Normalize cross-platform Auth error names like Android `toWireCode`.
    private static func toWireCode(from ns: NSError) -> String {
        if let name = ns.userInfo[AuthErrorUserInfoNameKey] as? String {
            return normalizeWireCode(name)
        }
        return authWireCodeFallback(ns.code)
    }

    private static func normalizeWireCode(_ raw: String) -> String {
        var normalized = raw
        if normalized.hasPrefix("ERROR_") {
            normalized = String(normalized.dropFirst("ERROR_".count))
        }
        normalized = normalized.lowercased().replacingOccurrences(of: "_", with: "-")
        switch normalized {
        case "wrong-password", "user-not-found":
            return "invalid-credential"
        case "":
            return "unknown"
        default:
            return normalized
        }
    }

    /// Fallback when `AuthErrorUserInfoNameKey` is absent.
    private static func authWireCodeFallback(_ code: Int) -> String {
        guard let authCode = AuthErrorCode(rawValue: code) else {
            return "unknown"
        }
        switch authCode {
        case .invalidCredential, .wrongPassword, .userNotFound:
            return "invalid-credential"
        case .emailAlreadyInUse:
            return "email-already-in-use"
        case .invalidEmail:
            return "invalid-email"
        case .weakPassword:
            return "weak-password"
        case .userDisabled:
            return "user-disabled"
        case .tooManyRequests:
            return "too-many-requests"
        case .networkError:
            return "network-request-failed"
        case .requiresRecentLogin:
            return "requires-recent-login"
        case .operationNotAllowed:
            return "operation-not-allowed"
        case .accountExistsWithDifferentCredential:
            return "account-exists-with-different-credential"
        case .credentialAlreadyInUse:
            return "credential-already-in-use"
        case .providerAlreadyLinked:
            return "provider-already-linked"
        case .noSuchProvider:
            return "no-such-provider"
        default:
            return "unknown"
        }
    }

    private enum HostError: Error {
        case mainThreadTimeout
    }

    private static func runOnMainSync<T>(_ block: @escaping () throws -> T) throws -> T {
        if Thread.isMainThread {
            return try block()
        }
        let semaphore = DispatchSemaphore(value: 0)
        var result: Result<T, Error>?
        DispatchQueue.main.async {
            do {
                result = .success(try block())
            } catch {
                result = .failure(error)
            }
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + mainThreadTimeout) == .timedOut {
            throw HostError.mainThreadTimeout
        }
        switch result {
        case .success(let value):
            return value
        case .failure(let error):
            throw error
        case .none:
            throw HostError.mainThreadTimeout
        }
    }

    private static func randomNonceString(length: Int = 32) -> String? {
        guard length > 0 else { return nil }
        let charset: [Character] = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVXYZabcdefghijklmnopqrstuvwxyz-._")
        var result = ""
        var remaining = length
        while remaining > 0 {
            var randoms = [UInt8](repeating: 0, count: 16)
            let status = SecRandomCopyBytes(kSecRandomDefault, randoms.count, &randoms)
            if status != errSecSuccess {
                return nil
            }
            for random in randoms {
                if remaining == 0 { break }
                if random < charset.count {
                    result.append(charset[Int(random)])
                    remaining -= 1
                }
            }
        }
        return result
    }

    private static func sha256(_ input: String) -> String {
        let data = Data(input.utf8)
        let hash = SHA256.hash(data: data)
        return hash.compactMap { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Timeout helpers

/// Set once the wait ended with a timeout. Late sheet callbacks check it and
/// stop, so nobody is signed in behind the error the app already showed.
private final class AbandonFlag {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

/// Lets the timeout handler reach the coordinator created later on the main thread.
private final class CoordinatorBox {
    var coordinator: AppleSignInCoordinator?
}

// MARK: - Apple Sign In coordinator
//
// Same shape as FlutterFire `launchAppleSignInRequest`: hashed nonce, email
// and name scopes, then `OAuthProvider.appleCredential`.

private final class AppleSignInCoordinator: NSObject, ASAuthorizationControllerDelegate,
    ASAuthorizationControllerPresentationContextProviding
{
    enum Outcome {
        case success(idToken: String, fullName: PersonNameComponents?, authorizationCode: String?)
        case canceled
        case failed(String)
    }

    private let completion: (Outcome) -> Void
    private var controller: ASAuthorizationController?

    init(completion: @escaping (Outcome) -> Void) {
        self.completion = completion
    }

    func start(hashedNonce: String) {
        let provider = ASAuthorizationAppleIDProvider()
        let request = provider.createRequest()
        request.requestedScopes = [.fullName, .email]
        request.nonce = hashedNonce
        let controller = ASAuthorizationController(authorizationRequests: [request])
        self.controller = controller
        controller.delegate = self
        controller.presentationContextProvider = self
        controller.performRequests()
    }

    /// Closes the Apple sheet on iOS 16+. On iOS 15 there is no API for it:
    /// the retry still works, but the old sheet can stay on screen.
    func cancel() {
        if #available(iOS 16.0, *) {
            controller?.cancel()
        }
    }

    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let key = scenes.flatMap({ $0.windows }).first(where: { $0.isKeyWindow }) {
            return key
        }
        return scenes.flatMap({ $0.windows }).first ?? ASPresentationAnchor()
    }

    func authorizationController(
        controller: ASAuthorizationController,
        didCompleteWithAuthorization authorization: ASAuthorization
    ) {
        guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential else {
            completion(.failed("unexpected Apple credential type"))
            return
        }
        guard let tokenData = credential.identityToken,
              let idToken = String(data: tokenData, encoding: .utf8),
              !idToken.isEmpty
        else {
            completion(.failed("Apple identity token missing"))
            return
        }
        let authorizationCode = credential.authorizationCode.flatMap {
            String(data: $0, encoding: .utf8)
        }
        completion(.success(
            idToken: idToken,
            fullName: credential.fullName,
            authorizationCode: authorizationCode
        ))
    }

    func authorizationController(
        controller: ASAuthorizationController,
        didCompleteWithError error: Error
    ) {
        let ns = error as NSError
        if ns.code == ASAuthorizationError.canceled.rawValue {
            completion(.canceled)
        } else {
            completion(.failed(ns.localizedDescription))
        }
    }
}

private extension UIViewController {
    func topMostViewController() -> UIViewController {
        if let presented = presentedViewController {
            return presented.topMostViewController()
        }
        if let nav = self as? UINavigationController, let visible = nav.visibleViewController {
            return visible.topMostViewController()
        }
        if let tab = self as? UITabBarController, let selected = tab.selectedViewController {
            return selected.topMostViewController()
        }
        return self
    }
}
