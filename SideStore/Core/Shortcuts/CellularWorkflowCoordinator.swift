//
//  CellularWorkflowCoordinator.swift
//  SideStore
//
//  蜂窝续签工作流协调员（阶段 2）：接真续签管线。
//
//  分工：快捷指令当工头，负责按纸条（CellularRenewalWorkflowStep）开关
//  蜂窝数据；协调员是应用侧的账房——建会话、点火真管线、把管线在开关点
//  的期望登记下来并挂起管线、等工头用「下一步」确认、把进展翻译成纸条。
//
//  会话状态落盘（App Group 容器的 CellularWorkflowSession.json），
//  进程被杀后重启能读回对账：若存档会话未结束、但本进程并没有管线在跑，
//  视为已中断，收尾成「已结束」让指令走无条件开蜂窝的兜底路径。
//

import CoreData
import Foundation
import UserNotifications

/// 落盘的会话状态。字段刻意保持简单类型，方便跨进程/跨版本读写。
struct CellularWorkflowSessionState: Codable
{
    /// 接续标识，会话的唯一 ID。
    var continuation: String
    /// 管线当前期望的蜂窝状态：true = 应该开着，false = 应该关着。
    var desiredCellularEnabled: Bool
    /// 是否正有管线挂起、等指令侧确认已按期望设定完蜂窝。
    var awaitingConfirmation: Bool
    /// 开关请求序号，每登记一次新请求 +1（防旧确认误放新请求）。
    var requestSequence: Int
    /// 已被「下一步」确认到的请求序号。
    var confirmedSequence: Int
    /// 已经通过纸条宣布给快捷指令的请求序号。协议关键：工头总是先按
    /// 上一张纸条设定蜂窝、再调「下一步」——所以某次请求只能在被宣布
    /// 之后的下一次「下一步」里被确认，绝不能在宣布它的同一次里确认。
    var announcedSequence: Int
    /// 管线是否已结束（成功、失败、取消都算结束）。
    var finished: Bool
    /// 结束时的结果摘要，如「成功 3 个，失败 1 个」或错误说明。
    var resultSummary: String?
    var createdAt: Date
    var updatedAt: Date
}

/// 管线在开关点等待确认的结果。
enum CellularWorkflowToggleOutcome
{
    /// 指令侧已确认按期望设定完蜂窝，可以继续。
    case confirmed
    /// 等待超时，调用方应回退到旧的打开链接办法。
    case timedOut
    /// 等待期间任务被取消。管理器的方法签名不是 throws（29 处调用点
    /// 都是无 try 的 await，不能改签名），取消以 outcome 形式返回，
    /// 调用方不得据此假装开关成功——管线自身的取消检查会把流程
    /// 带回 PipelineRunner 的收尾路径（那里还会再调一次开数据）。
    case cancelled
    /// 没有活动会话，调用方走原有逻辑。
    case noSession
}

/// 工作流会话正常收尾时要发的本地通知内容（标题+正文，均已拼好）。
private struct CellularWorkflowCompletionNotice
{
    var title: String
    var body: String
    /// Whether this notice reports a (partial or total)
    /// failure — the 续签通知 preference's failures-only
    /// mode keys on it. Success and empty-list notices
    /// are not failures.
    var isFailure: Bool
}

@available(iOS 17.0, tvOS 17.0, *)
final class CellularWorkflowCoordinator: @unchecked Sendable
{
    static let shared = CellularWorkflowCoordinator()

    /// 管线在开关点等待确认的上限。等不到就回退旧办法（打开链接喊
    /// TurnOffData / TurnOnData），绝不无限等——系统后台时间是硬顶。
    static let toggleConfirmationTimeout: TimeInterval = 180

    /// 「下一步」单次调用内，等待管线到达下一个开关点或结束的上限。
    /// 超时就回当前状态的纸条，指令循环会再来问。
    static let continuePollTimeout: TimeInterval = 25

    private let lock = NSLock()
    private var session: CellularWorkflowSessionState?
    private var didLoadSession = false
    /// 本进程是否有一条由 Begin 点火的管线在跑（不落盘，
    /// 进程重启后自然为 false，落盘会话据此判断是否成了孤儿）。
    private var pipelineRunningInThisProcess = false

    private init() {}

    // MARK: - 存档读写

    private var sessionFileURL: URL? {
        let directory = FileManager.default.altstoreSharedDirectory
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        return directory?.appendingPathComponent("CellularWorkflowSession.json")
    }

    /// 必须在 lock 内调用。
    private func loadSessionIfNeededLocked()
    {
        guard !self.didLoadSession else { return }
        self.didLoadSession = true

        guard let url = self.sessionFileURL,
              let data = try? Data(contentsOf: url) else { return }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let saved = try? decoder.decode(CellularWorkflowSessionState.self, from: data)
        {
            self.session = saved
            debugLog("[CellularWorkflow] Loaded persisted session \(saved.continuation) (finished=\(saved.finished), desired=\(saved.desiredCellularEnabled))")
        }
    }

    /// 必须在 lock 内调用。
    private func persistLocked()
    {
        guard let url = self.sessionFileURL else { return }

        guard let session = self.session else {
            try? FileManager.default.removeItem(at: url)
            return
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(session)
        {
            try? data.write(to: url, options: [.atomic])
        }
    }

    /// 必须在 lock 内调用。返回当前会话的快照副本。
    private func snapshotLocked() -> CellularWorkflowSessionState?
    {
        self.loadSessionIfNeededLocked()
        return self.session
    }

    private func makeStep(from state: CellularWorkflowSessionState) -> CellularRenewalWorkflowStep
    {
        return CellularRenewalWorkflowStep(continuation: state.continuation,
                                           cellularEnabled: state.desiredCellularEnabled,
                                           finished: state.finished)
    }

    // MARK: - 对 intent 的接口

    /// 是否有进行中的（未结束）会话。CellularRefreshManager 的工作流
    /// 分支靠它判断走不走新路；没有会话时一切行为与旧版完全一致。
    var hasActiveSession: Bool {
        return self.lock.withLock {
            guard let session = self.snapshotLocked() else { return false }
            return !session.finished
        }
    }

    /// 实体查询用：按接续标识取该会话当前的纸条形状。
    func step(forContinuation continuation: String) -> CellularRenewalWorkflowStep?
    {
        return self.lock.withLock {
            guard let session = self.snapshotLocked(), session.continuation == continuation else { return nil }
            return self.makeStep(from: session)
        }
    }

    /// Begin：建会话并点火真管线，立即返回首张纸条，绝不等管线干完。
    ///
    /// 重入规则：若已有未结束会话且本进程的管线还活着，返回现有会话的
    /// 纸条，不重复点火；若存档会话已成孤儿（进程被杀过、管线不在了），
    /// 先把它对账收尾为「已中断」，再开新会话。
    func begin() -> CellularRenewalWorkflowStep
    {
        let (step, continuationToStart): (CellularRenewalWorkflowStep, String?) = self.lock.withLock {
            if let existing = self.snapshotLocked(), !existing.finished
            {
                if self.pipelineRunningInThisProcess
                {
                    debugLog("[CellularWorkflow] Begin: resuming existing session \(existing.continuation), not starting pipeline again")
                    var resumed = existing
                    // 若已有开关请求正等宣布，这张恢复纸条就是它的宣布。
                    if resumed.awaitingConfirmation, resumed.requestSequence > resumed.announcedSequence
                    {
                        resumed.announcedSequence = resumed.requestSequence
                        resumed.updatedAt = Date()
                        self.session = resumed
                        self.persistLocked()
                    }
                    return (self.makeStep(from: resumed), nil)
                }
                else
                {
                    debugLog("[CellularWorkflow] Begin: previous session \(existing.continuation) was orphaned (process restarted), closing it as interrupted")
                    var orphaned = existing
                    orphaned.finished = true
                    orphaned.awaitingConfirmation = false
                    orphaned.desiredCellularEnabled = true
                    orphaned.resultSummary = "上次会话已中断（应用进程退出）"
                    orphaned.updatedAt = Date()
                    self.session = orphaned
                    self.persistLocked()
                }
            }

            let continuation = UUID().uuidString
            let now = Date()
            let session = CellularWorkflowSessionState(continuation: continuation,
                                                       desiredCellularEnabled: true,
                                                       awaitingConfirmation: false,
                                                       requestSequence: 0,
                                                       confirmedSequence: 0,
                                                       announcedSequence: 0,
                                                       finished: false,
                                                       resultSummary: nil,
                                                       createdAt: now,
                                                       updatedAt: now)
            self.session = session
            self.pipelineRunningInThisProcess = true
            self.persistLocked()
            debugLog("[CellularWorkflow] Begin: created session \(continuation), starting refresh pipeline")
            return (self.makeStep(from: session), continuation)
        }

        if let continuationToStart
        {
            self.startRefreshPipeline(continuation: continuationToStart)
        }

        return step
    }

    /// Continue：语义是「指令侧已按上一张纸条设定完蜂窝」。
    /// 先确认掉上一张已宣布纸条对应的开关请求（放行管线），再短轮询
    /// 等管线到达下一个开关点（宣布它）或结束，返回新纸条；管线还在
    /// 埋头干活就回当前状态的纸条，指令循环会再来问。会话不存在或
    /// 已成孤儿时返回「已结束」纸条，让指令走无条件开蜂窝收尾。
    func continueSession(continuation: String) async -> CellularRenewalWorkflowStep
    {
        // 第一步：确认上一张已宣布纸条的请求（若它还挂着）。
        // 本次调用稍后要宣布的新请求绝不能在本次里确认——
        // 工头还没按它设定过蜂窝。
        let sessionExists: Bool = self.lock.withLock {
            guard var session = self.snapshotLocked(),
                  session.continuation == continuation,
                  !session.finished else { return false }

            if session.awaitingConfirmation,
               session.requestSequence == session.announcedSequence,
               session.confirmedSequence < session.requestSequence
            {
                session.confirmedSequence = session.requestSequence
                session.awaitingConfirmation = false
                session.updatedAt = Date()
                self.session = session
                self.persistLocked()
                debugLog("[CellularWorkflow] Continue: confirmed toggle request #\(session.requestSequence) (desired=\(session.desiredCellularEnabled)) for session \(continuation)")
            }
            return true
        }

        guard sessionExists else {
            debugLog("[CellularWorkflow] Continue: unknown or finished session \(continuation), reporting finished")
            return CellularRenewalWorkflowStep(continuation: continuation, cellularEnabled: true, finished: true)
        }

        // 孤儿会话：管线不在本进程（进程被杀过），对账为已中断。
        let isOrphaned: Bool = self.lock.withLock {
            guard let session = self.snapshotLocked(), session.continuation == continuation else { return true }
            return !session.finished && !self.pipelineRunningInThisProcess
        }
        if isOrphaned
        {
            self.lock.withLock {
                if var session = self.snapshotLocked(), session.continuation == continuation, !session.finished
                {
                    session.finished = true
                    session.awaitingConfirmation = false
                    session.desiredCellularEnabled = true
                    session.resultSummary = "会话已中断（应用进程退出）"
                    session.updatedAt = Date()
                    self.session = session
                    self.persistLocked()
                }
            }
            debugLog("[CellularWorkflow] Continue: session \(continuation) was orphaned, reporting finished")
            return CellularRenewalWorkflowStep(continuation: continuation, cellularEnabled: true, finished: true)
        }

        // 短轮询：等新开关请求出现（宣布它）或管线结束。
        let deadline = Date().addingTimeInterval(Self.continuePollTimeout)
        while Date() < deadline
        {
            let announced: CellularWorkflowSessionState? = self.lock.withLock {
                guard var current = self.snapshotLocked(), current.continuation == continuation else { return nil }
                if !current.finished,
                   current.awaitingConfirmation,
                   current.requestSequence > current.announcedSequence
                {
                    current.announcedSequence = current.requestSequence
                    current.updatedAt = Date()
                    self.session = current
                    self.persistLocked()
                    debugLog("[CellularWorkflow] Continue: announcing toggle request #\(current.requestSequence) (desired=\(current.desiredCellularEnabled)) for session \(continuation)")
                }
                return current
            }
            guard let current = announced else {
                return CellularRenewalWorkflowStep(continuation: continuation, cellularEnabled: true, finished: true)
            }
            if current.finished
            {
                debugLog("[CellularWorkflow] Continue: session \(continuation) finished (\(current.resultSummary ?? "无摘要"))")
                return self.makeStep(from: current)
            }
            if current.awaitingConfirmation, current.requestSequence <= current.announcedSequence
            {
                // 新请求已被本次轮询宣布，纸条交给工头，它设定完后
                // 下一次 Continue 才会确认这条请求。
                return self.makeStep(from: current)
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }

        // 轮询超时：管线还在干活，回当前状态，指令会再来问。
        let current: CellularWorkflowSessionState? = self.lock.withLock { self.snapshotLocked() }
        guard let current, current.continuation == continuation else {
            return CellularRenewalWorkflowStep(continuation: continuation, cellularEnabled: true, finished: true)
        }
        debugLog("[CellularWorkflow] Continue: poll timed out for session \(continuation), returning current state (desired=\(current.desiredCellularEnabled), finished=\(current.finished))")
        return self.makeStep(from: current)
    }

    /// Finish：收尾确认。会话已结束 → 清掉存档、返回 true；
    /// 管线还在跑 → 不强杀、保留会话、返回 false；会话不存在 → false。
    @discardableResult
    func finishSession(continuation: String) -> Bool
    {
        return self.lock.withLock {
            guard let session = self.snapshotLocked(), session.continuation == continuation else {
                debugLog("[CellularWorkflow] Finish: unknown session \(continuation)")
                return false
            }

            guard session.finished else {
                debugLog("[CellularWorkflow] Finish: session \(continuation) still running, keeping session")
                return false
            }

            debugLog("[CellularWorkflow] Finish: session \(continuation) confirmed finished (\(session.resultSummary ?? "无摘要")), clearing archive")
            self.session = nil
            self.persistLocked()
            return true
        }
    }

    // MARK: - 对管线（CellularRefreshManager）的接口

    /// 管线在开关点调用：登记期望状态并挂起，直到 Continue 确认、
    /// 超时或任务被取消。轮询检查，取消靠 Task.sleep 自然感知。
    func requestToggleAndWait(desired: Bool) async -> CellularWorkflowToggleOutcome
    {
        let request: (continuation: String, sequence: Int)? = self.lock.withLock {
            guard var session = self.snapshotLocked(), !session.finished else { return nil }
            session.desiredCellularEnabled = desired
            session.requestSequence += 1
            session.awaitingConfirmation = true
            session.updatedAt = Date()
            self.session = session
            self.persistLocked()
            return (session.continuation, session.requestSequence)
        }

        guard let request else { return .noSession }

        debugLog("[CellularWorkflow] Toggle requested #\(request.sequence): desiredCellularEnabled=\(desired), pipeline suspending until confirmation (timeout \(Self.toggleConfirmationTimeout)s)")

        let deadline = Date().addingTimeInterval(Self.toggleConfirmationTimeout)
        while Date() < deadline
        {
            do
            {
                try await Task.sleep(nanoseconds: 200_000_000)
            }
            catch
            {
                // 被取消：撤销本次挂起登记，立即返回，不假装成功。
                self.lock.withLock {
                    if var session = self.snapshotLocked(),
                       session.continuation == request.continuation,
                       session.requestSequence == request.sequence
                    {
                        session.awaitingConfirmation = false
                        session.updatedAt = Date()
                        self.session = session
                        self.persistLocked()
                    }
                }
                debugLog("[CellularWorkflow] Toggle wait #\(request.sequence) cancelled")
                return .cancelled
            }

            let state: (confirmed: Bool, gone: Bool) = self.lock.withLock {
                guard let session = self.snapshotLocked(), session.continuation == request.continuation else { return (false, true) }
                if session.finished { return (true, false) }
                return (session.confirmedSequence >= request.sequence, false)
            }
            if state.gone
            {
                debugLog("[CellularWorkflow] Toggle wait #\(request.sequence): session gone, letting pipeline proceed")
                return .confirmed
            }
            if state.confirmed
            {
                debugLog("[CellularWorkflow] Toggle request #\(request.sequence) confirmed, pipeline resuming")
                return .confirmed
            }
        }

        // 超时：撤下挂起标记，免得迟到的确认误放已经回退旧办法的管线。
        self.lock.withLock {
            if var session = self.snapshotLocked(),
               session.continuation == request.continuation,
               session.requestSequence == request.sequence
            {
                session.awaitingConfirmation = false
                session.updatedAt = Date()
                self.session = session
                self.persistLocked()
            }
        }
        debugLog("[CellularWorkflow] Toggle request #\(request.sequence) timed out waiting for confirmation")
        return .timedOut
    }

    // MARK: - 管线点火与收尾

    /// 照 RefreshAllAppsIntent 的路径点火：detached 任务里启动
    /// backgroundRefresh，立即返回不等完；完成回调里给会话写结束与摘要。
    private func startRefreshPipeline(continuation: String)
    {
        Task.detached { [weak self] in
            do
            {
                try await DatabaseManager.shared.start()

                // 取名单必须用常驻的主上下文（viewContext），不能用
                // 一次性的 newBackgroundContext()：旧写法取完名单递给
                // 管线后，那个临时上下文随即失活，管线在自己的上下文
                // 里再读那条记录时 bundleIdentifier 读成空串，管线对
                // "" 死在证书核对那一步（326 二合一真机日志同轮实证：
                // 本处选取日志打印 usable ["com.kdt.livecontainer"]，
                // 一秒后管线打印 refresh() called for apps: [""]）。
                // viewContext 与应用内「刷新全部」
                // （MyAppsViewController.refreshAllApps）同一口径，随
                // 进程常驻，管线全程读它取到的记录都有效。取名单与
                // 过滤都在 context.perform 里做完再交出去。
                let context = DatabaseManager.shared.viewContext
                let installedApps: [InstalledApp] = await context.perform {
                    let fetchedApps = InstalledApp.fetchAppsForRefreshingAll(in: context)

                    // 工作流路径自己的选应用过滤（只这一条路，共用的
                    // fetchAppsForRefreshingAll 与应用内「刷新全部」不动）：
                    // 编号为空的残缺记录进管线必死在证书核对那一步——325
                    // 二合一真机日志实锤，Begin 点火的管线捞到一条
                    // bundleIdentifier 为 "" 的记录，VerifyCertificate 对
                    // ''（installedAppSerial 为 nil）失败，管线死在开关点
                    // 之前，整批陪葬。这类记录在任何路径上都不可能续签
                    // 成功，跳过并逐条留痕，剩下的照常点火；全是残缺记录
                    // 时不点火，会话直接以「没有可刷新的应用」收尾。
                    var usableApps: [InstalledApp] = []
                    usableApps.reserveCapacity(fetchedApps.count)
                    for app in fetchedApps
                    {
                        if app.bundleIdentifier.isEmpty
                        {
                            debugLog("[CellularWorkflow] Skipping defective installed app record with empty bundleIdentifier (objectID: \(app.objectID.uriRepresentation().absoluteString), name: '\(app.name)', isActive: \(app.isActive))")
                        }
                        else
                        {
                            usableApps.append(app)
                        }
                    }
                    debugLog("[CellularWorkflow] Pipeline app selection for session \(continuation): fetched \(fetchedApps.count), usable \(usableApps.count) (\(usableApps.map { $0.bundleIdentifier }))")
                    return usableApps
                }

                guard !installedApps.isEmpty else
                {
                    debugLog("[CellularWorkflow] Pipeline not started for session \(continuation): no usable apps after filtering")
                    self?.saveRefreshAttemptRecord(identifier: continuation,
                                                   isSuccess: true,
                                                   errorDescription: nil,
                                                   successCount: 0,
                                                   failureCount: 0,
                                                   earliestExpirationDate: nil,
                                                   appResults: [])
                    self?.markFinished(continuation: continuation,
                                       summary: "没有可刷新的应用",
                                       notice: CellularWorkflowCompletionNotice(title: "蜂窝续签完成", body: "没有可刷新的应用", isFailure: false))
                    return
                }

                let operation = try AppManager.shared.backgroundRefresh(installedApps, presentsNotifications: false, refreshAttemptSource: .workflow) { result in
                    self?.pipelineDidFinish(continuation: continuation, result: result)
                }
                _ = operation
                debugLog("[CellularWorkflow] Pipeline started for session \(continuation) (\(installedApps.count) app(s))")
            }
            catch
            {
                debugLog("[CellularWorkflow] Pipeline failed to start for session \(continuation): \(error.localizedDescription)")
                self?.saveRefreshAttemptRecord(identifier: continuation,
                                               isSuccess: false,
                                               errorDescription: error.localizedDescription,
                                               successCount: 0,
                                               failureCount: 0,
                                               earliestExpirationDate: nil,
                                               appResults: [])
                self?.markFinished(continuation: continuation,
                                   summary: "续签启动失败：\(error.localizedDescription)",
                                   notice: CellularWorkflowCompletionNotice(title: "蜂窝续签未全部完成", body: "续签启动失败：\(Self.truncatedReason(error.localizedDescription))", isFailure: true))
            }
        }
    }

    private func pipelineDidFinish(continuation: String, result: Result<[String: Result<InstalledApp, Error>], Error>)
    {
        do
        {
            let results = try result.get()

            // 汇总口径与刷新记录共用一份（RefreshAttempt.summarize）：
            // 按 bundle ID 排序遍历让「第一个失败原因」每次取到同一条；
            // 新到期日取成功应用里最早的那个——最先到期的才是用户
            // 真正要盯的期限；对象在它自己的 context 里读。
            let tally = RefreshAttempt.summarize(results: results)
            let succeeded = tally.succeededCount
            let failed = tally.failedCount
            let firstFailureReason = tally.firstError?.localizedDescription
            let earliestExpiration = tally.earliestExpirationDate

            let notice: CellularWorkflowCompletionNotice
            if failed == 0
            {
                var body = "成功 \(succeeded) 个"
                if let earliestExpiration
                {
                    body += "，新到期 \(Self.expirationDateText(earliestExpiration))"
                }
                notice = CellularWorkflowCompletionNotice(title: "蜂窝续签完成", body: body, isFailure: false)
            }
            else
            {
                var body = "成功 \(succeeded) 个，失败 \(failed) 个"
                if let firstFailureReason
                {
                    body += "：\(Self.truncatedReason(firstFailureReason))"
                }
                notice = CellularWorkflowCompletionNotice(title: "蜂窝续签未全部完成", body: body, isFailure: true)
            }
            self.saveRefreshAttemptRecord(identifier: continuation,
                                          isSuccess: failed == 0,
                                          errorDescription: firstFailureReason,
                                          successCount: succeeded,
                                          failureCount: failed,
                                          earliestExpirationDate: earliestExpiration,
                                          appResults: tally.appResults)
            self.markFinished(continuation: continuation, summary: "成功 \(succeeded) 个，失败 \(failed) 个", notice: notice)
        }
        catch OperationError.noInstalledApps
        {
            self.saveRefreshAttemptRecord(identifier: continuation,
                                          isSuccess: false,
                                          errorDescription: OperationError.noInstalledApps.localizedDescription,
                                          successCount: 0,
                                          failureCount: 0,
                                          earliestExpirationDate: nil,
                                          appResults: [])
            self.markFinished(continuation: continuation,
                              summary: "没有可刷新的应用",
                              notice: CellularWorkflowCompletionNotice(title: "蜂窝续签完成", body: "没有可刷新的应用", isFailure: false))
        }
        catch
        {
            self.saveRefreshAttemptRecord(identifier: continuation,
                                          isSuccess: false,
                                          errorDescription: error.localizedDescription,
                                          successCount: 0,
                                          failureCount: 0,
                                          earliestExpirationDate: nil,
                                          appResults: [])
            self.markFinished(continuation: continuation,
                              summary: "续签失败：\(error.localizedDescription)",
                              notice: CellularWorkflowCompletionNotice(title: "蜂窝续签未全部完成", body: "续签失败：\(Self.truncatedReason(error.localizedDescription))", isFailure: true))
        }
    }

    /// Ann's fork: 会话真正跑完时写一条刷新记录（方式=蜂窝续签
    /// （工作流）、来源=工作流），与成败通知同口径——只从管线收尾
    /// 的这几处调用；begin()/continueSession() 的孤儿对账收尾不写。
    /// 管线那侧的 BackgroundRefreshAppsOperation 对工作流来源会
    /// 跳过自己的记录，避免一轮跑出两条。
    private func saveRefreshAttemptRecord(identifier: String,
                                          isSuccess: Bool,
                                          errorDescription: String?,
                                          successCount: Int,
                                          failureCount: Int,
                                          earliestExpirationDate: Date?,
                                          appResults: [RefreshAttempt.AppResult])
    {
        let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        context.performAndWait {
            _ = RefreshAttempt(identifier: identifier,
                               isSuccess: isSuccess,
                               errorDescription: errorDescription,
                               successCount: successCount,
                               failureCount: failureCount,
                               mode: .cellularWorkflow,
                               source: .workflow,
                               earliestExpirationDate: earliestExpirationDate,
                               appResults: appResults,
                               context: context)
            do { try context.save() }
            catch { debugLog("[CellularWorkflow] Failed to save refresh attempt record for session \(identifier): \(error.localizedDescription)") }
        }
    }

    /// 会话收尾的唯一入口（管线真跑完才走这里）：写结束状态与摘要，
    /// 然后发成败通知。注意 begin()/continueSession() 里的孤儿对账
    /// 收尾不走这个方法——那种「进程被杀、上次会话已中断」的对账
    /// 不是用户主动跑完的一次续签，不发通知，免得用户收到莫名其妙
    /// 的提醒。
    private func markFinished(continuation: String, summary: String, notice: CellularWorkflowCompletionNotice?)
    {
        let didFinish: Bool = self.lock.withLock {
            self.pipelineRunningInThisProcess = false
            guard var session = self.snapshotLocked(), session.continuation == continuation, !session.finished else { return false }
            session.finished = true
            session.awaitingConfirmation = false
            // 结束时纸条上的期望状态一律是「开着」，与指令侧
            // 「结束前无条件开蜂窝」的收尾相配合。
            session.desiredCellularEnabled = true
            session.resultSummary = summary
            session.updatedAt = Date()
            self.session = session
            self.persistLocked()
            debugLog("[CellularWorkflow] Session \(continuation) finished: \(summary)")
            return true
        }

        // 状态落盘之后再发通知：只有本次调用真正把会话收尾的
        // 才发，重复收尾不会重复发。
        if didFinish, let notice
        {
            self.postCompletionNotification(continuation: continuation, notice: notice)
        }
    }

    // MARK: - 成败通知

    private static let completionNotificationIDPrefix = "sidestore-cellular-workflow-completion"

    /// 发一条立即呈现的本地通知（顶部横幅/锁屏/通知中心）。
    /// 授权请求由 AppDelegate 统一做，这里不新造授权逻辑：
    /// 先查授权状态，没授权就只打日志静默跳过，绝不让会话
    /// 收尾因为通知失败而报错。
    private func postCompletionNotification(continuation: String, notice: CellularWorkflowCompletionNotice)
    {
        Self.postCompletionNotification(title: notice.title, body: notice.body,
                                        identifier: "\(Self.completionNotificationIDPrefix).\(continuation)",
                                        isFailure: notice.isFailure)
    }

    /// 投递一份成败通知（标题/正文/标识由调用方组装好）。
    /// 开始Wi-Fi续签的收尾通知共用这条投递路（Ann 2026-12-05：
    /// Wi-Fi 成功也要弹和蜂窝同款的汇总通知），组装口径在它
    /// 那边与本类 pipelineDidFinish 对齐。
    static func postCompletionNotification(title: String, body: String, identifier: String, isFailure: Bool)
    {
        #if !os(tvOS)
        // The 续签通知 preference (Ann 2026-12-05): both
        // workflow branches post through here, so this
        // one check governs them all.
        guard RenewalNotificationMode.current.allows(isFailure: isFailure) else
        {
            debugLog("[CellularWorkflow] Completion notification suppressed by the renewal-notification preference (\(identifier))")
            return
        }

        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus
            {
            case .authorized, .provisional, .ephemeral:
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = body
                content.sound = .default

                let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
                center.add(request) { error in
                    if let error
                    {
                        debugLog("[CellularWorkflow] Failed to post completion notification (\(identifier)): \(error.localizedDescription)")
                    }
                }
            default:
                debugLog("[CellularWorkflow] Completion notification skipped (\(identifier)): notifications not authorized (status \(settings.authorizationStatus.rawValue))")
            }
        }
        #endif
    }

    /// 失败原因只取第一行并截到一句话的长度，通知正文不铺长文。
    /// （internal：开始Wi-Fi续签的收尾通知共用同一口径组装正文。）
    static func truncatedReason(_ text: String) -> String
    {
        let firstLine = text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? text
        let limit = 60
        guard firstLine.count > limit else { return firstLine }
        return String(firstLine.prefix(limit)) + "…"
    }

    /// （internal：开始Wi-Fi续签的收尾通知共用同一新到期日格式。）
    static func expirationDateText(_ date: Date) -> String
    {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日"
        return formatter.string(from: date)
    }
}
