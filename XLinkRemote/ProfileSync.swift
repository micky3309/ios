import Foundation
import SwiftUI

// MARK: - 云同步模型

/// 服务端 `GET/PUT /api/v1/profiles` 返回的账号级方案快照（服务端 v6）。
/// `data` 是客户端自己序列化的 `[VirtualControlProfile]` JSON 字符串，
/// 服务端只校验它是合法 JSON 并限长（256 KiB）；`revision` 每次成功写入 +1。
struct CloudProfileSnapshot: Equatable {
    var data: String
    var revision: Int
    var updatedAt: String
}

/// 方案同步的专用错误：PUT 撞上 base_revision 过期（409）时把云端当前快照
/// 一起带给上层，由上层决定「采用云端」还是「用本地覆盖云端」。
enum ProfileSyncError: LocalizedError {
    case conflict(CloudProfileSnapshot)

    var errorDescription: String? {
        switch self {
        case .conflict:
            return "云端方案已被其他设备更新"
        }
    }
}

// MARK: - ProfileSync

/// 账号级虚拟按键方案云同步。
///
/// 流程：
/// 1. 登录后（ContentView 的 `.task(id: account.phase)`）调 `syncOnSignIn`：
///    GET 云端快照，与本地方案和上次同步基线（UserDefaults 里的 lastSynced）比对：
///    - 云端没有快照 → 首次上传本地方案（base 0）；
///    - 本地自上次同步后没改过、云端变了 → 采用云端；
///    - 云端没变、本地改了 → 用云端 revision 作 base 上传本地；
///    - 两边都改了 → 进入 conflict，界面让用户选；
///    - 本设备第一次同步 → 以账号里的云端方案为准。
/// 2. 编辑方案后由 ContentView 的 `.onChange(of: settings)` 调 `schedulePush`，
///    1.2 秒防抖合并连续修改再 PUT；撞 409 同样进入 conflict。
/// 3. 冲突时界面按钮：`adoptCloudProfiles()` / `overwriteCloud(profiles:)`。
@MainActor
final class ProfileSync: ObservableObject {

    enum Status: Equatable {
        case idle
        case syncing
        case synced
        case conflict
        case failed(String)
    }

    static let shared = ProfileSync()

    @Published private(set) var status: Status = .idle
    @Published private(set) var lastSyncedAt: Date?
    @Published private(set) var serverRevision: Int = 0

    private weak var account: AccountModel?
    private var accountKey: String = ""
    private var lastSynced: [VirtualControlProfile]?
    private var pendingRemote: [VirtualControlProfile]?
    private var pushTask: Task<Void, Never>?
    private var syncTask: Task<Void, Never>?

    private static let revisionPrefix = "xlink.profileSync.revision."
    private static let payloadPrefix = "xlink.profileSync.payload."
    private static let syncedAtPrefix = "xlink.profileSync.syncedAt."
    private static let debounceNanos: UInt64 = 1_200_000_000

    private init() {}

    // MARK: 状态

    var canSync: Bool { account?.isSignedIn == true }

    var statusText: String {
        switch status {
        case .idle:
            return account == nil ? "登录后自动同步" : "尚未同步"
        case .syncing:
            return "正在同步…"
        case .synced:
            if let at = lastSyncedAt { return "已同步 \(Self.timeText(at))" }
            return "已同步"
        case .conflict:
            return "云端方案已被其他设备修改，请选择保留哪一份"
        case .failed(let message):
            return "同步失败：\(message)"
        }
    }

    private static func timeText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    // MARK: 账号绑定

    private static func key(for account: AccountModel) -> String {
        let uid = account.user?.id ?? account.user?.name ?? "anon"
        return account.serverText + "|" + uid
    }

    /// 退出登录/切换账号时清掉内存态（不动 UserDefaults 里的其他账号基线）。
    func reset() {
        pushTask?.cancel(); pushTask = nil
        syncTask?.cancel(); syncTask = nil
        account = nil
        accountKey = ""
        lastSynced = nil
        pendingRemote = nil
        serverRevision = 0
        lastSyncedAt = nil
        status = .idle
    }

    private func bind(_ account: AccountModel) {
        self.account = account
        let key = Self.key(for: account)
        guard key != accountKey else { return }
        accountKey = key
        let defaults = UserDefaults.standard
        serverRevision = defaults.integer(forKey: Self.revisionPrefix + key)
        if let data = defaults.data(forKey: Self.payloadPrefix + key),
           let profiles = try? JSONDecoder().decode([VirtualControlProfile].self, from: data) {
            lastSynced = profiles
        } else {
            lastSynced = nil
        }
        if let at = defaults.object(forKey: Self.syncedAtPrefix + key) as? Date {
            lastSyncedAt = at
        } else {
            lastSyncedAt = nil
        }
        pendingRemote = nil
        status = lastSynced == nil ? .idle : .synced
    }

    private func store() {
        let defaults = UserDefaults.standard
        defaults.set(serverRevision, forKey: Self.revisionPrefix + accountKey)
        if let profiles = lastSynced, let data = try? JSONEncoder().encode(profiles) {
            defaults.set(data, forKey: Self.payloadPrefix + accountKey)
        } else {
            defaults.removeObject(forKey: Self.payloadPrefix + accountKey)
        }
        if let at = lastSyncedAt {
            defaults.set(at, forKey: Self.syncedAtPrefix + accountKey)
        } else {
            defaults.removeObject(forKey: Self.syncedAtPrefix + accountKey)
        }
    }

    // MARK: 编解码

    private func decode(_ json: String) -> [VirtualControlProfile]? {
        guard !json.isEmpty, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([VirtualControlProfile].self, from: data)
    }

    private func encode(_ profiles: [VirtualControlProfile]) -> String? {
        guard let data = try? JSONEncoder().encode(profiles) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: 同步

    /// 登录后同步：返回需要替换本地方案的云端方案（若采用了云端或首次以云端为准）。
    func syncOnSignIn(account: AccountModel, local: [VirtualControlProfile]) async -> [VirtualControlProfile]? {
        bind(account)
        guard account.isSignedIn else { return nil }
        status = .syncing
        do {
            let snap = try await account.fetchCloudProfiles()
            return try await reconcile(local: local, snap: snap)
        } catch let error as ProfileSyncError {
            if case .conflict(let cur) = error { handleConflict(cur) }
            return nil
        } catch {
            fail(error)
            return nil
        }
    }

    /// 手动「立即同步」（设置页按钮）：拉云端并解决，返回需要应用的本地方案。
    func syncNow(profiles: [VirtualControlProfile]) async -> [VirtualControlProfile]? {
        guard let account else { return nil }
        return await syncOnSignIn(account: account, local: profiles)
    }

    /// 本地方案变化后调用：延迟 1.2 秒合并连续编辑再上传。
    func schedulePush(account: AccountModel, profiles: [VirtualControlProfile]) {
        bind(account)
        guard account.isSignedIn else { return }
        pushTask?.cancel()
        pushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.debounceNanos)
            guard !Task.isCancelled else { return }
            await self?.pushIfNeeded(profiles: profiles)
        }
    }

    private func reconcile(local: [VirtualControlProfile],
                           snap: CloudProfileSnapshot) async throws -> [VirtualControlProfile]? {
        serverRevision = snap.revision
        guard snap.revision > 0,
              let remote = decode(snap.data),
              !remote.isEmpty else {
            // 云端还没有快照：把本地传上去。
            _ = try await pushToCloud(local)
            return nil
        }
        if remote == local {
            markSynced(remote)
            return nil
        }
        if let base = lastSynced {
            if base == local {
                // 本地没动过、云端变了：采用云端。
                markSynced(remote)
                return remote
            }
            if base == remote {
                // 云端没动过、本地变了：推本地。
                _ = try await pushToCloud(local)
                return nil
            }
            // 两边都改了：交给用户选。
            pendingRemote = remote
            status = .conflict
            return nil
        }
        // 这台设备第一次同步：以账号里的方案为准。
        markSynced(remote)
        return remote
    }

    private func pushIfNeeded(profiles: [VirtualControlProfile]) async {
        guard let account, account.isSignedIn else { return }
        if status == .conflict { return }
        if lastSynced == nil {
            _ = await syncOnSignIn(account: account, local: profiles)
            return
        }
        if lastSynced == profiles { return }
        status = .syncing
        do {
            _ = try await pushToCloud(profiles)
        } catch let error as ProfileSyncError {
            if case .conflict(let cur) = error { handleConflict(cur) }
        } catch {
            fail(error)
        }
    }

    private func pushToCloud(_ profiles: [VirtualControlProfile]) async throws -> CloudProfileSnapshot {
        guard let account, let encoded = encode(profiles) else {
            throw AccountError.message("没有可上传的方案")
        }
        let snap = try await account.putCloudProfiles(data: encoded, baseRevision: serverRevision)
        serverRevision = snap.revision
        markSynced(profiles)
        return snap
    }

    private func markSynced(_ profiles: [VirtualControlProfile]) {
        lastSynced = profiles
        lastSyncedAt = Date()
        pendingRemote = nil
        status = .synced
        store()
    }

    private func handleConflict(_ snap: CloudProfileSnapshot) {
        serverRevision = snap.revision
        if let remote = decode(snap.data), !remote.isEmpty {
            pendingRemote = remote
        } else {
            pendingRemote = nil
        }
        status = .conflict
    }

    private func fail(_ error: Error) {
        if let accountError = error as? AccountError, case .needLogin = accountError {
            status = .idle
            return
        }
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        status = .failed(message)
    }

    // MARK: 冲突解决

    /// 采用云端方案：返回要替换本地的方案并标记已同步。
    func adoptCloudProfiles() -> [VirtualControlProfile]? {
        guard let remote = pendingRemote else { return nil }
        markSynced(remote)
        return remote
    }

    /// 用本地方案覆盖云端（冲突时用户选择本地；也用于手动重试）。
    func overwriteCloud(profiles: [VirtualControlProfile]) {
        guard let account, account.isSignedIn else { return }
        status = .syncing
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.pushToCloud(profiles)
            } catch let error as ProfileSyncError {
                if case .conflict(let cur) = error { self.handleConflict(cur) }
            } catch {
                self.fail(error)
            }
        }
    }
}
