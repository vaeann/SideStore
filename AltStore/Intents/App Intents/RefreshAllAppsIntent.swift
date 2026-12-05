//
//  RefreshAllAppsIntent.swift
//  AltStore
//
//  Created by Riley Testut on 8/18/23.
//  Copyright © 2023 Riley Testut. All rights reserved.
//

import AppIntents

// Shouldn't conform types we don't own to protocols we don't own, so make custom
// NSError subclass that conforms to CustomLocalizedStringResourceConvertible instead.
//
// Would prefer to just conform ALTLocalizedError to CustomLocalizedStringResourceConvertible,
// but that can't be done without raising minimum version for ALTLocalizedError to iOS 16 :/
@available(iOS 16, tvOS 16, *)
class IntentError: NSError, CustomLocalizedStringResourceConvertible, @unchecked Sendable
{
    var localizedStringResource: LocalizedStringResource {
        return "\(self.localizedDescription)"
    }
    
    init(_ error: some Error)
    {
        let serializedError = (error as NSError).sanitizedForSerialization()
        super.init(domain: serializedError.domain, code: serializedError.code, userInfo: serializedError.userInfo)
    }
    
    required init?(coder: NSCoder)
    {
        super.init(coder: coder)
    }
}

@available(iOS 17.0, tvOS 17.0, *)
struct InstallIPAIntent: AppIntent, ProgressReportingIntent
{
    static var title: LocalizedStringResource = "安装 IPA"
    static var description = IntentDescription("使用 SideStore 安装一个 IPA 文件。")
    static var openAppWhenRun = false

    @Parameter(title: "IPA 文件")
    var ipaFile: IntentFile

    static var parameterSummary: some ParameterSummary {
        Summary("安装 \(\.$ipaFile)")
    }

    init()
    {
        self.progress.completedUnitCount = 0
        self.progress.totalUnitCount = 1
    }

    func perform() async throws -> some IntentResult
    {
        do
        {
            try await DatabaseManager.shared.start()

            let temporaryDirectory = FileManager.default.uniqueTemporaryURL()
            defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

            try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)

            let ipaURL = temporaryDirectory.appendingPathComponent("App.ipa")
            try self.ipaFile.data.write(to: ipaURL)

            let intentProgress = self.progress
            _ = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<InstalledApp, Error>) in
                let group = AppManager.shared.install(.url(ipaURL)) { result in
                    continuation.resume(with: result)
                }
                intentProgress.addChild(group.progress, withPendingUnitCount: 1)
            }

            return .result()
        }
        catch
        {
            let intentError = IntentError(error)
            throw intentError
        }
    }
}


// MARK: - LC 宿主语境护栏
//
// 与工作流四口的护栏（CellularWorkflowHostForwarding）同款判定：若
// 本真口在 LC 宿主进程里被投递（SS 没在岗），绝不能本地跑
// backgroundRefresh（数据库、容器语境都不对），直接抛错让快捷指令
// 显示中文说明。二合一冷投递修复（甲-2）已放弃并删码，宿主不再预
// 装本框架、转发桥也已删除，宿主语境在现行包里实际已不可达；判定
// 留作防御，语境判定本身在 CellularRenewalWorkflowIntents.swift。

@available(iOS 17.0, tvOS 17.0, *)
extension RefreshAllAppsIntent
{
    private actor OperationActor
    {
        private(set) var operation: BackgroundRefreshAppsOperation?
        
        func set(_ operation: BackgroundRefreshAppsOperation?)
        {
            self.operation = operation
        }
    }
    
    private actor ResultActor
    {
        private(set) var refreshedCount: Int = 0
        
        func setRefreshedCount(_ count: Int)
        {
            self.refreshedCount = count
        }
    }
}

@available(iOS 17.0, tvOS 17.0, *)
struct RefreshAllAppsIntent: AppIntent, CustomIntentMigratedAppIntent, PredictableIntent, ProgressReportingIntent, ForegroundContinuableIntent
{
    static let intentClassName = "RefreshAllIntent"
    
    static var title: LocalizedStringResource = "刷新所有应用"
    static var description = IntentDescription("刷新你侧载的应用，防止它们过期。")
    
    static var parameterSummary: some ParameterSummary {
        Summary("刷新所有应用")
    }
    
    static var predictionConfiguration: some IntentPredictionConfiguration {
        IntentPrediction {
            DisplayRepresentation(
                title: "刷新所有应用",
                subtitle: ""
            )
        }
    }
    
    let presentsNotifications: Bool
    
    private let operationActor = OperationActor()
    private let resultActor = ResultActor()
    
    init(presentsNotifications: Bool)
    {
        self.presentsNotifications = presentsNotifications
        
        self.progress.completedUnitCount = 0
        self.progress.totalUnitCount = 1
    }
    
    init()
    {
        self.init(presentsNotifications: false)
    }
    
    func perform() async throws -> some IntentResult & ReturnsValue<Int> & ProvidesDialog
    {
        // 宿主语境护栏：在 LC 宿主进程里被投递时（SS 没在岗），不
        // 在本地跑刷新，按本文件既有口径包成 IntentError 抛出，让
        // 快捷指令显示中文说明。SS 在岗（独立版、接管、客人）时判
        // 定为假，下面原逻辑一行不变。
        if CellularWorkflowHostForwarding.isLiveContainerHostContext
        {
            throw IntentError(NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "SideStore 未在运行，无法刷新应用。请先打开一次 SideStore 再运行此快捷指令。"]))
        }

        // Cold-delivery forensics (2026-12-05): a cold shortcut
        // run in the combo dies with Shortcuts' generic error
        // and no refresh record, and every hop of the chain was
        // blaming the next. These lines land in the SideStore
        // log Ann can export, so the next cold failure names
        // its own step.
        debugLog("[RefreshAllAppsIntent] perform entered")
        do
        {
            // Request foreground execution at ~27 seconds to gracefully handle timeout.
            let deadline: ContinuousClock.Instant = .now + .seconds(27)
            
            try await withThrowingTaskGroup(of: Void.self) { taskGroup in
                taskGroup.addTask {
                    let refreshedCount = try await self.refreshAllApps()
                    await self.resultActor.setRefreshedCount(refreshedCount)
                }
                
                taskGroup.addTask {
                    try await Task.sleep(until: deadline)
                    throw OperationError.timedOut
                }
                
                do
                {
                    for try await _ in taskGroup.prefix(1)
                    {
                        // We only care about the first child task to complete.
                        taskGroup.cancelAll()
                        break
                    }
                }
                catch OperationError.timedOut
                {
                    // We took too long to finish and return the final result,
                    // so we'll now present a normal notification when finished.
                    let operation = await self.operationActor.operation
                    debugLog("[RefreshAllAppsIntent] 27s deadline hit; operation was set: \(operation != nil)")
                    operation?.presentsFinishedNotification = true

                    try await self.requestToContinueInForeground()
                }
            }
            
            let refreshedCount = await self.resultActor.refreshedCount
            debugLog("[RefreshAllAppsIntent] perform returning refreshedCount: \(refreshedCount)")
            return .result(value: refreshedCount, dialog: "已刷新 \(refreshedCount) 个应用。")
        }
        catch
        {
            debugLog("[RefreshAllAppsIntent] perform throwing: \(error)")
            let intentError = IntentError(error)
            throw intentError
        }
    }
}

@available(iOS 17.0, tvOS 17.0, *)
private extension RefreshAllAppsIntent
{
    func refreshAllApps() async throws -> Int
    {
        try await DatabaseManager.shared.start()
        debugLog("[RefreshAllAppsIntent] database started")

        let installedApps: [InstalledApp]
        if Source.isCombinedBuild
        {
            // 二合一口径（一码归一码：独立版走下面 else 原逻辑，一行不变）。
            // 取名单必须用常驻的 viewContext：原写法用一次性
            // newBackgroundContext 取名单，临时上下文失活后管线再读
            // 记录时 bundleIdentifier 读成空串，整批死在证书核对
            // （335 真机日志实证：refresh() called for apps: [""] →
            // Could not locate signing certificate for ''）。蜂窝工作流
            // 路径同病已治（见 CellularWorkflowCoordinator 的
            // startRefreshPipeline），此处照同一口径。
            // 另按工作流路径同款过滤：编号为空的残缺记录进管线必
            // 死，跳过并逐条留痕，不连累整批。
            let context = DatabaseManager.shared.viewContext
            installedApps = await context.perform {
                let fetchedApps = InstalledApp.fetchAppsForRefreshingAll(in: context)
                var usableApps: [InstalledApp] = []
                usableApps.reserveCapacity(fetchedApps.count)
                for app in fetchedApps
                {
                    if app.bundleIdentifier.isEmpty
                    {
                        debugLog("[RefreshAllAppsIntent] Skipping defective installed app record with empty bundleIdentifier (objectID: \(app.objectID.uriRepresentation().absoluteString), name: '\(app.name)', isActive: \(app.isActive))")
                    }
                    else
                    {
                        usableApps.append(app)
                    }
                }
                debugLog("[RefreshAllAppsIntent] Combined-build app selection: fetched \(fetchedApps.count), usable \(usableApps.count) (\(usableApps.map { $0.bundleIdentifier }))")
                return usableApps
            }
            
            // 名单为空直接返回 0，不点火：空名单递进管线可能拿
            // 不到回调而悬空（与工作流路径「没有可刷新的应用」同义）。
            if installedApps.isEmpty
            {
                return 0
            }
        }
        else
        {
            let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()
            installedApps = await context.perform { InstalledApp.fetchAppsForRefreshingAll(in: context) }
        }
        
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, Error>) in
            let operation = try? AppManager.shared.backgroundRefresh(installedApps, presentsNotifications: self.presentsNotifications, refreshAttemptSource: .shortcut) { (result) in
                debugLog("[RefreshAllAppsIntent] backgroundRefresh completion fired")
                do
                {
                    let results = try result.get()
                    
                    // 返回值口径：本次成功续签的应用数。
                    // 沿用原有语义——只要有一个应用失败就整体抛错，
                    // 不返回部分计数（快捷指令会停下并显示错误）。
                    var refreshedCount = 0
                    
                    for (_, result) in results
                    {
                        switch result
                        {
                        case .success:
                            refreshedCount += 1
                            
                        case .failure(let error):
                            throw error
                        }
                    }
                    
                    debugLog("[RefreshAllAppsIntent] backgroundRefresh finished, refreshedCount: \(refreshedCount)")
                    continuation.resume(returning: refreshedCount)
                }
                catch OperationError.noInstalledApps
                {
                    debugLog("[RefreshAllAppsIntent] backgroundRefresh reported no installed apps")
                    continuation.resume(returning: 0)
                }
                catch
                {
                    debugLog("[RefreshAllAppsIntent] backgroundRefresh failed: \(error)")
                    continuation.resume(throwing: error)
                }
            }
            
            guard let operation else {
                debugLog("[RefreshAllAppsIntent] backgroundRefresh instance is nil")
                return 
            }
            
            operation.ignoresServerNotFoundError = false
            
            self.progress.addChild(operation.progress, withPendingUnitCount: 1)
            
            Task {
                await self.operationActor.set(operation)
            }
        }
    }
}
