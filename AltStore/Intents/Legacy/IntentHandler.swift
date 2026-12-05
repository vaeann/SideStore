//
//  IntentHandler.swift
//  AltStore
//
//  Created by Riley Testut on 7/6/20.
//  Copyright © 2020 Riley Testut. All rights reserved.
//

#if !os(tvOS)
@preconcurrency import UIKit
import Foundation

final class IntentHandler: NSObject, RefreshAllIntentHandling
{
    private let queue = DispatchQueue(label: "io.sidestore.IntentHandler")
    
    private var completionHandlers = [RefreshAllIntent: (RefreshAllIntentResponse) -> Void]()
    private var queuedResponses = [RefreshAllIntent: RefreshAllIntentResponse]()
    
    private var operations = [RefreshAllIntent: BackgroundRefreshAppsOperation]()
    
    func confirm(intent: RefreshAllIntent, completion: @escaping (RefreshAllIntentResponse) -> Void)
    {
        // Refreshing apps usually, but not always, completes within alotted time.
        // As a workaround, we'll start refreshing apps in confirm() so we can
        // take advantage of some extra time before starting handle() timeout timer.

        self.completionHandlers[intent] = { (response) in
            if response.code != .ready
            {
                // Operation finished before confirmation "timeout".
                // Cache response to return it when handle() is called.
                self.queuedResponses[intent] = response
            }
            
            completion(RefreshAllIntentResponse(code: .ready, userActivity: nil))
        }
        
        // Give ourselves 9 extra seconds before starting handle() timeout timer.
        // 10 seconds or longer results in timeout regardless.
        self.queue.asyncAfter(deadline: .now() + 8.0) {
            Task {
                if await isMinimuxerReady().isSuccess {
                    self.finish(intent, response: RefreshAllIntentResponse(code: .success, userActivity: nil))
                } else {
                    self.finish(intent, response: RefreshAllIntentResponse(code: .failure, userActivity: nil))
                }
            }
        }
        
        Task<Void, Never>.detached(priority: .userInitiated) {
            do
            {
                try await DatabaseManager.shared.start()
                self.finish(intent, response: RefreshAllIntentResponse(code: .ready, userActivity: nil))
                self.refreshApps(intent: intent)
            }
            catch
            {
                self.finish(intent, response: RefreshAllIntentResponse.failure(localizedDescription: error.localizedDescription))
            }
        }
    }
    
    func handle(intent: RefreshAllIntent, completion: @escaping (RefreshAllIntentResponse) -> Void)
    {
        self.completionHandlers[intent] = { (response) in
            // Ignore .ready response from confirm() timeout.
            guard response.code != .ready else { return }
            completion(response)
        }

        if let response = self.queuedResponses[intent]
        {
            self.queuedResponses[intent] = nil
            self.finish(intent, response: response)
        }
        else
        {
            self.queue.asyncAfter(deadline: .now() + 7.0) {
                if let operation = self.operations[intent]
                {
                    // We took too long to finish and return the final result,
                    // so we'll now present a normal notification when finished.
                    operation.presentsFinishedNotification = true
                    Task {
                        if await isMinimuxerReady().isSuccess {
                            self.finish(intent, response: RefreshAllIntentResponse(code: .success, userActivity: nil))
                        } else {
                            self.finish(intent, response: RefreshAllIntentResponse(code: .failure, userActivity: nil))
                        }
                    }
                }
                
                self.finish(intent, response: RefreshAllIntentResponse(code: .inProgress, userActivity: nil))
            }
        }
    }
}

private extension IntentHandler
{
    func finish(_ intent: RefreshAllIntent, response: RefreshAllIntentResponse)
    {
        self.queue.async {
            if let completionHandler = self.completionHandlers[intent]
            {
                self.completionHandlers[intent] = nil
                completionHandler(response)
            }
            else if response.code != .ready && response.code != .inProgress
            {
                // Queue response in case refreshing finishes after confirm() but before handle().
                self.queuedResponses[intent] = response
                DispatchQueue.main.async {
                    UIApplication.shared.perform(#selector(NSXPCConnection.suspend))
                }
            }
        }
    }
    
    func refreshApps(intent: RefreshAllIntent)
    {
        let installedApps: [InstalledApp]
        if Source.isCombinedBuild
        {
            // 二合一口径（一码归一码：独立版走下面 else 原逻辑，一行不变）。
            // 二合一里快捷指令经 LC 转发投递的是老式 RefreshAllIntent，
            // 实际执行的是本处理器，不是新式 RefreshAllAppsIntent——
            // 336 真机日志实证：新式那份（ac6d9164）的标记行从未出现，
            // 名单仍是 [""] 整批死在证书核对。本处理器原写法与新式
            // 同病：一次性 newBackgroundContext 取名单（且没包
            // context.perform），临时上下文失活后管线再读记录时
            // bundleIdentifier 读成空串。此处照新式同一口径治：
            // 常驻 viewContext 取名单 + 过滤空编号记录并逐条留痕。
            // 标记行带 [IntentHandler] 前缀，与新式那份区分，
            // 下次日志一看便知走的是哪个门。
            let context = DatabaseManager.shared.viewContext
            var usableApps: [InstalledApp] = []
            context.performAndWait {
                let fetchedApps = InstalledApp.fetchAppsForRefreshingAll(in: context)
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
            }
            installedApps = usableApps
        }
        else
        {
            let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()
            installedApps = InstalledApp.fetchAppsForRefreshingAll(in: context)
        }
        let operation = try? AppManager.shared.backgroundRefresh(installedApps, presentsNotifications: false, refreshAttemptSource: .shortcut) { (result) in
            do
            {
                let results = try result.get()
                
                for (_, result) in results
                {
                    guard case let .failure(error) = result else { continue }
                    throw error
                }
                
                self.finish(intent, response: RefreshAllIntentResponse(code: .success, userActivity: nil))
                UIApplication.shared.perform(#selector(NSXPCConnection.suspend))
            }
            catch OperationError.noInstalledApps
            {
                self.finish(intent, response: RefreshAllIntentResponse(code: .success, userActivity: nil))
                UIApplication.shared.perform(#selector(NSXPCConnection.suspend))
            }
            catch let error as NSError
            {
                debugLog("Failed to refresh apps in background. \(error)")
                self.finish(intent, response: RefreshAllIntentResponse.failure(localizedDescription: error.localizedFailureReason ?? error.localizedDescription))
            }
            
            self.operations[intent] = nil
        }
        
        self.operations[intent] = operation
    }
}
#endif
