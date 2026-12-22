import Foundation
import LocalAuthentication
import SwiftUI

/// In-app lock (1.2.0). The app starts locked and shows nothing until
/// the user authenticates with `.deviceOwnerAuthentication` — Face ID
/// first, with the system automatically falling back to the device
/// passcode inside the same evaluation (that is the policy's native
/// behaviour, including after biometric lockout).
///
/// Relock rule: cold start is always locked. Returning from the
/// background re-locks only when the app spent more than
/// `relockInterval` (60 s) in the background, so a quick app switch
/// does not nag. The timestamp is recorded on the `.background` phase
/// only — the Face ID prompt itself resigns the app to `.inactive`,
/// which must not count as backgrounding.
final class AppLockManager: ObservableObject {
    @Published private(set) var isUnlocked = false
    /// Explanation shown on the lock screen (cancelled attempt, errors).
    @Published private(set) var lockMessage: String?
    /// One-shot notice presented after an unlock that had to bypass the
    /// lock (e.g. the device has no passcode at all, so no credential
    /// exists that could gate the app).
    @Published var bypassNotice: String?

    private let relockInterval: TimeInterval = 60
    private var backgroundedAt: Date?
    private var isAuthenticating = false

    // MARK: - Scene phase

    func sceneDidEnterBackground() {
        backgroundedAt = Date()
    }

    func sceneDidBecomeActive() {
        if isUnlocked,
           let backgroundedAt,
           Date().timeIntervalSince(backgroundedAt) > relockInterval {
            isUnlocked = false
            lockMessage = nil
        }
        backgroundedAt = nil
    }

    // MARK: - Authentication

    /// Evaluate device-owner authentication. Safe to call repeatedly:
    /// concurrent evaluations are coalesced, and every failure path
    /// leaves the lock screen usable (message + retry), never stuck.
    func authenticate() {
        guard !isUnlocked, !isAuthenticating else { return }

        let context = LAContext()
        var evaluationError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &evaluationError) else {
            handleUnavailable(evaluationError)
            return
        }

        isAuthenticating = true
        lockMessage = nil
        context.evaluatePolicy(
            .deviceOwnerAuthentication,
            localizedReason: "解鎖 CMD"
        ) { [weak self] success, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isAuthenticating = false
                if success {
                    self.isUnlocked = true
                    self.lockMessage = nil
                } else {
                    self.lockMessage = Self.message(for: error)
                }
            }
        }
    }

    /// The policy cannot be evaluated at all. When the device simply
    /// has no passcode, no credential exists that could protect the
    /// app, so locking is impossible: let the user in and say so once,
    /// instead of trapping them on the lock screen forever. Any other
    /// failure keeps the app locked with an explanation and a retry.
    private func handleUnavailable(_ error: NSError?) {
        let code = LAError.Code(rawValue: error?.code ?? 0)
        if code == .passcodeNotSet {
            isUnlocked = true
            lockMessage = nil
            bypassNotice = "此裝置未設定密碼或 Face ID，沒有可用的驗證方式能保護 App，因此本次未上鎖。建議先在 iOS 設定中設定裝置密碼。"
        } else {
            lockMessage = "目前無法使用裝置驗證：\(error?.localizedDescription ?? "未知錯誤")。請確認 Face ID／裝置密碼已設定後再試一次。"
        }
    }

    private static func message(for error: Error?) -> String {
        guard let error = error as? LAError else {
            return "驗證失敗，請再試一次。"
        }
        switch error.code {
        case .userCancel, .appCancel, .systemCancel:
            return "已取消驗證。"
        case .authenticationFailed:
            return "驗證失敗，請再試一次。"
        case .biometryLockout:
            // With .deviceOwnerAuthentication the system normally drops
            // to the passcode UI on its own; if it still reports lockout,
            // the passcode is the way back in.
            return "Face ID 已鎖定，請改用裝置密碼解鎖。"
        case .passcodeNotSet:
            return "此裝置未設定密碼，請先在 iOS 設定中設定。"
        case .biometryNotAvailable, .biometryNotEnrolled:
            return "Face ID 目前不可用，請改用裝置密碼解鎖。"
        default:
            return "驗證失敗：\(error.localizedDescription)"
        }
    }
}

/// Full-screen lock shown before any app content (and therefore before
/// any connection attempt) while the app is locked.
struct LockView: View {
    @ObservedObject var lock: AppLockManager

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "lock.fill")
                .font(.system(size: 52))
                .foregroundStyle(.secondary)

            Text("CMD 已鎖定")
                .font(.title2)
                .fontWeight(.semibold)

            Text("使用 Face ID 或裝置密碼解鎖")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            if let message = lock.lockMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }

            Button {
                lock.authenticate()
            } label: {
                Label("解鎖", systemImage: "faceid")
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .onAppear { lock.authenticate() }
    }
}
