//
//  RefreshGroup.swift
//  AltStore
//
//  Created by Riley Testut on 6/20/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

import Foundation
import CoreData
import SideSign

final class RefreshGroup: NSObject
{
    let dbContext: NSManagedObjectContext
    let sharedContext: SharedPipelineContext
    let progress = Progress.discreteProgress(totalUnitCount: 100)
    var error: Error?
    var isCellularRefreshGroup: Bool = false
    let operationStartTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    
    var completionHandler: (([String: Result<InstalledApp, Error>]) -> Void)?
    var beginInstallationHandler: ((InstalledApp) -> Void)?

    /// Ann's fork (2026-12-12): when every operation in
    /// the group downloads its app first (install /
    /// update / reinstall), the LocalDevVPN loopback is
    /// opened only after the download finishes, so the
    /// download itself can go through the user's proxy
    /// instead of the loopback tunnel. PipelineRunner
    /// sets this before the pipeline starts;
    /// PipelineExecutor opens the loopback (and runs
    /// the readiness gate) right after the download
    /// step, and records in loopbackStartedByPipeline
    /// whether it actually started the tunnel so the
    /// runner knows to close it at the end.
    private var _deferLoopbackUntilDownloaded = false
    var deferLoopbackUntilDownloaded: Bool
    {
        get { self.lock.withLock { self._deferLoopbackUntilDownloaded } }
        set { self.lock.withLock { self._deferLoopbackUntilDownloaded = newValue } }
    }

    private var _loopbackStartedByPipeline = false
    var loopbackStartedByPipeline: Bool
    {
        get { self.lock.withLock { self._loopbackStartedByPipeline } }
        set { self.lock.withLock { self._loopbackStartedByPipeline = newValue } }
    }

    /// Ann's fork (2026-12-05): the pipeline step currently
    /// executing, written by PipelineExecutor as it walks the
    /// steps. The floating install-progress card reads this to
    /// label its stages （准备/下载/签名/安装）.
    private var _currentStep: PipelineStep?
    var currentStep: PipelineStep?
    {
        get { self.lock.withLock { self._currentStep } }
        set { self.lock.withLock { self._currentStep = newValue } }
    }
        
    /// Ann's fork (2026-12-20): this job failed in
    /// the download/unpack operation on a package
    /// that came over the network — the one failure
    /// class that only gets the unified
    /// 「下载失败 / 是否重试？」 prompt. Local files keep their
    /// detailed error, and preflight / signing /
    /// install failures never set the mark.
    var isDownloadOrUnpackFailure: Bool
    {
        return self.sharedContext.downloadOrUnpackFailed
            && !self.sharedContext.downloadSourceIsLocalFile
    }

    private(set) var results = [String: Result<InstalledApp, Error>]()
    
    // Keep strong references to managed object contexts
    // so they don't die out from under us.
    private(set) var retainedContexts = Set<NSManagedObjectContext>()
    
    var activeTask: Task<Void, Never>?
    private let lock = NSLock()
    
    init(dbContext: NSManagedObjectContext, sharedContext: SharedPipelineContext = SharedPipelineContext())
    {
        self.dbContext = dbContext
        self.sharedContext = sharedContext
        super.init()
    }
    
    func set(_ result: Result<InstalledApp, Error>, forAppWithBundleIdentifier bundleIdentifier: String)
    {
        self.lock.withLock {
            self.results[bundleIdentifier] = result
            
            switch result
            {
            case .failure: break
            case .success(let installedApp):
                guard let context = installedApp.managedObjectContext else { break }
                self.retainedContexts.insert(context)
            }
        }
    }
    
    func cancel()
    {
        self.activeTask?.cancel()
    }
}
