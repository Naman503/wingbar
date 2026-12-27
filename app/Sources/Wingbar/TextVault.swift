import CryptoKit
import Foundation
import Security
import WingbarCore

/// Copied text on disk, so it outlives a restart: encrypted, with the key in the
/// user's Keychain, readable by this user only, and left out of backups.
final class TextVault: @unchecked Sendable {
    private let file: URL
    private let fixedKey: SymmetricKey?
    private let queue = DispatchQueue(label: "dev.naman.wingbar.texts", qos: .utility)
    private var key: SymmetricKey?

    /// `key`: this one instead of the Keychain's (for the self-check).
    init(file: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Wingbar/Texts.sealed"),
         key: SymmetricKey? = nil) {
        self.file = file
        fixedKey = key
    }

    /// Nil when the Keychain won't give the key: then nothing is saved either, so what's there stays.
    func load() async -> [CopiedText]? {
        await withCheckedContinuation { done in
            queue.async {
                self.key = self.fixedKey ?? Self.keychainKey()
                guard let key = self.key else { return done.resume(returning: nil) }
                guard let sealed = try? Data(contentsOf: self.file) else { return done.resume(returning: []) }
                do {
                    let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key)
                    done.resume(returning: try JSONDecoder().decode([CopiedText].self, from: plain))
                } catch {
                    Diag.log("shelf.log", "saved copied text can't be read (\(error)); starting anew")
                    done.resume(returning: [])
                }
            }
        }
    }

    /// `andWait`: until it's on disk (before quitting).
    func save(_ items: [CopiedText], andWait: Bool = false) {
        let write = {
            guard !items.isEmpty else { return self.delete() }
            guard let key = self.key, let plain = try? JSONEncoder().encode(items), let sealed = try? AES.GCM.seal(plain, using: key).combined else { return }
            do {
                try FileManager.default.createDirectory(at: self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try sealed.write(to: self.file, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: self.file.path)
                var file = self.file, about = URLResourceValues()
                about.isExcludedFromBackup = true
                try file.setResourceValues(about)
            } catch { Diag.log("shelf.log", "couldn't save copied text: \(error.localizedDescription)") }
        }
        if andWait { queue.sync(execute: write) } else { queue.async(execute: write) }
    }

    func clear() { queue.async { self.delete() } }

    private func delete() { try? FileManager.default.removeItem(at: file) }

    private static func keychainKey() -> SymmetricKey? {
        let item: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "dev.naman.wingbar.texts", kSecAttrAccount: "key"]
        var found: CFTypeRef?
        let status = SecItemCopyMatching(item.merging([kSecReturnData: true]) { $1 } as CFDictionary, &found)
        if status == errSecSuccess, let data = found as? Data, data.count == 32 { return SymmetricKey(data: data) }
        guard status == errSecItemNotFound else {
            Diag.log("shelf.log", "no key for copied text (\(status)); it's kept in memory only")
            return nil
        }
        let key = SymmetricKey(size: .bits256)
        let added = SecItemAdd(item.merging([kSecValueData: key.withUnsafeBytes { Data($0) }, kSecAttrLabel: "Wingbar copied text"]) { $1 } as CFDictionary, nil)
        return added == errSecSuccess ? key : nil
    }
}
