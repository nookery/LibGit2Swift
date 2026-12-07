import Foundation
import Clibgit2
import OSLog
import MagicLog
import Security

// MARK: - Credential

/// 一个可用于 HTTP(S) 认证的身份。
public struct GitCredential: Sendable, Equatable {
    public enum Source: Sendable, Equatable {
        /// 用户 git 配置里的 `credential.helper` 链给出的身份。
        case gitHelper
        /// macOS Keychain 中该 host 下的条目。
        case keychain
    }

    public let username: String
    public let password: String
    public let source: Source

    public init(username: String, password: String, source: Source) {
        self.username = username
        self.password = password
        self.source = source
    }
}

/// 当前网络操作正在使用的身份。
///
/// libgit2 的凭据回调与进度回调共用 `callbacks.payload`，而 payload 已被进度
/// 负载占用，所以当前身份只能按 host 记录在进程内。同一 host 的网络操作由
/// `hostLock` 串行化，避免并发仓库互相覆盖。
final class ActiveCredentialStore: @unchecked Sendable {
    static let shared = ActiveCredentialStore()

    private let stateLock = NSLock()
    private var credentialsByHost: [String: GitCredential] = [:]
    private var hostLocks: [String: NSRecursiveLock] = [:]

    func hostLock(for host: String) -> NSRecursiveLock {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let existing = hostLocks[host] { return existing }
        let created = NSRecursiveLock()
        hostLocks[host] = created
        return created
    }

    func set(_ credential: GitCredential?, for host: String) {
        stateLock.lock()
        defer { stateLock.unlock() }
        credentialsByHost[host] = credential
    }

    func credential(for host: String) -> GitCredential? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return credentialsByHost[host]
    }
}

// MARK: - Credential Manager

/// 管理Git凭据的辅助类
public class CredentialManager: SuperLog {
    public static let emoji = "🔑"

    /// 控制凭据回调函数的日志输出
    public static var verboseCredentialCallback: Bool = true

    /// 远程 URL 的 host（小写），用作身份与锁的键。
    static func host(of urlString: String) -> String? {
        URL(string: urlString)?.host?.lowercased()
    }

    /// Keychain 的 `kSecAttrProtocol` 存的是 4 字符 SecProtocolType 码，
    /// 不是 URL scheme；写成 "https" 永远匹配不到任何条目。
    static func keychainProtocol(for scheme: String?) -> String? {
        switch scheme?.lowercased() {
        case "https": return "htps"
        case "http": return "http"
        case "ftp": return "ftp "
        case "ftps": return "ftps"
        default: return nil
        }
    }

    // MARK: - Keychain

    /// 读取 Keychain 中该 host 下的**全部**身份。
    ///
    /// 同一 host 可以有多个账号（例如个人号与组织号），钥匙串的返回顺序不稳定，
    /// 因此取全部并按账号名排序，让上层「逐个尝试」的顺序可复现。
    public static func keychainCredentials(for urlString: String, verbose: Bool = true) -> [GitCredential] {
        guard let url = URL(string: urlString), let host = url.host else {
            if verbose { os_log("\(t) Invalid URL: \(urlString)") }
            return []
        }

        var attributesQuery: [String: Any] = [
            kSecClass as String: kSecClassInternetPassword,
            kSecAttrServer as String: host,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        if let keychainProtocol = keychainProtocol(for: url.scheme) {
            attributesQuery[kSecAttrProtocol as String] = keychainProtocol
        }

        var result: CFTypeRef?
        var status = SecItemCopyMatching(attributesQuery as CFDictionary, &result)

        // 精确匹配失败时退回只按 server 匹配，兼容历史写入的异常 protocol 值。
        if status != errSecSuccess, attributesQuery[kSecAttrProtocol as String] != nil {
            if verbose { os_log("\(t)Exact match failed (status: \(status)), retrying without protocol filter") }
            attributesQuery.removeValue(forKey: kSecAttrProtocol as String)
            status = SecItemCopyMatching(attributesQuery as CFDictionary, &result)
        }

        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            if verbose { os_log("\(t) SecItemCopyMatching failed with status: \(status)") }
            return []
        }

        // kSecReturnData 与 kSecMatchLimitAll 不能同时使用（errSecParam），
        // 所以先取属性，再按账号逐条取密码。
        let credentials = items.compactMap { item -> GitCredential? in
            guard let username = item[kSecAttrAccount as String] as? String, username.isEmpty == false else {
                return nil
            }

            var passwordQuery: [String: Any] = [
                kSecClass as String: kSecClassInternetPassword,
                kSecAttrServer as String: host,
                kSecAttrAccount as String: username,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne
            ]
            if let itemProtocol = item[kSecAttrProtocol as String] as? String {
                passwordQuery[kSecAttrProtocol as String] = itemProtocol
            }

            var passwordResult: CFTypeRef?
            guard SecItemCopyMatching(passwordQuery as CFDictionary, &passwordResult) == errSecSuccess,
                  let passwordData = passwordResult as? Data,
                  let password = String(data: passwordData, encoding: .utf8),
                  password.isEmpty == false else {
                return nil
            }
            return GitCredential(username: username, password: password, source: .keychain)
        }

        if verbose { os_log("\(t)Found \(credentials.count) Keychain credential(s) for host: \(host)") }
        return credentials.sorted { $0.username < $1.username }
    }

    /// 从 macOS Keychain 获取指定URL的Git凭据
    /// - Parameter urlString: Git远程URL
    /// - Returns: 用户名和密码元组，如果未找到则返回nil
    public static func getCredentialFromKeychain(for urlString: String, verbose: Bool = true) -> (username: String, password: String)? {
        guard let credential = keychainCredentials(for: urlString, verbose: verbose).first else { return nil }
        return (credential.username, credential.password)
    }

    // MARK: - git credential helper

    /// `/usr/bin/git` 在未安装 Command Line Tools 时只是个会弹安装框的 stub，
    /// 直接调用会打断用户，因此必须先用 `xcode-select -p` 探测。
    private static let isSystemGitUsable: Bool = {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/git"),
              FileManager.default.isExecutableFile(atPath: "/usr/bin/xcode-select") else {
            return false
        }
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        probe.arguments = ["-p"]
        probe.standardOutput = Pipe()
        probe.standardError = Pipe()
        do {
            try probe.run()
        } catch {
            return false
        }
        probe.waitUntilExit()
        return probe.terminationStatus == 0
    }()

    /// 走用户自己配置的 `credential.helper` 链（`git credential fill`），
    /// 得到与终端 git 完全一致的身份。
    static func gitHelperCredential(
        for urlString: String,
        workingDirectory: String?,
        verbose: Bool = true
    ) -> GitCredential? {
        guard let url = URL(string: urlString),
              let host = url.host,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        guard isSystemGitUsable else {
            if verbose { os_log("\(t)System git unavailable, skipping credential helper") }
            return nil
        }

        var input = "protocol=\(scheme)\nhost=\(host)\n"
        if let user = url.user, user.isEmpty == false {
            input += "username=\(user)\n"
        }
        input += "\n"

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["credential", "fill"]
        if let workingDirectory {
            process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
        }
        process.environment = ProcessInfo.processInfo.environment.merging(
            ["GIT_TERMINAL_PROMPT": "0"],
            uniquingKeysWith: { _, new in new }
        )

        let inputPipe = Pipe()
        let outputPipe = Pipe()
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = Pipe()

        // 凭据助手是外部进程，卡住会永久占住后台同步线程。
        let watchdog = DispatchSource.makeTimerSource(queue: .global())
        watchdog.schedule(deadline: .now() + 10)
        watchdog.setEventHandler { if process.isRunning { process.terminate() } }
        watchdog.resume()
        defer { watchdog.cancel() }

        do {
            try process.run()
        } catch {
            if verbose { os_log("\(t)Failed to launch git credential fill: \(error.localizedDescription)") }
            return nil
        }

        inputPipe.fileHandleForWriting.write(Data(input.utf8))
        try? inputPipe.fileHandleForWriting.close()
        let output = outputPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            if verbose { os_log("\(t)git credential fill exited with \(process.terminationStatus)") }
            return nil
        }

        var fields: [String: String] = [:]
        for line in String(decoding: output, as: UTF8.self).split(separator: "\n") {
            guard let separator = line.firstIndex(of: "=") else { continue }
            fields[String(line[line.startIndex..<separator])] = String(line[line.index(after: separator)...])
        }

        guard let username = fields["username"], username.isEmpty == false,
              let password = fields["password"], password.isEmpty == false else {
            if verbose { os_log("\(t)git credential fill returned no usable credential") }
            return nil
        }

        if verbose { os_log("\(t)git credential helper provided user: \(username)") }
        return GitCredential(username: username, password: password, source: .gitHelper)
    }

    // MARK: - Candidates

    /// 该远程可用的全部身份，按尝试顺序排列：先用户 git 配置给出的身份，
    /// 再钥匙串中的其余账号（去重）。
    public static func credentials(
        for urlString: String,
        workingDirectory: String? = nil,
        verbose: Bool = true
    ) -> [GitCredential] {
        guard let url = URL(string: urlString),
              url.host != nil,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return []
        }

        var candidates: [GitCredential] = []
        if let helper = gitHelperCredential(for: urlString, workingDirectory: workingDirectory, verbose: verbose) {
            candidates.append(helper)
        }
        candidates.append(contentsOf: keychainCredentials(for: urlString, verbose: verbose))

        var seen = Set<String>()
        return candidates.filter { seen.insert("\($0.username)\u{0}\($0.password)").inserted }
    }

    /// 为指定的URL获取凭据
    /// - Parameter urlString: Git远程URL
    /// - Returns: 用户名和密码元组，如果未找到则返回nil
    public static func getCredential(for urlString: String, verbose: Bool = true) -> (username: String, password: String)? {
        guard let credential = credentials(for: urlString, verbose: verbose).first else { return nil }
        return (credential.username, credential.password)
    }

    /// 凭据回调实际使用的身份：重试期间由调用方按 host 指定，
    /// 否则退回候选列表的第一个。
    static func activeCredential(for urlString: String, verbose: Bool = true) -> GitCredential? {
        if let host = host(of: urlString),
           let active = ActiveCredentialStore.shared.credential(for: host) {
            return active
        }
        return credentials(for: urlString, verbose: verbose).first
    }

    /// 将凭据保存到Keychain
    /// - Parameters:
    ///   - username: 用户名
    ///   - password: 密码
    ///   - urlString: Git远程URL
    public static func saveCredentialToKeychain(username: String, password: String, for urlString: String, verbose: Bool = true) {
        guard let url = URL(string: urlString), let host = url.host else {
            if verbose { os_log("\(t) Invalid URL for saving credential: \(urlString)") }
            return
        }

        let passwordData = password.data(using: .utf8)!

        var query: [String: Any] = [
            kSecClass as String: kSecClassInternetPassword,
            kSecAttrServer as String: host,
            kSecAttrAccount as String: username,
            kSecValueData as String: passwordData
        ]
        if let keychainProtocol = keychainProtocol(for: url.scheme) {
            query[kSecAttrProtocol as String] = keychainProtocol
        }

        // 先删除旧的凭据（如果存在）
        SecItemDelete(query as CFDictionary)

        // 添加新凭据
        let status = SecItemAdd(query as CFDictionary, nil)

        if status == errSecSuccess {
            if verbose { os_log("\(t) Credentials saved to Keychain for user: \(username)") }
        } else {
            if verbose { os_log("\(t) Failed to save credentials to Keychain: \(status)") }
        }
    }
}

// MARK: - C Callback Function

/// libgit2的credential回调函数
/// 这个函数会被libgit2调用以获取认证凭据
public let gitCredentialCallback: @convention(c) (
    UnsafeMutablePointer<UnsafeMutablePointer<git_credential>?>?,
    UnsafePointer<CChar>?,
    UnsafePointer<CChar>?,
    UInt32,
    UnsafeMutableRawPointer?
) -> Int32 = { out, url, username_from_url, allowed_types, payload in
    // 检查 out 指针是否有效
    guard let outPointer = out else {
        return -1
    }

    guard let urlPointer = url else {
        return -1
    }

    // 使用更安全的方式创建字符串，限制最大长度
    let maxURLLength = 2048
    var urlBuffer = [CChar](repeating: 0, count: maxURLLength)
    strncpy(&urlBuffer, urlPointer, maxURLLength - 1)
    let urlString = String(cString: urlBuffer)

    // 检查 urlString 是否有效
    guard !urlString.isEmpty else {
        return Int32(GIT_EUSER.rawValue)
    }

    // 尝试使用文件密钥（SSH KEY 认证）
    if allowed_types & GIT_CREDENTIAL_SSH_KEY.rawValue != 0 {
        // SSH 密钥认证
        // 从 URL 中提取用户名（例如 git@github.com 中的 "git"）
        let defaultUsername = username_from_url.map { String(cString: $0) } ?? "git"

        // 尝试常见的 SSH 密钥路径
        let homeDir = FileManager.default.homeDirectoryForCurrentUser.path
        let sshDir = homeDir + "/.ssh"
        let possibleKeys = [
            ("id_ed25519", ""),
            ("id_rsa", ""),
            ("id_ecdsa", ""),
            ("id_dsa", "")
        ]

        for (keyName, passphrase) in possibleKeys {
            let publicKeyPath = "\(sshDir)/\(keyName).pub"
            let privateKeyPath = "\(sshDir)/\(keyName)"

            // 检查私钥文件是否存在
            guard FileManager.default.fileExists(atPath: privateKeyPath) else {
                continue
            }

            // 使用默认的 SSH 密钥创建凭据
            let result = defaultUsername.withCString { usernamePtr in
                publicKeyPath.withCString { publicKeyPtr in
                    privateKeyPath.withCString { privateKeyPtr in
                        passphrase.withCString { passphrasePtr in
                            git_credential_ssh_key_new(outPointer, usernamePtr, publicKeyPtr, privateKeyPtr, passphrasePtr)
                        }
                    }
                }
            }

            if result == 0 {
                if CredentialManager.verboseCredentialCallback {
                    os_log("🔑 SSH credential created with key: \(keyName)")
                }
                return 0
            }
        }
    }

    // 根据allowed_types选择合适的凭据类型
    if allowed_types & GIT_CREDENTIAL_USERPASS_PLAINTEXT.rawValue != 0 {
        guard let credential = CredentialManager.activeCredential(
            for: urlString,
            verbose: CredentialManager.verboseCredentialCallback
        ) else {
            return Int32(GIT_EUSER.rawValue)
        }

        // 创建凭证对象
        // git_credential_userpass_plaintext_new 会使用 strdup 在内部复制字符串
        let result = credential.username.withCString { usernamePtr in
            credential.password.withCString { passwordPtr in
                git_credential_userpass_plaintext_new(outPointer, usernamePtr, passwordPtr)
            }
        }

        if result == 0 {
            return 0
        } else {
            return Int32(GIT_EUSER.rawValue)
        }
    }

    // 尝试 SSH 内存密钥（适用于内存中的密钥数据）
    if allowed_types & GIT_CREDENTIAL_SSH_MEMORY.rawValue != 0 {
        // 目前不支持内存中的密钥数据
        // 如果需要支持，可以在这里实现 git_credential_ssh_key_memory_new
    }

    return Int32(GIT_EUSER.rawValue)
}
