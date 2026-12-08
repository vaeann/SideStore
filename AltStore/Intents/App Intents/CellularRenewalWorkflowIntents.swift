//
//  CellularRenewalWorkflowIntents.swift
//  AltStore
//
//  蜂窝续签工作流接口：让快捷指令当工头，SideStore 只递纸条汇报。
//  形状照 SideKite 的四个工作流接口（查网络 / 开始 / 下一步 / 结束）。
//
//  阶段 2 已接真管线：会话与状态机由 CellularWorkflowCoordinator 驱动
//  （会话落盘、Begin 点火真续签、管线在开关点挂起等确认）。
//  四个 intent 的签名、系统名与显示名与阶段 1 完全一致，
//  Ann 已搭好的快捷指令继续可用。
//

import AppIntents
import Foundation

// MARK: - Step 实体（递给快捷指令的纸条）

@available(iOS 17.0, tvOS 17.0, *)
struct CellularRenewalWorkflowStep: AppEntity
{
    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        return "蜂窝续签步骤"
    }

    static var defaultQuery = CellularRenewalWorkflowStepQuery()

    // 接续标识同时就是实体的 id：快捷指令靠它把同一次会话串起来。
    var id: String { self.continuation }

    @Property(title: "接续标识")
    var continuation: String

    @Property(title: "开启蜂窝")
    var cellularEnabled: Bool

    @Property(title: "已结束")
    var finished: Bool

    var displayRepresentation: DisplayRepresentation {
        return DisplayRepresentation(title: "蜂窝续签步骤")
    }

    init(continuation: String, cellularEnabled: Bool, finished: Bool)
    {
        self.continuation = continuation
        self.cellularEnabled = cellularEnabled
        self.finished = finished
    }
}

@available(iOS 17.0, tvOS 17.0, *)
struct CellularRenewalWorkflowStepQuery: EntityQuery
{
    func entities(for identifiers: [CellularRenewalWorkflowStep.ID]) async throws -> [CellularRenewalWorkflowStep]
    {
        return identifiers.compactMap { CellularWorkflowCoordinator.shared.step(forContinuation: $0) }
    }

    func suggestedEntities() async throws -> [CellularRenewalWorkflowStep]
    {
        return []
    }
}

// MARK: - 与 LC 转发的交接（共享容器里的两张小条子）
//
// 二合一形态下，快捷指令点的是 LC 名下的代理口，LC 再经 XPC 让
// LiveProcess 里的 SS guest 跑这四个真口。私有 Link 框架触发 intent
// 时带不了参数（parameters 写死为空）、也带不回结构化结果，所以
// 入场券和纸条改走共享容器（与会话存档同一个 altstoreSharedDirectory）：
//
// - 待执行入场券 CellularWorkflowPendingRequest.json：调用方（LC 的
//   XPC 宿主端 / 在进程内调用方）在触发前写下 {continuation, nonce}，
//   intent 在 perform() 开头取走（读完即删），Continue / Finish 用它
//   里的 continuation 覆盖 @Parameter（经 Link 触发时参数是空的）。
// - 结果纸条 CellularWorkflowLastResult.json：intent 在 perform()
//   结尾写下本次结果 {nonce, kind, 三个纸条字段, boolValue}，
//   调用方按 nonce 核对后读回组装返回值。
//
// 独立版 SS 被系统直接调用时没人写待执行入场券，取到 nil 就照旧用
// @Parameter；结果纸条照常写，只是没人读，无副作用。

enum CellularWorkflowHandoff
{
    struct PendingRequest: Codable
    {
        var continuation: String
        var nonce: String
    }

    struct ResultNote: Codable
    {
        var nonce: String?
        var kind: String
        var continuation: String
        var cellularEnabled: Bool
        var finished: Bool
        var boolValue: Bool
        // 刷新全部（工作流版）专用：成功数与失败原因。旧纸条没有
        // 这两个字段也能解（可选），四个老口不写它们。
        var refreshedCount: Int?
        var errorMessage: String?
        // 静默续签（LC 自动续签）专用：本轮结局状态
        // （notNeeded / skippedNoJumps / refreshed / failed）、
        // 失败数、以及按「续签通知」偏好算好的宿主浮动条放行位。
        // 手动路不写（nil），旧纸条照常可解。
        var state: String?
        var failedCount: Int?
        var noticeAllowed: Bool?
        // 最近到期日（1970 起秒数）：宿主据此算下次到期窗口，
        // 没到时间就不喊客体检查，省电。名单为空时不写。
        var nearestExpiration: Double?
    }

    private static var pendingRequestURL: URL? {
        return FileManager.default.altstoreSharedDirectory?.appendingPathComponent("CellularWorkflowPendingRequest.json")
    }

    private static var resultNoteURL: URL? {
        return FileManager.default.altstoreSharedDirectory?.appendingPathComponent("CellularWorkflowLastResult.json")
    }

    /// 取走待执行入场券（读完即删，保证一张券只用一次）。
    static func takePendingRequest() -> PendingRequest?
    {
        guard let url = self.pendingRequestURL,
              let data = try? Data(contentsOf: url) else { return nil }

        try? FileManager.default.removeItem(at: url)
        return try? JSONDecoder().decode(PendingRequest.self, from: data)
    }

    static func writeResultNote(_ note: ResultNote)
    {
        guard let url = self.resultNoteURL,
              let data = try? JSONEncoder().encode(note) else { return }

        try? data.write(to: url, options: [.atomic])
        debugLog("[CellularWorkflow] Wrote result note (kind=\(note.kind), continuation=\(note.continuation), cellularEnabled=\(note.cellularEnabled), finished=\(note.finished), boolValue=\(note.boolValue))")
    }
}

// MARK: - LC 宿主语境护栏
//
// 四个 perform 开头先判语境：
// - SS 在岗（独立版、二合一 guest/接管）→ 走原有本地执行，一行不变；
// - LC 宿主语境（SS 没在岗）→ 绝不在宿主里跑协调器/管线，直接按
//   LC 代理口的同口径兜底：检查回 false、开始抛错、下一步回保底
//   纸条、结束回 false，绝不让指令断在半路把蜂窝数据忘在关着。
//
// 背景：二合一冷投递修复（甲-2）已放弃并删码——LC 宿主不再预装本
// 框架，当年的转发桥也已删除，宿主语境在现行包里实际已不可达；
// 这道判定留作防御，万一将来宿主进程里再出现本框架的副本，四个
// perform 仍只会走兜底、不会误跑管线。
//
// 语境信号用 LC 自己的 NSUserDefaults.isSideStore（LC 主二进制给
// NSUserDefaults 加的类目）：它只在二合一里存在，且恰好在 SS 被当作
// guest 拉起（接管或 LiveProcess）时为真、纯宿主时为假。独立版里
// 这个类目根本不存在 → 判定恒为「非宿主语境」，护栏永不触发、行为
// 零变化。本文件不能在编译期引用 LC 的任何东西（独立版没有），所
// 以全程动态查找；判定每次 perform 都现算（同一进程会从宿主转入
// 接管，语境会变）。

@available(iOS 17.0, tvOS 17.0, *)
enum CellularWorkflowHostForwarding
{
    /// 当前进程是不是「LC 宿主、SS 没在岗」。
    static var isLiveContainerHostContext: Bool
    {
        let selector = NSSelectorFromString("isSideStore")
        guard UserDefaults.responds(to: selector) else
        {
            // 类目不存在 = 独立版（或任何没有 LC 的环境）：不是宿主语境。
            return false
        }

        typealias IsSideStoreIMP = @convention(c) (AnyObject, Selector) -> Bool
        let implementation = UserDefaults.method(for: selector)
        let isSideStore = unsafeBitCast(implementation, to: IsSideStoreIMP.self)
        return !isSideStore(UserDefaults.self, selector)
    }
}

// MARK: - 四个汇报口

@available(iOS 17.0, tvOS 17.0, *)
struct RequiresCellularRenewalWorkflowIntent: AppIntent
{
    static var title: LocalizedStringResource = "检查续签网络"
    static var description = IntentDescription("检查当前是否需要走蜂窝续签：蜂窝续签已启用且当前没有 Wi-Fi 时返回真。")
    static var openAppWhenRun = false

    init() {}

    func perform() async throws -> some IntentResult & ReturnsValue<Bool>
    {
        // 宿主语境护栏：直接回 false，与 LC 代理口同口径（让指令走
        // Wi-Fi 分支，不碰蜂窝开关）。判定必须赶在取入场券之前——
        // 入场券文件在宿主进程里可能读到真共享目录，宿主路径绝不碰
        // 交接文件。
        if CellularWorkflowHostForwarding.isLiveContainerHostContext
        {
            debugLog("[CellularWorkflow] Requires in LC host context, reporting false")
            return .result(value: false)
        }

        // 判断口径同 isCellularMode（已支持 && 已启用 && 没有 Wi-Fi），
        // 但先等首份网络路径送达再定案，免得冷进程误判（见
        // CellularRefreshManager.requiresCellularRenewal）。
        let pending = CellularWorkflowHandoff.takePendingRequest()
        let requires = await CellularRefreshManager.shared.requiresCellularRenewal()
        debugLog("[CellularWorkflow] Requires: \(requires)")
        CellularWorkflowHandoff.writeResultNote(.init(nonce: pending?.nonce, kind: "requires", continuation: "", cellularEnabled: false, finished: false, boolValue: requires))
        return .result(value: requires)
    }
}

@available(iOS 17.0, tvOS 17.0, *)
struct BeginCellularRenewalWorkflowIntent: AppIntent
{
    static var title: LocalizedStringResource = "开始蜂窝续签"
    static var description = IntentDescription("开始一次蜂窝续签工作流，返回第一张步骤纸条。")
    static var openAppWhenRun = false

    init() {}

    func perform() async throws -> some IntentResult & ReturnsValue<CellularRenewalWorkflowStep>
    {
        // 宿主语境护栏：直接抛错，与 LC 代理口同口径——此时会话还没
        // 建、蜂窝还没动，指令停下来是安全的。
        if CellularWorkflowHostForwarding.isLiveContainerHostContext
        {
            throw NSError(domain: "CellularWorkflow", code: 1, userInfo: [NSLocalizedDescriptionKey: "SideStore 未在运行，无法开始蜂窝续签。请先打开一次 SideStore 再运行此快捷指令。"])
        }

        // 协调员建会话并以 detached 任务点火真续签管线，随即返回纸条，
        // 绝不在此等待管线干完。已有未结束会话时返回现有会话，不重复点火。
        let pending = CellularWorkflowHandoff.takePendingRequest()
        let step = CellularWorkflowCoordinator.shared.begin()
        CellularWorkflowHandoff.writeResultNote(.init(nonce: pending?.nonce, kind: "begin", continuation: step.continuation, cellularEnabled: step.cellularEnabled, finished: step.finished, boolValue: false))
        return .result(value: step)
    }
}

@available(iOS 17.0, tvOS 17.0, *)
struct ContinueCellularRenewalWorkflowIntent: AppIntent
{
    static var title: LocalizedStringResource = "下一步蜂窝续签"
    static var description = IntentDescription("把接续标识传回，取下一张步骤纸条：蜂窝该开还是该关、是否已结束。调用它表示你已按上一张纸条设定完蜂窝数据。")
    static var openAppWhenRun = false

    @Parameter(title: "接续标识")
    var continuation: String

    static var parameterSummary: some ParameterSummary {
        Summary("下一步蜂窝续签 \(\.$continuation)")
    }

    init() {}

    init(continuation: String)
    {
        self.continuation = continuation
    }

    func perform() async throws -> some IntentResult & ReturnsValue<CellularRenewalWorkflowStep>
    {
        // 宿主语境护栏：直接回保底纸条（蜂窝开、未结束）、绝不抛错，
        // 与 LC 代理口同口径——指令循环中途一抛错，后面的无条件开
        // 数据收尾整段不跑，数据可能被忘在关着。宿主进程里没有纸条
        // 缓存可读（那是 LC 代理口一侧的存档），直接用保底纸条。
        if CellularWorkflowHostForwarding.isLiveContainerHostContext
        {
            debugLog("[CellularWorkflow] Continue in LC host context, degrading to default step")
            return .result(value: CellularRenewalWorkflowStep(continuation: self.continuation, cellularEnabled: true, finished: false))
        }

        // 协调员先确认掉正挂起的开关请求（放行管线），再短轮询等管线
        // 到达下一个开关点或结束，返回新纸条。
        // 经 LC 转发触发时 @Parameter 是空的，优先用待执行入场券里的
        // continuation；独立版被系统直接调用时入场券不存在，用 @Parameter。
        let pending = CellularWorkflowHandoff.takePendingRequest()
        let effectiveContinuation = (pending?.continuation.isEmpty == false) ? pending!.continuation : self.continuation
        let step = await CellularWorkflowCoordinator.shared.continueSession(continuation: effectiveContinuation)
        CellularWorkflowHandoff.writeResultNote(.init(nonce: pending?.nonce, kind: "continue", continuation: step.continuation, cellularEnabled: step.cellularEnabled, finished: step.finished, boolValue: false))
        return .result(value: step)
    }
}

@available(iOS 17.0, tvOS 17.0, *)
struct FinishCellularRenewalWorkflowIntent: AppIntent
{
    static var title: LocalizedStringResource = "结束蜂窝续签"
    static var description = IntentDescription("结束一次蜂窝续签工作流并清理会话。无论成功失败，快捷指令都应先无条件打开蜂窝数据再调用它。")
    static var openAppWhenRun = false

    @Parameter(title: "接续标识")
    var continuation: String

    static var parameterSummary: some ParameterSummary {
        Summary("结束蜂窝续签 \(\.$continuation)")
    }

    init() {}

    init(continuation: String)
    {
        self.continuation = continuation
    }

    func perform() async throws -> some IntentResult & ReturnsValue<Bool>
    {
        // 宿主语境护栏：直接回 false（未确认结束、会话保留），与 LC
        // 代理口同口径，绝不抛错打断指令的无条件开蜂窝收尾。
        if CellularWorkflowHostForwarding.isLiveContainerHostContext
        {
            debugLog("[CellularWorkflow] Finish in LC host context, reporting false")
            return .result(value: false)
        }

        // 收尾确认：会话已结束才清理存档并返回 true；
        // 管线还在跑时不强杀，返回 false 并保留会话。
        // continuation 的取值规则与「下一步」相同（入场券优先）。
        let pending = CellularWorkflowHandoff.takePendingRequest()
        let effectiveContinuation = (pending?.continuation.isEmpty == false) ? pending!.continuation : self.continuation
        let finished = CellularWorkflowCoordinator.shared.finishSession(continuation: effectiveContinuation)
        CellularWorkflowHandoff.writeResultNote(.init(nonce: pending?.nonce, kind: "finish", continuation: effectiveContinuation, cellularEnabled: true, finished: finished, boolValue: finished))
        return .result(value: finished)
    }
}

// MARK: - 开始Wi-Fi续签
//
// Ann 2026-12-05 拍板重写：上游「刷新所有应用」在二合一冷启动下
// 一直死（链条太长：代理口 → XPC 监听 → 拉客人 → 回连 → 下令 →
// 客人转交真口，多手交接、报错还看不见；已修对走错门、名单变空、
// 中间人三处仍死）。改走本文件四个工作流口同款的路：LC 代理口经
// 已验冷跑的转发通道把活儿递进 guest，guest 里直接在本进程跑完
// 整条刷新管线，结果经结果纸条 + 抛错回带——错误原文能回到快捷
// 指令，不再是泛化的「App 出现问题」。
//
// 与上游 RefreshAllAppsIntent 的分工：老口一行不动（独立版继续用
// 它）；本口是新增动作，两边共用（新代码不存在隔离问题，取名单
// 两边都用常驻 viewContext + 空编号过滤——老口在独立版上的一次
// 性上下文取法正是名单变空的病根，新口不重蹈）。
// 本口没有 27 秒转前台那套（那是老口在客人进程里多半失败的嫌疑
// 步）：管线跑多久就等多久，外层有 LC 转发通道的 120 秒看门狗
// 兜底；刷新操作创建不出来时明确抛错回传，绝不像老口那样忘了
// resume 让 perform 悬空。


/// 静默续签结果的 SS 界面浮动条（Ann 2026-12-08）：LC 应用
/// 列表有一份，SS 界面再加一份——用户在哪个界面就看哪个。
/// 结果出来时先存下待飘的一份并广播：SS 在前台就立刻飘，
/// 不在前台就留着，用户 5 分钟内打开 SS 时补飘最近一次。
/// 成功/失败受「续签通知」偏好管（noticeAllowed），跳过不
/// 受管但 1 小时最多一份，与 LC 侧口径一致。手动路 state
/// 为 nil，永不触发；独立版没有 LC 发起静默续签，同样永不
/// 触发，行为不变。
enum AutoRefreshPill
{
    static let notificationName = Notification.Name("vaeann.autoRefreshPill")

    private static let pendingKey = "vaeann.autoRefreshPillPending"
    private static let lastSkippedKey = "vaeann.autoRefreshPillLastSkipped"

    static func record(state: String?, refreshedCount: Int, failedCount: Int, noticeAllowed: Bool?)
    {
        guard let state else { return }

        let kind: String
        let message: String
        let persistent: Bool
        switch state
        {
        case "refreshed":
            guard noticeAllowed == true else { return }
            kind = "success"
            message = "✓ 静默续签完成，成功 \(refreshedCount) 个"
            persistent = false
        case "failed":
            guard noticeAllowed == true else { return }
            kind = "error"
            message = failedCount > 0 ? "✕ 静默续签未完成，失败 \(failedCount) 个" : "✕ 静默续签未完成"
            persistent = false
        case "skippedNoJumps":
            let now = Date().timeIntervalSince1970
            guard now - UserDefaults.standard.double(forKey: lastSkippedKey) >= 3600 else { return }
            UserDefaults.standard.set(now, forKey: lastSkippedKey)
            kind = "warning"
            message = "⚠ 静默续签已跳过：蜂窝下需开启静默"
            persistent = true
        default:
            return
        }

        UserDefaults.standard.set(["kind": kind, "message": message, "persistent": persistent,
                                   "timestamp": Date().timeIntervalSince1970, "shown": false],
                                  forKey: pendingKey)
        NotificationCenter.default.post(name: notificationName, object: nil)
    }

    /// 待飘的一份：5 分钟内、还没在 SS 界面飘过才返回。
    static func pendingPill() -> (kind: String, message: String, persistent: Bool)?
    {
        guard let pending = UserDefaults.standard.dictionary(forKey: pendingKey),
              let kind = pending["kind"] as? String,
              let message = pending["message"] as? String,
              let timestamp = pending["timestamp"] as? Double,
              pending["shown"] as? Bool != true,
              Date().timeIntervalSince1970 - timestamp <= 300
        else { return nil }
        return (kind, message, pending["persistent"] as? Bool ?? false)
    }

    static func markShown()
    {
        guard var pending = UserDefaults.standard.dictionary(forKey: pendingKey) else { return }
        pending["shown"] = true
        UserDefaults.standard.set(pending, forKey: pendingKey)
    }
}

@available(iOS 17.0, tvOS 17.0, *)
struct RefreshAllAppsWorkflowIntent: AppIntent
{
    static var title: LocalizedStringResource = "开始Wi-Fi续签"
    static var description = IntentDescription("Wi-Fi 下刷新你侧载的应用，防止它们过期。冷启动可用。")
    static var openAppWhenRun = false

    init() {}

    func perform() async throws -> some IntentResult & ReturnsValue<Int>
    {
        // 宿主语境护栏：与老口同口径抛错，让快捷指令显示中文说明。
        if CellularWorkflowHostForwarding.isLiveContainerHostContext
        {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "SideStore 未在运行，无法刷新应用。请先打开一次 SideStore 再运行此快捷指令。"])
        }

        let pending = CellularWorkflowHandoff.takePendingRequest()
        // 静默续签（LC 自动续签）标记：宿主在入场券 continuation 里
        // 写 "autoRefresh:<提前天数>"。手动路传空串，解析为 nil，
        // 行为与改前一字不变。自动路不抛管线失败——结局经结果纸条
        // 的 state 带回宿主（notNeeded / skippedNoJumps /
        // refreshed / failed），宿主据此记账与弹浮动条。
        let autoLeadDays = Self.autoRefreshLeadDays(fromContinuation: pending?.continuation)
        do
        {
            let outcome = try await Self.refreshAllApps(nonce: pending?.nonce, autoLeadDays: autoLeadDays)
            AutoRefreshPill.record(state: outcome.state, refreshedCount: outcome.refreshedCount, failedCount: outcome.failedCount, noticeAllowed: outcome.noticeAllowed)
            CellularWorkflowHandoff.writeResultNote(.init(nonce: pending?.nonce, kind: "refreshAll", continuation: "", cellularEnabled: false, finished: true, boolValue: outcome.state == nil || outcome.state == "refreshed", refreshedCount: outcome.refreshedCount, errorMessage: nil, state: outcome.state, failedCount: outcome.failedCount, noticeAllowed: outcome.noticeAllowed, nearestExpiration: outcome.nearestExpiration?.timeIntervalSince1970))
            return .result(value: outcome.refreshedCount)
        }
        catch
        {
            // 结果纸条记下失败，错误本身照常抛出：LC 转发侧靠抛错
            // 把原文带回宿主（纸条的 errorMessage 只作留痕）。
            // 自动路的管线失败已在 refreshAllApps 里转成 failed
            // 结局返回，能走到这里抛错的只有手动路与启动级失败。
            CellularWorkflowHandoff.writeResultNote(.init(nonce: pending?.nonce, kind: "refreshAll", continuation: "", cellularEnabled: false, finished: true, boolValue: false, refreshedCount: nil, errorMessage: error.localizedDescription))
            throw error
        }
    }

    /// 一次刷新全部的结局。手动路 state 为 nil、失败照旧抛错；
    /// 自动路 state 区分还不需要 / 跳过 / 已刷新 / 失败，失败
    /// 不抛错。noticeAllowed 是按「续签通知」偏好算好的宿主
    /// 浮动条放行位（系统通知在客体侧已按同一偏好把关）。
    private struct RefreshAllOutcome
    {
        var state: String?
        var refreshedCount: Int
        var failedCount: Int
        var noticeAllowed: Bool?
        var nearestExpiration: Date?
    }

    /// 解析静默续签标记：continuation 为 "autoRefresh" 或
    /// "autoRefresh:<提前天数>" 时返回提前天数（夹到 2–6，
    /// 缺省 3）；其余（手动空串、工作流接续标识）返回 nil。
    private static func autoRefreshLeadDays(fromContinuation continuation: String?) -> Int?
    {
        guard let continuation, continuation.hasPrefix("autoRefresh") else { return nil }
        let rest = continuation.dropFirst("autoRefresh".count)
        if rest.hasPrefix(":"), let days = Int(rest.dropFirst())
        {
            return min(max(days, 2), 6)
        }
        return 3
    }

    /// 在本进程直接跑完整刷新管线。手动路（autoLeadDays 为 nil）
    /// 口径与改前一致：任一应用失败即整体抛错、名单为空回 0 并发
    /// 空名单通知。自动路（静默续签）先看到期日：最近到期还在
    /// 提前天数之外回 notNeeded、会走开关数据回 skippedNoJumps，
    /// 两者都不跑管线、不发通知；真跑时失败转 failed 结局返回、
    /// 不抛错。收尾通知与蜂窝工作流同款，标题手动 Wi-Fi、自动
    /// 静默续签（Ann 2026-12-08）。
    private static func refreshAllApps(nonce: String?, autoLeadDays: Int?) async throws -> RefreshAllOutcome
    {
        try await DatabaseManager.shared.start()

        let context = DatabaseManager.shared.viewContext
        let (installedApps, nearestExpiration): ([InstalledApp], Date?) = await context.perform {
            let fetchedApps = InstalledApp.fetchAppsForRefreshingAll(in: context)
            var usableApps: [InstalledApp] = []
            usableApps.reserveCapacity(fetchedApps.count)
            for app in fetchedApps
            {
                if app.bundleIdentifier.isEmpty
                {
                }
                else
                {
                    usableApps.append(app)
                }
            }
            return (usableApps, usableApps.map(\.expirationDate).min())
        }

        if let autoLeadDays
        {
            // 静默续签两道闸：到期还早不刷，会开关数据不刷。
            // 名单为空归到还不需要（没有要续的），静默返回。
            guard let nearestExpiration else
            {
                return RefreshAllOutcome(state: "notNeeded", refreshedCount: 0, failedCount: 0, noticeAllowed: false, nearestExpiration: nil)
            }
            let threshold = Date().addingTimeInterval(TimeInterval(autoLeadDays) * 24 * 60 * 60)
            guard nearestExpiration <= threshold else
            {
                debugLog("[CellularWorkflow] Auto-refresh not needed: nearest expiration \(nearestExpiration) is beyond \(autoLeadDays)-day lead.")
                return RefreshAllOutcome(state: "notNeeded", refreshedCount: 0, failedCount: 0, noticeAllowed: false, nearestExpiration: nearestExpiration)
            }
            // 手动工作流会话进行中：本轮让路（busy），宿主静默
            // 重试、不弹跳过条——跳过条的文案是给静默没开的，
            // 套在这里会误导。
            if CellularWorkflowCoordinator.shared.hasActiveSession
            {
                debugLog("[CellularWorkflow] Auto-refresh deferred: a manual workflow session is active.")
                return RefreshAllOutcome(state: "busy", refreshedCount: 0, failedCount: 0, noticeAllowed: false, nearestExpiration: nearestExpiration)
            }
            if CellularRefreshManager.shared.wouldToggleCellularData
            {
                // 冷进程 Wi-Fi 快照可能还没送到、把 Wi-Fi 误判成
                // 蜂窝（与 requiresCellularRenewal 同病）：等最多
                // 2 秒复查，Wi-Fi 出现就不跳过。真纯蜂窝时这
                // 2 秒只是把跳过结论推迟，宿主侧无感。
                let settleDeadline = Date().addingTimeInterval(2)
                while CellularRefreshManager.shared.wouldToggleCellularData && Date() < settleDeadline
                {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
            }
            guard !CellularRefreshManager.shared.wouldToggleCellularData else
            {
                debugLog("[CellularWorkflow] Auto-refresh skipped: this round would toggle cellular data.")
                return RefreshAllOutcome(state: "skippedNoJumps", refreshedCount: 0, failedCount: 0, noticeAllowed: false, nearestExpiration: nearestExpiration)
            }
        }

        if installedApps.isEmpty
        {
            postEmptyCompletionNotice(nonce: nonce)
            return RefreshAllOutcome(state: nil, refreshedCount: 0, failedCount: 0, noticeAllowed: nil, nearestExpiration: nil)
        }

        // 持有操作到完成回调为止：操作 → 完成闭包 → box → 操作，
        // AppManager 在回调后释放闭包，环自然断开。
        final class OperationBox
        {
            var operation: BackgroundRefreshAppsOperation?
        }
        let box = OperationBox()

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RefreshAllOutcome, Error>) in
            let isAuto = autoLeadDays != nil
            let operation = try? AppManager.shared.backgroundRefresh(installedApps, presentsNotifications: false, refreshAttemptSource: .shortcut) { (result) in
                box.operation = nil
                var noticePosted = false
                do
                {
                    let results = try result.get()

                    // 汇总与蜂窝工作流、刷新记录共用一份口径
                    // （RefreshAttempt.summarize）：成功/失败数、
                    // 第一个失败原因（按 bundle ID 排序取，比原先
                    // 遍历字典抛第一个遇到的更稳定）、最早到期日。
                    let tally = RefreshAttempt.summarize(results: results)
                    postCompletionNotice(tally: tally, nonce: nonce, isAuto: isAuto)
                    noticePosted = true
                    let noticeAllowed = RenewalNotificationMode.current.allows(isFailure: tally.failedCount > 0)

                    // 返回/抛错口径：手动路与改前一致（全成功回
                    // 成功数、任一失败抛第一个失败原因）；自动路
                    // 失败转 failed 结局返回，不抛错。
                    if let firstError = tally.firstError
                    {
                        if isAuto
                        {
                            continuation.resume(returning: RefreshAllOutcome(state: "failed", refreshedCount: tally.succeededCount, failedCount: tally.failedCount, noticeAllowed: noticeAllowed, nearestExpiration: [tally.earliestExpirationDate, nearestExpiration].compactMap { $0 }.min()))
                        }
                        else
                        {
                            throw firstError
                        }
                    }
                    else
                    {
                        continuation.resume(returning: RefreshAllOutcome(state: isAuto ? "refreshed" : nil, refreshedCount: tally.succeededCount, failedCount: tally.failedCount, noticeAllowed: isAuto ? noticeAllowed : nil, nearestExpiration: tally.earliestExpirationDate))
                    }
                }
                catch OperationError.noInstalledApps
                {
                    if isAuto
                    {
                        continuation.resume(returning: RefreshAllOutcome(state: "notNeeded", refreshedCount: 0, failedCount: 0, noticeAllowed: false, nearestExpiration: nil))
                    }
                    else
                    {
                        postEmptyCompletionNotice(nonce: nonce)
                        continuation.resume(returning: RefreshAllOutcome(state: nil, refreshedCount: 0, failedCount: 0, noticeAllowed: nil, nearestExpiration: nil))
                    }
                }
                catch
                {
                    if !noticePosted
                    {
                        // result.get() 本身的失败（管线整体没跑成）：
                        // 与蜂窝 catch-all 同款发一条失败通知，再
                        // 照旧抛错。tally 抛出的第一个失败原因也
                        // 经过这个 catch，但它的通知已在上面发过，
                        // 靠标记跳过，不重复发。
                        CellularWorkflowCoordinator.postCompletionNotification(
                            title: isAuto ? "静默续签未全部完成" : "WiFi续签未全部完成",
                            body: "续签失败：\(CellularWorkflowCoordinator.truncatedReason(error.localizedDescription))",
                            identifier: Self.completionNoticeIdentifier(nonce: nonce),
                            isFailure: true)
                    }
                    if isAuto
                    {
                        continuation.resume(returning: RefreshAllOutcome(state: "failed", refreshedCount: 0, failedCount: 0, noticeAllowed: RenewalNotificationMode.current.allows(isFailure: true), nearestExpiration: nearestExpiration))
                    }
                    else
                    {
                        continuation.resume(throwing: error)
                    }
                }
            }

            guard let operation else
            {
                if isAuto
                {
                    CellularWorkflowCoordinator.postCompletionNotification(
                        title: "静默续签未全部完成",
                        body: "续签失败：刷新操作未能启动",
                        identifier: Self.completionNoticeIdentifier(nonce: nonce),
                        isFailure: true)
                    continuation.resume(returning: RefreshAllOutcome(state: "failed", refreshedCount: 0, failedCount: 0, noticeAllowed: RenewalNotificationMode.current.allows(isFailure: true), nearestExpiration: nearestExpiration))
                }
                else
                {
                    // 老口死在这里还忘了 resume（perform 悬空到超时）；
                    // 本口明确抛错，让失败第一时间带原文回去。
                    continuation.resume(throwing: NSError(domain: "SideStore", code: 2, userInfo: [NSLocalizedDescriptionKey: "刷新操作未能启动，请重试；若反复出现请把日志发给开发者。"]))
                }
                return
            }

            operation.ignoresServerNotFoundError = false
            box.operation = operation
        }
    }

    // MARK: - 收尾通知（与蜂窝工作流同款）

    private static func completionNoticeIdentifier(nonce: String?) -> String
    {
        "sidestore-wifi-refresh-completion.\(nonce ?? "shortcut")"
    }

    /// 按汇总发成败通知：文案组装与蜂窝工作流的
    /// pipelineDidFinish 一字对齐（成功带最早到期日、失败带
    /// 第一个原因），标题手动 Wi-Fi、自动静默续签。
    private static func postCompletionNotice(tally: (appResults: [RefreshAttempt.AppResult], succeededCount: Int, failedCount: Int, firstError: Error?, earliestExpirationDate: Date?), nonce: String?, isAuto: Bool)
    {
        let title: String
        var body: String
        if tally.failedCount == 0
        {
            title = isAuto ? "静默续签已完成" : "WiFi续签已完成"
            body = "成功 \(tally.succeededCount) 个"
            if let earliestExpiration = tally.earliestExpirationDate
            {
                body += "，新到期 \(CellularWorkflowCoordinator.expirationDateText(earliestExpiration))"
            }
        }
        else
        {
            title = isAuto ? "静默续签未全部完成" : "WiFi续签未全部完成"
            body = "成功 \(tally.succeededCount) 个，失败 \(tally.failedCount) 个"
            if let firstFailureReason = tally.firstError?.localizedDescription
            {
                body += "：\(CellularWorkflowCoordinator.truncatedReason(firstFailureReason))"
            }
        }
        CellularWorkflowCoordinator.postCompletionNotification(title: title, body: body,
                                                               identifier: completionNoticeIdentifier(nonce: nonce),
                                                               isFailure: tally.failedCount > 0)
    }

    /// 名单为空时的收尾通知，与蜂窝的空名单口径一致。
    private static func postEmptyCompletionNotice(nonce: String?)
    {
        CellularWorkflowCoordinator.postCompletionNotification(title: "WiFi续签已完成", body: "没有可刷新的应用",
                                                               identifier: completionNoticeIdentifier(nonce: nonce),
                                                               isFailure: false)
    }
}
