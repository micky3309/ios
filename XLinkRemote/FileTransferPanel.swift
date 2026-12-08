//
//  FileTransferPanel.swift
//  XLinkRemote
//
//  Browse the host's shared roots, pull files down, push files up.
//
//  ============================ THE FOUR HARD RULES =========================
//  1. Progress comes from `kFileAck`, never from bytes handed to the socket.
//     The host hard-rejects any chunk whose seq/offset is not exactly next
//     (`common.h:412-416`), and with an 8-chunk window a "bytes written" meter
//     would run ahead by the whole window and never come back down. `acked` is
//     the only number the UI is allowed to show as done.
//
//  2. Cancel sends `kFileError`, not `kFileClose`. A close tells the host the
//     transfer finished; it then validates the SHA-256 of a truncated file,
//     fails, and reports corruption — which looks to the user like the file
//     was damaged in transit. `kFileError` is the only abort that makes the
//     host discard its partial data.
//
//  3. `UIDocumentPickerViewController` hands back a *security-scoped* URL.
//     Reading it without `startAccessingSecurityScopedResource()` returns
//     "operation not permitted"; forgetting `stopAccessing…` leaks a kernel
//     resource that eventually stops all file access for the app. Both halves
//     are in `upload(url:)`, in a `defer`.
//
//  4. Paging has no last-page flag. The host returns entries from
//     `page * 256` and also caps a page by bytes, so neither the entry count
//     nor a short page signals the end — only an empty page does. See
//     `QDSKFileListPage.isLastPage`.
//

import SwiftUI
import Combine
import UniformTypeIdentifiers

// MARK: - Transfer model

/// One in-flight push or pull. Only one runs at a time: the protocol allows
/// several `xid`s, but two simultaneous transfers over a phone link starve the
/// video stream and there is no UI reason for it.
struct QDSKTransfer: Equatable {

    enum Direction: Equatable {
        case download   // host -> client (`kFileFlagPull`)
        case upload     // client -> host (`kFileFlagPush`)

        var label: String {
            return self == .download ? "下载" : "上传"
        }

        var symbolName: String {
            return self == .download ? "arrow.down.circle" : "arrow.up.circle"
        }
    }

    enum State: Equatable {
        case preparing
        case running
        case finishing
        /// Every byte was acked by the host and the close was sent.
        case completed
        case cancelled
        case failed(String)
    }

    var direction: Direction
    /// Display name: the file's basename on either side.
    var name: String
    /// Path on the host. For a download this is the source, for an upload the
    /// destination.
    var hostPath: String
    var state: State = .preparing

    /// Total bytes, known from `FileOpenRsp.size` (pull) or the local file's
    /// size (push). Zero until the open reply arrives.
    var totalBytes: UInt64 = 0
    /// Bytes the *host* has confirmed. For a pull this is our own written
    /// offset; for a push it is `ackedChunks * chunkSize`, clamped to the total.
    var doneBytes: UInt64 = 0

    /// Chunks sent but not yet acked. Never allowed to exceed
    /// `QDSK.fileWindowChunks`.
    var inFlightChunks: Int = 0

    var chunkSize: Int = QDSK.fileMaxChunk
    var chunkCount: UInt32 = 0
    var nextChunk: UInt32 = 0
    var ackedChunks: UInt32 = 0

    var xid: UInt32 = 0
    /// Local destination (download) or source (upload) URL. Nil for a pull
    /// until the chosen save location is known.
    var localURL: URL?

    var failureText: String? {
        if case .failed(let message) = state { return message }
        return nil
    }

    var isTerminal: Bool {
        switch state {
        case .completed, .cancelled, .failed: return true
        case .preparing, .running, .finishing: return false
        }
    }

    var fraction: Double {
        return QDSKFormat.percent(done: doneBytes, total: totalBytes)
    }
}

/// One row in the browser: an entry from the host's listing, or the synthetic
/// "go up" row.
struct QDSKBrowseItem: Identifiable, Equatable {
    var id: String { return name + (isParent ? "/.." : "") }
    /// Name as the host sent it. Never contains a path separator
    /// (`common.h:465-466`), so joining is the client's job.
    var name: String
    var size: UInt64
    var modified: UInt64
    var isDirectory: Bool
    /// The synthetic parent row that walks the path up one level.
    var isParent: Bool = false

    var modifiedDate: Date? {
        return modified > 0 ? Date(timeIntervalSince1970: TimeInterval(modified)) : nil
    }
}

// MARK: - Session

/// Owns the file-transfer state machine.
///
/// Deliberately not `@MainActor` (see the same note in `PowerPanel.swift`):
/// `View.init` is nonisolated, and every mutation happens either from a SwiftUI
/// action or inside an explicit `Task { @MainActor in }`.
final class QDSKFileSession: ObservableObject {

    // MARK: Published state

    @Published private(set) var items: [QDSKBrowseItem] = []
    /// Host path currently displayed. Empty means "the shared roots".
    @Published private(set) var currentPath: String = ""
    @Published private(set) var isLoadingList: Bool = false
    @Published private(set) var listError: String?
    @Published private(set) var transfer: QDSKTransfer?
    @Published private(set) var statusText: String = ""
    @Published private(set) var statusIsError: Bool = false
    /// Files this session has downloaded, newest first, so the user can share
    /// them without leaving the panel.
    @Published private(set) var downloadedFiles: [URL] = []

    // MARK: Dependencies

    private let channel: QDSKChannel
    private var listTimeoutTask: Task<Void, Never>?
    private var transferTimeoutTask: Task<Void, Never>?

    /// Page cursor for the in-progress listing. Held across the page replies
    /// so a multi-page directory can be assembled without re-requesting page 0.
    private var nextPage: UInt32 = 0
    private var accumulatedItems: [QDSKBrowseItem] = []
    private var pendingListXID: UInt32 = 0
    private var listActive = false

    // MARK: Init

    init(channel: QDSKChannel) {
        self.channel = channel
        // Subscribe rather than being pushed to by name: the transport knows
        // nothing about `ObservableObject`s, and this object is the one that has
        // to hop to the main actor before touching published state.
        //
        // `[weak self]` because the channel outlives this session (it is owned
        // by `ContentView`), so a strong capture would keep every closed panel
        // alive for the rest of the connection.
        channel.setFileHandler { [weak self] frame in
            guard let self = self else { return }
            DispatchQueue.main.async {
                self.receive(frame)
            }
        }
    }

    deinit {
        listTimeoutTask?.cancel()
        transferTimeoutTask?.cancel()
    }

    // MARK: Availability

    var availability: QDSKFeatureAvailability {
        return channel.availability(for: .file)
    }

    var isAvailable: Bool {
        return availability.isAvailable
    }

    var canGoUp: Bool {
        return !currentPath.isEmpty
    }

    // MARK: Listing

    /// Loads the current directory from page 0, replacing whatever is shown.
    func refresh() {
        guard isAvailable else { return }
        listTimeoutTask?.cancel()
        accumulatedItems = []
        nextPage = 0
        listActive = true
        isLoadingList = true
        listError = nil
        pendingListXID = channel.makeRequestID()
        requestPage(0)
    }

    /// Enters a directory or walks up. `item` nil means "up one level".
    func open(_ item: QDSKBrowseItem?) {
        guard isAvailable else { return }
        if let item = item {
            guard item.isDirectory, !item.isParent else { return }
            currentPath = Self.join(path: currentPath, name: item.name)
        } else {
            guard canGoUp else { return }
            currentPath = Self.parent(of: currentPath)
        }
        refresh()
    }

    private func requestPage(_ page: UInt32) {
        nextPage = page
        let xid = pendingListXID
        let frame = QDSK.fileListFrame(xid: xid, page: page, path: currentPath)
        let result = channel.send(frame, for: .file)
        switch result {
        case .sent:
            startListTimeout()
        case .wouldBlock:
            finishList(error: "网络繁忙，目录没有读到。稍后再试。")
        case .unavailable(let reason):
            // Reachable only if the capability was revoked between the check
            // and the send; the strip at the top of the panel covers the
            // ordinary case.
            finishList(error: reason.message)
        case .disconnected:
            finishList(error: "连接已断开。")
        }
    }

    /// Fed every decoded FT_FILE frame by the transport.
    func receive(_ frame: QDSKFileFrame) {
        switch frame.op {
        case .list:
            handleList(frame)

        case .open:
            handleOpen(frame)

        case .data:
            handleData(frame)

        case .ack:
            handleAck(frame)

        case .close:
            handleClose(frame)

        case .error:
            handleError(frame)
        }
    }

    // ---- list ----------------------------------------------------------

    private func handleList(_ frame: QDSKFileFrame) {
        guard listActive, frame.xid == pendingListXID else { return }

        guard let page = QDSK.parseFileListPage(frame.tail) else {
            finishList(error: "目录回复格式不对，可能是版本不匹配。")
            return
        }
        guard page.isOK else {
            finishList(error: QDSK.errorText(page.result))
            return
        }

        accumulatedItems.append(contentsOf: page.entries.map {
            QDSKBrowseItem(name: $0.name,
                           size: $0.size,
                           modified: $0.modified,
                           isDirectory: $0.isDirectory)
        })

        // Keep going until the host returns an empty page. Do not stop on a
        // short page: the host also caps a page by bytes, so a short page with
        // more behind it is normal.
        if page.isLastPage {
            finishList(error: nil)
        } else {
            requestPage(nextPage + 1)
        }
    }

    private func finishList(error: String?) {
        listTimeoutTask?.cancel()
        listTimeoutTask = nil
        listActive = false
        isLoadingList = false

        if let error = error {
            listError = error
            items = []
            return
        }

        var rows = accumulatedItems
        // The host's own listing is alphabetical with directories first, but
        // it is a host-side sort; re-sort defensively so the UI order matches
        // the section grouping below regardless of what the host sent.
        rows.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        if canGoUp {
            rows.insert(QDSKBrowseItem(name: "..", size: 0, modified: 0,
                                       isDirectory: true, isParent: true),
                        at: 0)
        }
        items = rows
        listError = nil
    }

    private func startListTimeout() {
        listTimeoutTask?.cancel()
        listTimeoutTask = Task { @MainActor [weak self] in
            let slept = await QDSKFileSession.sleep(seconds: 8)
            guard slept, let self = self, self.isLoadingList else { return }
            self.listTimeoutTask = nil
            self.finishList(error: "被控端没有在 8 秒内回复目录内容。")
        }
    }

    // ---- open ----------------------------------------------------------

    private func handleOpen(_ frame: QDSKFileFrame) {
        guard let active = transfer, frame.xid == active.xid else { return }
        let response = QDSK.parseFileOpenResponse(frame.tail)

        guard let parsed = response, parsed.isOK else {
            let code = response?.result ?? frame.errorCode
            failTransfer(QDSK.errorText(code))
            // The host also leaves an open failed without a body when the path
            // is outside its roots; either way there is nothing to clean up.
            return
        }

        transferTimeoutTask?.cancel()
        transferTimeoutTask = nil

        switch active.direction {
        case .download:
            beginPullReceive(response: parsed)
        case .upload:
            beginPushSend(response: parsed)
        }
    }

    // ---- download ------------------------------------------------------

    private func beginPullReceive(response: QDSKFileOpenResponse) {
        guard var active = transfer else { return }
        active.totalBytes = response.size
        active.doneBytes = 0
        active.state = .running
        active.chunkCount = response.size == 0
            ? 0
            : UInt32((response.size + UInt64(active.chunkSize) - 1) / UInt64(active.chunkSize))
        transfer = active
        statusText = "正在下载 \(active.name)（\(QDSKFormat.bytes(response.size))）"
        statusIsError = false
        startTransferTimeout(seconds: 20)
    }

    /// A pull chunk: append it, advance the write cursor, ack it.
    ///
    /// The host may emit seq N+1 before N has been written here, so the ack is
    /// driven by what has actually been flushed to disk, not by what arrived.
    private func handleData(_ frame: QDSKFileFrame) {
        guard var active = transfer, frame.xid == active.xid else { return }
        guard active.direction == .download else { return }

        guard let handle = active.localURL else {
            cancel(reason: "保存位置丢失，下载已中止。")
            return
        }

        guard !frame.tail.isEmpty else { return }

        do {
            let file = try FileHandle(forWritingTo: handle)
            defer { try? file.close() }
            try file.seekToEnd()
            try file.write(contentsOf: frame.tail)
        } catch {
            cancel(reason: "写入本地文件失败：\(error.localizedDescription)")
            return
        }

        active.doneBytes += UInt64(frame.tail.count)
        if active.doneBytes > active.totalBytes, active.totalBytes > 0 {
            active.doneBytes = active.totalBytes
        }
        transfer = active

        // Ack every chunk immediately. The host stalls at an 8-chunk window, so
        // a lazy ack throttles the transfer to the ack rate.
        let ack = QDSK.fileAckFrame(xid: frame.xid, sequence: frame.sequence)
        _ = channel.send(ack, for: .file)
        startTransferTimeout(seconds: 20)
    }

    // ---- upload --------------------------------------------------------

    private func beginPushSend(response: QDSKFileOpenResponse) {
        guard var active = transfer else { return }
        // The host reports how many bytes it is willing to accept. It is the
        // file's size in the normal case; a smaller number means the host
        // clamped the request, and sending more would be a protocol error.
        if response.size > 0, response.size < active.totalBytes {
            active.totalBytes = response.size
            active.chunkCount = UInt32((response.size + UInt64(active.chunkSize) - 1)
                                       / UInt64(active.chunkSize))
        }
        active.state = .running
        transfer = active
        statusText = "正在上传 \(active.name)（\(QDSKFormat.bytes(active.totalBytes))）"
        statusIsError = false
        pumpUploadChunks()
    }

    /// Fills the send window and returns. Called again from `handleAck`.
    private func pumpUploadChunks() {
        guard var active = transfer, active.direction == .upload else { return }
        guard let source = active.localURL else {
            cancel(reason: "源文件已不可用，上传已中止。")
            return
        }

        while active.inFlightChunks < QDSK.fileWindowChunks && active.nextChunk < active.chunkCount {
            let sequence = active.nextChunk
            let offset = UInt64(sequence) * UInt64(active.chunkSize)
            guard let payload = Self.readChunk(url: source,
                                               offset: offset,
                                               length: active.chunkSize) else {
                cancel(reason: "读取本地文件失败，上传已中止。")
                return
            }
            guard !payload.isEmpty else {
                // Short file relative to the advertised size — the file changed
                // under us. Abort rather than send a gap the host will reject.
                cancel(reason: "文件在传输过程中被修改，上传已中止。")
                return
            }

            let index = active.nextChunk
            let frame = QDSK.fileDataFrame(xid: active.xid,
                                           sequence: index,
                                           offset: offset,
                                           payload: payload)
            let result = channel.send(frame, for: .file)
            switch result {
            case .sent:
                active.nextChunk += 1
                active.inFlightChunks += 1
            case .wouldBlock:
                // Window is full at the socket level; leave `nextChunk` where it
                // is and retry when an ack frees space.
                transfer = active
                return
            case .unavailable(let reason):
                transfer = active
                cancel(reason: reason.message)
                return
            case .disconnected:
                transfer = active
                failTransfer("连接已断开。")
                return
            }
        }

        transfer = active
        if active.nextChunk >= active.chunkCount && active.inFlightChunks == 0 {
            finishUpload()
        } else {
            startTransferTimeout(seconds: 20)
        }
    }

    private func handleAck(_ frame: QDSKFileFrame) {
        guard var active = transfer, frame.xid == active.xid else { return }

        // `kFileAck` is cumulative: "everything up to and including seq".
        let acked = frame.sequence &+ 1
        guard acked > active.ackedChunks else { return }

        active.ackedChunks = min(acked, active.chunkCount)
        active.inFlightChunks = Int(active.nextChunk &- min(active.nextChunk,
                                                           active.ackedChunks))
        if active.inFlightChunks < 0 { active.inFlightChunks = 0 }

        // THE ONLY PROGRESS NUMBER: durable chunks. Not bytes written to the
        // socket, not bytes queued — acked bytes.
        let ackedBytes = UInt64(active.ackedChunks) * UInt64(active.chunkSize)
        active.doneBytes = min(ackedBytes, active.totalBytes)
        // The last chunk is short, so the arithmetic above can land under the
        // total. Snap to the total once every chunk is acked so the UI does not
        // sit at 99% on a finished file.
        if active.ackedChunks >= active.chunkCount {
            active.doneBytes = active.totalBytes
        }

        transfer = active
        startTransferTimeout(seconds: 20)

        if active.ackedChunks >= active.chunkCount && active.nextChunk >= active.chunkCount {
            finishUpload()
        } else {
            pumpUploadChunks()
        }
    }

    private func finishUpload() {
        guard var active = transfer, let source = active.localURL else { return }
        guard active.state != .finishing else { return }

        active.state = .finishing
        transfer = active

        let digest = Self.sha256Hex(of: source)
        let closeFrame = QDSK.fileCloseFrame(xid: active.xid,
                                             sequence: active.chunkCount,
                                             offset: active.totalBytes,
                                             digest: digest)
        switch channel.send(closeFrame, for: .file) {
        case .sent:
            active.state = .completed
            active.doneBytes = active.totalBytes
            transfer = active
            statusText = "上传完成：\(active.name)"
            statusIsError = false
            clearTimeout()
            discardStagedCopy(of: active)
        case .wouldBlock:
            active.state = .failed("收尾请求没有发出去，文件可能不完整。")
            transfer = active
            statusText = "上传收尾失败。"
            statusIsError = true
        case .unavailable(let reason):
            active.state = .failed(reason.message)
            transfer = active
            statusText = reason.message
            statusIsError = true
        case .disconnected:
            active.state = .failed("连接已断开。")
            transfer = active
            statusText = "连接已断开。"
            statusIsError = true
        }
    }

    // ---- close / error -------------------------------------------------

    private func handleClose(_ frame: QDSKFileFrame) {
        guard var active = transfer, frame.xid == active.xid else { return }

        switch active.direction {
        case .download:
            // The host closes a pull once it has written every byte. Verify
            // what we have against what it promised before calling it done.
            active.state = .completed
            if active.totalBytes > 0, active.doneBytes < active.totalBytes {
                active.state = .failed("文件可能不完整：收到 "
                                       + "\(QDSKFormat.bytes(active.doneBytes))／"
                                       + "\(QDSKFormat.bytes(active.totalBytes))。")
            }
            if case .completed = active.state {
                if let url = active.localURL {
                    registerDownload(url)
                }
                statusText = "下载完成：\(active.name)"
                statusIsError = false
            } else {
                statusText = active.failureText ?? "下载失败。"
                statusIsError = true
            }
            transfer = active
            clearTimeout()

        case .upload:
            // The host can also close an upload after verifying the digest.
            active.state = .completed
            active.doneBytes = active.totalBytes
            transfer = active
            statusText = "上传完成，被控端已校验：\(active.name)"
            statusIsError = false
            clearTimeout()
            discardStagedCopy(of: active)
        }
    }

    private func handleError(_ frame: QDSKFileFrame) {
        let code = QDSK.fileErrorCode(flags: frame.flags)
        var reason = frame.errorReason
        if reason.isEmpty {
            reason = QDSK.errorText(code)
        }
        guard var active = transfer, frame.xid == active.xid else {
            statusText = "被控端中断了传输：\(reason)"
            statusIsError = true
            return
        }
        if active.direction == .upload {
            discardStagedCopy(of: active)
        }
        active.state = .failed(reason)
        transfer = active
        statusText = "传输失败：\(reason)"
        statusIsError = true
        clearTimeout()
    }

    // ---- download start ------------------------------------------------

    /// Starts a pull of `item`. `saveDirectory` must already exist; the caller
    /// creates it once via `ensureDownloadDirectory()`.
    func download(_ item: QDSKBrowseItem, to saveDirectory: URL) {
        guard isAvailable else { return }
        guard transfer == nil || (transfer?.isTerminal ?? true) else { return }
        guard !item.isDirectory, !item.isParent else { return }

        let hostPath = Self.join(path: currentPath, name: item.name)
        guard let destination = Self.uniqueDestination(in: saveDirectory,
                                                      name: item.name) else {
            statusText = "无法在本地创建文件。"
            statusIsError = true
            return
        }

        // Create the file up front so the write path is a plain append and a
        // failure is detectable before any bytes move.
        let created = FileManager.default.createFile(atPath: destination.path,
                                                     contents: nil,
                                                     attributes: nil)
        guard created, let handle = try? FileHandle(forWritingTo: destination) else {
            statusText = "无法在本地创建文件。"
            statusIsError = true
            return
        }
        try? handle.close()

        let xid = channel.makeRequestID()
        var active = QDSKTransfer(direction: .download,
                                  name: item.name,
                                  hostPath: hostPath)
        active.localURL = destination
        active.xid = xid
        active.totalBytes = item.size
        active.chunkSize = QDSK.fileMaxChunk
        active.state = .preparing
        transfer = active
        statusText = "正在请求下载 \(item.name)…"
        statusIsError = false

        let frame = QDSK.fileOpenFrame(xid: xid,
                                       flags: QDSK.fileFlagPull,
                                       size: 0,
                                       path: hostPath)
        switch channel.send(frame, for: .file) {
        case .sent:
            startTransferTimeout(seconds: 12)
        case .wouldBlock:
            failTransfer("网络繁忙，下载请求没有发出去。")
        case .unavailable(let reason):
            failTransfer(reason.message)
        case .disconnected:
            failTransfer("连接已断开。")
        }
    }

    // ---- upload start --------------------------------------------------

    /// Starts a push of a local file that the caller has ALREADY made
    /// security-scoped (see `upload(url:)`).
    func upload(localURL: URL, destinationDirectory: String) {
        guard isAvailable else { return }
        guard transfer == nil || (transfer?.isTerminal ?? true) else { return }

        let name = localURL.lastPathComponent
        guard !name.isEmpty else {
            statusText = "选中的文件没有文件名。"
            statusIsError = true
            return
        }

        let size = Self.fileSize(at: localURL)
        guard size > 0 else {
            statusText = "选中的文件是空的或者读不到。"
            statusIsError = true
            return
        }
        guard size <= QDSK.fileMaxBytes else {
            statusText = "文件太大，被控端单次最多接受 \(QDSKFormat.bytes(QDSK.fileMaxBytes))。"
            statusIsError = true
            return
        }

        let destination = Self.join(path: destinationDirectory, name: name)
        let xid = channel.makeRequestID()
        var active = QDSKTransfer(direction: .upload,
                                  name: name,
                                  hostPath: destination)
        active.localURL = localURL
        active.xid = xid
        active.totalBytes = size
        active.chunkSize = QDSK.fileMaxChunk
        active.chunkCount = UInt32((size + UInt64(QDSK.fileMaxChunk) - 1)
                                   / UInt64(QDSK.fileMaxChunk))
        active.state = .preparing
        active.doneBytes = 0
        transfer = active
        statusText = "正在请求上传 \(name)…"
        statusIsError = false

        let frame = QDSK.fileOpenFrame(xid: xid,
                                       flags: QDSK.fileFlagPush | QDSK.fileFlagOverwrite,
                                       size: size,
                                       path: destination)
        switch channel.send(frame, for: .file) {
        case .sent:
            startTransferTimeout(seconds: 12)
        case .wouldBlock:
            failTransfer("网络繁忙，上传请求没有发出去。")
        case .unavailable(let reason):
            failTransfer(reason.message)
        case .disconnected:
            failTransfer("连接已断开。")
        }
    }

    // ---- cancel --------------------------------------------------------

    /// User-initiated abort. Always `kFileError` — see the header note.
    func cancelActiveTransfer() {
        cancel(reason: "已取消。")
    }

    private func cancel(reason: String) {
        guard var active = transfer, !active.isTerminal else { return }

        // Tell the host to throw its partial file away. Sending close here
        // would make it finalise and then fail the digest check.
        let errorFrame = QDSK.fileErrorFrame(xid: active.xid,
                                             code: QDSKErrorCode.failed.rawValue,
                                             reason: reason)
        _ = channel.send(errorFrame, for: .file)

        if active.direction == .download, let url = active.localURL {
            try? FileManager.default.removeItem(at: url)
        }
        if active.direction == .upload {
            discardStagedCopy(of: active)
        }

        active.state = .cancelled
        active.inFlightChunks = 0
        transfer = active
        statusText = "\(active.direction.label)已取消：\(active.name)"
        statusIsError = false
        clearTimeout()
    }

    /// Deletes the sandbox copy made by `stageImportedFile`. Called on every
    /// path where an upload stops — done, failed or cancelled — so the temp
    /// directory does not grow by one full file per upload.
    private func discardStagedCopy(of transfer: QDSKTransfer) {
        guard let url = transfer.localURL else { return }
        // Only staging copies are ever stored here; a download's URL points
        // into Documents and is handled separately, so check the parent.
        guard url.deletingLastPathComponent().lastPathComponent == "XLinkUploads" else {
            return
        }
        try? FileManager.default.removeItem(at: url)
    }

    private func failTransfer(_ message: String) {
        guard var active = transfer else {
            statusText = message
            statusIsError = true
            return
        }
        if active.direction == .upload {
            discardStagedCopy(of: active)
        }
        active.state = .failed(message)
        transfer = active
        statusText = message
        statusIsError = true
        clearTimeout()
    }

    /// Clears the transient card so the next transfer starts from a clean slate.
    func dismissFinishedTransfer() {
        guard let active = transfer, active.isTerminal else { return }
        transfer = nil
    }

    /// Surfaces a file-importer failure (cancelled scope, unreadable file) in
    /// the same status line the transfer errors use, so the user has one place
    /// to look instead of a silent no-op.
    func reportImportFailure(_ message: String) {
        statusText = "选文件失败：\(message)"
        statusIsError = true
    }

    // ---- timeouts ------------------------------------------------------

    /// A stalled transfer must not leave the UI spinning forever: the host
    /// sends nothing at all when it decides to drop a transfer, so silence is
    /// the only signal and it has to be turned into a timeout.
    private func startTransferTimeout(seconds: Int) {
        transferTimeoutTask?.cancel()
        transferTimeoutTask = Task { @MainActor [weak self] in
            let slept = await QDSKFileSession.sleep(seconds: seconds)
            guard slept, let self = self else { return }
            guard let active = self.transfer, !active.isTerminal else { return }
            self.transferTimeoutTask = nil
            self.cancel(reason: "被控端 \(seconds) 秒没有回应，传输已中止。")
        }
    }

    private func clearTimeout() {
        transferTimeoutTask?.cancel()
        transferTimeoutTask = nil
    }

    // ---- downloads -----------------------------------------------------

    private func registerDownload(_ url: URL) {
        downloadedFiles.removeAll { $0 == url }
        downloadedFiles.insert(url, at: 0)
        if downloadedFiles.count > 20 {
            downloadedFiles.removeLast(downloadedFiles.count - 20)
        }
    }

    /// `Documents/XLink` — visible in Files.app because the app declares
    /// `UIFileSharingEnabled` (see project.yml / Info.plist), and reachable by
    /// the share sheet without copying.
    static func downloadDirectory() -> URL? {
        guard let base = FileManager.default.urls(for: .documentDirectory,
                                                  in: .userDomainMask).first else {
            return nil
        }
        let directory = base.appendingPathComponent("XLink", isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            do {
                try FileManager.default.createDirectory(at: directory,
                                                        withIntermediateDirectories: true)
            } catch {
                return nil
            }
        }
        return directory
    }

    // ---- upload staging -------------------------------------------------

    /// `TemporaryDirectory/XLinkUploads`.
    ///
    /// The imported URL from `.fileImporter` is security-scoped: it is only
    /// readable between `startAccessingSecurityScopedResource()` and
    /// `stopAccessingSecurityScopedResource()`. The upload, however, reads the
    /// file *chunk by chunk across many runloop turns* — first chunk in
    /// `pumpUploadChunks`, the rest driven by host acks, and the SHA-256 in
    /// `finishUpload` after that. Holding the scope that long would mean
    /// keeping it open across an unbounded number of awaits, and losing it early
    /// (which is what the `defer` in `handleImport` does) makes every later
    /// `FileHandle(forReadingFrom:)` fail — the upload then aborts with
    /// "读取本地文件失败" on a file the user can plainly see.
    ///
    /// So the file is copied into the sandbox once, while the scope is held,
    /// and the transfer reads the copy. That is the documented pattern and it
    /// also survives the provider revoking access mid-transfer.
    static func uploadStagingDirectory() -> URL? {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("XLinkUploads", isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            do {
                try FileManager.default.createDirectory(at: directory,
                                                        withIntermediateDirectories: true)
            } catch {
                return nil
            }
        }
        return directory
    }

    /// Copies `source` into the staging directory. Call this **inside** the
    /// security scope. Returns nil when the copy fails, which is the only
    /// honest answer — there is nothing to upload.
    static func stageImportedFile(from source: URL) -> URL? {
        guard let directory = uploadStagingDirectory() else { return nil }
        var name = source.lastPathComponent
        if name.isEmpty { name = "upload" }
        let destination = directory.appendingPathComponent(name)
        // A stale copy from an earlier attempt would make `copyItem` throw and
        // leave the old bytes in place, i.e. upload the wrong file.
        if FileManager.default.fileExists(atPath: destination.path) {
            try? FileManager.default.removeItem(at: destination)
        }
        do {
            try FileManager.default.copyItem(at: source, to: destination)
        } catch {
            return nil
        }
        return destination
    }

    /// Drops every staged copy except `keeping`, so a long session does not
    /// accumulate one sandbox copy per upload. `nil` clears the directory.
    static func clearStagedUploads(keeping: URL?) {
        guard let directory = uploadStagingDirectory(),
              let entries = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil) else { return }
        for entry in entries {
            if let keeping = keeping,
               entry.lastPathComponent == keeping.lastPathComponent {
                continue
            }
            try? FileManager.default.removeItem(at: entry)
        }
    }

    // ---- helpers -------------------------------------------------------

    /// The host never sends a path separator inside a name (`common.h:465`),
    /// so joining is purely additive. An empty base means "a shared root", and
    /// joining onto it yields the name alone, which is what the host expects.
    static func join(path: String, name: String) -> String {
        guard !path.isEmpty else { return name }
        let separator = path.hasSuffix("/") || path.hasSuffix("\\") ? "" : "/"
        return path + separator + name
    }

    static func parent(of path: String) -> String {
        guard !path.isEmpty else { return "" }
        var trimmed = path
        while trimmed.count > 1, trimmed.hasSuffix("/") || trimmed.hasSuffix("\\") {
            trimmed.removeLast()
        }
        if let index = trimmed.lastIndex(where: { $0 == "/" || $0 == "\\" }) {
            let head = String(trimmed[trimmed.startIndex..<index])
            // "C:/" and "/" are roots; stepping above them means "the roots
            // list" again, which is the empty path.
            if head.isEmpty { return "" }
            if head.count == 2, head.hasSuffix(":") { return head + "/" }
            return head
        }
        return ""
    }

    static func uniqueDestination(in directory: URL, name: String) -> URL? {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = directory.appendingPathComponent(name)
        var counter = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            let fileName = ext.isEmpty ? "\(base) (\(counter))" : "\(base) (\(counter)).\(ext)"
            candidate = directory.appendingPathComponent(fileName)
            counter += 1
            if counter > 999 { return nil }
        }
        return candidate
    }

    static func fileSize(at url: URL) -> UInt64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        guard let size = values?.fileSize, size > 0 else { return 0 }
        return UInt64(size)
    }

    /// Reads one chunk at an absolute offset. Returns nil only on a real I/O
    /// error; an empty result means the file ended early.
    static func readChunk(url: URL, offset: UInt64, length: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: offset)
            let data = try handle.read(upToCount: length) ?? Data()
            return data
        } catch {
            return nil
        }
    }

    /// Streaming SHA-256 over the file the user picked.
    ///
    /// Returns nil when the file cannot be read, in which case the close frame
    /// carries 32 zero bytes. The host compares against its own copy, so a nil
    /// digest fails the check and the file is discarded — which is the correct
    /// outcome for a file we could not read.
    static func sha256Hex(of url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        var hasher = QDSKSHA256()
        while true {
            let chunk = (try? handle.read(upToCount: 64 * 1024)) ?? nil
            guard let data = chunk, !data.isEmpty else { break }
            hasher.update(data)
        }
        return hasher.finalize()
    }

    private static func sleep(seconds: Int) async -> Bool {
        do {
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds)) * 1_000_000_000)
            return true
        } catch {
            return false
        }
    }
}

// MARK: - Panel view

struct FileTransferPanel: View {

    let channel: QDSKChannel

    @StateObject private var session: QDSKFileSession
    @State private var showImporter = false
    @State private var shareItem: SharePayload?
    @State private var showShareSheet = false

    init(channel: QDSKChannel) {
        self.channel = channel
        _session = StateObject(wrappedValue: QDSKFileSession(channel: channel))
    }

    var body: some View {
        PanelScaffold(title: "文件", systemImage: "folder") {
            Group {
                if session.isAvailable {
                    browser
                } else {
                    UnavailablePlaceholder(
                        feature: .file,
                        availability: session.availability,
                        capabilities: [
                            "浏览：列出被控端共享目录，分页读取。",
                            "下载：点一下条目存到本机，之后可以分享出去。",
                            "上传：从「文件」里挑一个本地文件推到被控端。"
                        ],
                        actionHint: "文件传输要手机端直连被控端才可用，"
                            + "现在连的是 VNC 兼容通道，所以这一页先只做展示。",
                        actionTitle: nil,
                        action: nil)
                }
            }
        }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.item],
                      allowsMultipleSelection: false) { result in
            handleImport(result)
        }
        .sheet(isPresented: $showShareSheet) {
            if let payload = shareItem {
                ActivityView(items: [payload.url])
            }
        }
        .onDisappear {
            // A download left running with the sheet gone keeps writing into a
            // file nobody can see. Abort it the same way the Cancel button does
            // — kFileError, so the host discards its half too.
            if let transfer = session.transfer, !transfer.isTerminal {
                session.cancelActiveTransfer()
            }
        }
    }

    // MARK: Browser

    private var browser: some View {
        List {
            Section {
                PanelModeBanner(mode: channel.mode)
            }

            if !session.statusText.isEmpty {
                Section {
                    PanelStatusLine(text: session.statusText,
                                    kind: statusKind,
                                    busy: isTransferRunning)
                }
            }

            if let transfer = session.transfer {
                Section {
                    transferCard(transfer)
                }
            }

            Section {
                pathHeader
            }

            if let error = session.listError {
                Section {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 14))
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(error)
                                .font(.subheadline)
                            Button("重试") { session.refresh() }
                                .font(.subheadline)
                        }
                    }
                }
            }

            if session.isLoadingList {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在读取目录…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if !session.items.isEmpty {
                Section {
                    ForEach(session.items) { item in
                        row(for: item)
                    }
                } header: {
                    Text("条目")
                } footer: {
                    Text("点文件夹进入，点文件下载到本机。"
                         + "下载完成后可以在下面「已下载」里长按分享。")
                }
            } else if !session.isLoadingList && session.listError == nil {
                Section {
                    Text(session.currentPath.isEmpty
                         ? "被控端没有共享任何目录，或者这一页是空的。"
                         : "这个目录是空的。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            if !session.downloadedFiles.isEmpty {
                Section {
                    ForEach(session.downloadedFiles, id: \.self) { url in
                        downloadedRow(url)
                    }
                } header: {
                    Text("已下载")
                } footer: {
                    Text("文件保存在「文件」App 的 XLink 文件夹里，"
                         + "点右边的分享按钮可以发到别处。")
                }
            }

            Section {
                Button {
                    showImporter = true
                } label: {
                    Label("上传文件到当前目录", systemImage: "arrow.up.doc")
                }
                .disabled(isTransferRunning)

                Button {
                    session.refresh()
                } label: {
                    Label("刷新目录", systemImage: "arrow.clockwise")
                }
                .disabled(session.isLoadingList)

                if let transfer = session.transfer, !transfer.isTerminal {
                    Button(role: .destructive) {
                        session.cancelActiveTransfer()
                    } label: {
                        Label("取消当前\(transfer.direction.label)",
                              systemImage: "xmark.circle")
                    }
                }
            } header: {
                Text("操作")
            } footer: {
                Text("取消会通知被控端丢弃没传完的部分，"
                     + "不会留下一个「看起来传完了」的坏文件。")
            }
        }
        .listStyle(.insetGrouped)
        .refreshable {
            // Pull-to-refresh maps onto the same page-0 reload. Cheap to add and
            // the gesture is what a list of remote files invites.
            session.refresh()
        }
        .task {
            // Load once when the sheet first appears. `.task` is iOS 15+, the
            // deployment target here is 17, and it cancels on dismissal, which
            // is exactly the lifetime the initial listing wants.
            if session.items.isEmpty && session.listError == nil {
                session.refresh()
            }
        }
    }

    // MARK: Pieces

    private var pathHeader: some View {
        HStack(spacing: 8) {
            Image(systemName: "folder")
                .foregroundStyle(.secondary)
            Text(session.currentPath.isEmpty ? "共享目录" : session.currentPath)
                .font(.system(.footnote, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            if session.canGoUp {
                Button {
                    session.open(nil)
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 13, weight: .semibold))
                }
                .buttonStyle(.borderless)
            }
        }
    }

    private func row(for item: QDSKBrowseItem) -> some View {
        Button {
            if item.isParent || item.isDirectory {
                session.open(item.isParent ? nil : item)
            } else {
                startDownload(item)
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: item.isParent
                      ? "arrow.up.forward"
                      : (item.isDirectory ? "folder.fill" : "doc"))
                    .font(.system(size: 15))
                    .foregroundStyle(item.isDirectory ? Color.accentColor : .secondary)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.isParent ? "上一级" : item.name)
                        .font(.body)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !item.isDirectory {
                        Text(secondaryLine(for: item))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 0)

                if !item.isDirectory {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 16))
                        .foregroundStyle(.tertiary)
                } else if !item.isParent {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isTransferRunning && !item.isDirectory)
    }

    private func secondaryLine(for item: QDSKBrowseItem) -> String {
        var parts: [String] = [QDSKFormat.bytes(item.size)]
        if let date = item.modifiedDate {
            parts.append(QDSKFormat.date(date))
        }
        return parts.joined(separator: " · ")
    }

    private func downloadedRow(_ url: URL) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.fill")
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(url.lastPathComponent)
                    .font(.body)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(QDSKFormat.bytes(QDSKFileSession.fileSize(at: url)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button {
                shareItem = SharePayload(url: url)
                showShareSheet = true
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 16))
            }
            .buttonStyle(.borderless)
        }
    }

    private func transferCard(_ transfer: QDSKTransfer) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: transfer.direction.symbolName)
                    .font(.system(size: 16))
                    .foregroundStyle(transferColor(transfer))
                Text(transfer.name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                Text(transfer.state.label)
                    .font(.caption)
                    .foregroundStyle(transferColor(transfer))
            }

            if !transfer.isTerminal || transfer.state == .completed {
                ProgressView(value: transfer.fraction)
                    .tint(transferColor(transfer))
                HStack {
                    Text("\(QDSKFormat.bytes(transfer.doneBytes)) / "
                         + "\(QDSKFormat.bytes(transfer.totalBytes))")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(Int(transfer.fraction * 100))%")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            if let failure = transfer.failureText {
                Text(failure)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if transfer.isTerminal {
                Button {
                    session.dismissFinishedTransfer()
                } label: {
                    Text("收起")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 2)
    }

    private func transferColor(_ transfer: QDSKTransfer) -> Color {
        switch transfer.state {
        case .completed: return .green
        case .cancelled: return .secondary
        case .failed: return .red
        case .preparing, .running, .finishing: return .accentColor
        }
    }

    private var isTransferRunning: Bool {
        guard let transfer = session.transfer else { return false }
        return !transfer.isTerminal
    }

    private var statusKind: PanelStatusLine.Kind {
        if session.statusIsError { return .failure }
        if isTransferRunning || session.isLoadingList { return .working }
        return .success
    }

    // MARK: Actions

    private func startDownload(_ item: QDSKBrowseItem) {
        guard let directory = QDSKFileSession.downloadDirectory() else {
            return
        }
        session.download(item, to: directory)
    }

    /// `.fileImporter` hands back a security-scoped URL that is only valid
    /// inside the scope. Both calls are required, and the copy into the staging
    /// directory has to happen **before** the scope is released — see
    /// `uploadStagingDirectory()` for why the transfer cannot just keep the
    /// original URL.
    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            session.reportImportFailure(error.localizedDescription)
        case .success(let urls):
            guard let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            guard scoped else {
                session.reportImportFailure(
                    "系统没有把这个文件的访问权限交给本 App，换一个位置再试。")
                return
            }
            guard let staged = QDSKFileSession.stageImportedFile(from: url) else {
                session.reportImportFailure(
                    "没能把这个文件复制进 App 的沙盒，可能空间不足。")
                return
            }
            session.upload(localURL: staged,
                           destinationDirectory: session.currentPath)
        }
    }
}

// MARK: - Small models

/// Wrapper so `.sheet(item:)`-style presentation has an identity. `URL` is
/// already `Identifiable`-ish but not conforming, and conforming it globally
/// would be rude to the rest of the app.
private struct SharePayload: Identifiable {
    let url: URL
    var id: String { return url.absoluteString }
}

/// `UIActivityViewController` as a SwiftUI sheet.
///
/// Still the right tool on iOS 17: `ShareLink` exists, but it needs a concrete
/// value at build time and cannot be triggered from a state change as cleanly
/// as this. Both are fine; this one keeps the sheet presentation consistent
/// with the rest of the panel.
struct ActivityView: UIViewControllerRepresentable {

    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        return UIActivityViewController(activityItems: items,
                                        applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController,
                                context: Context) {
        // Nothing to update: the controller is built once per presentation.
    }
}

// MARK: - State label

extension QDSKTransfer.State {
    var label: String {
        switch self {
        case .preparing: return "准备中"
        case .running: return "传输中"
        case .finishing: return "收尾"
        case .completed: return "完成"
        case .cancelled: return "已取消"
        case .failed: return "失败"
        }
    }
}

// MARK: - Previews

#if DEBUG
struct FileTransferPanel_Previews: PreviewProvider {

    static var previews: some View {
        Group {
            FileTransferPanel(channel: UnavailableChannel())
                .previewDisplayName("VNC 兼容模式")

            FileTransferPanel(channel: UnavailableChannel(
                reason: .capabilityNotGranted(.file),
                mode: .native))
                .previewDisplayName("未开启文件权限")
        }
    }
}
#endif
