//
//  MyAppsViewController.swift
//  AltStore
//
//  Created by Riley Testut on 7/16/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

@preconcurrency import UIKit
@preconcurrency import Intents
import SideSign
import SwiftUI
import MobileCoreServices
import Combine
import CoreData
import UniformTypeIdentifiers
import SemanticVersion

import Nuke

/// Download bar (Ann 2026-12-20, scheme 1):
/// 5pt rounded track, yellow-to-orange gradient
/// fill, gliding between paint ticks.
private final class DownloadProgressBarView: UIView
{
    private let fillView = UIView()
    private let gradientLayer = CAGradientLayer()
    private var fillWidthConstraint: NSLayoutConstraint?
    private(set) var progress: Float = 0

    override init(frame: CGRect)
    {
        super.init(frame: frame)
        self.backgroundColor = UIColor.systemGray5
        self.layer.cornerRadius = 2.5
        self.clipsToBounds = true

        self.gradientLayer.colors = [
            UIColor(red: 0.96, green: 0.77, blue: 0.09, alpha: 1).cgColor,
            UIColor(red: 1.0, green: 0.58, blue: 0.0, alpha: 1).cgColor
        ]
        self.gradientLayer.startPoint = CGPoint(x: 0, y: 0.5)
        self.gradientLayer.endPoint = CGPoint(x: 1, y: 0.5)
        self.fillView.layer.addSublayer(self.gradientLayer)
        self.fillView.clipsToBounds = true
        self.fillView.layer.cornerRadius = 2.5
        self.fillView.translatesAutoresizingMaskIntoConstraints = false
        self.addSubview(self.fillView)
        self.fillWidthConstraint = self.fillView.widthAnchor.constraint(equalTo: self.widthAnchor, multiplier: 0)
        NSLayoutConstraint.activate([
            self.fillView.leadingAnchor.constraint(equalTo: self.leadingAnchor),
            self.fillView.topAnchor.constraint(equalTo: self.topAnchor),
            self.fillView.bottomAnchor.constraint(equalTo: self.bottomAnchor),
            self.fillWidthConstraint!,
            self.heightAnchor.constraint(equalToConstant: 5)
        ])
    }

    required init?(coder: NSCoder)
    {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews()
    {
        super.layoutSubviews()
        self.gradientLayer.frame = self.fillView.bounds
    }

    func setProgress(_ target: Float, animated: Bool)
    {
        let clamped = min(max(target, 0), 1)
        self.progress = clamped
        // Width multiplier constraints cannot be
        // mutated; swap in a fresh one each tick.
        self.fillWidthConstraint?.isActive = false
        self.fillWidthConstraint = self.fillView.widthAnchor.constraint(
            equalTo: self.widthAnchor, multiplier: CGFloat(clamped))
        self.fillWidthConstraint?.isActive = true
        if animated
        {
            UIView.animate(withDuration: 0.25, delay: 0,
                           options: [.curveLinear, .beginFromCurrentState, .allowUserInteraction]) {
                self.layoutIfNeeded()
            }
        }
        else
        {
            self.layoutIfNeeded()
        }
    }
}

/// Unified download-failure prompt (Ann
/// 2026-12-20): native UIAlertController
/// 「下载失败 / 是否重试？」, queued one at a
/// time on the topmost screen. "Yes" re-runs
/// the captured job with resume data kept;
/// "no" discards that job's leftover partial
/// download. Temp package files go either way.
enum DownloadFailurePromptCenter
{
    private struct Prompt
    {
        var identity: String
        var resumeEntries: [String: UUID]
        var temporaryURLs: [URL]
        var onRetry: () -> Void
        var onDecline: () -> Void
    }

    private static var queue = [Prompt]()
    private static var isPresenting = false
    private static var isWaitingToPresent = false

    static func enqueue(identity: String,
                        resumeEntries: [String: UUID],
                        temporaryURLs: [URL] = [],
                        onRetry: @escaping () -> Void,
                        onDecline: @escaping () -> Void = {})
    {
        DispatchQueue.main.async {
            // The same failure can settle through two
            // channels; identity is per failure, so
            // that prompts once while a later failure
            // of the same app prompts again.
            guard !self.queue.contains(where: { $0.identity == identity }) else { return }
            self.queue.append(Prompt(identity: identity,
                                     resumeEntries: resumeEntries,
                                     temporaryURLs: temporaryURLs,
                                     onRetry: onRetry,
                                     onDecline: onDecline))
            self.presentNext()
        }
    }

    private static var topmostViewController: UIViewController?
    {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
        var host = window?.rootViewController
        while let presented = host?.presentedViewController
        {
            host = presented
        }
        return host
    }

    private static func presentNext()
    {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !self.isPresenting, let prompt = self.queue.first else { return }

        // Wait out other alerts/backgrounding.
        guard UIApplication.shared.applicationState == .active,
              let host = self.topmostViewController,
              host.view.window != nil,
              !(host is UIAlertController),
              !host.isBeingPresented, !host.isBeingDismissed
        else
        {
            guard !self.isWaitingToPresent else { return }
            self.isWaitingToPresent = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self.isWaitingToPresent = false
                self.presentNext()
            }
            return
        }

        self.isPresenting = true
        let alert = UIAlertController(title: "下载失败", message: "是否重试？", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "否", style: .cancel) { _ in
            self.answer(prompt, retry: false)
        })
        alert.addAction(UIAlertAction(title: "是", style: .default) { _ in
            self.answer(prompt, retry: true)
        })
        host.present(alert, animated: true)
    }

    private static func answer(_ prompt: Prompt, retry: Bool)
    {
        dispatchPrecondition(condition: .onQueue(.main))
        self.queue.removeFirst()
        self.isPresenting = false

        for url in prompt.temporaryURLs
        {
            try? FileManager.default.removeItem(at: url)
        }
        if retry
        {
            // Let this alert finish dismissing first:
            // the retry may present its own dialogs
            // from the topmost screen.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                prompt.onRetry()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    self.presentNext()
                }
            }
            return
        }
        else
        {
            // Generation-checked: an old prompt's
            // "no" cannot delete a newer job's
            // residual under the same key.
            DownloadAppOperation.discardResumeData(entries: prompt.resumeEntries)
            prompt.onDecline()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            self.presentNext()
        }
    }
}

extension MyAppsViewController
{
    private enum Section: Int, CaseIterable
    {
        case noUpdates
        case activeApps
        case inactiveApps
    }
}

// @livecontainer
@objc(MyAppsViewController)
class MyAppsViewController: UICollectionViewController
{
    private let coordinator = NSFileCoordinator()
    private let operationQueue = OperationQueue()
    
    private lazy var dataSource = self.makeDataSource()
    private lazy var noUpdatesDataSource = self.makeNoUpdatesDataSource()
    private lazy var activeAppsDataSource = self.makeActiveAppsDataSource()
    private lazy var inactiveAppsDataSource = self.makeInactiveAppsDataSource()
    private lazy var unsupportedUpdates = Set<StoreApp>()

    // State
    private var isRefreshingAllApps = false
    /// Action deferred until the context menu finishes
    /// dismissing (see willEndFor below).
    private var pendingContextMenuAction: (() -> Void)?
    private var refreshGroup: RefreshGroup?
    private var dropDestinationIndexPath: IndexPath?
    private var isCheckingForUpdates = false
    private var didChangeActiveApps = false
    private var previousInactiveAppsCount = 0

    // Health indicator (Ann 2026-12-05): the nav bar's
    // right-hand verdict over the health check's six core
    // statuses. It replaces the old title-side ready dot,
    // which only knew the muxer's own readiness and could
    // disagree with the full check.
    private enum HealthIndicatorState
    {
        case unknown
        case checking
        case healthy
        case unhealthy
    }

    private var healthIndicatorState: HealthIndicatorState = .unknown
    {
        didSet { self.renderHealthIndicator() }
    }

    // One fixed-width container for all four states
    // (Ann 2026-12-20): the spinner (~20pt) and the
    // 22pt symbols used to size the bar item
    // differently, so finishing a check widened the
    // item and changed its width. Fixed 30pt box,
    // glyph centered inside,
    // only the contents swap.
    private lazy var healthSymbolView = UIImageView()
    private lazy var healthSpinnerView: UIActivityIndicatorView = {
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.hidesWhenStopped = true
        return spinner
    }()
    private lazy var healthIndicatorItem: UIBarButtonItem = {
        let button = UIButton(type: .custom)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 30).isActive = true
        button.heightAnchor.constraint(equalToConstant: 30).isActive = true
        button.accessibilityLabel = "连接健康状态"
        button.addTarget(self, action: #selector(MyAppsViewController.showHealthCheck(_:)), for: .primaryActionTriggered)
        for subview in [self.healthSymbolView, self.healthSpinnerView]
        {
            subview.translatesAutoresizingMaskIntoConstraints = false
            subview.isUserInteractionEnabled = false
            button.addSubview(subview)
            subview.centerXAnchor.constraint(equalTo: button.centerXAnchor).isActive = true
            subview.centerYAnchor.constraint(equalTo: button.centerYAnchor).isActive = true
        }
        return UIBarButtonItem(customView: button)
    }()

    private var healthCheckTask: Task<Void, Never>?
    // Current anisette server status for the section
    // header (Ann 2026-12-09, plan B).
    private var serverStatusText: NSAttributedString?
    private var serverStatusGeneration = 0
    private var serverStatusProbing = false

    // Row progress (Ann 2026-12-05): install/update/refresh
    // progress is drawn on each app's own row — a tint fill
    // under the row, the pipeline stage where the "Expires
    // in" label sits, and the percentage inside the pill —
    // driven from AppManager's progress dictionaries and
    // each job's RefreshGroup step. A job that ends in
    // failure leaves a failure mark on its row until the
    // app's next job starts.
    private enum RowProgressKind { case install, refresh, delete }
    private var rowProgressCancellables = Set<AnyCancellable>()
    private var rowProgressTimer: Timer?
    // Minimal download UI (Ann 2026-12-20): one
    // native progress bar under this page's title
    // bar, download phase only. Unpacking/install
    // and local imports spin the top-left plus;
    // a download failure queues the unified
    // retry prompt. No ring or panel.
    private let downloadProgressView = DownloadProgressBarView()
    private var downloadFailureCardIDs = [String: UUID]()
    private var leftSpinnerHolds = 0
    private var rowProgressKinds = [String: RowProgressKind]()
    private var rowProgressStages = [String: Int]()
    private var rowProgressTints = [String: UIColor]()
    // Icon-sampled card tints by bundle ID
    // (Ann 2026-12-15); filled when a row's icon
    // lands, read back at configuration so
    // recycled rows keep their color.
    private var iconCardTints = [String: UIColor]()
    private var rowProgressGroups = [String: RefreshGroup]()
    private var rowProgressFailures = [String: String]()
    // Ann (2026-12-13): card subtitle is the version at
    // rest (2026-12-14: "version · bundleID"); remember
    // each row's so progress paint can restore it after
    // a download subtitle.
    private var rowVersions = [String: String]()
    // Resting pill (title / label / tint) per row,
    // captured at configuration so the download-
    // phase still paint can restore the countdown
    // pill exactly (Ann 2026-12-20).
    private var rowRestingPills = [String: (title: String?, label: String?, labelHidden: Bool, tint: UIColor?)]()
    // Subtitle a failed card/row settles on, captured
    // before its group is released: "下载失败" when the
    // network download itself failed (Ann 2026-12-13).
    private var failureSubtitles = [String: String]()

    // Failure retry (Ann 2026-12-14): what a failed
    // card/row re-runs when its red pill — now a
    // retry button — is tapped. Captured when the
    // job starts (link/local file) or is booked
    // (source install/update, refresh), keyed like
    // the failure mark it belongs to, and cleared
    // when the mark is dismissed, the job succeeds,
    // or a new job takes the card/row over. A
    // failure with no entry (task info gone) shows
    // only the close badge.
    private enum FailureRetry
    {
        case link(URL, LinkExpectedIdentity?)
        /// Link package already downloaded; install-phase
        /// failure retries from this file, falling back
        /// to the link if it is gone (Ann 2026-12-20).
        case downloadedLink(URL, URL, LinkExpectedIdentity?)
        case localFile(URL)
        case storeInstall
        /// Exact targeted version (object-ID URI).
        case storeVersion(URL)
        /// Source install/update whose package
        /// already downloaded; signing/install
        /// failure retries from this kept file,
        /// falling back to the store (exact
        /// version when known) if it is gone or
        /// no longer matches (Ann 2026-12-28).
        case downloadedStore(URL, URL?)
        case refresh
        case reinstall
    }
    private var failureRetries = [String: FailureRetry]()

    // Rows whose finish is waiting for a result
    // that has not been written yet, and the real
    // operation kind last seen per row, so an
    // outcome-less finish can tell a group job
    // (install/update/reinstall/refresh) from a
    // progress-only one (activate/delete/...).
    private var finishUnknownDeadlines = [String: Date]()
    private var rowOperationKinds = [String: String]()

    // Temporary install cards (Ann's fork, 2026-12-06):
    // a brand-new app has no row while it installs, so
    // a real cell stands in for it at the foot of the
    // Active section — same cell, same progress paint —
    // until the finished app's own row takes its place
    // (the list sorts by expiration, so a fresh install
    // lands at the bottom anyway). A failed install
    // keeps its card, marked failed, until the app's
    // next job starts — the rows' failure rule.
    private var pendingCardIDs = [String]()
    private var pendingCardStages = [String: Int]()
    private var pendingCardFailures = Set<String>()
    private var pendingCardIconLoads = Set<String>()
    // Real icon kept card-side once revealed: the
    // group (and its pendingAppIcon) is released when
    // the job ends, and a failure card must not fall
    // back to the grid tile over an icon it already
    // showed (Ann 2026-12-13).
    private var pendingCardIconArchive = [String: UIImage]()
    // Same for the card tint: at the 100% hold the
    // group (and its source tint) is gone, and an
    // icon with no samplable color fell back to the
    // theme color — Ann's yellow theme flashed the
    // whole card yellow (Ann 2026-12-20).
    private var pendingCardTintArchive = [String: UIColor]()
    private weak var pendingFooterView: PendingInstallsFooterView?

    // Link installs (Ann 2026-12-12, one card
    // 2026-12-13): the download phase runs before the
    // package - and so its real bundle ID - exists, so
    // the temporary card starts under a synthetic local
    // key. The key is display-only: never registered
    // with Apple, never handed to the pipeline. The
    // SAME card carries the whole job: once the
    // download lands, the local-file pipeline's group
    // is booked under the synthetic key
    // (linkInstallGroups, mirrored into
    // rowProgressGroups so the shared paint reads its
    // name/icon/version), and the card settles in
    // sideloadApp's completion — removed on success,
    // kept as the failure mark on failure. No swap, no
    // pause between download and install.
    // Link byte counts for the bar/subtitle, fed
    // by the shared ResumableDownload callback.
    private final class LinkDownloadProgress: @unchecked Sendable
    {
        private let lock = NSLock()
        private var rawReceived: Int64 = 0
        private var rawExpected: Int64 = 0

        var received: Int64 { lock.withLock { rawReceived } }
        var expected: Int64 { lock.withLock { rawExpected } }

        func update(received: Int64, expected: Int64)
        {
            lock.withLock {
                rawReceived = received
                rawExpected = expected
            }
        }
    }
    private var linkDownloadCards = [String: (name: String, progress: LinkDownloadProgress)]()
    // Finished link download's size, kept for the
    // card subtitle: "下载完成 · 46.0MB" stays until
    // the bundle yields the version, then the version
    // takes its place — no timed disappearance
    // (Ann 2026-12-13).
    private var linkDownloadFinishedBytes = [String: Int64]()
    private var linkInstallGroups = [String: RefreshGroup]()

    // Ann's fork (2026-12-14): identity handed over
    // with an install deep link (LiveContainer's
    // source-card handoff). Matching/display only —
    // the pipeline still reads the real bundle ID
    // from the package and registers nothing from
    // this.
    struct LinkExpectedIdentity
    {
        var bundleID: String
        var name: String?
        var version: String?
    }

    // One link job's bookkeeping, keyed by the same
    // key as its card/row entries. rowBundleID is
    // set while the job paints on an installed app's
    // own row (overwrite style, no temporary card);
    // nil means the temporary card carries it. The
    // job can move between the two — and between
    // rows — when the package's real bundle ID, or
    // the final ID after customization, turns out
    // to target a different app than expected
    // (reconcileLinkJobs).
    private struct LinkJob
    {
        // Stable across rekeys: the pipeline
        // completion captures the key the job started
        // under, which may no longer be its key when
        // it settles.
        var token: String
        var url: URL
        var expected: LinkExpectedIdentity?
        var rowBundleID: String?
        var lastReconciledTargetID: String? = nil
        var downloadedFileURL: URL? = nil
    }
    private var linkJobs = [String: LinkJob]()

    // The group progress object identifies a link
    // job's pipeline phase for reconcile/booking
    // identity checks (Ann 2026-12-13).
    private var linkInstallProgresses = [String: Progress]()
    // Link jobs in start order; tick keep-alive
    // reads it (Ann 2026-12-13).
    private var linkCardOrder = [String]()

    // Success hold (Ann 2026-12-13): a finished card
    // sits at a full 100% for a beat before it hands
    // its place to the real row, instead of vanishing
    // from the low nineties.
    private var completingCardIDs = Set<String>()
    private var completingRowStageTexts = [String: String]()
    // Rows a link card currently covers (overwrite
    // install): the row stays still, the card paints.
    private var linkCoveredBundleIDs = Set<String>()

    // Icon URL loads that failed, with the last try,
    // so the paint tick retries on a delay instead of
    // never (or every tick) (Ann 2026-12-13).
    private var pendingCardIconRetryDates = [String: Date]()

    private var _imagePickerInstalledApp: InstalledApp?
    private var _viewDidAppear = false
    private var pendingImportURL: URL?
    private var pendingImportExpected: LinkExpectedIdentity?
    /// Deep-link install the user confirmed (Ann
    /// 2026-12-15): LiveContainer also copies the same
    /// link to the clipboard as a fallback, so when the
    /// clipboard check later finds this exact link it
    /// clears it silently instead of offering the same
    /// install again after the loopback shortcut jump.
    /// Cancelling the dialog records nothing, keeping
    /// the clipboard fallback alive.
    private var confirmedDeepLinkURL: URL?
    
    private var activeTeam: ALTTeam?
    
    required init?(coder aDecoder: NSCoder)
    {
        super.init(coder: aDecoder)
        
        NotificationCenter.default.addObserver(self, selector: #selector(MyAppsViewController.didFetchSource(_:)), name: AppManager.didFetchSourceNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(MyAppsViewController.importApp(_:)), name: AppDelegate.importAppDeepLinkNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(MyAppsViewController.appIDsViewControllerDidDismiss(_:)), name: AppIDsViewController.didDismissNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(MyAppsViewController.healthCheckDidBecomeActive(_:)), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    deinit {
        self.healthCheckTask?.cancel()
        self.rowProgressTimer?.invalidate()
    }
    
    override func viewDidLoad()
    {
        super.viewDidLoad()

        // Ann's fork: this page and its tab are just called 「应用」.
        // The translator module renders the storyboard's "My Apps"
        // as 「我的应用」; she wants the shorter name. Setting both
        // titles literally here wins over the storyboard, and the
        // module only replaces known English strings, so the
        // literal Chinese passes through untouched.
        self.navigationItem.title = "应用"
        self.tabBarItem.title = "应用"
        // The tab bar actually displays the *navigation controller's*
        // tab item (this page is embedded in one), so the shorter
        // name must be set there too — setting only this controller's
        // own item left the bottom menu showing 「我的应用」.
        self.navigationController?.tabBarItem.title = "应用"
        
        #if !os(tvOS)
        NotificationCenter.default.addObserver(self, selector: #selector(MyAppsViewController.themeColorDidChange(_:)), name: ThemeManager.themeDidChangeNotification, object: nil)
        #endif

        // Failure cards live in memory only, so any
        // kept local package from a previous run has
        // no retry left to serve; clear the directory
        // before anything installs (Ann 2026-12-25).
        try? FileManager.default.removeItem(at: Self.retryPackagesDirectory)

        self.startRowProgressTracking()

        self.collectionView.register(PendingInstallsFooterView.self, forSupplementaryViewOfKind: UICollectionView.elementKindSectionFooter, withReuseIdentifier: "PendingInstallsFooter")

        // Allows us to intercept delegate callbacks.
        self.activeAppsDataSource.fetchedResultsController.delegate = self
        self.inactiveAppsDataSource.fetchedResultsController.delegate = self
        
        self.collectionView.dataSource = self.dataSource
        self.collectionView.prefetchDataSource = self.dataSource
        self.dataSource.contentView = self.collectionView
        #if !os(tvOS)
        self.collectionView.dragDelegate = self
        self.collectionView.dropDelegate = self
        self.collectionView.dragInteractionEnabled = false
        #endif
                
        self.collectionView.register(InstalledAppsCollectionHeaderView.self, forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader, withReuseIdentifier: "ActiveAppsHeader")
        self.collectionView.register(InstalledAppsCollectionHeaderView.self, forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader, withReuseIdentifier: "InactiveAppsHeader")
        
        #if !os(tvOS)
        let refreshControl = UIRefreshControl()
        refreshControl.addTarget(self, action: #selector(MyAppsViewController.checkForUpdates(_:)), for: .primaryActionTriggered)
        self.collectionView.refreshControl = refreshControl
        #endif
        
        #if !os(tvOS)
        self.registerForPreviewing(with: self, sourceView: self.collectionView)
        #endif
        
        NotificationCenter.default.addObserver(self, selector: #selector(MyAppsViewController.didChangeAppIcon(_:)), name: UIApplication.didChangeAppIconNotification, object: nil)

        self.installDownloadProgressBar()
        self.refreshDownloadProgressBarAndSpinner()

        // Health indicator: starts undetermined (the orange
        // exclamation); the first check runs on appear.
        self.renderHealthIndicator()

        Task { @MainActor [weak self] in
            self?.activeTeam = try? await AuthManager.shared.getAuthenticatedTeam()
        }
    }
    
    override func viewIsAppearing(_ animated: Bool)
    {
        super.viewIsAppearing(animated)
        
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            let team = try? await AuthManager.shared.getAuthenticatedTeam()
            if self.activeTeam != team
            {
                self.activeTeam = team
                self.collectionView.reloadData()
            }
        }
        
        self.installDownloadProgressBar()
        self.refreshDownloadProgressBarAndSpinner()
        self.collectionView.reloadData()

        self.update()

        self.refreshHealthIndicator()

        self.fetchAppIDs()
        
        self.previousInactiveAppsCount = self.inactiveAppsDataSource.itemCount
    }
    
    override func viewDidLayoutSubviews()
    {
        super.viewDidLayoutSubviews()
    }

    override func viewDidAppear(_ animated: Bool)
    {
        super.viewDidAppear(animated)
        
        _viewDidAppear = true

        if let pendingURL = self.pendingImportURL {
            self.pendingImportURL = nil
            let expected = self.pendingImportExpected
            self.pendingImportExpected = nil
            self.presentImportDialog(for: pendingURL, expected: expected)
        }

        self.autoCheckForUpdatesIfNeeded()
        if self.serverStatusText == nil,
           let cached = UserDefaults.standard.stringArray(forKey: "AnisetteConnectivity.cachedAppsStatus"), cached.count == 2
        {
            // Show last known state through the throttle.
            let color: UIColor = cached[1] == "green" ? .systemGreen : cached[1] == "yellow" ? .systemYellow : .systemRed
            let parts = cached[0].split(separator: "\u{1}", maxSplits: 1).map(String.init)
            let attributed = NSMutableAttributedString(string: "● ", attributes: [.foregroundColor: color, .font: UIFont.systemFont(ofSize: 8), .baselineOffset: 2])
            attributed.append(NSAttributedString(string: parts.joined(separator: " · "), attributes: [.foregroundColor: UIColor.secondaryLabel, .font: UIFont.systemFont(ofSize: 13)]))
            self.serverStatusText = attributed
        }
        self.refreshServerStatus()

        // If an update for the host app itself is already known
        // (checked earlier, or a previous attempt was skipped
        // because something was busy), offer it now.
        self.presentSelfUpdateAlertIfNeeded()

        self.checkClipboardForIPAURL()
    }

    private static let lastUpdateCheckKey = "vaeann.lastUpdateCheckDate"

    /// Ann's fork: opening this page checks for updates on its
    /// own, at most once per hour. Every check (automatic or
    /// pull-to-refresh) stamps the time in performCheckForUpdates,
    /// so a manual check also resets the hour. Pull-to-refresh
    /// itself is never throttled.
    private func autoCheckForUpdatesIfNeeded()
    {
        if let last = UserDefaults.standard.object(forKey: Self.lastUpdateCheckKey) as? Date,
           Date().timeIntervalSince(last) < 3600
        {
            return
        }
        self.performCheckForUpdates()
    }
    
    /// Probe the current anisette server for the
    /// section header, throttled to once every five minutes
    /// (Ann 2026-12-09). With auto rotation on, walk
    /// the list from the current server until one
    /// answers and show that one; the spinner covers
    /// the walking. On-device mode shows as itself.
    /// Spinner takes the dot's place while probing
    /// (Ann 2026-12-10): old name stays, no overlap.
    /// Combined build: the host card follows the
    /// desktop icon choice (Ann 2026-12-10).
    private static func hostAlternateIcon(for cell: InstalledAppCollectionViewCell) -> UIImage?
    {
        guard Source.isCombinedBuild,
              let bundleID = cell.bundleIdentifier,
              bundleID.hasPrefix(Bundle.Info.appbundleIdentifier),
              let name = UIApplication.shared.alternateIconName
        else { return nil }
        // Loose PNGs bundled with SideStore: alternate
        // icons live only in the host Assets.car, which
        // reads back white from the framework.
        if let path = Bundle(for: MyAppsViewController.self).path(forResource: name, ofType: "png")
            ?? Bundle.main.path(forResource: name, ofType: "png")
        {
            return UIImage(contentsOfFile: path)
        }
        return nil
    }

    private func applyServerStatus(to header: InstalledAppsCollectionHeaderView)
    {
        if self.serverStatusProbing
        {
            if let text = self.serverStatusText
            {
                let stripped = NSMutableAttributedString(attributedString: text)
                if stripped.string.hasPrefix("● ")
                {
                    stripped.deleteCharacters(in: NSRange(location: 0, length: 2))
                }
                header.serverStatusLabel.attributedText = stripped
                header.serverStatusLabel.isHidden = false
            }
            else
            {
                header.serverStatusLabel.isHidden = true
            }
            header.serverStatusLabelLeading.constant = 30
            header.serverStatusSpinner.startAnimating()
        }
        else
        {
            header.serverStatusSpinner.stopAnimating()
            header.serverStatusLabelLeading.constant = 10
            header.serverStatusLabel.attributedText = self.serverStatusText
            header.serverStatusLabel.isHidden = self.serverStatusText == nil
        }
    }

    private func refreshServerStatus(manual: Bool = false)
    {
        let key = "AnisetteConnectivity.lastAppsPageCheck"
        let last = UserDefaults.standard.double(forKey: key)
        guard manual || Date().timeIntervalSince1970 - last >= 300 else { return }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key)
        self.serverStatusGeneration += 1
        let generation = self.serverStatusGeneration

        func render(dotColor: UIColor, text: String)
        {
            // Small dot before the name (Ann 2026-12-09).
            let parts = text.split(separator: "\u{1}", maxSplits: 1).map(String.init)
            let attributed = NSMutableAttributedString(
                string: "● ",
                attributes: [.foregroundColor: dotColor, .font: UIFont.systemFont(ofSize: 8), .baselineOffset: 2]
            )
            attributed.append(NSAttributedString(
                string: parts.joined(separator: " · "),
                attributes: [.foregroundColor: UIColor.secondaryLabel, .font: UIFont.systemFont(ofSize: 13)]
            ))
            self.serverStatusText = attributed
            self.serverStatusProbing = false
            UserDefaults.standard.set([text, dotColor == .systemGreen ? "green" : dotColor == .systemYellow ? "yellow" : "red"],
                                      forKey: "AnisetteConnectivity.cachedAppsStatus")
            if let header = self.collectionView.supplementaryView(forElementKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: Section.activeApps.rawValue)) as? InstalledAppsCollectionHeaderView
            {
                self.applyServerStatus(to: header)
            }
        }

        if UserDefaults.standard.useOnDeviceAnisette
        {
            render(dotColor: .systemGreen, text: "本机 Anisette")
            return
        }

        let address = UserDefaults.standard.menuAnisetteURL
        guard !address.isEmpty else { return }
        self.serverStatusProbing = true
        if let header = self.collectionView.supplementaryView(forElementKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: Section.activeApps.rawValue)) as? InstalledAppsCollectionHeaderView
        {
            self.applyServerStatus(to: header)
        }
        Task { @MainActor [weak self] in
            let servers = await AnisetteServersManager.shared.loadLocalServers().filter { !$0.isHidden }
            let startIndex = servers.firstIndex(where: { $0.address == address }) ?? 0
            let rotation = !UserDefaults.standard.disableAnisetteRotation
            let ordered = rotation && !servers.isEmpty
                ? Array(servers[startIndex...]) + Array(servers[..<startIndex])
                : servers.filter { $0.address == address }
            for server in ordered
            {
                if let ms = await AnisetteConnectivity.probe(address: server.address)
                {
                    guard let self, self.serverStatusGeneration == generation else { return }
                    render(dotColor: ms > 2000 ? .systemYellow : .systemGreen,
                           text: "\(server.name)\u{1}\(AnisetteConnectivity.formatLatency(ms: ms))")
                    return
                }
            }
            guard let self, self.serverStatusGeneration == generation else { return }
            let name = servers.first(where: { $0.address == address })?.name ?? URL(string: address)?.host ?? address
            render(dotColor: .systemRed, text: name + "\u{1}超时")
        }
    }

    override func viewWillDisappear(_ animated: Bool)
    {
        super.viewWillDisappear(animated)
    }
    
    // MARK: - Health indicator

    private func renderHealthIndicator()
    {
        #if !os(tvOS)
        switch self.healthIndicatorState
        {
        case .checking:
            self.healthSymbolView.isHidden = true
            self.healthSpinnerView.startAnimating()

        case .unknown:
            self.showHealthSymbol("exclamationmark.circle.fill", tint: .systemOrange)

        case .healthy:
            self.showHealthSymbol("checkmark.circle.fill", tint: .systemGreen)

        case .unhealthy:
            self.showHealthSymbol("xmark.circle.fill", tint: .systemRed)
        }
        self.navigationItem.rightBarButtonItem = self.healthIndicatorItem
        #endif
    }

    private func showHealthSymbol(_ name: String, tint: UIColor)
    {
        // Sized like the bar's own system items (the Add
        // button opposite it), so the two ends of the bar
        // read as one family.
        let configuration = UIImage.SymbolConfiguration(pointSize: 22, weight: .regular)
        self.healthSpinnerView.stopAnimating()
        self.healthSymbolView.isHidden = false
        self.healthSymbolView.image = UIImage(systemName: name, withConfiguration: configuration)
        self.healthSymbolView.tintColor = tint
    }

    /// Runs one health evaluation (the same single pass
    /// the health check page opens with) and lands the
    /// indicator on its verdict. A check already in
    /// flight is left to finish.
    private func refreshHealthIndicator()
    {
        #if !os(tvOS)
        // Ann's fork (2026-12-06): appearing on (or
        // returning to) this page is also the moment
        // to unstick the connection manager's
        // reachable record if it went stale while the
        // app was in the background — a fire-and-forget
        // re-bind, the same heal Connection Config's
        // Confirm performs, so the record is usually
        // live again before any renewal is tapped.
        // Remote-server mode only: in local-VPN mode
        // the flag carries no meaning and is held
        // false by design.
        if !ConnectionConfig.shared.useLocalVPN, !ConnectionConfig.shared.remoteReachable
        {
            Task { await bindConnectionConfig() }
        }

        guard self.healthCheckTask == nil else { return }

        self.healthIndicatorState = .checking
        self.healthCheckTask = Task { @MainActor [weak self] in
            let verdict = await HealthCheckViewModel().evaluateOverallHealth()
            guard let self else { return }

            self.healthCheckTask = nil
            switch verdict
            {
            case .some(true):
                self.healthIndicatorState = .healthy

            case .some(false):
                self.healthIndicatorState = .unhealthy

            case .none:
                self.healthIndicatorState = .unknown
            }
        }
        #endif
    }

    @objc private func healthCheckDidBecomeActive(_ notification: Notification)
    {
        // Returning to the foreground does not re-appear
        // this page, so re-check here — but only while it
        // is actually on screen.
        guard self.viewIfLoaded?.window != nil else { return }
        self.refreshHealthIndicator()
        // Copying a link in another app and coming back
        // does not re-appear this page either.
        self.checkClipboardForIPAURL()
    }

    @IBAction func showHealthCheck(_ sender: Any)
    {
        #if !os(tvOS)
        // Same presentation the Settings page uses: the
        // health check view pushed on the current stack.
        let vc = UIHostingController(rootView: HealthCheckView())

        let appearance = UINavigationBarAppearance()
        appearance.configureWithDefaultBackground()
        vc.navigationItem.scrollEdgeAppearance = appearance
        vc.navigationItem.standardAppearance = appearance

        self.navigationController?.pushViewController(vc, animated: true)
        #endif
    }

    // MARK: - Row progress

    private func startRowProgressTracking()
    {
        let manager = AppManager.shared
        for publisher in [manager.$installationProgress.eraseToAnyPublisher(),
                          manager.$refreshProgress.eraseToAnyPublisher()]
        {
            publisher
                .receive(on: DispatchQueue.main)
                .sink { [weak self] dict in
                    self?.syncRowProgress()
                }
                .store(in: &self.rowProgressCancellables)
        }
        manager.$activeGroups
            .receive(on: DispatchQueue.main)
            .sink { [weak self] groups in
                guard let self else { return }
                // Keep the last group seen per app: when a job
                // ends, its entries vanish from AppManager, and
                // the group is the only place its result lives.
                for (bundleID, group) in groups
                {
                    self.rowProgressGroups[bundleID] = group
                }
                self.syncRowProgress()
            }
            .store(in: &self.rowProgressCancellables)
    }

    /// Native download bar (Ann 2026-12-20): pinned
    /// to the bottom of this page's navigation bar
    /// only, like the original sideloading progress
    /// view. Other tabs and detail pages get none.
    private func installDownloadProgressBar()
    {
        #if !os(tvOS)
        guard let navigationBar = self.navigationController?.navigationBar else { return }
        guard self.downloadProgressView.superview !== navigationBar else { return }
        self.downloadProgressView.removeFromSuperview()
        self.downloadProgressView.translatesAutoresizingMaskIntoConstraints = false
        self.downloadProgressView.isUserInteractionEnabled = false
        self.downloadProgressView.isHidden = true
        navigationBar.addSubview(self.downloadProgressView)
        NSLayoutConstraint.activate([
            self.downloadProgressView.leadingAnchor.constraint(equalTo: navigationBar.leadingAnchor, constant: 16),
            self.downloadProgressView.trailingAnchor.constraint(equalTo: navigationBar.trailingAnchor, constant: -16),
            self.downloadProgressView.bottomAnchor.constraint(equalTo: navigationBar.bottomAnchor, constant: -2)
        ])
        #endif
    }

    /// One bar for every download, one spinner for
    /// every unpack/install (Ann 2026-12-20). The
    /// bar aggregates bytes across pipeline and link
    /// downloads; unknown totals weigh in at the
    /// usual 100MB estimate capped at 95%. A job
    /// leaves the bar the moment its network
    /// download finishes and joins the spinner
    /// instead, so one job unpacking beside another
    /// still downloading shows both. Local imports
    /// spin from the start. Refresh/delete and
    /// other progress-only jobs do neither.
    private func refreshDownloadProgressBarAndSpinner()
    {
        dispatchPrecondition(condition: .onQueue(.main))
        self.installDownloadProgressBar()

        var received: Double = 0
        var expected: Double = 0
        var hasDownload = false
        var spins = self.leftSpinnerHolds > 0 || !self.linkInstallGroups.isEmpty

        func addDownload(receivedBytes: Int64, expectedBytes: Int64)
        {
            hasDownload = true
            let total = expectedBytes > 0 ? Double(expectedBytes) : 100 * 1024 * 1024
            received += Self.downloadFraction(completed: receivedBytes, total: expectedBytes) * total
            expected += total
        }

        let manager = AppManager.shared
        var groups = Array(manager.activeGroups)
        // A job whose outcome is still landing keeps
        // its bar/spinner through the gap instead of
        // flickering off before the toast/card.
        for (bundleID, group) in self.rowProgressGroups
        where self.finishUnknownDeadlines[bundleID] != nil
            && manager.activeGroups[bundleID] == nil
        {
            groups.append((bundleID, group))
        }

        for (bundleID, group) in groups
        {
            let shared = group.sharedContext
            let kind = manager.activeOperationKind(forBundleID: bundleID)
                ?? self.rowOperationKinds[bundleID]
                ?? shared.operationKind
            let isInstallKind = ["install", "update", "reinstall"].contains(kind ?? "")
                || (kind == nil && shared.pendingAppName != nil)
            guard isInstallKind, !shared.downloadCancelledByUser else { continue }

            let step = group.currentStep
            if shared.downloadSourceIsLocalFile
                || shared.downloadFinishedAt != nil
                || (step != nil && step != .downloadApp)
            {
                spins = true
                continue
            }
            // Preparing, or waiting on the
            // unsupported-version confirmation: no
            // bar at 0% (Ann 2026-12-20).
            if step == nil || !shared.networkDownloadStarted { continue }
            if shared.downloadFailed { continue }
            if let result = group.results[bundleID], case .failure = result { continue }
            if group.error != nil { continue }
            addDownload(receivedBytes: shared.downloadBytesWritten,
                        expectedBytes: shared.downloadBytesExpected)
        }

        for download in self.linkDownloadCards.values
        {
            addDownload(receivedBytes: download.progress.received,
                        expectedBytes: download.progress.expected)
        }

        // The bar lives on this page's navigation
        // bar, which pushed pages share: only show
        // it while this page itself is on top.
        self.downloadProgressView.isHidden = !hasDownload
            || self.navigationController?.topViewController !== self
        if hasDownload, expected > 0
        {
            // Glide between the 0.25s paint ticks
            // instead of jumping (Ann 2026-12-20).
            // A fresh download starting behind the
            // last one's value snaps, never rewinds
            // through an animation.
            let target = Float(min(received / expected, 1))
            if target >= self.downloadProgressView.progress
            {
                self.downloadProgressView.setProgress(target, animated: true)
            }
            else
            {
                self.downloadProgressView.setProgress(target, animated: false)
            }
        }
        self.navigationItem.leftBarButtonItem?.isIndicatingActivity = spins
    }

    /// Queue the retry prompt; the captured retry
    /// travels with it, so bookkeeping clearing
    /// its own copy while it waits cannot lose
    /// it. A newer job for the app wins.
    private func enqueueDownloadFailurePrompt(key: String,
                                              promptID: UUID,
                                              resumeEntries: [String: UUID],
                                              temporaryURLs: [URL] = [])
    {
        dispatchPrecondition(condition: .onQueue(.main))
        let retry = self.failureRetries[key]
        // Latest prompt owns the row's retry. A
        // newer job booking removes the marker,
        // and a newer failure replaces it: a
        // queued older prompt then neither retries
        // over the newer job nor clears its retry
        // registration (Ann 2026-12-20 audit).
        self.downloadFailureCardIDs[key] = promptID
        DownloadFailurePromptCenter.enqueue(
            identity: promptID.uuidString,
            resumeEntries: resumeEntries,
            temporaryURLs: temporaryURLs,
            onRetry: { [weak self] in
                guard let self, let retry,
                      self.downloadFailureCardIDs[key] == promptID
                else { return }
                let rowID = self.failureRowBundleID(forKey: key)
                // A link job under a fresh temporary
                // key is still the same download: an
                // older prompt must not start it again
                // while that newer attempt is live
                // (Ann 2026-12-20 audit).
                if case .link(let url, _) = retry,
                   self.linkJobs.values.contains(where: { $0.url == url })
                {
                    return
                }
                guard !self.hasLiveJob(for: key),
                      rowID.map({ !self.hasLiveJob(for: $0) }) ?? true
                else { return }
                if !self.retryFailure(bundleID: key, retry: retry)
                {
                    // Target gone; resume data stays.
                    if self.downloadFailureCardIDs[key] == promptID
                    {
                        self.failureRetries[key] = nil
                        self.downloadFailureCardIDs[key] = nil
                    }
                }
            },
            onDecline: { [weak self] in
                guard let self else { return }
                // Only the latest prompt clears the
                // registration, and only if no newer
                // job took the row meanwhile.
                if self.downloadFailureCardIDs[key] == promptID
                {
                    self.downloadFailureCardIDs[key] = nil
                    if !self.hasLiveJob(for: key)
                    {
                        self.failureRetries[key] = nil
                    }
                }
                self.collectionView.reloadData()
            }
        )
    }

    /// Captures what a failure of the job now running
    /// on this row/card re-runs (Ann 2026-12-14),
    /// from the job's real operation kind — the
    /// progress channel alone guesses wrong: the
    /// refresh channel also carries activate /
    /// deactivate / delete / backup / restore /
    /// resign, and the install channel also carries
    /// reinstall and local-file installs. Only a
    /// true refresh and a source install/update earn
    /// a retry here; link and local-file jobs
    /// register their own, everything else gets the
    /// close badge only. No kind recorded yet (group
    /// booked ahead of the pipeline) captures
    /// nothing; a later sync retries.
    private func captureFailureRetry(bundleID: String, kind: RowProgressKind, group: RefreshGroup? = nil)
    {
        let manager = AppManager.shared
        let group = group ?? manager.activeGroups[bundleID]
        // The group's seeded kind survives the
        // preparing phase (minimuxer gate / preflight
        // run before the progress dictionaries record
        // anything), so settlement can still capture
        // the retry (Ann 2026-12-20 audit).
        switch manager.activeOperationKind(forBundleID: bundleID) ?? group?.sharedContext.operationKind
        {
        case "refresh" where kind == .refresh:
            self.failureRetries[bundleID] = .refresh
        case "reinstall":
            // Cache-missing reinstall truly downloads
            // (Ann 2026-12-20); a cached reinstall is
            // a local file. The exact version the
            // download targeted wins when known.
            if group?.sharedContext.downloadSourceIsLocalFile == false,
               self.installedApp(matching: bundleID) != nil
            {
                if let versionID = group?.sharedContext.downloadRetryVersionID
                {
                    self.failureRetries[bundleID] = .storeVersion(versionID)
                }
                else
                {
                    self.failureRetries[bundleID] = .reinstall
                }
            }
        case "install", "update":
            // A local-file install re-runs from its
            // file, registered on failure — never
            // from the store, which would install a
            // different package (and, for a
            // custom-bundle-ID clone, a second app).
            if group?.sharedContext.downloadSourceIsLocalFile == true
            {
                return
            }
            if let versionID = group?.sharedContext.downloadRetryVersionID
            {
                self.failureRetries[bundleID] = .storeVersion(versionID)
            }
            else if self.storeApp(matching: bundleID) != nil
            {
                self.failureRetries[bundleID] = .storeInstall
            }
        default:
            break
        }
    }

    /// Signing/install failure of a source
    /// install/update: keep the downloaded
    /// package in the retry directory so the
    /// failure card's retry reuses it instead
    /// of downloading again (Ann 2026-12-28).
    /// Download/unpack failures never reach
    /// here — they keep the resume prompt.
    private func keepStorePackageForRetry(bundleID: String, group: RefreshGroup?)
    {
        guard let group,
              group.sharedContext.downloadFinishedAt != nil,
              !group.sharedContext.downloadOrUnpackFailed,
              let packageURL = group.sharedContext.downloadedPackageURL,
              FileManager.default.fileExists(atPath: packageURL.path)
        else { return }
        let versionID: URL?
        switch self.failureRetries[bundleID]
        {
        case .storeInstall:
            versionID = nil
        case .storeVersion(let id):
            versionID = id
        case .downloadedStore(_, let id):
            versionID = id
        default:
            return
        }
        // Already our kept copy (a retry that
        // failed again): just re-register it.
        if packageURL.path.hasPrefix(Self.retryPackagesDirectory.path)
        {
            self.failureRetries[bundleID] = .downloadedStore(packageURL, versionID)
            return
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            let keptURL = Self.keepLocalPackageForRetry(at: packageURL)
            await MainActor.run {
                guard let self, let keptURL else { return }
                // Only upgrade a still-standing store
                // failure; a newer job or a dismissal
                // meanwhile owns the row now.
                switch self.failureRetries[bundleID]
                {
                case .storeInstall, .storeVersion, .downloadedStore:
                    if case .downloadedStore(let oldURL, _) = self.failureRetries[bundleID], oldURL != keptURL
                    {
                        self.discardDownloadedPackage(at: oldURL)
                    }
                    self.failureRetries[bundleID] = .downloadedStore(keptURL, versionID)
                    self.collectionView.reloadData()
                default:
                    self.discardDownloadedPackage(at: keptURL)
                }
            }
        }
    }

    private func syncRowProgress()
    {
        let manager = AppManager.shared
        var activeKinds = [String: RowProgressKind]()
        for bundleID in manager.installationProgress.keys
        {
            activeKinds[bundleID] = .install
        }
        for bundleID in manager.refreshProgress.keys where activeKinds[bundleID] == nil
        {
            // The refresh channel also carries
            // delete/remove (Ann 2026-12-20): booked
            // as refresh they painted 准备中 / 0%.
            let operationKind = manager.activeOperationKind(forBundleID: bundleID)
            activeKinds[bundleID] = ["deleteApp", "removeApp", "removeDeactivatedApp"].contains(operationKind ?? "")
                ? .delete : .refresh
        }

        // Ann's fork (2026-12-07): a live group books the
        // job too. The dictionaries are written
        // synchronously on pipeline threads while their
        // deliveries hop through the main queue, and
        // back-to-back jobs can cross the two channels -
        // device-traced 2026-12-07: an overwrite install
        // whose start delivery found both dictionaries
        // momentarily empty was never booked at all (no
        // kind, no timer, no paint for the whole job),
        // while its group registration, applied on the
        // main queue when the job started and removed the
        // same way when it ended, bracketed the job
        // exactly. The kind follows the group's own
        // context: an install seeds a pending-app name at
        // group creation, a refresh never does.
        for (bundleID, group) in manager.activeGroups where activeKinds[bundleID] == nil
        {
            activeKinds[bundleID] = group.sharedContext.pendingAppName != nil ? .install : .refresh
        }


        // Jobs that vanished have finished; settle their rows.
        // A link job painting on an installed row is
        // booked by hand during its download phase,
        // before AppManager knows it exists — it is
        // not finished just because the dictionaries
        // lack it (Ann 2026-12-14).
        for bundleID in Set(self.rowProgressKinds.keys).subtracting(activeKinds.keys)
        {
            if self.linkJobs[bundleID]?.rowBundleID == bundleID,
               self.linkDownloadCards[bundleID] != nil || self.linkInstallGroups[bundleID] != nil
            {
                continue
            }
            self.finishRowProgress(for: bundleID)
        }
        for (bundleID, group) in manager.activeGroups
        {
            if let operationKind = manager.activeOperationKind(forBundleID: bundleID)
                ?? group.sharedContext.operationKind
            {
                self.rowOperationKinds[bundleID] = operationKind
            }
        }
        for (bundleID, kind) in activeKinds where self.rowProgressKinds[bundleID] == nil
        {
            self.finishUnknownDeadlines[bundleID] = nil
            self.rowProgressKinds[bundleID] = kind
            self.rowProgressStages[bundleID] = 0
            self.rowProgressFailures[bundleID] = nil
            if kind == .delete
            {
                // Delete registers no group; a stale
                // group from the previous job must not
                // settle this one (Ann 2026-12-20).
                self.rowProgressGroups[bundleID] = nil
            }
            self.downloadFailureCardIDs[bundleID] = nil
            self.failureSubtitles[bundleID] = nil
            // Capture the retry for a failure of this
            // job (Ann 2026-12-14). A link job already
            // registered its own (URL + expected
            // identity); a local-file job registers on
            // failure, when its bundle ID is known.
            // A new job supersedes any previous
            // failure's retry on this row.
            if self.linkJobs[bundleID] == nil,
               !(manager.activeGroups[bundleID].map { group in self.linkInstallGroups.values.contains(where: { $0 === group }) } ?? false)
            {
                self.failureRetries[bundleID] = nil
                self.captureFailureRetry(bundleID: bundleID, kind: kind, group: manager.activeGroups[bundleID])
            }
            self.completingRowStageTexts[bundleID] = nil
            self.pendingCardIconArchive[bundleID] = nil
            // A link install covering this row is marked
            // covered the moment its bundle ID is known
            // (here, at booking), not when the row first
            // paints — an off-screen row must not earn
            // its own completion hold later
            // (Ann 2026-12-13).
            if let group = manager.activeGroups[bundleID],
               self.linkInstallGroups.values.contains(where: { $0 === group }),
               self.linkJobs[bundleID]?.rowBundleID != bundleID
            {
                self.linkCoveredBundleIDs.insert(bundleID)
            }
            else
            {
                self.linkCoveredBundleIDs.remove(bundleID)
            }
        }

        // A job booked from its group alone may not
        // have recorded its operation kind yet (the
        // pipeline sets progress after the group
        // registers), so its retry capture above found
        // nothing to go on. Retry the capture on
        // later syncs while the job runs; a job whose
        // kind earns no retry (activate, reinstall,
        // ...) simply never captures.
        for (bundleID, kind) in activeKinds where self.failureRetries[bundleID] == nil && self.linkJobs[bundleID] == nil
        {
            if let group = manager.activeGroups[bundleID],
               self.linkInstallGroups.values.contains(where: { $0 === group })
            {
                continue
            }
            self.captureFailureRetry(bundleID: bundleID, kind: kind, group: manager.activeGroups[bundleID])
        }

        // Ann's fork (2026-12-13): a kind booked from
        // the group alone can be wrong — an update
        // whose pending-app name was missing booked as
        // refresh and stayed that way (no "正在下载").
        // The installation
        // dictionary is authoritative once it lands:
        // correct refresh to install. The recorded
        // stage needs no reset: painting takes
        // max(recorded, install-mapped current step),
        // and a refresh-mapped stage never exceeds the
        // install-mapped index for the same step, so
        // the stage only moves forward. Failure wording
        // reads the kind at finish, so it follows.
        for bundleID in manager.installationProgress.keys where self.rowProgressKinds[bundleID] == .refresh
        {
            self.rowProgressKinds[bundleID] = .install
        }
        // Same correction for a delete booked as
        // refresh before its kind was recorded.
        // The stale group from the previous job goes
        // too, exactly as when booking a delete
        // directly: left in place, its old success
        // settled the delete and flashed a 100%
        // hold (Ann 2026-12-20 audit).
        for (bundleID, kind) in activeKinds where kind == .delete && self.rowProgressKinds[bundleID] == .refresh
        {
            self.rowProgressKinds[bundleID] = .delete
            self.rowProgressStages[bundleID] = 0
            self.rowProgressGroups[bundleID] = nil
        }

        self.syncPendingCards()

        let hasRunningCards = self.pendingCardIDs.contains { !self.pendingCardFailures.contains($0) }
        if activeKinds.isEmpty && !hasRunningCards && self.linkCardOrder.isEmpty
        {
            self.rowProgressTimer?.invalidate()
            self.rowProgressTimer = nil
        }
        else if self.rowProgressTimer == nil
        {
            // Fractions and pipeline steps change without
            // touching the dictionaries, so visible rows are
            // refreshed on a tick while anything runs.
            self.rowProgressTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                self?.refreshVisibleRowProgress()
            }
        }
        self.refreshVisibleRowProgress()
        self.refreshDownloadProgressBarAndSpinner()
    }

    /// Handover (Ann 2026-12-20): the moment a
    /// brand-new app's record lands (~99%) its real
    /// row joins the list, so the temporary install
    /// card retires the same tick and the real row
    /// paints the rest — 99% to the 100% hold to
    /// the countdown, one card throughout. The row
    /// is already booked by syncRowProgress (the
    /// install channel carries the real bundle ID);
    /// a failure after landing settles on the row.
    /// Link cards hand over in reconcileLinkJobs;
    /// failure cards stay.
    @discardableResult
    private func handOverLandedPendingCards(installedIDs: Set<String>) -> Bool
    {
        var changed = false
        for bundleID in self.pendingCardIDs
        where installedIDs.contains(bundleID)
            && !self.pendingCardFailures.contains(bundleID)
            && self.linkJobs[bundleID] == nil
        {
            self.pendingCardIDs.removeAll { $0 == bundleID }
            self.pendingCardStages[bundleID] = nil
            self.pendingCardIconLoads.remove(bundleID)
            self.pendingCardIconRetryDates[bundleID] = nil
            self.pendingCardIconArchive[bundleID] = nil
            self.completingCardIDs.remove(bundleID)
            self.failureSubtitles[bundleID] = nil
            changed = true
        }
        return changed
    }

    /// Tracks which running installs belong to apps
    /// with no row yet and keeps their temporary cards
    /// in step: a card appears when such an install
    /// starts, hands its place over to the real row
    /// when the install lands the app, and stays as a
    /// failure mark when the install fails.
    private func syncPendingCards()
    {
        let manager = AppManager.shared
        var runningInstalls = Set(manager.installationProgress.keys)

        // Ann's fork (2026-12-07): group-anchored
        // installs count as running too (see
        // syncRowProgress) - a live group whose context
        // carries a pending-app name is an install,
        // whether or not its dictionary entry arrived.
        for (bundleID, group) in manager.activeGroups where group.sharedContext.pendingAppName != nil
        {
            runningInstalls.insert(bundleID)
        }

        let fetchRequest = InstalledApp.fetchRequest()
        let installedIDs = Set(((try? DatabaseManager.shared.viewContext.fetch(fetchRequest)) ?? []).map(\.bundleIdentifier))

        var changed = self.handOverLandedPendingCards(installedIDs: installedIDs)

        for bundleID in runningInstalls where !installedIDs.contains(bundleID) && !self.pendingCardIDs.contains(bundleID)
        {
            // A link install already has its card under
            // the synthetic key; the pipeline job must
            // not book a second one under the real
            // bundle ID. Identity, not name: the two
            // registration channels (progress dictionary,
            // active groups) can cross, so check both
            // (Ann 2026-12-13, one card).
            if let progress = manager.installationProgress[bundleID],
               self.linkInstallGroups.values.contains(where: { $0.progress === progress })
            {
                continue
            }
            if let group = manager.activeGroups[bundleID],
               self.linkInstallGroups.values.contains(where: { $0 === group })
            {
                continue
            }
            self.pendingCardIDs.append(bundleID)
            self.pendingCardStages[bundleID] = 0
            self.downloadFailureCardIDs[bundleID] = nil
            // Source install of a not-yet-installed
            // app: retry re-installs from the store
            // app (Ann 2026-12-14), captured from the
            // real operation kind like the rows. A
            // local-file card's retry registers on
            // failure instead, even when a source
            // carries the same bundle ID.
            self.captureFailureRetry(bundleID: bundleID, kind: .install, group: manager.activeGroups[bundleID])
            self.pendingCardFailures.remove(bundleID)
            self.completingCardIDs.remove(bundleID)
            self.pendingCardIconArchive[bundleID] = nil
            changed = true
        }

        // Same late capture as the rows: a card booked
        // before its operation kind was recorded picks
        // its retry up on a later sync.
        for bundleID in self.pendingCardIDs where runningInstalls.contains(bundleID)
            && self.failureRetries[bundleID] == nil && self.linkJobs[bundleID] == nil
        {
            self.captureFailureRetry(bundleID: bundleID, kind: .install, group: manager.activeGroups[bundleID])
        }

        for bundleID in self.pendingCardIDs where !runningInstalls.contains(bundleID) && self.linkDownloadCards[bundleID] == nil && self.linkInstallGroups[bundleID] == nil
        {
            if installedIDs.contains(bundleID)
            {
                // The app landed. Hold the card at a
                // full 100% for a beat, then its real
                // row takes over (Ann 2026-12-13).
                if self.completingCardIDs.contains(bundleID)
                {
                    continue
                }
                self.completingCardIDs.insert(bundleID)
                self.refreshPendingCards()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    guard let self, self.completingCardIDs.contains(bundleID) else { return }
                    self.completingCardIDs.remove(bundleID)
                    // A new job for the same app may have
                    // started during the hold; its card is
                    // the same ID and must stay.
                    let manager = AppManager.shared
                    guard manager.installationProgress[bundleID] == nil,
                          manager.activeGroups[bundleID]?.sharedContext.pendingAppName == nil
                    else { return }
                    self.pendingCardIDs.removeAll { $0 == bundleID }
                    self.pendingCardStages[bundleID] = nil
                    self.pendingCardFailures.remove(bundleID)
                    self.pendingCardIconLoads.remove(bundleID)
                    self.pendingCardIconRetryDates[bundleID] = nil
                    self.pendingCardIconArchive[bundleID] = nil
                    self.failureSubtitles[bundleID] = nil
                    self.failureRetries[bundleID] = nil
                    self.collectionView.collectionViewLayout.invalidateLayout()
                    self.refreshPendingCards()
                }
            }
            else if !self.pendingCardFailures.contains(bundleID)
            {
                // The job ended without landing the app:
                // a failure if its group says so, else
                // the card has nothing left to stand for.
                let group = self.rowProgressGroups[bundleID]
                var resultError: Error?
                if let result = group?.results[bundleID], case .failure(let error) = result
                {
                    resultError = error
                }
                // Outcome not written yet (progress
                // cleared a beat before the result):
                // leave the card booked; finishRowProgress
                // rechecks and settles, then this runs
                // again (Ann 2026-12-20 audit). A card
                // whose finish already exhausted its
                // rechecks settles below instead.
                if group != nil, group?.results[bundleID] == nil, group?.error == nil,
                   group?.sharedContext.downloadCancelledByUser != true,
                   self.rowProgressKinds[bundleID] != nil
                {
                    continue
                }
                let failed: Bool
                if group?.sharedContext.downloadCancelledByUser == true
                    || Self.isCancellation(resultError)
                    || Self.isCancellation(group?.error)
                {
                    // A dialog/preflight cancellation:
                    // the card just goes away, no
                    // failure mark, no prompt.
                    failed = false
                }
                else if resultError != nil
                {
                    failed = true
                }
                else if group?.results[bundleID] == nil, group?.error != nil
                {
                    failed = true
                }
                else if group != nil, group?.results[bundleID] == nil,
                        ["install", "update", "reinstall"].contains(group?.sharedContext.operationKind ?? "")
                {
                    // No result and no error after the
                    // finish rechecks: a failure, never
                    // a success (Ann 2026-12-20 audit).
                    failed = true
                }
                else
                {
                    failed = false
                }

                if self.downloadFailureCardIDs[bundleID] != nil
                {
                    // Download/unpack failure: the
                    // retry prompt owns it now (Ann
                    // 2026-12-20) — no failure card,
                    // and the retry registration and
                    // marker stay until the answer.
                    self.pendingCardIDs.removeAll { $0 == bundleID }
                    self.pendingCardStages[bundleID] = nil
                    self.pendingCardIconLoads.remove(bundleID)
                    self.pendingCardIconRetryDates[bundleID] = nil
                    self.pendingCardIconArchive[bundleID] = nil
                    self.failureSubtitles[bundleID] = nil
                    changed = true
                }
                else if failed
                {
                    self.keepStorePackageForRetry(bundleID: bundleID, group: group)
                    self.pendingCardFailures.insert(bundleID)
                    changed = true
                }
                else
                {
                    self.pendingCardIDs.removeAll { $0 == bundleID }
                    self.pendingCardStages[bundleID] = nil
                    self.pendingCardIconLoads.remove(bundleID)
                    self.pendingCardIconRetryDates[bundleID] = nil
                    self.pendingCardIconArchive[bundleID] = nil
                    self.failureSubtitles[bundleID] = nil
                    self.failureRetries[bundleID] = nil
                    changed = true
                }
            }
        }

        if changed
        {
            // Ann's fork (2026-12-06): if the Active
            // section's footer is on screen, put the
            // new card set into it right away — a
            // layout invalidation alone only resizes
            // the footer's frame, it does not rebuild
            // its contents, so the card would wait for
            // a re-vend that may never come.
            if let footerView = self.pendingFooterView
            {
                footerView.setCardIDs(self.visiblePendingCardIDs) { bundleID in
                    self.makePendingCardView(bundleID: bundleID)
                }
                self.refreshPendingCards()
            }
            self.collectionView.collectionViewLayout.invalidateLayout()
        }
    }

    private func finishRowProgress(for bundleID: String)
    {
        let kind = self.rowProgressKinds[bundleID]
        // Delete registers no group; any group found
        // here is a previous job's and must not
        // settle this one (Ann 2026-12-20 audit).
        let group = kind == .delete
            ? nil
            : self.rowProgressGroups[bundleID] ?? AppManager.shared.activeGroups[bundleID]
        let operationKind = self.rowOperationKinds[bundleID]
            ?? AppManager.shared.activeOperationKind(forBundleID: bundleID)
            ?? group?.sharedContext.operationKind
        var resultError: Error?
        var succeeded = false
        if let result = group?.results[bundleID]
        {
            switch result
            {
            case .success: succeeded = true
            case .failure(let error): resultError = error
            }
        }
        let cancelledByUser = group?.sharedContext.downloadCancelledByUser == true
        let cancelled = cancelledByUser
            || Self.isCancellation(resultError)
            || Self.isCancellation(group?.error)
        let knownFailure = resultError != nil || group?.error != nil
        // No result and no error yet: progress is
        // cleared a beat before the result is
        // written, and reading that gap as success
        // flashed 100% over real failures and ate
        // their retry (Ann 2026-12-20 audit). Group
        // jobs (install/update/reinstall/refresh)
        // wait for the outcome, bounded; progress-
        // only jobs (activate/delete/...) never
        // write one and settle as before.
        let isGroupJob = group != nil
            || ["install", "update", "reinstall", "refresh"].contains(operationKind ?? "")
        if isGroupJob, !succeeded, !knownFailure, !cancelled
        {
            let deadline = self.finishUnknownDeadlines[bundleID]
                ?? Date().addingTimeInterval(2)
            if Date() < deadline
            {
                self.finishUnknownDeadlines[bundleID] = deadline
                let deferredGroup = group
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    guard let self, self.rowProgressKinds[bundleID] != nil else { return }
                    // A new job for the same app booked
                    // over the gap: abandon this finish
                    // and book the new job cleanly
                    // instead of settling it as the old.
                    if let current = self.rowProgressGroups[bundleID],
                       let deferredGroup, current !== deferredGroup
                    {
                        self.rowProgressKinds[bundleID] = nil
                        self.rowProgressStages[bundleID] = nil
                        self.finishUnknownDeadlines[bundleID] = nil
                        self.syncRowProgress()
                        return
                    }
                    self.finishRowProgress(for: bundleID)
                }
                return
            }
        }
        self.finishUnknownDeadlines[bundleID] = nil
        self.rowProgressKinds[bundleID] = nil
        self.rowProgressStages[bundleID] = nil
        self.rowOperationKinds[bundleID] = nil
        let wasLinkCovered = self.linkCoveredBundleIDs.remove(bundleID) != nil

        // Exhausted rechecks with still no outcome
        // settle as failure, never success.
        var failed = knownFailure || (isGroupJob && !succeeded && !cancelled && group != nil)
        if let group
        {
            // Keep the revealed icon card-side before
            // the group goes away, so a failure card
            // never regresses to the grid tile
            // (Ann 2026-12-13).
            if let icon = group.sharedContext.pendingAppIcon
            {
                self.pendingCardIconArchive[bundleID] = icon
            }
            // A link-covered row's failure mark is the
            // temporary card's, retry included; writing
            // the row's own mark too left two marks to
            // dismiss, the row's without a retry
            // (Ann 2026-12-14).
            // Cancellation (preflight / unsupported-
            // version / confirm / customization
            // dialog, manual refusal) settles
            // silently: no failure mark, no prompt
            // (Ann 2026-12-20).
            if cancelled
            {
                failed = false
                if !wasLinkCovered
                {
                    self.failureRetries[bundleID] = nil
                }
            }
            else
            {
                // Download/unpack failure (Ann
                // 2026-12-20): the unified retry
                // prompt only — no failure card/row
                // mark. Only the download/unpack
                // operation's own mark classifies it:
                // preflight / login / loopback
                // preparation before it and signing/
                // install after it keep their failure
                // card and real reason. A link-covered
                // row's failure is the link card's to
                // settle (and prompt); the resign-host
                // screen prompts with its own retry.
                let isDownloadFailure = failed && !wasLinkCovered && kind == .install
                    && self.linkJobs[bundleID] == nil
                    && group.isDownloadOrUnpackFailure
                if isDownloadFailure
                {
                    self.failureSubtitles[bundleID] = nil
                    if group.sharedContext.downloadFailurePromptHandledExternally
                    {
                        self.downloadFailureCardIDs[bundleID] = group.sharedContext.downloadFailurePromptID ?? UUID()
                    }
                    else
                    {
                        // Recapture now the exact
                        // version/resume keys are known;
                        // booking may have guessed
                        // storeInstall before the
                        // download step ran.
                        self.captureFailureRetry(bundleID: bundleID, kind: .install, group: group)
                        self.enqueueDownloadFailurePrompt(
                            key: bundleID,
                            promptID: group.sharedContext.downloadFailurePromptID ?? UUID(),
                            resumeEntries: group.sharedContext.downloadResumeEntries,
                            temporaryURLs: [group.sharedContext.downloadTemporaryDirectory].compactMap { $0 }
                        )
                    }
                }
                else if failed, !wasLinkCovered
                {
                    self.keepStorePackageForRetry(bundleID: bundleID, group: group)
                    self.rowProgressFailures[bundleID] = (kind == .refresh) ? "续签失败" : "安装失败"
                    if group.sharedContext.downloadFailed
                    {
                        self.failureSubtitles[bundleID] = "下载失败"
                    }
                }
            }
            self.rowProgressGroups[bundleID] = nil
        }
        else if cancelled
        {
            self.failureRetries[bundleID] = nil
        }

        if succeeded
        {
            self.failureRetries[bundleID] = nil
            // Installed/refreshed through another
            // channel: a stale link retry for this
            // app must not invite a re-download of
            // an old package. The expected ID is
            // resolved to its row first (custom IDs).
            for (key, retry) in Array(self.failureRetries)
            {
                if case .link(_, let expected) = retry, let expected,
                   self.linkJobs[key] == nil,
                   self.resolvedRowBundleID(forExpectedBundleID: expected.bundleID) == bundleID
                {
                    self.failureRetries[key] = nil
                }
            }
        }

        // Temporary cards settle against the same
        // outcome (the async recheck path reaches
        // here outside syncRowProgress).
        self.syncPendingCards()

        // Success hold (Ann 2026-12-13): sit at a full
        // 100% for a beat before the reload hands the
        // row back to its countdown. A link-covered row
        // skips it — its card is holding instead, and
        // two full progresses is the double display
        // being removed. Failure and cancellation
        // never wait.
        // Deletion has no percentage and no success
        // hold: the row simply goes (Ann 2026-12-20).
        if succeeded, !wasLinkCovered, kind != nil, kind != .delete
        {
            self.completingRowStageTexts[bundleID] = Self.rowStageNames(kind: kind ?? .install).last
            self.refreshVisibleRowProgress()
            self.refreshDownloadProgressBarAndSpinner()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self, self.completingRowStageTexts[bundleID] != nil else { return }
                self.completingRowStageTexts[bundleID] = nil
                // A new job may have started during the
                // hold; it owns the row now.
                guard self.rowProgressKinds[bundleID] == nil else { return }
                self.collectionView.reloadData()
            }
            return
        }

        // Reconfiguring hands finished rows back to their
        // countdown (or to the failure mark) in one pass.
        self.collectionView.reloadData()
        self.refreshDownloadProgressBarAndSpinner()
    }

    /// Whether this job is still in its download
    /// phase (preparing / downloading / unpacking):
    /// rows paint still and temporary cards stay
    /// hidden; the top bar (downloading) and the
    /// top-left spinner (unpacking) carry it
    /// instead (Ann 2026-12-20). Local files are
    /// exempt — hiding their card would leave the
    /// import with only the spinner.
    private func isDownloadPhase(bundleID: String) -> Bool
    {
        if self.linkDownloadCards[bundleID] != nil
        {
            return true
        }
        if self.rowProgressKinds[bundleID] == .refresh
            || self.rowProgressKinds[bundleID] == .delete
        {
            return false
        }
        let group = self.linkInstallGroups[bundleID]
            ?? self.rowProgressGroups[bundleID]
            ?? AppManager.shared.activeGroups[bundleID]
        guard let group else { return false }
        if self.linkInstallGroups[bundleID] == nil,
           group.sharedContext.downloadSourceIsLocalFile
        {
            return false
        }
        let step = group.currentStep
        return step == nil || step == .downloadApp
    }

    /// Temporary cards actually on screen: download-
    /// phase cards are booked but hidden until
    /// unpacking finishes; failure and success-hold
    /// cards always show.
    private var visiblePendingCardIDs: [String]
    {
        return self.pendingCardIDs.filter { bundleID in
            self.pendingCardFailures.contains(bundleID)
                || self.completingCardIDs.contains(bundleID)
                || !self.isDownloadPhase(bundleID: bundleID)
        }
    }

    /// Download-phase still paint (Ann 2026-12-20):
    /// the installed row looks exactly at rest —
    /// real icon, version subtitle, countdown pill —
    /// with the pill's action blocked so a stray tap
    /// cannot refresh/activate over the download.
    private func paintStillRow(_ banner: AppBannerView, bundleID: String)
    {
        banner.resetRowProgress()
        banner.hideInstallIconPlaceholder()
        if let pill = self.rowRestingPills[bundleID]
        {
            // Write only on change, without animation:
            // re-setting the day-count title every
            // tick made it roll like a percentage
            // (Ann 2026-12-20 audit).
            UIView.performWithoutAnimation {
                if banner.button.title(for: .normal) != pill.title
                {
                    banner.button.setTitle(pill.title, for: .normal)
                }
                if banner.button.tintColor != pill.tint
                {
                    banner.button.tintColor = pill.tint
                }
                if banner.buttonLabel.text != pill.label
                {
                    banner.buttonLabel.text = pill.label
                }
                banner.buttonLabel.isHidden = pill.labelHidden
            }
        }
        if banner.subtitleLabel.text != self.rowVersions[bundleID]
        {
            banner.subtitleLabel.text = self.rowVersions[bundleID]
        }
        banner.isPillActionBlocked = true
    }

    /// Every pipeline cancellation surfaces as a
    /// CancellationError (OperationError.cancelled
    /// is one), preflight / unsupported-version /
    /// confirm dialogs included; none of them is a
    /// download failure (2026-12-20 audit).
    private static func isCancellation(_ error: Error?) -> Bool
    {
        return error is CancellationError
    }

    private func refreshVisibleRowProgress()
    {
        // A link job may need to move cards/rows once
        // the package's real (or post-customization
        // final) bundle ID is known (Ann 2026-12-14).
        self.reconcileLinkJobs()

        // A brand-new app lands in the database at
        // ~99% without touching the progress
        // dictionaries, so the handover check rides
        // the paint tick (Ann 2026-12-20).
        if self.pendingCardIDs.contains(where: { !self.pendingCardFailures.contains($0) && self.linkJobs[$0] == nil })
        {
            let fetchRequest = InstalledApp.fetchRequest()
            let installedIDs = Set(((try? DatabaseManager.shared.viewContext.fetch(fetchRequest)) ?? []).map(\.bundleIdentifier))
            if self.handOverLandedPendingCards(installedIDs: installedIDs)
            {
                if let footerView = self.pendingFooterView
                {
                    footerView.setCardIDs(self.visiblePendingCardIDs) { bundleID in
                        self.makePendingCardView(bundleID: bundleID)
                    }
                }
                self.collectionView.collectionViewLayout.invalidateLayout()
            }
        }

        for cell in self.collectionView.visibleCells
        {
            guard let cell = cell as? InstalledAppCollectionViewCell,
                  let bundleID = cell.bundleIdentifier else { continue }
            let paints = self.rowProgressKinds[bundleID] != nil || self.rowProgressFailures[bundleID] != nil || self.completingRowStageTexts[bundleID] != nil
            guard paints else { continue }
            self.updateRowProgress(for: cell, bundleID: bundleID)
        }
        self.refreshPendingCards()
        self.refreshDownloadProgressBarAndSpinner()
    }


    /// Ann (2026-12-13): byte counts for the download
    /// subtitle, compact like "352KB/3MB".
    private static func byteText(_ bytes: Int64) -> String
    {
        let units = ["B", "KB", "MB", "GB"]
        var value = Double(max(0, bytes))
        var unit = 0
        while value >= 1024, unit < units.count - 1
        {
            value /= 1024
            unit += 1
        }
        // Rounding must not strand the value at the
        // unit boundary: 1023.6KB is 1.0MB, 999.95MB
        // is 1.0GB, never "1024KB" / "1000MB"
        // (Ann 2026-12-13).
        while unit < units.count - 1
        {
            let decimals = value >= 100 || unit == 0 ? 0 : 1
            let factor = pow(10.0, Double(decimals))
            let rounded = (value * factor).rounded() / factor
            guard rounded >= 1000 else { break }
            value /= 1024
            unit += 1
        }
        let text: String
        if value >= 100 || unit == 0
        {
            text = String(format: "%.0f", value)
        }
        else if (value * 10).rounded() / 10 >= 100
        {
            text = String(format: "%.0f", value)
        }
        else
        {
            text = String(format: "%.1f", value)
        }
        return text + units[unit]
    }

    /// Download subtitle bytes, one format for the link
    /// card and the pipeline alike (Ann 2026-12-13):
    /// received clamped to the total (a lying
    /// Content-Length must not print "50MB/46MB"),
    /// zero bytes still prints ("正在下载 · 0B", never a
    /// blank line), and while paused the stage word
    /// already says 已暂停, so the subtitle is bytes
    /// only.
    private static func downloadSubtitle(received: Int64, expected: Int64, paused: Bool) -> String
    {
        let clamped = expected > 0 ? min(max(received, 0), expected) : max(received, 0)
        let bytes = expected > 0
            ? "\(Self.byteText(clamped))/\(Self.byteText(expected))"
            : Self.byteText(clamped)
        return paused ? bytes : "正在下载 · \(bytes)"
    }

    /// Ann (2026-12-13): what the card subtitle shows
    /// while a job runs — download bytes while
    /// downloading (zero bytes included, never blank);
    /// once the download lands, "下载完成 · 总大小"
    /// stays put until the version is known, then the
    /// version takes its place. No timed
    /// disappearance. A version already in hand (the
    /// store's, or the installed row's) shows right
    /// away instead — no "下载完成" flash in front of
    /// it. Nil leaves the label as it is.
    /// "version · bundleID" everywhere (Ann
    /// 2026-12-14): the resting row already reads that
    /// way, so progress/failure subtitles match instead
    /// of dropping the bundle ID mid-job. A synthetic
    /// link key never prints; the expected/real bundle
    /// ID stands in when known.
    private func versionSubtitle(version: String?, bundleID: String, shared: SharedPipelineContext?) -> String?
    {
        guard let version else { return nil }
        let realID = shared?.pendingFinalBundleID ?? shared?.pendingAppBundleID
            ?? self.linkJobs[bundleID]?.expected?.bundleID
            ?? (bundleID.hasPrefix("link-download-") ? nil : bundleID)
        guard let realID, !realID.isEmpty else { return version }
        return "\(version) · \(realID)"
    }

    private func jobSubtitle(shared: SharedPipelineContext?, stage: Int, localFile: Bool, fallbackVersion: String?, bundleID: String = "") -> String?
    {
        guard let shared else { return fallbackVersion }
        if stage == 1, !localFile, shared.downloadFinishedAt == nil
        {
            return Self.downloadSubtitle(received: shared.downloadBytesWritten,
                                         expected: shared.downloadBytesExpected,
                                         paused: shared.downloadPaused)
        }
        if let version = shared.pendingAppVersion ?? fallbackVersion
        {
            return self.versionSubtitle(version: version, bundleID: bundleID, shared: shared)
        }
        if shared.downloadFinishedAt != nil
        {
            // The byte counts outlive the download in
            // the shared context; an unknown total
            // falls back to what actually arrived.
            let total = shared.downloadBytesExpected > 0
                ? shared.downloadBytesExpected
                : shared.downloadBytesWritten
            return "下载完成 · \(Self.byteText(total))"
        }
        return nil
    }

    /// The link card's half of the same rule: its
    /// download ran outside the pipeline, so the
    /// finished size is kept per card and shown until
    /// the bundle yields the version (which
    /// jobSubtitle then returns instead).
    private func linkDownloadFinishedSubtitle(bundleID: String) -> String?
    {
        guard let bytes = self.linkDownloadFinishedBytes[bundleID] else { return nil }
        return "下载完成 · \(Self.byteText(bytes))"
    }

    /// Ann (2026-12-13): download fraction for the
    /// icon placeholder ring. Unknown totals estimate
    /// the same way DownloadAppOperation does
    /// (received / 100MB, capped at 0.95), so the
    /// ring never sits at zero.
    private static func downloadFraction(completed: Int64, total: Int64) -> Double
    {
        if total > 0
        {
            return min(max(Double(completed) / Double(total), 0), 1)
        }
        return min(0.95, Double(max(0, completed)) / (100 * 1024 * 1024))
    }

    /// Install-phase fraction for the card/row
    /// (Ann 2026-12-20): the download step weighs
    /// 16 of the pipeline's 100, and the card only
    /// appears once it is done, so rescale the
    /// remainder to start at 0% instead of popping
    /// in at 16%. Card paint only — pipeline
    /// weights and the source-detail pill keep the
    /// raw fraction. Refresh never downloads and
    /// is never rescaled (callers gate on kind).
    private func installFraction(_ progress: Progress) -> Double
    {
        return min(max((progress.fractionCompleted - 0.16) / 0.84, 0), 1)
    }

    /// A link job painting no card (Ann 2026-12-16,
    /// 不要重复画卡片): identity unknown yet, so
    /// neither the installed row nor a temporary
    /// card carries it — top bar only.
    private func isCardlessLinkJob(_ cardID: String) -> Bool
    {
        return self.linkJobs[cardID] != nil
            && self.linkJobs[cardID]?.rowBundleID == nil
            && !self.pendingCardIDs.contains(cardID)
    }

    /// The Range peek landed an identity for a
    /// cardless link download (Ann 2026-12-16):
    /// book it like a deep link that carried the
    /// identity from the start — installed and row
    /// free paints on the row, otherwise the
    /// temporary card appears with the real name.
    /// Display/matching only; the downloaded
    /// package's real bundle ID still wins later
    /// (reconcileLinkJobs), so a link whose target
    /// changed mid-download rekeys again then.
    private func applyPeekedIdentity(_ identity: LinkIdentityPeek.Identity, url: URL, token: String)
    {
        guard let cardID = self.linkJobs.first(where: { $0.value.token == token })?.key,
              var job = self.linkJobs[cardID],
              job.expected == nil,
              self.linkDownloadCards[cardID] != nil,
              self.isCardlessLinkJob(cardID)
        else { return }

        let expected = LinkExpectedIdentity(bundleID: identity.bundleID,
                                            name: identity.name,
                                            version: identity.version)
        job.expected = expected
        self.linkJobs[cardID] = job
        self.failureRetries[cardID] = .link(url, expected)
        if let name = identity.name, let download = self.linkDownloadCards[cardID]
        {
            self.linkDownloadCards[cardID] = (name: name, progress: download.progress)
        }

        let matchedRow = self.installedApp(matching: identity.bundleID)?.bundleIdentifier
        // Identity known: a same-app stale retry
        // from another channel gives way to this
        // live job.
        for staleKey in [identity.bundleID, matchedRow].compactMap({ $0 }) where staleKey != cardID
        {
            if self.rowProgressKinds[staleKey] == nil
            {
                self.failureRetries[staleKey] = nil
            }
        }
        let manager = AppManager.shared
        let rowBundleID = matchedRow.flatMap { row in
            (self.linkJobs[row] == nil && self.rowProgressKinds[row] == nil
             && manager.activeGroups[row] == nil
             && manager.installationProgress[row] == nil
             && manager.refreshProgress[row] == nil) ? row : nil
        }
        if let rowBundleID
        {
            self.rekeyLinkJob(from: cardID, to: rowBundleID, rowBundleID: rowBundleID)
        }
        else
        {
            // Not installed, or its row is busy with
            // another job (the existing 认卡抢行 rule:
            // wait on the temporary card, reconcile
            // moves it if the row frees up).
            self.pendingCardIDs.append(cardID)
            self.pendingCardStages[cardID] = 1
            self.collectionView.collectionViewLayout.invalidateLayout()
            self.syncRowProgress()
        }
    }

    /// The row a link failure belongs to, from its
    /// retry registration: a row booked under a
    /// temporary key still names its app here, as
    /// the installed row's bundle ID
    /// (Ann 2026-12-20 audit).
    private func failureRowBundleID(forKey key: String) -> String?
    {
        let expected: LinkExpectedIdentity?
        switch self.failureRetries[key]
        {
        case .link(_, let value), .downloadedLink(_, _, let value):
            expected = value
        default:
            expected = nil
        }
        if let expected
        {
            return self.resolvedRowBundleID(forExpectedBundleID: expected.bundleID)
        }
        return nil
    }

    /// Deletes a downloaded link package kept for
    /// retry. Only our own temporary download
    /// directory goes; the installed app and its
    /// Payloads resign cache are elsewhere
    /// (Ann 2026-12-20). A kept local package
    /// (below) goes the same way.
    private func discardDownloadedPackage(at fileURL: URL?)
    {
        guard let fileURL else { return }
        let directory = fileURL.deletingLastPathComponent()
        let temporaryDirectory = FileManager.default.temporaryDirectory
        let retryDirectory = Self.retryPackagesDirectory
        guard (directory.path.hasPrefix(temporaryDirectory.path) && directory.path != temporaryDirectory.path)
                || (directory.path.hasPrefix(retryDirectory.path) && directory.path != retryDirectory.path)
        else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    /// Local packages kept for failure retry live
    /// here, in a directory we own: the file
    /// picker's and share sheet's copies sit in
    /// the system temporary directory, which the
    /// system clears whenever it likes, so a
    /// retry tapped later found no package
    /// (Ann 2026-12-25). Application Support is
    /// not purged and not user-visible.
    private static var retryPackagesDirectory: URL
    {
        FileManager.default.applicationSupportDirectory.appendingPathComponent("RetryPackages", isDirectory: true)
    }

    /// Copies a local package into the retry
    /// directory before it enters the pipeline.
    /// Runs off the main thread; nil on failure,
    /// and the caller falls back to the original
    /// file (the old behaviour).
    private static func keepLocalPackageForRetry(at url: URL) -> URL?
    {
        let directory = Self.retryPackagesDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let destination = directory.appendingPathComponent(url.lastPathComponent)
        do
        {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: nil)
            try FileManager.default.copyItem(at: url, to: destination)
            return destination
        }
        catch
        {
            debugLog("[MyApps] Failed to keep local package for retry: \(error)")
            try? FileManager.default.removeItem(at: directory)
            return nil
        }
    }

    /// The installed row a link package's expected
    /// (original) bundle ID belongs to: it can equal
    /// an app's custom/resigned ID while its row
    /// sits under the original ID, so literal
    /// comparison misses it. installedApp(matching:)
    /// resolves the alias (exact match wins, so
    /// another app's row is never claimed); not
    /// installed yet, the literal ID stands.
    private func resolvedRowBundleID(forExpectedBundleID expectedID: String) -> String
    {
        self.installedApp(matching: expectedID)?.bundleIdentifier ?? expectedID
    }

    /// Clears a failure mark and every piece of its
    /// bookkeeping (Ann 2026-12-14): the temporary
    /// card goes away, an installed row returns to
    /// its countdown and detail entry. The app and
    /// its data are untouched.
    private func dismissFailure(bundleID: String, keepRetry: Bool = false)
    {
        // A settled failure mark beside another
        // channel's live job for the same app: ✕
        // closes only the mark, never the live
        // job's ledger (Ann 2026-12-20 audit). A
        // temporary-key mark names its app only in
        // the retry's expected identity, resolved
        // to its row, so the live check follows it
        // even under a custom ID.
        let failureRowID = self.failureRowBundleID(forKey: bundleID)
        let failureRowHasLiveJob = failureRowID.map { $0 != bundleID && self.hasLiveJob(for: $0) } ?? false
        if !keepRetry, self.hasLiveJob(for: bundleID) || failureRowHasLiveJob
        {
            if let failureRowID, failureRowID != bundleID
            {
                if case .downloadedLink(let fileURL, _, _) = self.failureRetries[bundleID]
                {
                    self.discardDownloadedPackage(at: fileURL)
                }
                else if case .localFile(let fileURL) = self.failureRetries[bundleID]
                {
                    self.discardDownloadedPackage(at: fileURL)
                }
                else if case .downloadedStore(let fileURL, _) = self.failureRetries[bundleID]
                {
                    self.discardDownloadedPackage(at: fileURL)
                }
                self.failureRetries[bundleID] = nil
            }
            self.rowProgressFailures[bundleID] = nil
            self.failureSubtitles[bundleID] = nil
            if self.pendingCardFailures.remove(bundleID) != nil
            {
                self.pendingCardIDs.removeAll { $0 == bundleID }
                self.pendingCardStages[bundleID] = nil
            }
            self.collectionView.collectionViewLayout.invalidateLayout()
            self.collectionView.reloadData()
            self.syncRowProgress()
            return
        }
        // keepRetry: retry paths with a confirm
        // dialog ahead keep the registration until
        // the job actually books.
        self.pendingCardIDs.removeAll { $0 == bundleID }
        self.pendingCardStages[bundleID] = nil
        self.pendingCardFailures.remove(bundleID)
        self.pendingCardIconLoads.remove(bundleID)
        self.pendingCardIconRetryDates[bundleID] = nil
        self.pendingCardIconArchive[bundleID] = nil
        self.completingCardIDs.remove(bundleID)
        self.rowProgressFailures[bundleID] = nil
        self.failureSubtitles[bundleID] = nil
        self.downloadFailureCardIDs[bundleID] = nil
        if !keepRetry
        {
            if case .downloadedLink(let fileURL, _, _) = self.failureRetries[bundleID]
            {
                self.discardDownloadedPackage(at: fileURL)
            }
            else if case .localFile(let fileURL) = self.failureRetries[bundleID]
            {
                self.discardDownloadedPackage(at: fileURL)
            }
            else if case .downloadedStore(let fileURL, _) = self.failureRetries[bundleID]
            {
                self.discardDownloadedPackage(at: fileURL)
            }
            self.failureRetries[bundleID] = nil
        }
        self.linkDownloadFinishedBytes[bundleID] = nil
        self.rowProgressGroups[bundleID] = nil
        self.linkJobs[bundleID] = nil
        self.collectionView.collectionViewLayout.invalidateLayout()
        self.collectionView.reloadData()
        self.refreshPendingCards()
    }

    /// The failure pill's tap (Ann 2026-12-14):
    /// re-runs the failed job from the information
    /// captured when it started. The mark clears
    /// first, so the card/row paints the new job
    /// from zero. When the retry target is gone
    /// (local file deleted, store app removed) the
    /// mark stays and a toast says why.
    /// Toasts go on the window with the host
    /// recomputed at show time, so they land even
    /// while this page is off-screen.
    private func showToastOnWindow(_ toast: ToastView)
    {
        let host = self.topmostHostViewController
        if let window = host.view.window
        {
            toast.show(in: window)
        }
        else
        {
            toast.show(in: host)
        }
    }

    private var topmostHostViewController: UIViewController
    {
        var host: UIViewController = self.tabBarController ?? self
        while let presented = host.presentedViewController
        {
            host = presented
        }
        return host
    }

    @discardableResult
    private func retryFailure(bundleID: String, retry capturedRetry: FailureRetry? = nil) -> Bool
    {
        // A stale failure mark beside another
        // channel's live job: retrying would start
        // a second job over it. A temporary-key
        // mark names its app only in the retry's
        // expected identity, resolved to its row,
        // so the live check follows it even under
        // a custom ID.
        let failureRowID = self.failureRowBundleID(forKey: bundleID)
        let failureRowHasLiveJob = failureRowID.map { $0 != bundleID && self.hasLiveJob(for: $0) } ?? false
        if self.hasLiveJob(for: bundleID) || failureRowHasLiveJob
        {
            if let failureRowID, failureRowID != bundleID
            {
                self.failureRetries[bundleID] = nil
            }
            return false
        }
        guard let retry = capturedRetry ?? self.failureRetries[bundleID] else { return false }
        let host = self.topmostHostViewController
        // No-target toasts go on the window.
        func showToast(_ toast: ToastView)
        {
            if let window = host.view.window
            {
                toast.show(in: window)
            }
            else
            {
                toast.show(in: host)
            }
        }
        switch retry
        {
        case .link(let url, let expected):
            // The new job clears the registration
            // as it books.
            self.dismissFailure(bundleID: bundleID, keepRetry: true)
            self.downloadAndSideload(from: url, expected: expected, presentingViewController: host) { _ in }
        case .downloadedLink(let fileURL, let url, let expected):
            self.dismissFailure(bundleID: bundleID, keepRetry: true)
            if FileManager.default.fileExists(atPath: fileURL.path)
            {
                // Reuse the downloaded package; only
                // signing/install runs again. A repeat
                // failure re-registers as downloadedLink
                // so closing its card still deletes the
                // temporary package (Ann 2026-12-20).
                self.sideloadApp(at: fileURL, presentingViewController: host, keepPackageForRetry: false) { [weak self] result in
                    guard let self else { return }
                    switch result
                    {
                    case .success:
                        self.discardDownloadedPackage(at: fileURL)
                    case .failure:
                        for (key, retry) in Array(self.failureRetries)
                        {
                            if case .localFile(let localURL) = retry, localURL == fileURL
                            {
                                self.failureRetries[key] = .downloadedLink(fileURL, url, expected)
                            }
                        }
                    }
                }
            }
            else
            {
                self.downloadAndSideload(from: url, expected: expected, presentingViewController: host) { _ in }
            }
        case .localFile(let url):
            guard FileManager.default.fileExists(atPath: url.path) else
            {
                showToast(ToastView(text: "原安装包已不在，无法重试", detailText: nil))
                return false
            }
            self.dismissFailure(bundleID: bundleID, keepRetry: true)
            self.sideloadApp(at: url, presentingViewController: host) { _ in }
        case .storeInstall, .storeVersion, .downloadedStore:
            // Kept package from the failed attempt,
            // reused when still there; gone, the
            // store path below downloads again
            // (Ann 2026-12-28).
            var keptPackageURL: URL?
            var capturedVersionID: URL?
            if case .downloadedStore(let fileURL, let versionID) = retry
            {
                capturedVersionID = versionID
                if FileManager.default.fileExists(atPath: fileURL.path)
                {
                    keptPackageURL = fileURL
                }
            }
            else if case .storeVersion(let versionID) = retry
            {
                capturedVersionID = versionID
            }
            // Exact version when captured (historical
            // version, compatible fallback, self
            // update); otherwise the store app's
            // current offer.
            var version: AppVersion?
            if let versionID = capturedVersionID
            {
                let context = DatabaseManager.shared.viewContext
                if let objectID = context.persistentStoreCoordinator?.managedObjectID(forURIRepresentation: versionID)
                {
                    version = try? context.existingObject(with: objectID) as? AppVersion
                }
                if version == nil, let keptPackageURL
                {
                    // Source dropped the version but
                    // the package is in hand: install
                    // from it directly.
                    self.dismissFailure(bundleID: bundleID, keepRetry: true)
                    self.sideloadApp(at: keptPackageURL, presentingViewController: host, keepPackageForRetry: false) { [weak self] result in
                        guard let self else { return }
                        switch result
                        {
                        case .success:
                            self.discardDownloadedPackage(at: keptPackageURL)
                        case .failure:
                            for (key, retry) in Array(self.failureRetries)
                            {
                                if case .localFile(let localURL) = retry, localURL == keptPackageURL
                                {
                                    self.failureRetries[key] = .downloadedStore(keptPackageURL, capturedVersionID)
                                }
                            }
                        }
                    }
                    return true
                }
                guard version != nil else
                {
                    showToast(ToastView(text: "源里已找不到这个应用，无法重试", detailText: nil))
                    return false
                }
            }
            let storeApp = version?.app ?? self.storeApp(matching: bundleID)
            guard version != nil || storeApp != nil else
            {
                showToast(ToastView(text: "源里已找不到这个应用，无法重试", detailText: nil))
                return false
            }
            // An installed row retries through the
            // update path, which preserves its custom
            // bundle ID; anything else re-installs.
            // A captured version updates to itself
            // even without a pending update (the
            // historical-version case).
            if let installedApp = self.installedApp(matching: bundleID),
               version != nil || installedApp.hasUpdate
            {
                self.dismissFailure(bundleID: bundleID, keepRetry: true)
                var group: RefreshGroup?
                group = AppManager.shared.update(installedApp, to: version, reusePackageURL: keptPackageURL, presentingViewController: host) { [weak self] result in
                    Task { @MainActor in
                        // Download/unpack failure: the
                        // unified retry prompt only
                        // (Ann 2026-12-20).
                        if case .success = result
                        {
                            self?.discardDownloadedPackage(at: keptPackageURL)
                        }
                        if case .failure(let error) = result, !(error is CancellationError),
                           group?.isDownloadOrUnpackFailure != true, let self
                        {
                            self.showToastOnWindow(ToastView(error: error, opensLog: true))
                        }
                        self?.reconfigureVisibleCells()
                    }
                }
                self.reconfigureVisibleCells()
                return true
            }
            self.dismissFailure(bundleID: bundleID, keepRetry: true)
            var group: RefreshGroup!
            group = AppManager.shared.install(.app((version as AppProtocol?) ?? storeApp!), reusePackageURL: keptPackageURL, presentingViewController: host) { [weak self] result in
                Task { @MainActor in
                    switch result
                    {
                    case .failure(let error) where error is CancellationError:
                        self?.reconfigureVisibleCells()
                    case .failure(let error):
                        // Download/unpack failure: the
                        // unified retry prompt only
                        // (Ann 2026-12-20).
                        if let self, !group.isDownloadOrUnpackFailure
                        {
                            self.showToastOnWindow(ToastView(error: error, opensLog: true))
                        }
                        self?.reconfigureVisibleCells()
                    case .success:
                        self?.discardDownloadedPackage(at: keptPackageURL)
                        self?.reconfigureVisibleCells()
                    }
                }
            }
            self.reconfigureVisibleCells()
        case .refresh:
            guard let installedApp = self.installedApp(matching: bundleID) else
            {
                self.dismissFailure(bundleID: bundleID)
                return true
            }
            self.dismissFailure(bundleID: bundleID)
            self.refresh(installedApp)
        case .reinstall:
            guard let installedApp = self.installedApp(matching: bundleID) else
            {
                self.dismissFailure(bundleID: bundleID)
                return true
            }
            self.dismissFailure(bundleID: bundleID, keepRetry: true)
            self.reinstallFromCache(installedApp, presentingViewController: host)
        }
        return true
    }

    /// Link jobs stack in start order
    /// (Ann 2026-12-13).
    private func noteLinkCardStarted(_ cardID: String)
    {
        self.linkCardOrder.removeAll { $0 == cardID }
        self.linkCardOrder.append(cardID)
    }

    private func noteLinkCardFinished(_ cardID: String)
    {
        self.linkCardOrder.removeAll { $0 == cardID }
    }

    /// The installed app a bundle ID belongs to,
    /// matching the original, customized or resigned
    /// ID — an app installed under a changed bundle
    /// ID is still the same row (Ann 2026-12-14).
    /// Exact original-ID matches win over alias
    /// matches. Matching only; never identity for
    /// the pipeline.
    private func installedApp(matching bundleID: String) -> InstalledApp?
    {
        let apps = (try? DatabaseManager.shared.viewContext.fetch(InstalledApp.fetchRequest())) ?? []
        if let exact = apps.first(where: { $0.bundleIdentifier == bundleID })
        {
            return exact
        }
        return apps.first(where: { $0.customBundleIdentifier == bundleID || $0.resignedBundleIdentifier == bundleID })
    }

    /// The store app for a bundle ID, if a source
    /// carries it — a source install/update retry
    /// re-installs from this (Ann 2026-12-14).
    private func storeApp(matching bundleID: String) -> StoreApp?
    {
        if let storeApp = self.installedApp(matching: bundleID)?.storeApp
        {
            return storeApp
        }
        let request = StoreApp.fetchRequest()
        request.predicate = NSPredicate(format: "%K == %@", #keyPath(StoreApp.bundleIdentifier), bundleID)
        request.fetchLimit = 1
        return (try? DatabaseManager.shared.viewContext.fetch(request))?.first
    }

    /// Whether an installed row is already owned by
    /// a job other than the given link job
    /// (Ann 2026-12-14): another link job painting
    /// on it, a booked row job whose group is not
    /// this job's, or an AppManager job registered
    /// under the row whose group/progress is not
    /// this job's. Anything unidentified counts as
    /// another job — waiting a tick is safe, stealing
    /// the row is not.
    private func rowIsOwnedByAnotherJob(_ row: String, thanLinkCard cardID: String) -> Bool
    {
        if cardID != row, self.linkJobs[row] != nil
        {
            return true
        }
        let ownGroup = self.linkInstallGroups[cardID]
        let manager = AppManager.shared
        if let group = manager.activeGroups[row], group !== ownGroup
        {
            return true
        }
        if self.rowProgressKinds[row] != nil, self.rowProgressGroups[row] !== ownGroup
        {
            return true
        }
        if let progress = manager.installationProgress[row],
           progress !== self.linkInstallProgresses[cardID]
        {
            return true
        }
        if manager.refreshProgress[row] != nil
        {
            return true
        }
        return false
    }

    /// Moves a link job's progress to the card/row
    /// its real target belongs on (Ann 2026-12-14).
    /// Runs on the paint tick: once the downloaded
    /// bundle yields the real bundle ID — and again
    /// once customization settles the final ID — the
    /// job paints on that app's installed row if
    /// there is one, else on its temporary card. A
    /// job already in the right place is untouched,
    /// so the common overwrite never flickers.
    private func reconcileLinkJobs()
    {
        for cardID in Array(self.linkInstallGroups.keys)
        {
            guard var job = self.linkJobs[cardID],
                  let shared = self.linkInstallGroups[cardID]?.sharedContext,
                  let targetID = shared.pendingFinalBundleID ?? shared.pendingAppBundleID
            else { continue }
            let desiredRow = self.installedApp(matching: targetID)?.bundleIdentifier
            if desiredRow == job.rowBundleID
            {
                job.lastReconciledTargetID = targetID
                self.linkJobs[cardID] = job
                continue
            }
            // Already reconciled onto a temporary
            // card for this target and the real row
            // has not landed yet: stay. Once it lands
            // (desiredRow appears, ~99%), fall through
            // and hand over to it the same tick, so
            // the temporary card and the real card
            // never coexist (Ann 2026-12-20).
            if job.lastReconciledTargetID == targetID, desiredRow == nil, job.rowBundleID == nil
            {
                continue
            }
            // Another job owns the desired row; keep
            // the temporary card rather than steal it
            // and overwrite that job's bookkeeping.
            // Not marked reconciled: a later tick
            // retries once the row frees up. The row
            // this job booked itself through AppManager
            // (its group registered under the real
            // bundle ID while the card still carries
            // the synthetic key) is its own, not
            // another job's — group/progress identity
            // tells them apart.
            if let desiredRow, self.rowIsOwnedByAnotherJob(desiredRow, thanLinkCard: cardID)
            {
                continue
            }
            job.lastReconciledTargetID = targetID
            self.linkJobs[cardID] = job
            self.rekeyLinkJob(from: cardID, to: desiredRow ?? ("link-download-" + UUID().uuidString), rowBundleID: desiredRow)
        }
    }

    /// Rekeys every piece of a link job's bookkeeping
    /// from its old card/row key to the new one,
    /// restoring the old row and booking the new
    /// row (or temporary card) in its place.
    private func rekeyLinkJob(from oldID: String, to newID: String, rowBundleID: String?)
    {
        // The card already carries the real bundle
        // ID and its row just landed (Ann
        // 2026-12-20): no rekey, just retire the
        // temporary card and book the real row.
        if oldID == newID, rowBundleID == newID, var job = self.linkJobs[oldID]
        {
            job.rowBundleID = rowBundleID
            self.linkJobs[oldID] = job
            let stage = self.pendingCardStages[oldID] ?? self.rowProgressStages[oldID] ?? 1
            self.pendingCardIDs.removeAll { $0 == oldID }
            self.pendingCardStages[oldID] = nil
            self.pendingCardFailures.remove(oldID)
            self.pendingCardIconLoads.remove(oldID)
            self.completingCardIDs.remove(oldID)
            self.linkCoveredBundleIDs.remove(oldID)
            self.rowProgressKinds[oldID] = .install
            self.rowProgressStages[oldID] = stage
            self.rowProgressFailures[oldID] = nil
            self.failureSubtitles[oldID] = nil
            self.completingRowStageTexts[oldID] = nil
            self.collectionView.collectionViewLayout.invalidateLayout()
            self.collectionView.reloadData()
            self.refreshPendingCards()
            return
        }
        guard oldID != newID, var job = self.linkJobs[oldID] else { return }
        let wasRow = job.rowBundleID == oldID
        job.rowBundleID = rowBundleID
        self.linkJobs[oldID] = nil
        self.linkJobs[newID] = job

        func move<Value>(_ dict: inout [String: Value])
        {
            if let value = dict[oldID]
            {
                dict[oldID] = nil
                dict[newID] = value
            }
        }
        move(&self.linkDownloadCards)
        move(&self.linkDownloadFinishedBytes)
        move(&self.linkInstallGroups)
        move(&self.linkInstallProgresses)
        move(&self.rowProgressGroups)
        move(&self.pendingCardIconArchive)
        move(&self.pendingCardIconRetryDates)
        move(&self.failureSubtitles)
        move(&self.failureRetries)
        if let index = self.linkCardOrder.firstIndex(of: oldID)
        {
            self.linkCardOrder[index] = newID
        }
        let stage = self.pendingCardStages[oldID] ?? self.rowProgressStages[oldID] ?? 1
        self.pendingCardStages[oldID] = nil
        self.pendingCardFailures.remove(oldID)
        self.pendingCardIconLoads.remove(oldID)
        self.completingCardIDs.remove(oldID)
        self.pendingCardIDs.removeAll { $0 == oldID }
        self.linkCoveredBundleIDs.remove(oldID)

        if wasRow
        {
            // The old row is no longer being
            // overwritten: hand it back to its
            // countdown.
            self.rowProgressKinds[oldID] = nil
            self.rowProgressStages[oldID] = nil
            self.completingRowStageTexts[oldID] = nil
        }
        if let rowBundleID
        {
            self.rowProgressKinds[rowBundleID] = .install
            self.rowProgressStages[rowBundleID] = stage
            self.rowProgressFailures[rowBundleID] = nil
            self.failureSubtitles[rowBundleID] = nil
            self.completingRowStageTexts[rowBundleID] = nil
            self.linkCoveredBundleIDs.remove(rowBundleID)
        }
        else
        {
            self.pendingCardIDs.append(newID)
            self.pendingCardStages[newID] = stage
        }
        self.collectionView.collectionViewLayout.invalidateLayout()
        self.collectionView.reloadData()
        self.refreshPendingCards()
    }

    /// Builds one temporary install card, configured
    /// with whatever identity the job has so far. The
    /// progress paint (refreshPendingCards) takes over
    /// its label and pill right away.
    private func makePendingCardView(bundleID: String) -> PendingInstallCardView
    {
        let card = PendingInstallCardView()
        card.bundleIdentifier = bundleID
        card.layoutMargins.left = self.view.layoutMargins.left
        card.layoutMargins.right = self.view.layoutMargins.right

        let shared = self.rowProgressGroups[bundleID]?.sharedContext
        let tintColor = (shared?.pendingAppIcon ?? self.pendingCardIconArchive[bundleID])?.cardTintColor
            ?? shared?.pendingAppTintColor ?? self.pendingCardTintArchive[bundleID] ?? .altPrimary
        card.tintColor = tintColor

        let app = AnyApp(name: shared?.pendingAppName ?? self.linkDownloadCards[bundleID]?.name ?? "", bundleIdentifier: bundleID, url: nil, storeApp: nil)
        card.bannerView.configure(for: app, action: .custom(""))
        // A long filename truncates in the middle so
        // the version at its tail survives; only the
        // temporary card, never the real rows
        // (Ann 2026-12-13).
        card.bannerView.titleLabel.lineBreakMode = .byTruncatingMiddle
        card.bannerView.subtitleLabel.text = self.versionSubtitle(version: shared?.pendingAppVersion ?? self.linkJobs[bundleID]?.expected?.version, bundleID: bundleID, shared: shared)
            ?? self.linkDownloadFinishedSubtitle(bundleID: bundleID)
            ?? ""
        if self.pendingCardFailures.contains(bundleID)
        {
            // Failed card rebuilt (footer re-vend): the
            // paint tick settles text and pill; the icon
            // frame is the real icon if known, else the
            // bare grid tile — never blank white.
            if let icon = shared?.pendingAppIcon ?? self.pendingCardIconArchive[bundleID]
            {
                card.bannerView.iconImageView.image = icon
                card.bannerView.hideInstallIconPlaceholder()
            }
            else
            {
                card.bannerView.showInstallIconPlaceholderBase()
            }
            return card
        }
        // Rebuilt mid-job (footer re-vend, theme-change
        // reload) with the real icon already revealed:
        // show it directly — the placeholder must not
        // cover it and replay the fade (Ann
        // 2026-12-13). Unpacked is the gate: a seeded
        // store icon during download still waits.
        let unpackDone = (self.pendingCardStages[bundleID] ?? 0) > 1
            || shared?.pendingAppVersion != nil
            || self.completingCardIDs.contains(bundleID)
        if let icon = shared?.pendingAppIcon ?? self.pendingCardIconArchive[bundleID], unpackDone
        {
            self.pendingCardIconArchive[bundleID] = icon
            card.bannerView.iconImageView.image = icon
            card.bannerView.hideInstallIconPlaceholder()
            return card
        }
        let initialSector: Double
        if let download = self.linkDownloadCards[bundleID]
        {
            initialSector = Self.downloadFraction(completed: download.progress.received, total: download.progress.expected)
        }
        else if self.linkInstallGroups[bundleID] != nil, shared?.pendingAppIcon == nil
        {
            initialSector = 1
        }
        else if let shared, shared.downloadBytesWritten > 0, shared.downloadFinishedAt == nil
        {
            initialSector = Self.downloadFraction(completed: shared.downloadBytesWritten, total: shared.downloadBytesExpected)
        }
        else
        {
            initialSector = 0
        }
        // No pause entry (Ann 2026-12-20): the
        // placeholder is display-only.
        let downloadDone = self.linkInstallGroups[bundleID] != nil || shared?.downloadFinishedAt != nil
        let state: InstallIconPlaceholderState = downloadDone ? .downloaded : .progressOnly
        card.bannerView.showInstallIconPlaceholder(progress: initialSector, state: state, onTap: nil)
        return card
    }

    /// The App IDs count line's content, shared by the
    /// real footer's own slot and by the strip that
    /// rides under the temporary install cards. A nil
    /// result means "leave the label as it is".
    private func appIDsFooterContent() -> (text: String?, isHidden: Bool)?
    {
        guard let team = self.activeTeam else { return nil }
        switch team.type
        {
        case .free:
            guard let managedTeam = Team.first(satisfying: NSPredicate(format: "%K == %@", #keyPath(Team.identifier), team.identifier), in: DatabaseManager.shared.viewContext) else { return nil }
            let registeredAppIDs = managedTeam.appIDs.count

            let maximumAppIDCount = 10
            let remainingAppIDs = maximumAppIDCount - registeredAppIDs

            let text: String
            if remainingAppIDs == 1
            {
                text = String(format: NSLocalizedString("1 App ID Remaining", comment: ""))
            }
            else
            {
                text = String(format: NSLocalizedString("%@ App IDs Remaining", comment: ""), NSNumber(value: remainingAppIDs))
            }
            return (text, remainingAppIDs < 0)

        case .individual, .organization, .unknown: return (nil, true)
        @unknown default: return nil
        }
    }

    private func configureAppIDsFooter(_ footerView: InstalledAppsCollectionFooterView)
    {
        // Ann wants the "View App IDs" button below the count
        // label (not the remaining-count label itself) on the
        // theme color.
        footerView.button.tintColor = .altPrimary

        if let content = self.appIDsFooterContent()
        {
            footerView.textLabel.text = content.text
            footerView.textLabel.isHidden = content.isHidden
        }
    }

    private func configureAppIDsStrip(_ footerView: PendingInstallsFooterView)
    {
        footerView.appIDsButton.tintColor = .altPrimary

        if let content = self.appIDsFooterContent()
        {
            footerView.appIDsLabel.text = content.text
            footerView.appIDsLabel.isHidden = content.isHidden
        }
    }

    /// Paints every temporary card from its job's
    /// current state — fraction, stage word, icon or
    /// placeholder — exactly the rows' paint, through
    /// the same banner calls.
    private func refreshPendingCards()
    {
        let manager = AppManager.shared

        // Ledger pass first, for every booked card —
        // hidden download-phase cards included
        // (Ann 2026-12-20): stage advance and icon
        // preload used to ride the paint loop, and a
        // hidden card has no view to paint, so both
        // would stall until reveal.
        for bundleID in self.pendingCardIDs
        {
            let group = self.rowProgressGroups[bundleID]
            let stage = max(self.pendingCardStages[bundleID] ?? 0,
                            Self.rowStageIndex(for: group?.currentStep, kind: .install))
            self.pendingCardStages[bundleID] = stage

            let shared = group?.sharedContext
            if shared?.pendingAppIcon == nil, let iconURL = shared?.pendingAppIconURL,
               !self.pendingCardIconLoads.contains(bundleID),
               Date().timeIntervalSince(self.pendingCardIconRetryDates[bundleID] ?? .distantPast) >= 5
            {
                self.pendingCardIconLoads.insert(bundleID)
                Task { [weak self] in
                    let image = try? await ImagePipeline.shared.image(for: iconURL)
                    guard let self else { return }
                    self.pendingCardIconLoads.remove(bundleID)
                    guard self.pendingCardIDs.contains(bundleID) else { return }
                    if let image
                    {
                        self.rowProgressGroups[bundleID]?.sharedContext.pendingAppIcon = image
                        self.pendingCardIconArchive[bundleID] = image
                        self.pendingCardIconRetryDates[bundleID] = nil
                    }
                    else
                    {
                        self.pendingCardIconRetryDates[bundleID] = Date()
                    }
                    self.refreshPendingCards()
                }
            }
        }

        guard let footerView = self.pendingFooterView else { return }

        // Keep the footer's card set in step with the
        // VISIBLE cards on the tick itself: revealing
        // (unpack done) fires no notification, so the
        // tick compares and invalidates layout when
        // the visible set flips (Ann 2026-12-20).
        let visibleIDs = self.visiblePendingCardIDs
        if footerView.cardOrder != visibleIDs
        {
            footerView.setCardIDs(visibleIDs) { bundleID in
                self.makePendingCardView(bundleID: bundleID)
            }
            self.collectionView.collectionViewLayout.invalidateLayout()
        }

        for bundleID in visibleIDs
        {
            guard let card = footerView.cardViews[bundleID] else { continue }
            let shared = self.rowProgressGroups[bundleID]?.sharedContext
            let sampledTint = (shared?.pendingAppIcon ?? self.pendingCardIconArchive[bundleID])?.cardTintColor
                ?? shared?.pendingAppTintColor
            if let sampledTint
            {
                self.pendingCardTintArchive[bundleID] = sampledTint
            }
            let tintColor = sampledTint ?? self.pendingCardTintArchive[bundleID] ?? .altPrimary
            if card.tintColor != tintColor
            {
                card.tintColor = tintColor
            }
            if let name = shared?.pendingAppName, !name.isEmpty, card.bannerView.titleLabel.text != name
            {
                card.bannerView.titleLabel.text = name
            }

            if self.completingCardIDs.contains(bundleID)
            {
                if let icon = shared?.pendingAppIcon ?? self.pendingCardIconArchive[bundleID]
                {
                    card.bannerView.iconImageView.image = icon
                    card.bannerView.hideInstallIconPlaceholder()
                }
                card.bannerView.showRowProgress(fraction: 1, stageText: "正在安装", tintColor: tintColor)
                continue
            }

            if self.pendingCardFailures.contains(bundleID)
            {
                // Install-phase failure card (download
                // failures only toast now).
                let failureSubtitle = self.failureSubtitles[bundleID]
                card.bannerView.showRowProgressFailure(text: failureSubtitle == nil
                    ? "安装失败"
                    : "",
                    onRetry: self.failureRetries[bundleID] != nil ? { [weak self] in self?.retryFailure(bundleID: bundleID) } : nil,
                    onClose: { [weak self] in self?.dismissFailure(bundleID: bundleID) })
                if let icon = shared?.pendingAppIcon ?? self.pendingCardIconArchive[bundleID]
                {
                    card.bannerView.iconImageView.image = icon
                    card.bannerView.hideInstallIconPlaceholder()
                }
                else
                {
                    card.bannerView.showInstallIconPlaceholderBase()
                }
                card.bannerView.subtitleLabel.text = failureSubtitle
                    ?? self.versionSubtitle(version: shared?.pendingAppVersion, bundleID: bundleID, shared: shared)
                    ?? ""
                continue
            }

            // Install phase only from here: download-
            // phase cards are hidden, except local
            // files, whose unpacking still paints here
            // (the ring never shows them).
            guard let progress = manager.installationProgress[bundleID] ?? manager.activeGroups[bundleID]?.progress ?? self.rowProgressGroups[bundleID]?.progress else { continue }
            let stage = self.pendingCardStages[bundleID] ?? 0
            let localFile = shared?.downloadSourceIsLocalFile ?? false
            let stageText = stage == 1 && !localFile
                ? "准备中"
                : Self.rowStageNames(kind: .install, localFile: localFile)[stage]
            // Local files never downloaded, so their
            // fraction is not rescaled.
            let fraction = localFile && self.linkInstallGroups[bundleID] == nil
                ? progress.fractionCompleted
                : self.installFraction(progress)
            card.bannerView.showRowProgress(fraction: fraction, stageText: stageText, tintColor: tintColor)
            card.bannerView.subtitleLabel.text = self.jobSubtitle(shared: shared, stage: stage, localFile: localFile, fallbackVersion: nil, bundleID: bundleID)
                ?? self.linkDownloadFinishedSubtitle(bundleID: bundleID)
                ?? ""

            if let icon = shared?.pendingAppIcon ?? self.pendingCardIconArchive[bundleID],
               !self.isDownloadPhase(bundleID: bundleID)
            {
                self.pendingCardIconArchive[bundleID] = icon
                card.bannerView.hideInstallIconPlaceholder(revealingIcon: icon, animated: true)
            }
            else if localFile, self.linkInstallGroups[bundleID] == nil
            {
                // Local unpacking: placeholder ring.
                let sector = min(1, progress.fractionCompleted / 0.16)
                card.bannerView.showInstallIconPlaceholder(progress: sector, state: .progressOnly, onTap: nil)
            }
            else
            {
                card.bannerView.showInstallIconPlaceholderBase()
            }
        }
    }

    /// Resting card subtitle (Ann 2026-12-14):
    /// "version · bundleID", e.g.
    /// "3.8.15.421 · com.kdt.livecontainer". The label
    /// tail-truncates, so a long bundle ID never
    /// squeezes the pill.
    private static func restingSubtitle(for installedApp: InstalledApp) -> String
    {
        return "\(installedApp.localizedVersion) · \(installedApp.bundleIdentifier)"
    }

    /// Called at the end of both cell configuration handlers:
    /// records the app's tint and puts the row into whichever
    /// of the three states (running, failed, idle) applies.
    private func applyRowProgress(to cell: InstalledAppCollectionViewCell, installedApp: InstalledApp)
    {
        let bundleID = installedApp.bundleIdentifier
        self.rowProgressTints[bundleID] = self.iconCardTints[bundleID] ?? .altPrimary
        self.rowVersions[bundleID] = Self.restingSubtitle(for: installedApp)
        if let banner = cell.bannerView
        {
            self.rowRestingPills[bundleID] = (title: banner.button.title(for: .normal),
                                              label: banner.buttonLabel.text,
                                              labelHidden: banner.buttonLabel.isHidden,
                                              tint: banner.button.tintColor)
        }
        self.updateRowProgress(for: cell, bundleID: bundleID)
    }

    private func updateRowProgress(for cell: InstalledAppCollectionViewCell, bundleID: String)
    {
        guard let banner = cell.bannerView else { return }

        // Success hold (Ann 2026-12-13): the row sits
        // at a full 100% for a beat before the reload
        // hands it back to its countdown.
        if let stageText = self.completingRowStageTexts[bundleID]
        {
            banner.showRowProgress(fraction: 1, stageText: stageText, tintColor: self.rowProgressTints[bundleID] ?? .altPrimary)
            banner.subtitleLabel.text = self.rowVersions[bundleID]
            banner.hideInstallIconPlaceholder(animated: true)
            return
        }

        // A link install covering this app: the row
        // stays still for the whole job — download in
        // the top bar, installation on its
        // temporary card (Ann 2026-12-20).
        if let group = AppManager.shared.activeGroups[bundleID],
           self.linkInstallGroups.values.contains(where: { $0 === group }),
           self.linkJobs[bundleID]?.rowBundleID != bundleID
        {
            self.linkCoveredBundleIDs.insert(bundleID)
            self.paintStillRow(banner, bundleID: bundleID)
            return
        }

        // Link download on the installed row itself:
        // still card, progress on the top bar.
        if self.linkJobs[bundleID]?.rowBundleID == bundleID,
           self.linkDownloadCards[bundleID] != nil
        {
            self.paintStillRow(banner, bundleID: bundleID)
            return
        }

        if let kind = self.rowProgressKinds[bundleID],
           let progress = AppManager.shared.installationProgress[bundleID] ?? AppManager.shared.refreshProgress[bundleID] ?? AppManager.shared.activeGroups[bundleID]?.progress ?? self.rowProgressGroups[bundleID]?.progress
        {
            let group = AppManager.shared.activeGroups[bundleID] ?? self.rowProgressGroups[bundleID]
            let stage = max(self.rowProgressStages[bundleID] ?? 0,
                            Self.rowStageIndex(for: group?.currentStep, kind: kind))
            self.rowProgressStages[bundleID] = stage

            // Download phase: still card (Ann
            // 2026-12-20). Stage bookkeeping above
            // still advances so the install paint
            // lands on the right word at reveal.
            if kind == .install, self.isDownloadPhase(bundleID: bundleID)
            {
                self.paintStillRow(banner, bundleID: bundleID)
                return
            }

            if kind == .delete
            {
                // No percentage for deletion (Ann
                // 2026-12-20): 正在删除 inside the
                // pill, the label above it hidden.
                banner.showRowDeleting(tintColor: self.rowProgressTints[bundleID] ?? .altPrimary)
                banner.subtitleLabel.text = self.rowVersions[bundleID]
                banner.hideInstallIconPlaceholder(animated: true)
                return
            }

            let localFile = group?.sharedContext.downloadSourceIsLocalFile ?? false
            let fraction = kind == .install && !(localFile && self.linkInstallGroups[bundleID] == nil)
                ? self.installFraction(progress)
                : progress.fractionCompleted
            let tintColor = self.rowProgressTints[bundleID] ?? .altPrimary
            // Stage 1 outlives the download step until
            // the signing bucket; the card only shows
            // after unpacking, so it must not keep
            // saying 正在下载 (Ann 2026-12-20).
            let stageText = kind == .install && stage == 1 && !localFile
                ? "准备中"
                : Self.rowStageNames(kind: kind, localFile: localFile)[stage]
            banner.showRowProgress(fraction: fraction, stageText: stageText, tintColor: tintColor)
            if let subtitle = self.jobSubtitle(shared: group?.sharedContext, stage: stage, localFile: localFile, fallbackVersion: nil, bundleID: bundleID)
                ?? self.linkDownloadFinishedSubtitle(bundleID: bundleID)
                ?? self.rowVersions[bundleID]
            {
                banner.subtitleLabel.text = subtitle
            }
            banner.hideInstallIconPlaceholder(animated: true)
        }
        else if let failureText = self.rowProgressFailures[bundleID]
        {
            banner.hideInstallIconPlaceholder()
            banner.showRowProgressFailure(text: self.failureSubtitles[bundleID] == nil ? failureText : "",
                                          onRetry: self.failureRetries[bundleID] != nil ? { [weak self] in self?.retryFailure(bundleID: bundleID) } : nil,
                                          onClose: { [weak self] in self?.dismissFailure(bundleID: bundleID) })
            banner.subtitleLabel.text = self.failureSubtitles[bundleID] ?? self.rowVersions[bundleID]
        }
        else
        {
            banner.resetRowProgress()
            banner.subtitleLabel.text = self.rowVersions[bundleID]
        }
    }

    private static func rowStageNames(kind: RowProgressKind, localFile: Bool = false) -> [String]
    {
        switch kind
        {
        // Ann 2026-12-06: the pipeline's download step
        // downloads nothing for a local .ipa — it
        // unpacks it — so the word follows the source.
        case .install: return ["准备中", localFile ? "正在解包" : "正在下载", "正在签名", "准备安装", "正在安装"]
        case .refresh: return ["准备中", "正在签名", "正在安装"]
        // Deletion has no percentage (Ann
        // 2026-12-20): one word the whole way.
        case .delete: return ["正在删除"]
        }
    }

    /// Buckets the pipeline's many small steps into the stage
    /// words the row shows. Refresh never downloads and has
    /// no separate send step, so it only ever lands on its
    /// three words; stages only move forward within a job.
    private static func rowStageIndex(for step: PipelineStep?, kind: RowProgressKind) -> Int
    {
        if kind == .delete { return 0 }
        guard let step else { return 0 }

        switch step
        {
        case .downloadApp:
            return kind == .install ? 1 : 0

        // Ann's fork (2026-12-06): fetchProvisioningProfiles
        // joins the signing bucket — it is the signing
        // phase's front half (45% of a refresh, ~1.6s of a
        // local install) and previously fell through to
        // the default, leaving the stage word on
        // "准备中" for most of a refresh.
        case .removeAppExtensions, .patchInfoPlist, .verifyApp, .resignApp,
             .embedSigningCert, .updateAppCertificate, .fetchProvisioningProfiles,
             .createIPA, .cacheResignedMetadata, .exportResignedIPA:
            return kind == .install ? 2 : 1

        case .sendApp:
            return kind == .install ? 3 : 2

        case .installApp, .refreshApp, .cleanStagedApp:
            return kind == .install ? 4 : 2

        default:
            return 0
        }
    }

    override func prepare(for segue: UIStoryboardSegue, sender: Any?)
    {
        guard let identifier = segue.identifier else { return }
        
        switch identifier
        {
        case "showApp", "showUpdate":
            guard let cell = sender as? UICollectionViewCell, let indexPath = self.collectionView.indexPath(for: cell) else { return }
            
            let installedApp = self.dataSource.item(at: indexPath)
            
            let appViewController = segue.destination as! AppViewController
            appViewController.app = installedApp.storeApp
            
        case "showAppIDs":
            let navigationController = segue.destination as? UINavigationController
            let appIDsViewController = navigationController?.viewControllers.first as? AppIDsViewController
            appIDsViewController?.activeTeam = self.activeTeam
            
        default: break
        }
    }
    
    override func shouldPerformSegue(withIdentifier identifier: String, sender: Any?) -> Bool
    {
        guard identifier == "showApp" || identifier == "showUpdate" else { return true }

        guard let cell = sender as? UICollectionViewCell, let indexPath = self.collectionView.indexPath(for: cell) else { return true }

        let installedApp = self.dataSource.item(at: indexPath)
        // No detail page while a live job owns this
        // row; a settled failure (red ring row or
        // failure mark) no longer blocks it
        // (Ann 2026-12-13, 2026-12-20 audit).
        guard !self.hasLiveJob(for: installedApp.bundleIdentifier) else { return false }
        return !installedApp.isSideloaded
    }

    /// Whether a live job owns this row — booked
    /// row job, group/progress registration (the
    /// preparing phase included, before any
    /// progress entry exists), link job on the row,
    /// link job covering it, or a link job whose
    /// known target is this app. Settled failures
    /// do not count: the card is the detail entry
    /// again and keeps its long-press menu, same
    ///口径 for tap and menu (Ann 2026-12-20 audit).
    private func hasLiveJob(for bundleID: String) -> Bool
    {
        if self.rowProgressKinds[bundleID] != nil
            || self.completingRowStageTexts[bundleID] != nil
            || self.linkCoveredBundleIDs.contains(bundleID)
            || self.linkJobs[bundleID]?.rowBundleID == bundleID
            || self.linkDownloadCards[bundleID] != nil
            || self.linkInstallGroups[bundleID] != nil
        {
            return true
        }
        if self.linkJobs.values.contains(where: { $0.expected.map { self.resolvedRowBundleID(forExpectedBundleID: $0.bundleID) } == bundleID })
        {
            return true
        }
        let manager = AppManager.shared
        return manager.installationProgress[bundleID] != nil
            || manager.refreshProgress[bundleID] != nil
            || manager.activeGroups[bundleID] != nil
    }
    
    @IBAction func unwindToMyAppsViewController(_ segue: UIStoryboardSegue)
    {
    }


}

private extension MyAppsViewController
{
    func makeDataSource() -> CompositeCollectionViewPrefetchingDataSource<InstalledApp, UIImage>
    {
        let dataSource = CompositeCollectionViewPrefetchingDataSource<InstalledApp, UIImage>(dataSources: [self.noUpdatesDataSource, self.activeAppsDataSource, self.inactiveAppsDataSource])
        dataSource.proxy = self
        return dataSource
    }
    
    func makeNoUpdatesDataSource() -> DynamicCollectionViewDataSource<InstalledApp>
    {
        let dynamicDataSource = DynamicCollectionViewDataSource<InstalledApp>()
        dynamicDataSource.numberOfSectionsHandler = { 1 }
        // Ann's fork: the "No Updates Available" banner is gone for
        // good — with no updates this section is simply empty and
        // takes no space (its insets below are zeroed to match).
        dynamicDataSource.numberOfItemsHandler = { _ in 0 }
        dynamicDataSource.cellIdentifierHandler = { _ in "NoUpdatesCell" }
        dynamicDataSource.dynamicCellConfigurationHandler = { (cell, indexPath) in
            let cell = cell as! NoUpdatesCollectionViewCell
            cell.layoutMargins.left = self.view.layoutMargins.left
            cell.layoutMargins.right = self.view.layoutMargins.right
            
            cell.blurView.layer.cornerRadius = 20
            cell.blurView.layer.masksToBounds = true
            cell.blurView.backgroundColor = .altPrimary
            
            cell.button.addTarget(self, action: #selector(MyAppsViewController.showHiddenUpdatesAlert(_:)), for: .primaryActionTriggered)
            
            if !self.unsupportedUpdates.isEmpty
            {
                cell.textLabel.text = NSLocalizedString("Unsupported Updates Available", comment: "")
                cell.button.isHidden = false
            }
            else
            {
                cell.textLabel.text = NSLocalizedString("No Updates Available", comment: "")
                cell.button.isHidden = true
            }
        }
        
        return dynamicDataSource
    }
    
    func makeActiveAppsDataSource() -> FetchedResultsCollectionViewPrefetchingDataSource<InstalledApp, UIImage>
    {
        let fetchRequest = InstalledApp.activeAppsFetchRequest()
        fetchRequest.relationshipKeyPathsForPrefetching = [#keyPath(InstalledApp.storeApp)]
        fetchRequest.sortDescriptors = [NSSortDescriptor(keyPath: \InstalledApp.expirationDate, ascending: true),
                                        NSSortDescriptor(keyPath: \InstalledApp.refreshedDate, ascending: false),
                                        NSSortDescriptor(keyPath: \InstalledApp.name, ascending: true)]
        fetchRequest.returnsObjectsAsFaults = false
        
        let dataSource = FetchedResultsCollectionViewPrefetchingDataSource<InstalledApp, UIImage>(fetchRequest: fetchRequest, managedObjectContext: DatabaseManager.shared.viewContext)
        // Ann's fork (2026-12-06): plan B — this list
        // reloads instead of batch-updating (see
        // FetchedResultsDataSource).
        dataSource.forkReloadsOnContentChange = true
        dataSource.cellIdentifierHandler = { _ in "AppCell" }
        dataSource.cellConfigurationHandler = { (cell, installedApp, indexPath) in
            let tintColor = self.iconCardTints[installedApp.bundleIdentifier] ?? .altPrimary
            
            let cell = cell as! InstalledAppCollectionViewCell
            cell.layoutMargins.left = self.view.layoutMargins.left
            cell.layoutMargins.right = self.view.layoutMargins.right
            cell.tintColor = tintColor
            
            cell.deactivateBadge?.isHidden = false
            
            if let dropIndexPath = self.dropDestinationIndexPath, dropIndexPath.section == Section.activeApps.rawValue && dropIndexPath.item == indexPath.item
            {
                cell.bannerView.alpha = 0.4
                
                cell.deactivateBadge?.alpha = 1.0
                cell.deactivateBadge?.transform = .identity
            }
            else
            {
                cell.bannerView.alpha = 1.0
                
                cell.deactivateBadge?.alpha = 0.0
                cell.deactivateBadge?.transform = CGAffineTransform.identity.scaledBy(x: 0.33, y: 0.33)
            }
            
            // No animation on the resting pill
            // writes (Ann 2027-01-01): applyRowProgress
            // below overwrites the day count with the
            // percentage while a job runs, and an
            // animated day-count write showed through
            // on every reload — the pill jumped
            // between time and percentage.
            UIView.performWithoutAnimation {
                cell.bannerView.button.configure(for: installedApp)
                cell.bannerView.button.isIndicatingActivity = false
                cell.bannerView.configure(for: installedApp, action: .custom(cell.bannerView.button.title(for: .normal) ?? ""))
                cell.bannerView.subtitleLabel.text = Self.restingSubtitle(for: installedApp)
            }


            if cell.bundleIdentifier != installedApp.bundleIdentifier
            {
                cell.bundleIdentifier = installedApp.bundleIdentifier
                cell.bannerView.iconImageView.image = nil
                cell.bannerView.iconImageView.isIndicatingActivity = true
            }
            
            let currentDate = Date()
            let isExpired = currentDate > installedApp.expirationDate
            UIView.performWithoutAnimation {
                cell.bannerView.buttonLabel.isHidden = isExpired || installedApp.certificateStatus == .revoked
                cell.bannerView.buttonLabel.text = NSLocalizedString("Expires in", comment: "")
            }
            
            // The pill's single dispatch lives in the
            // banner (Ann 2026-12-16); configuration
            // only hands in the normal action, capturing
            // this row's app directly instead of
            // reverse-looking it up from the tap point.
            cell.bannerView.pillActionHandler = { [weak self] _ in
                self?.refresh(installedApp)
            }
            
            cell.bannerView.button.accessibilityLabel = String(format: NSLocalizedString("Refresh %@", comment: ""), installedApp.name)
            
            if let storeApp = installedApp.storeApp, storeApp.isPledgeRequired, !storeApp.isPledged
            {
                cell.bannerView.button.isEnabled = false
                cell.bannerView.button.alpha = 0.5
            }
            else
            {
                cell.bannerView.button.isEnabled = true
                cell.bannerView.button.alpha = 1.0
            }
            
            cell.layoutIfNeeded()

            // Ann's fork (2026-12-05): install/update/refresh
            // progress lives on this row (see applyRowProgress
            // at the end of this handler) — the pill's own
            // internal progress bar stays unbound.

            // Ann's fork: inline update marker on the app's own
            // row — the update cards are gone, so this (plus the
            // detail page's update button) is how other apps
            // offer updates now. Same source data the cards used:
            // hasUpdate already respects the per-version ignore
            // list, and it clears itself once the app is updated.
            // The host app itself is excluded: its update is
            // offered as an alert, never as a row marker.
            if installedApp.bundleIdentifier != Bundle.Info.appbundleIdentifier,
               installedApp.hasUpdate,
               let latestVersion = installedApp.storeApp?.latestSupportedVersion
            {
                cell.setUpdateMarker(version: latestVersion.localizedVersion)
            }
            else
            {
                cell.setUpdateMarker(version: nil)
            }

            // Applied last so it wins over the countdown
            // configuration above while a job is running.
            // Only the title writes are unanimated (in
            // showRowProgress); the fill glide and entry
            // crossfade stay animated (Ann 2027-01-01).
            self.applyRowProgress(to: cell, installedApp: installedApp)
        }
        dataSource.prefetchHandler = { (item, indexPath) in
            let icon = try await item.loadIcon()
            return icon
        }
        dataSource.prefetchCompletionHandler = { (cell, image, indexPath, error) in
            let cell = cell as! InstalledAppCollectionViewCell
            let icon = Self.hostAlternateIcon(for: cell) ?? image
            cell.bannerView.iconImageView.image = icon
            cell.bannerView.iconImageView.isIndicatingActivity = false
            // Recolor the card from its icon
            // (Ann 2026-12-15); cached so later
            // configurations start colored.
            if let icon, let bundleID = cell.bundleIdentifier,
               let tint = icon.cardTintColor
            {
                self.iconCardTints[bundleID] = tint
                self.rowProgressTints[bundleID] = tint
                cell.tintColor = tint
            }
        }

        return dataSource
    }

    func makeInactiveAppsDataSource() -> FetchedResultsCollectionViewPrefetchingDataSource<InstalledApp, UIImage>
    {
        let fetchRequest = InstalledApp.fetchRequest() as NSFetchRequest<InstalledApp>
        fetchRequest.relationshipKeyPathsForPrefetching = [#keyPath(InstalledApp.storeApp)]
        fetchRequest.predicate = NSPredicate(format: "%K == NO", #keyPath(InstalledApp.isActive))
        fetchRequest.sortDescriptors = [NSSortDescriptor(keyPath: \InstalledApp.expirationDate, ascending: true),
                                        NSSortDescriptor(keyPath: \InstalledApp.refreshedDate, ascending: false),
                                        NSSortDescriptor(keyPath: \InstalledApp.name, ascending: true)]
        fetchRequest.returnsObjectsAsFaults = false
        
        let dataSource = FetchedResultsCollectionViewPrefetchingDataSource<InstalledApp, UIImage>(fetchRequest: fetchRequest, managedObjectContext: DatabaseManager.shared.viewContext)
        // Ann's fork (2026-12-06): plan B — this list
        // reloads instead of batch-updating (see
        // FetchedResultsDataSource).
        dataSource.forkReloadsOnContentChange = true
        dataSource.cellIdentifierHandler = { _ in "AppCell" }
        dataSource.cellConfigurationHandler = { (cell, installedApp, indexPath) in
            let tintColor = self.iconCardTints[installedApp.bundleIdentifier] ?? .altPrimary
            
            let cell = cell as! InstalledAppCollectionViewCell
            cell.layoutMargins.left = self.view.layoutMargins.left
            cell.layoutMargins.right = self.view.layoutMargins.right
            cell.tintColor = UIColor.gray
            
            if cell.bundleIdentifier != installedApp.bundleIdentifier
            {
                cell.bundleIdentifier = installedApp.bundleIdentifier
                cell.bannerView.iconImageView.image = nil
                cell.bannerView.iconImageView.isIndicatingActivity = true
            }
            cell.bannerView.buttonLabel.isHidden = true
            cell.bannerView.alpha = 1.0
            
            cell.deactivateBadge?.isHidden = true
            cell.deactivateBadge?.alpha = 0.0
            cell.deactivateBadge?.transform = CGAffineTransform.identity.scaledBy(x: 0.5, y: 0.5)
            
            UIView.performWithoutAnimation {
                cell.bannerView.button.isIndicatingActivity = false
                cell.bannerView.configure(for: installedApp, action: .custom(NSLocalizedString("ACTIVATE", comment: "")))
                cell.bannerView.subtitleLabel.text = Self.restingSubtitle(for: installedApp)
                cell.bannerView.button.tintColor = tintColor
            }
            cell.bannerView.pillActionHandler = { [weak self] _ in
                self?.activate(installedApp)
            }
            cell.bannerView.button.accessibilityLabel = String(format: NSLocalizedString("Activate %@", comment: ""), installedApp.name)
            
            if let storeApp = installedApp.storeApp, storeApp.isPledgeRequired, !storeApp.isPledged
            {
                cell.bannerView.button.isEnabled = false
                cell.bannerView.button.alpha = 0.5
            }
            else
            {
                cell.bannerView.button.isEnabled = true
                cell.bannerView.button.alpha = 1.0
            }
            
            // Make sure refresh button is correct size.
            cell.layoutIfNeeded()

            // Inactive apps can't have updates (hasUpdate requires
            // isActive); clear any marker left over from reuse.
            cell.setUpdateMarker(version: nil)

            // Row progress applies here too (activation jobs);
            // see the active-apps cell above.
            self.applyRowProgress(to: cell, installedApp: installedApp)
        }
        dataSource.prefetchHandler = { (item, indexPath) in
            let icon = try await item.loadIcon()
            return icon
        }
        dataSource.prefetchCompletionHandler = { (cell, image, indexPath, error) in
            let cell = cell as! InstalledAppCollectionViewCell
            let icon = Self.hostAlternateIcon(for: cell) ?? image
            cell.bannerView.iconImageView.image = icon
            cell.bannerView.iconImageView.isIndicatingActivity = false
            // Inactive cards stay gray; only the
            // button takes the icon color.
            if let icon, let bundleID = cell.bundleIdentifier,
               let tint = icon.cardTintColor
            {
                self.iconCardTints[bundleID] = tint
                self.rowProgressTints[bundleID] = tint
                cell.bannerView.button.tintColor = tint
            }
        }
        
        return dataSource
    }
}

private extension MyAppsViewController
{
    func update()
    {
        self.updateUnsupportedUpdates()

        // Ann's fork: the updates section (and its fetched
        // results controller) is gone, so count updates with a
        // plain fetch. The fetch predicate reads the stored
        // hasUpdate column, which can be stale, so filter by
        // the live value too — the same value that drives the
        // inline row markers and the self-update alert.
        let updateCount = InstalledApp.fetch(InstalledApp.supportedUpdatesFetchRequest(), in: DatabaseManager.shared.viewContext)
            .filter { $0.hasUpdate }
            .count

        if updateCount > 0
        {
            self.navigationController?.tabBarItem.badgeValue = String(describing: updateCount)
            UIApplication.shared.applicationIconBadgeNumber = updateCount
        }
        else
        {
            self.navigationController?.tabBarItem.badgeValue = nil
            UIApplication.shared.applicationIconBadgeNumber = 0
        }

        // Reloading collection view when not visible can mess with cell margins.
        guard self.isViewLoaded && self.view.window != nil else { return }

        // Ann's fork: this used to reconfigure the "No Updates
        // Available" cell, which no longer exists.

        self.presentSelfUpdateAlertIfNeeded()
    }

    /// One of several presenters for the shared automatic
    /// self-update offer (see SelfUpdateAlert.presentAutoIfNeeded):
    /// this page only adds its own visibility guards — the offer
    /// itself, its once-per-launch limit and its busy check are
    /// shared with the tab bar controller's app-wide attempts, so
    /// opening the app onto any page can surface the alert.
    func presentSelfUpdateAlertIfNeeded()
    {
        guard self.isViewLoaded, self.view.window != nil,
              self.navigationController?.visibleViewController == self,
              self.presentedViewController == nil
        else { return }

        SelfUpdateAlert.presentAutoIfNeeded(from: self) { [weak self] in
            self?.update()
        }
    }

    func updateUnsupportedUpdates()
    {
        // TIL includesPendingChanges does not apply to relationships, so we NEED to fetch InstalledApp to check isActive.
        // let fetchRequest = StoreApp.fetchRequest()
        // fetchRequest.includesPendingChanges = true // isActive might not be persisted to disk
        
        let predicate = NSPredicate(format: "%K == YES AND %K != nil", #keyPath(InstalledApp.isActive), #keyPath(InstalledApp.storeApp))
        let activeSourceApps = InstalledApp.all(satisfying: predicate, in: DatabaseManager.shared.viewContext)
                    
        let unsupportedUpdates = activeSourceApps.compactMap { (installedApp) -> StoreApp? in
            guard let storeApp = installedApp.storeApp, let appVersion = storeApp.latestAvailableVersion, !appVersion.isSupported else { return nil }
            return storeApp
        }
        
        // Keep StoreApp, not AppVersion, to prevent us accidentally holding onto AppVersions that may be deleted.
        self.unsupportedUpdates = Set(unsupportedUpdates)
    }
    
    func fetchAppIDs()
    {
        AppManager.shared.syncAppIDs { (result) in
            do
            {
                try result.get()
            }
            catch
            {
                debugLog("Failed to fetch App IDs. \(error)")
            }
        }
    }
    
    @objc private func appIDsViewControllerDidDismiss(_ notification: Notification)
    {
        DispatchQueue.main.async {
            self.fetchAppIDs()
        }
    }
    
    func refresh(_ installedApps: [InstalledApp], completionHandler: @escaping ([String : Result<InstalledApp, Error>]) -> Void)
    {
        let group = AppManager.shared.refresh(installedApps, presentingViewController: self, group: self.isRefreshingAllApps ? self.refreshGroup : nil)
        group.completionHandler = { (results) in
            DispatchQueue.main.async {
                let failures = results.compactMapValues { (result) -> Error? in
                    switch result
                    {
                    case .failure(let error) where error is CancellationError: return nil
                    case .failure(let error): return error
                    case .success: return nil
                    }
                }
                
                if failures.isEmpty
                {
                    // Cancellations are filtered out of `failures`
                    // above so they don't show a red error, but they
                    // are not successes either: count only real
                    // successes, and report cancellations separately
                    // instead of claiming everything succeeded.
                    let successCount = results.values.filter { result in
                        if case .success = result { return true }
                        return false
                    }.count
                    let cancelledCount = results.values.filter { result in
                        if case .failure(let error) = result, error is CancellationError { return true }
                        return false
                    }.count

                    // All cancelled (or nothing ran): the user
                    // cancelled it themselves, no success toast.
                    guard successCount > 0 else { return }

                    // Ann's fork: manual in-app refresh gets the same
                    // floating pill as auto-refresh — green on success,
                    // so the result is visible without opening the log.
                    let toastText = cancelledCount > 0
                        ? "刷新完成，成功 \(successCount) 个，已取消 \(cancelledCount) 个"
                        : "刷新完成，成功 \(successCount) 个"
                    let toastView = ToastView(text: toastText, detailText: nil)
                    toastView.pillStyle = true
                    toastView.presentationEdge = .top
                    toastView.edgeOffset = UIOffset(horizontal: 15, vertical: 56)
                    toastView.backgroundColor = .systemGreen
                    toastView.show(in: self.view, duration: 3)
                    return
                }
                
                if let failure = failures.first, results.count == 1
                {
                    ToastView(error: failure.value).show(in: self)
                }
                else
                {
                    let localizedText: String
                    
                    if failures.count == 1
                    {
                        localizedText = NSLocalizedString("Failed to refresh 1 app.", comment: "")
                    }
                    else
                    {
                        localizedText = String(format: NSLocalizedString("Failed to refresh %@ apps.", comment: ""), NSNumber(value: failures.count))
                    }
                    
                    let error = failures.first?.value as NSError?
                    let detailText = error?.localizedFailure ?? error?.localizedFailureReason ?? error?.localizedDescription
                    
                    let toastView = ToastView(text: localizedText, detailText: detailText, opensLog: true)
                    toastView.preferredDuration = 4.0
                    toastView.show(in: self)
                }
            }
            
            self.refreshGroup = nil
            completionHandler(results)
        }
        
        self.refreshGroup = group
        
        if self.isRefreshingAllApps
        {
            self.reconfigureVisibleCells()
        }
    }
}

private extension MyAppsViewController
{
    @IBAction func refreshAllApps(_ sender: UIBarButtonItem)
    {
        Task { @MainActor in
            let installedApps = InstalledApp.fetchAppsForRefreshingAll(in: DatabaseManager.shared.viewContext)
            guard !installedApps.isEmpty else {
                let error: Error
                
                if let altstoreApp = InstalledApp.fetchAltStore(in: DatabaseManager.shared.viewContext),
                   let storeApp = altstoreApp.storeApp, storeApp.isPledgeRequired && !storeApp.isPledged
                {
                    // Assume the reason there are no apps is because we are no longer pledged to AltStore beta.
                    error = OperationError.pledgeInactive(appName: altstoreApp.name)
                }
                else
                {
                    // Otherwise, fall back to generic noInstalledApps.
                    error = OperationError.noInstalledApps
                }
                
                let toastView = ToastView(error: error)
                toastView.show(in: self)
                return
            }
            
            self.isRefreshingAllApps = true
            if let activeAppsHeader = self.collectionView.supplementaryView(forElementKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: Section.activeApps.rawValue)) as? InstalledAppsCollectionHeaderView {
                activeAppsHeader.button.isIndicatingActivity = true
                activeAppsHeader.button.accessibilityLabel = NSLocalizedString("Refreshing", comment: "")
            }
            self.reconfigureVisibleCells()
            
            self.refresh(installedApps) { (result) in
                DispatchQueue.main.async {
                    self.isRefreshingAllApps = false
                    if let activeAppsHeader = self.collectionView.supplementaryView(forElementKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: Section.activeApps.rawValue)) as? InstalledAppsCollectionHeaderView {
                        activeAppsHeader.button.isIndicatingActivity = false
                        activeAppsHeader.button.accessibilityLabel = nil
                    }
                    self.reconfigureVisibleCells()
                }
            }
            
            #if !os(tvOS)
            let interaction = INInteraction.refreshAllApps()
            do {
                try await interaction.donate()
            } catch {
                debugLog("Donate intent failed \(interaction.intent). \(error)")
            }
            #endif
        }
    }
    
    @IBAction func sideloadApp(_ sender: UIBarButtonItem)
    {
        // Ann's fork (2026-12-12): install-from-URL is
        // back, but download-first — the package is
        // downloaded to a file and its real bundle ID
        // read from Info.plist before any signing or
        // App ID registration. No guessed identity.
        InstallAppDialog.presentSourceSelection(
            from: self,
            barButtonItem: sender,
            onChooseFiles: { [weak self] in
                #if !os(tvOS)
                self?.presentDocumentPicker()
                #else
                self?.presentTVWebTransfer()
                #endif
            },
            onConfirm: { [weak self] url in
                self?.sideloadApp(at: url) { _ in }
            }
        )
    }
    
    #if !os(tvOS)
    private func presentDocumentPicker()
    {
        let supportedTypes = UTType.types(tag: "ipa", tagClass: .filenameExtension, conformingTo: nil)
        
        let documentPickerViewController = UIDocumentPickerViewController(forOpeningContentTypes: supportedTypes, asCopy: true)
        documentPickerViewController.delegate = self
        self.present(documentPickerViewController, animated: true, completion: nil)
    }
    #else
    private func presentTVWebTransfer()
    {
        TVWebFileTransferManager.shared.startImport(
            acceptedExtensions: ["ipa"],
            title: "Sideload IPA",
            presentingVC: self
        ) { [weak self] fileURL in
            guard let fileURL = fileURL, let self else { return }
            InstallAppDialog.present(ipaURL: fileURL, from: self) { [weak self] in
                self?.sideloadApp(at: fileURL) { result in
                    debugLog("Sideloaded app at \(fileURL) with result: \(result)")
                }
            }
        }
    }
    #endif
    
    /// Installs a local package, or downloads a remote
    /// link first. With `linkCardID` set, this is the
    /// install phase of a link download and the same
    /// temporary card carries it to the end: the group
    /// is returned so the caller can book it under the
    /// card's synthetic key, and the completion settles
    /// that card (Ann 2026-12-13, one card).
    ///
    /// A local package is first copied into the retry
    /// directory we own, off the main thread, and the
    /// copy is what installs and what a failure retry
    /// reuses; it is deleted on success, on cancel, or
    /// when its failure card is dismissed. The file
    /// picker's and share sheet's temporary copies can
    /// be cleared by the system before a retry tap
    /// (Ann 2026-12-25). A downloaded link package
    /// already sits in our own directory and its
    /// caller owns deleting it, so its retry passes
    /// `keepPackageForRetry: false`.
    @discardableResult
    func sideloadApp(at url: URL, expected: LinkExpectedIdentity? = nil, linkCardID: String? = nil, linkJobToken: String? = nil, presentingViewController: UIViewController? = nil, keepPackageForRetry: Bool = true, completion: @escaping (Result<Void, Error>) -> Void) -> RefreshGroup?
    {
        guard url.isFileURL, linkCardID == nil, keepPackageForRetry else
        {
            return self.beginSideloadApp(at: url, expected: expected, linkCardID: linkCardID, linkJobToken: linkJobToken, presentingViewController: presentingViewController, completion: completion)
        }
        if url.path.hasPrefix(Self.retryPackagesDirectory.path)
        {
            // Already the kept copy (a failure retry).
            return self.beginSideloadApp(at: url, keptPackageURL: url, expected: expected, presentingViewController: presentingViewController, completion: completion)
        }
        // Hold the plus spinner across the copy; the
        // install itself takes its own hold below.
        self.leftSpinnerHolds += 1
        self.refreshDownloadProgressBarAndSpinner()
        Task.detached(priority: .userInitiated) { [weak self] in
            let keptPackageURL = Self.keepLocalPackageForRetry(at: url)
            await MainActor.run {
                guard let self else
                {
                    if let keptPackageURL
                    {
                        try? FileManager.default.removeItem(at: keptPackageURL.deletingLastPathComponent())
                    }
                    completion(.failure(OperationError.cancelled))
                    return
                }
                self.leftSpinnerHolds = max(0, self.leftSpinnerHolds - 1)
                self.refreshDownloadProgressBarAndSpinner()
                // Copy failed: install from the original
                // file, the old behaviour.
                self.beginSideloadApp(at: keptPackageURL ?? url, keptPackageURL: keptPackageURL, expected: expected, presentingViewController: presentingViewController, completion: completion)
            }
        }
        return nil
    }

    @discardableResult
    private func beginSideloadApp(at url: URL, keptPackageURL: URL? = nil, expected: LinkExpectedIdentity? = nil, linkCardID: String? = nil, linkJobToken: String? = nil, presentingViewController: UIViewController? = nil, completion: @escaping (Result<Void, Error>) -> Void) -> RefreshGroup?
    {
        // Remote link: download first, then install
        // from the local file so the real bundle ID
        // is read from the package (Ann 2026-12-12).
        if !url.isFileURL {
            self.downloadAndSideload(from: url, expected: expected, presentingViewController: presentingViewController, completion: completion)
            return nil
        }
        let host = presentingViewController ?? self
        self.pendingImportURL = nil
        self.pendingImportExpected = nil
        // Local import / link unpack+install: the
        // top-left plus spins (Ann 2026-12-20). The
        // hold covers the gap before the group
        // registers; the derived state covers the
        // rest, and other jobs keep it spinning.
        self.leftSpinnerHolds += 1
        self.refreshDownloadProgressBarAndSpinner()

        // Declared before the call: the completion
        // reads group.results, and referencing a `let`
        // inside its own initializer's closure does
        // not compile (SS 122 build error).
        var group: RefreshGroup!
        group = AppManager.shared.install(.url(url), presentingViewController: host) { [weak self] result in
            Task { @MainActor in
                let settledCardID = linkJobToken.flatMap { token in
                    self?.linkJobs.first(where: { $0.value.token == token })?.key
                } ?? linkCardID
                if let settledCardID
                {
                    self?.linkInstallProgresses[settledCardID] = nil
                    if let self
                    {
                        self.settleLinkCard(settledCardID, result: result)
                    }
                }
                if let self
                {
                    self.leftSpinnerHolds = max(0, self.leftSpinnerHolds - 1)
                    self.refreshDownloadProgressBarAndSpinner()
                }

                switch result {
                case .success(let installedApp):
                    if linkCardID == nil, let doneID = group.results.keys.first
                    {
                        self?.failureRetries[doneID] = nil
                    }
                    // Installed: the kept local package
                    // has done its job (Ann 2026-12-25).
                    self?.discardDownloadedPackage(at: keptPackageURL)
                    completion(.success(()))
                    installedApp.managedObjectContext?.perform {
                        debugLog("Successfully installed app: \(installedApp.bundleIdentifier)")
                    }
                case .failure(let error):
                    if error is CancellationError {
                        // A cancelled local-file install
                        // (the customization dialog, say)
                        // registers no local-file retry
                        // below; clear any store retry
                        // captured tentatively at booking,
                        // or the failure card would
                        // re-install from the source
                        // instead of this file
                        // (Ann 2026-12-14).
                        if linkCardID == nil, let self,
                           let failedID = group.results.keys.first ?? group.sharedContext.pendingAppBundleID
                        {
                            self.failureRetries[failedID] = nil
                        }
                        self?.discardDownloadedPackage(at: keptPackageURL)
                        completion(.failure(OperationError.cancelled))
                    } else {
                        // Local-file install (not a link
                        // job, which retries by
                        // re-downloading): keep the file
                        // URL for the failure card's
                        // retry, keyed by the bundle ID
                        // the pipeline read from the
                        // package (Ann 2026-12-14). The
                        // URL is our kept copy in the
                        // retry directory, so the system
                        // clearing its temporary copies
                        // cannot take it before the tap
                        // (Ann 2026-12-25).
                        if linkCardID == nil, let self,
                           let failedID = group.results.keys.first ?? group.sharedContext.pendingAppBundleID
                        {
                            self.failureRetries[failedID] = .localFile(url)
                        }
                        else
                        {
                            // No failure card will offer a
                            // retry, so nothing may keep
                            // the package around.
                            self?.discardDownloadedPackage(at: keptPackageURL)
                        }
                        if let self {
                            // Link unpack failure counts
                            // as download failure: the
                            // unified retry prompt only
                            // (queued by settleLinkCard),
                            // no error detail, no card
                            // (Ann 2026-12-20). Local
                            // imports and install-phase
                            // failures keep the error
                            // toast beside their card.
                            if !(linkCardID != nil && group.sharedContext.downloadOrUnpackFailed)
                            {
                                ToastView(error: error, opensLog: true).show(in: host)
                            }
                        }
                        completion(.failure(error))
                    }
                }
            }
        }
        
        if let linkCardID
        {
            self.linkInstallProgresses[linkCardID] = group.progress
            self.noteLinkCardStarted(linkCardID)
        }
        return group
    }

    /// Ends a link install's card (Ann 2026-12-13, one
    /// card): success hands its place to the real row;
    /// failure keeps the same card as the failure mark,
    /// group entry retained so the paint can still read
    /// the real icon/version off it.
    private func settleLinkCard(_ cardID: String, result: Result<InstalledApp, Error>)
    {
        // Classify before clearing (Ann 2026-12-20):
        // only the download/unpack operation's own
        // mark is a download failure (unified retry
        // prompt, no card); preflight before it and
        // signing/install after it keep the failure
        // card.
        let settleGroup = self.linkInstallGroups[cardID] ?? self.rowProgressGroups[cardID]
        let isDownloadFailure: Bool
        let isCancelled: Bool
        if case .failure(let error) = result
        {
            isCancelled = Self.isCancellation(error)
            isDownloadFailure = settleGroup?.sharedContext.downloadOrUnpackFailed == true
                && !isCancelled
        }
        else
        {
            isCancelled = false
            isDownloadFailure = false
        }
        self.linkInstallGroups[cardID] = nil
        self.noteLinkCardFinished(cardID)
        let job = self.linkJobs[cardID]
        self.linkJobs[cardID] = nil

        // Painting on the installed row itself
        // (Ann 2026-12-14): no temporary card to hold
        // or keep — the row settles like any
        // overwrite install. finishRowProgress may
        // race this from the sync channel; both write
        // the same outcome, and the hold guard keeps
        // whichever landed first.
        if job?.rowBundleID == cardID
        {
            self.linkDownloadFinishedBytes[cardID] = nil
            switch result
            {
            case .success:
                self.discardDownloadedPackage(at: job?.downloadedFileURL)
                self.failureRetries[cardID] = nil
                self.rowProgressGroups[cardID] = nil
                self.finishUnknownDeadlines[cardID] = nil
                self.rowOperationKinds[cardID] = nil
                if self.completingRowStageTexts[cardID] == nil
                {
                    self.rowProgressKinds[cardID] = nil
                    self.rowProgressStages[cardID] = nil
                    self.completingRowStageTexts[cardID] = Self.rowStageNames(kind: .install).last
                    self.refreshVisibleRowProgress()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                        guard let self, self.completingRowStageTexts[cardID] != nil else { return }
                        self.completingRowStageTexts[cardID] = nil
                        guard self.rowProgressKinds[cardID] == nil else { return }
                        self.collectionView.reloadData()
                    }
                }
            case .failure:
                self.rowProgressGroups[cardID] = nil
                self.rowProgressKinds[cardID] = nil
                self.rowProgressStages[cardID] = nil
                self.finishUnknownDeadlines[cardID] = nil
                self.rowOperationKinds[cardID] = nil
                if isCancelled
                {
                    self.discardDownloadedPackage(at: job?.downloadedFileURL)
                    self.failureRetries[cardID] = nil
                }
                else if isDownloadFailure
                {
                    // Retry registration stays until
                    // the prompt is answered.
                    self.enqueueDownloadFailurePrompt(
                        key: cardID,
                        promptID: settleGroup?.sharedContext.downloadFailurePromptID ?? UUID(),
                        resumeEntries: settleGroup?.sharedContext.downloadResumeEntries ?? [:],
                        temporaryURLs: [settleGroup?.sharedContext.downloadTemporaryDirectory,
                                        job?.downloadedFileURL?.deletingLastPathComponent()].compactMap { $0 }
                    )
                }
                else
                {
                    if let job, let fileURL = job.downloadedFileURL
                    {
                        self.failureRetries[cardID] = .downloadedLink(fileURL, job.url, job.expected)
                    }
                    self.rowProgressFailures[cardID] = "安装失败"
                }
                self.collectionView.reloadData()
            }
            return
        }

        switch result
        {
        case .success(let installedApp):
            self.discardDownloadedPackage(at: job?.downloadedFileURL)
            self.failureRetries[cardID] = nil
            // Settled before the paint tick handed
            // over (Ann 2026-12-20): the real row is
            // already in the list, so the 100% hold
            // lands on it, not on a second card.
            if let landedID = self.installedApp(matching: installedApp.bundleIdentifier)?.bundleIdentifier
            {
                self.pendingCardIDs.removeAll { $0 == cardID }
                self.pendingCardStages[cardID] = nil
                self.pendingCardFailures.remove(cardID)
                self.pendingCardIconLoads.remove(cardID)
                self.pendingCardIconRetryDates[cardID] = nil
                self.pendingCardIconArchive[cardID] = nil
                self.failureSubtitles[cardID] = nil
                self.linkDownloadFinishedBytes[cardID] = nil
                self.rowProgressGroups[cardID] = nil
                self.rowProgressKinds[landedID] = nil
                self.rowProgressStages[landedID] = nil
                if self.completingRowStageTexts[landedID] == nil
                {
                    self.completingRowStageTexts[landedID] = Self.rowStageNames(kind: .install).last
                }
                self.collectionView.collectionViewLayout.invalidateLayout()
                self.refreshVisibleRowProgress()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    guard let self, self.completingRowStageTexts[landedID] != nil else { return }
                    self.completingRowStageTexts[landedID] = nil
                    guard self.rowProgressKinds[landedID] == nil else { return }
                    self.collectionView.reloadData()
                }
                return
            }
            // Hold at a full 100% for a beat, then the
            // real row takes the card's place
            // (Ann 2026-12-13).
            self.completingCardIDs.insert(cardID)
            self.refreshPendingCards()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self, self.completingCardIDs.contains(cardID) else { return }
                self.completingCardIDs.remove(cardID)
                self.pendingCardIDs.removeAll { $0 == cardID }
                self.pendingCardStages[cardID] = nil
                self.pendingCardFailures.remove(cardID)
                self.pendingCardIconLoads.remove(cardID)
                self.pendingCardIconRetryDates[cardID] = nil
                self.pendingCardIconArchive[cardID] = nil
                self.failureSubtitles[cardID] = nil
                self.linkDownloadFinishedBytes[cardID] = nil
                self.rowProgressGroups[cardID] = nil
                self.collectionView.collectionViewLayout.invalidateLayout()
                self.refreshPendingCards()
            }
            return
        case .failure:
            self.linkDownloadFinishedBytes[cardID] = nil
            if isCancelled
            {
                self.discardDownloadedPackage(at: job?.downloadedFileURL)
                // Silent settle: card and retry go,
                // no failure card (Ann 2026-12-20).
                self.pendingCardIDs.removeAll { $0 == cardID }
                self.pendingCardStages[cardID] = nil
                self.pendingCardFailures.remove(cardID)
                self.pendingCardIconLoads.remove(cardID)
                self.pendingCardIconRetryDates[cardID] = nil
                self.pendingCardIconArchive[cardID] = nil
                self.rowProgressGroups[cardID] = nil
                self.failureRetries[cardID] = nil
                self.collectionView.collectionViewLayout.invalidateLayout()
            }
            else if isDownloadFailure
            {
                // Download/unpack failure: unified
                // retry prompt only, card goes, retry
                // registration stays until answered
                // (Ann 2026-12-20).
                self.pendingCardIDs.removeAll { $0 == cardID }
                self.pendingCardStages[cardID] = nil
                self.pendingCardFailures.remove(cardID)
                self.pendingCardIconLoads.remove(cardID)
                self.pendingCardIconRetryDates[cardID] = nil
                self.pendingCardIconArchive[cardID] = nil
                self.rowProgressGroups[cardID] = nil
                self.collectionView.collectionViewLayout.invalidateLayout()
                self.enqueueDownloadFailurePrompt(
                    key: cardID,
                    promptID: settleGroup?.sharedContext.downloadFailurePromptID ?? UUID(),
                    resumeEntries: settleGroup?.sharedContext.downloadResumeEntries ?? [:],
                    temporaryURLs: [settleGroup?.sharedContext.downloadTemporaryDirectory,
                                    job?.downloadedFileURL?.deletingLastPathComponent()].compactMap { $0 }
                )
            }
            else
            {
                if let job, let fileURL = job.downloadedFileURL
                {
                    self.failureRetries[cardID] = .downloadedLink(fileURL, job.url, job.expected)
                }
                if !self.pendingCardIDs.contains(cardID)
                {
                    self.pendingCardIDs.append(cardID)
                    self.pendingCardStages[cardID] = 1
                }
                self.pendingCardFailures.insert(cardID)
            }
        }
        self.refreshPendingCards()
    }
    
    private func downloadAndSideload(from url: URL, expected: LinkExpectedIdentity? = nil, presentingViewController: UIViewController? = nil, completion: @escaping (Result<Void, Error>) -> Void)
    {
        self.pendingImportURL = nil
        self.pendingImportExpected = nil

        // Download phase: top bar only, the plus
        // stays a plus (Ann 2026-12-20).
        // One card for the whole job, with a download
        // stage in front (Ann 2026-12-12, one card
        // 2026-12-13). When the identity came with
        // the link and that app is already installed,
        // the installed row itself is the card —
        // overwrite style from the first byte
        // (Ann 2026-12-14). Otherwise a temporary
        // card under a synthetic key; the key is
        // display-only and never reaches Apple or
        // the pipeline. A row already busy with
        // another job keeps its job; this one starts
        // on a temporary card and reconcileLinkJobs
        // moves it if the row frees up in time.
        let matchedRow = expected.flatMap { self.installedApp(matching: $0.bundleID) }?.bundleIdentifier
        // Every channel a running job can be visible
        // on: AppManager registration and the progress
        // dictionaries land asynchronously, so checking
        // only the booked rows let a just-started
        // update/refresh be stolen from (Ann 2026-12-14).
        let manager = AppManager.shared
        let rowBundleID = matchedRow.flatMap { row in
            (self.linkJobs[row] == nil && self.rowProgressKinds[row] == nil
             && manager.activeGroups[row] == nil
             && manager.installationProgress[row] == nil
             && manager.refreshProgress[row] == nil) ? row : nil
        }
        let cardID = rowBundleID ?? ("link-download-" + UUID().uuidString)
        // This attempt supersedes queued failure
        // prompts for the same link or known app,
        // whatever temporary key they settled
        // under: their "yes" must not start a
        // duplicate, while their "no" still
        // discards only their own resume
        // generation in the prompt center.
        // Prompts for other links/apps keep
        // their ownership (Ann 2026-12-20 audit).
        let knownBundleIDs = Set([expected?.bundleID, matchedRow].compactMap { $0 })
        let knownRowIDs = Set(knownBundleIDs.map { self.resolvedRowBundleID(forExpectedBundleID: $0) })
        for oldKey in Array(self.downloadFailureCardIDs.keys)
        {
            var superseded = oldKey == cardID
                || knownBundleIDs.contains(oldKey)
                || knownRowIDs.contains(oldKey)
            if !superseded, case .link(let oldURL, let oldExpected) = self.failureRetries[oldKey]
            {
                superseded = oldURL == url
                    || oldExpected.map {
                        knownBundleIDs.contains($0.bundleID)
                            || knownRowIDs.contains(self.resolvedRowBundleID(forExpectedBundleID: $0.bundleID))
                    } ?? false
            }
            if superseded
            {
                self.downloadFailureCardIDs[oldKey] = nil
            }
        }
        let jobToken = UUID().uuidString
        self.linkJobs[cardID] = LinkJob(token: jobToken, url: url, expected: expected, rowBundleID: rowBundleID)
        // Retry re-downloads from the same link with
        // the same expected identity (Ann 2026-12-14).
        self.failureRetries[cardID] = .link(url, expected)
        let displayName = expected?.name
            ?? url.deletingPathExtension().lastPathComponent.removingPercentEncoding
            ?? url.deletingPathExtension().lastPathComponent
        // A same-app stale retry gives way to this
        // live job; expected ID and matched row can
        // differ under a custom bundle ID.
        for staleKey in [expected?.bundleID, matchedRow].compactMap({ $0 }) where staleKey != cardID
        {
            if self.rowProgressKinds[staleKey] == nil
            {
                self.failureRetries[staleKey] = nil
            }
        }
        for oldID in self.pendingCardIDs where oldID.hasPrefix("link-download-") && self.pendingCardFailures.contains(oldID)
        {
            self.pendingCardIDs.removeAll { $0 == oldID }
            self.pendingCardStages[oldID] = nil
            self.pendingCardFailures.remove(oldID)
            self.pendingCardIconLoads.remove(oldID)
            self.pendingCardIconRetryDates[oldID] = nil
            self.completingCardIDs.remove(oldID)
            self.pendingCardIconArchive[oldID] = nil
            self.failureSubtitles[oldID] = nil
            self.linkDownloadFinishedBytes[oldID] = nil
            self.rowProgressGroups[oldID] = nil
            self.linkInstallGroups[oldID] = nil
            self.linkInstallProgresses[oldID] = nil
            self.linkJobs[oldID] = nil
            self.failureRetries[oldID] = nil
        }

        // Shared resumable download (Ann 2026-12-20):
        // same auto-retry/resume machinery as the
        // pipeline, keyed by link URL. Failure keeps
        // the resume data for the prompt's "yes";
        // "no" discards it through the prompt center.
        let resumeKey = "link|" + url.absoluteString
        let linkProgress = LinkDownloadProgress()
        let download = ResumableDownload(
            url: url,
            progress: Progress.discreteProgress(totalUnitCount: 100),
            initialResumeData: DownloadAppOperation.takeResumeData(forKey: resumeKey),
            onBytes: { received, expected in
                linkProgress.update(received: received, expected: expected)
            }
        )
        self.linkDownloadCards[cardID] = (name: displayName, progress: linkProgress)
        self.noteLinkCardStarted(cardID)
        if rowBundleID != nil
        {
            self.rowProgressKinds[cardID] = .install
            self.rowProgressStages[cardID] = 1
            self.rowProgressFailures[cardID] = nil
            self.failureSubtitles[cardID] = nil
            self.completingRowStageTexts[cardID] = nil
        }
        else if expected != nil
        {
            self.pendingCardIDs.append(cardID)
            self.pendingCardStages[cardID] = 1
        }
        // No identity (copied/clipboard link): no
        // card at all until the peek or the package
        // identifies the app — 不要重复画卡片
        // (Ann 2026-12-16). The top bar paints the
        // download.
        self.collectionView.collectionViewLayout.invalidateLayout()
        // Starts the paint tick (a running card keeps it
        // alive) and paints the card right away.
        self.syncRowProgress()
        self.refreshDownloadProgressBarAndSpinner()

        Task { [weak self] in
            let result: Result<URL, Error>
            var resumeGeneration: UUID?
            do
            {
                result = .success(try await download.run())
            }
            catch
            {
                if let resumeData = download.leftoverResumeData
                {
                    resumeGeneration = DownloadAppOperation.storeResumeData(resumeData, forKey: resumeKey)
                }
                result = .failure(error)
            }
            await MainActor.run {
                guard let self else
                {
                    if case .success(let tempURL) = result
                    {
                        try? FileManager.default.removeItem(at: tempURL)
                    }
                    return
                }
                // The peek may have rekeyed this job
                // onto its row/card mid-download
                // (Ann 2026-12-16); settle under the
                // job's current key, found by token.
                var cardID = cardID
                if let currentID = self.linkJobs.first(where: { $0.value.token == jobToken })?.key
                {
                    cardID = currentID
                }

                func clearLinkDownload(keepRetry: Bool)
                {
                    self.noteLinkCardFinished(cardID)
                    self.linkDownloadCards[cardID] = nil
                    self.linkJobs[cardID] = nil
                    self.rowProgressKinds[cardID] = nil
                    self.rowProgressStages[cardID] = nil
                    self.rowProgressFailures[cardID] = nil
                    self.failureSubtitles[cardID] = nil
                    self.completingRowStageTexts[cardID] = nil
                    self.pendingCardIDs.removeAll { $0 == cardID }
                    self.pendingCardStages[cardID] = nil
                    self.pendingCardFailures.remove(cardID)
                    self.pendingCardIconLoads.remove(cardID)
                    self.pendingCardIconRetryDates[cardID] = nil
                    self.pendingCardIconArchive[cardID] = nil
                    self.completingCardIDs.remove(cardID)
                    if !keepRetry
                    {
                        self.failureRetries[cardID] = nil
                    }
                    self.collectionView.collectionViewLayout.invalidateLayout()
                    self.collectionView.reloadData()
                    self.refreshPendingCards()
                    self.refreshDownloadProgressBarAndSpinner()
                }
                func markDownloadFailed(temporaryURLs: [URL] = [])
                {
                    clearLinkDownload(keepRetry: true)
                    // This attempt's own prompt identity
                    // and residual generation only: a
                    // queued older prompt for the same
                    // app neither swallows this one nor
                    // deletes its residual.
                    self.enqueueDownloadFailurePrompt(
                        key: cardID,
                        promptID: UUID(uuidString: jobToken) ?? UUID(),
                        resumeEntries: resumeGeneration.map { [resumeKey: $0] } ?? [:],
                        temporaryURLs: temporaryURLs)
                }

                switch result
                {
                case .failure(let error) where (error as NSError).domain == NSURLErrorDomain
                    && (error as NSError).code == NSURLErrorCancelled:
                    // Cancelled download settles
                    // silently: no card, no prompt.
                    clearLinkDownload(keepRetry: false)
                    self.syncRowProgress()
                    completion(.failure(OperationError.cancelled))
                case .failure(let error):
                    markDownloadFailed()
                    completion(.failure(error))
                case .success(let tempURL):
                    let response = download.response
                    var filename = response?.suggestedFilename ?? url.lastPathComponent
                    if !filename.lowercased().hasSuffix(".ipa") { filename += ".ipa" }
                    let destination = FileManager.default.temporaryDirectory
                        .appendingPathComponent(UUID().uuidString)
                        .appendingPathComponent(filename)
                    do {
                        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try FileManager.default.moveItem(at: tempURL, to: destination)
                    } catch {
                        markDownloadFailed(temporaryURLs: [tempURL, destination.deletingLastPathComponent()])
                        completion(.failure(error))
                        return
                    }
                    // Ann (2026-12-13): one card — no swap.
                    // The download entry goes away (bar
                    // with it), the install pipeline's
                    // group is booked under the same
                    // synthetic key, and the top-left plus
                    // spins while it unpacks/installs.
                    self.linkDownloadCards[cardID] = nil
                    self.linkJobs[cardID]?.downloadedFileURL = destination
                    // Keep the finished size for the
                    // subtitle ("下载完成 · 46.0MB") until
                    // the bundle yields the version
                    // (Ann 2026-12-13). The file on disk is
                    // what actually arrived, whatever the
                    // server claimed.
                    let fileSize = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value
                    self.linkDownloadFinishedBytes[cardID] = fileSize
                        ?? max(response?.expectedContentLength ?? 0, 0)
                    if let group = self.sideloadApp(at: destination, linkCardID: cardID, linkJobToken: jobToken, presentingViewController: presentingViewController, completion: completion)
                    {
                        self.rowProgressGroups[cardID] = group
                        self.linkInstallGroups[cardID] = group
                    }
                    self.refreshPendingCards()
                    self.refreshDownloadProgressBarAndSpinner()
                }
            }
        }
        if expected == nil
        {
            // Peek beside the download, never in front
            // of it; failure is silent and simply
            // leaves the job cardless.
            Task { [weak self] in
                guard let identity = await LinkIdentityPeek.peek(url: url) else { return }
                await MainActor.run {
                    self?.applyPeekedIdentity(identity, url: url, token: jobToken)
                }
            }
        }
    }

    @IBAction func deactivateApp(_ sender: UIButton)
    {
        let point = self.collectionView.convert(sender.center, from: sender.superview)
        guard let indexPath = self.collectionView.indexPathForItem(at: point) else { return }
        
        let installedApp = self.dataSource.item(at: indexPath)
        self.deactivate(installedApp)
    }
    
    @objc func presentInactiveAppsAlert()
    {
        var message: String
        
        if UserDefaults.standard.activeAppLimitIncludesExtensions
        {
            message = NSLocalizedString("Non-developer Apple IDs are limited to 3 apps and app extensions. Inactive apps don't count towards your total, but cannot be opened until activated.", comment: "")
        }
        else
        {
            message = NSLocalizedString("Non-developer Apple IDs are limited to 3 apps. Inactive apps are backed up and uninstalled so they don't count towards your total, but will be reinstalled with all their data when activated again.", comment: "")
            
            if UserDefaults.standard.isAppLimitDisabled
            {
                message += "\n\n"
                message += NSLocalizedString("If you're using the MacDirtyCow exploit to remove the 3-app limit, you can install up to 10 apps and app extensions instead.", comment: "")
            }
        }
                
        let alertController = UIAlertController(title: NSLocalizedString("What are inactive apps?", comment: ""), message: message, preferredStyle: .alert)
        alertController.addAction(.ok)
        self.present(alertController, animated: true, completion: nil)
    }
    
    func updateCell(at indexPath: IndexPath)
    {
        guard let cell = collectionView.cellForItem(at: indexPath) as? InstalledAppCollectionViewCell else { return }
        
        let installedApp = self.dataSource.item(at: indexPath)
        self.dataSource.cellConfigurationHandler(cell, installedApp, indexPath)
        
        cell.bannerView.iconImageView.isIndicatingActivity = false
    }
    
    func reconfigureVisibleCells()
    {
        for indexPath in self.collectionView.indexPathsForVisibleItems
        {
            guard let section = Section(rawValue: indexPath.section) else { continue }
            switch section
            {
            case .activeApps, .inactiveApps:
                self.updateCell(at: indexPath)
            default:
                break
            }
        }
    }
    
    @objc func showHiddenUpdatesAlert(_ sender: UIButton)
    {
        guard !self.unsupportedUpdates.isEmpty else { return }
        
        let sortedHiddenUpdates = self.unsupportedUpdates.sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
        
        let title = sortedHiddenUpdates.count == 1 ? NSLocalizedString("Unsupported Update Available", comment: "") : String(format: NSLocalizedString("%@ Unsupported Updates Available", comment: ""), sortedHiddenUpdates.count as NSNumber)
        var message = String(format: NSLocalizedString("These updates don't support iOS %@. Please update your device to the latest iOS version to install them.", comment: ""), ProcessInfo.processInfo.operatingSystemVersion.stringValue)
        message += "\n"
        
        for storeApp in sortedHiddenUpdates
        {
            var title = storeApp.name
            if let appVersion = storeApp.latestAvailableVersion
            {
                title += " " + appVersion.localizedVersion
                
                var osVersion: String? = nil
                if let minOSVersion = appVersion.minOSVersion, !ProcessInfo.processInfo.isOperatingSystemAtLeast(minOSVersion)
                {
                    osVersion = String(format: NSLocalizedString("iOS %@ or later", comment: ""), minOSVersion.stringValue)
                }
                else if let maxOSVersion = appVersion.maxOSVersion, ProcessInfo.processInfo.operatingSystemVersion > maxOSVersion
                {
                    osVersion = String(format: NSLocalizedString("iOS %@ or earlier", comment: ""), maxOSVersion.stringValue)
                }
                
                if let osVersion
                {
                    title += " (" + osVersion + ")"
                }
            }
            
            message += "\n" + title
        }
        
        let alertController = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alertController.addAction(.ok)
        
        self.present(alertController, animated: true)
    }
}

private extension MyAppsViewController
{
    func open(_ installedApp: InstalledApp)
    {
        UIApplication.shared.open(installedApp.openAppURL) { success in
            guard !success else { return }
            
            ToastView(error: OperationError.openAppFailed(name: installedApp.name), opensLog: true).show(in: self)
        }
    }
    
    func refresh(_ installedApp: InstalledApp)
    {
        Task { @MainActor in
            let previousProgress = AppManager.shared.refreshProgress(for: installedApp)
            guard previousProgress == nil else { return }
            
            self.refresh([installedApp]) { (results) in
                // If an error occured, reload the section so the progress bar is no longer visible.
                if results.values.contains(where: { $0.error != nil })
                {
                    DispatchQueue.main.async {
                        self.reconfigureVisibleCells()
                    }
                }
                
                debugLog("Finished refreshing with results: \(results.map { ($0, $1.error?.localizedDescription ?? "success") })")
            }
        }
    }
    
    func resign(_ installedApp: InstalledApp, alternateIconMode: AlternateIconMode = .preserve)
    {
        Task { @MainActor in
            let previousProgress = AppManager.shared.refreshProgress(for: installedApp)
            guard previousProgress == nil else { return }
            
            AppManager.shared.resign(installedApp, alternateIconMode: alternateIconMode, presentingViewController: self) { (result) in
                switch result
                {
                case .failure(let error) where error is CancellationError:
                    debugLog("Resign app cancelled by user.")
                    DispatchQueue.main.async {
                        self.reconfigureVisibleCells()
                    }
                case .failure(let error):
                    debugLog("Failed to resign app: \(error)")
                    DispatchQueue.main.async {
                        ToastView(error: error, opensLog: true).show(in: self.presentingViewController ?? self)
                        self.reconfigureVisibleCells()
                    }
                case .success(let app):
                    debugLog("Successfully resigned app: \(app.name)")
                }
            }
        }
    }
    
    func reinstallFromCache(_ installedApp: InstalledApp, presentingViewController: UIViewController? = nil)
    {
        let host = presentingViewController ?? self
        InstallAppDialog.present(installedApp: installedApp, from: host) { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                let previousProgress = AppManager.shared.installationProgress(for: installedApp)
                guard previousProgress == nil else {
                    previousProgress?.cancel()
                    return
                }
                
                var group: RefreshGroup!
                group = AppManager.shared.reinstall(installedApp, presentingViewController: host) { [weak self] (result) in
                    Task { @MainActor in
                        switch result
                        {
                        case .failure(let error) where error is CancellationError:
                            debugLog("Reinstall from cache cancelled.")
                            self?.reconfigureVisibleCells()
                        case .failure(let error):
                            debugLog("Failed to reinstall from cache: \(error)")
                            // Cache-missing reinstall that
                            // truly downloaded: unified
                            // retry prompt only. A cached (local)
                            // reinstall keeps its detail
                            // (Ann 2026-12-20).
                            if let self, !group.isDownloadOrUnpackFailure {
                                ToastView(error: error, opensLog: true).show(in: host)
                            }
                            self?.reconfigureVisibleCells()
                        case .success(let app):
                            debugLog("Successfully reinstalled app from cache: \(app.name)")
                            self?.reconfigureVisibleCells()
                        }
                    }
                }
                self.reconfigureVisibleCells()
            }
        }
    }
    
    func reinstallFromSource(_ storeApp: StoreApp)
    {
        InstallAppDialog.present(storeApp: storeApp, from: self) { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                let previousProgress = AppManager.shared.installationProgress(for: storeApp)
                guard previousProgress == nil else {
                    previousProgress?.cancel()
                    return
                }
                
                var group: RefreshGroup!
                group = AppManager.shared.install(.app(storeApp), presentingViewController: self) { [weak self] (result) in
                    Task { @MainActor in
                        switch result
                        {
                        case .failure(let error) where error is CancellationError:
                            debugLog("Reinstall from source cancelled.")
                            self?.reconfigureVisibleCells()
                        case .failure(let error):
                            debugLog("Failed to reinstall from source: \(error)")
                            // Download/unpack failure:
                            // unified retry prompt only
                            // (Ann 2026-12-20).
                            if let self, !group.isDownloadOrUnpackFailure {
                                ToastView(error: error, opensLog: true).show(in: self)
                            }
                            self?.reconfigureVisibleCells()
                        case .success(let app):
                            debugLog("Successfully reinstalled app from source: \(app.name)")
                            self?.reconfigureVisibleCells()
                        }
                    }
                }
                self.reconfigureVisibleCells()
            }
        }
    }
    
    func activate(_ installedApp: InstalledApp)
    {
        Task { @MainActor in
            func finish(_ result: Result<InstalledApp, Error>)
            {
                do
                {
                    let app = try result.get()
                    app.managedObjectContext?.perform {
                        app.isActive = true
                        try? app.managedObjectContext?.save()
                    }
                }
                catch is CancellationError
                {
                    // Ignore
                }
                catch
                {
                    debugLog("Failed to activate app: \(error)")
                    
                    DispatchQueue.main.async {
                        ToastView(error: error, opensLog: true).show(in: self)
                    }
                }
            }
                    
            if !UserDefaults.standard.isAppLimitDisabled && UserDefaults.standard.activeAppsLimit != nil
            {
                self.promptToDeactivateApp(for: installedApp) { result in
                    installedApp.managedObjectContext?.perform {
                        switch result
                        {
                        case .failure(let error):
                            finish(.failure(error))
                            
                        case .success:
                            AppManager.shared.activate(installedApp, presentingViewController: self, completionHandler: finish(_:))
                        }
                    }
                }
            }
            else
            {
                AppManager.shared.activate(installedApp, presentingViewController: self, completionHandler: finish(_:))
            }
        }
    }

    private func promptToDeactivateApp(for installedApp: InstalledApp, completion: @escaping (Result<Void, Error>) -> Void) {
        guard let deactivationCandidates = AppManager.shared.appsToDeactivate(for: installedApp) else {
            return completion(.success(()))
        }

        let title: String
        let message: String

        if UserDefaults.standard.activeAppLimitIncludesExtensions {
            if installedApp.appExtensions.isEmpty {
                title = NSLocalizedString("Cannot Activate More than 3 Apps", comment: "")
                message = NSLocalizedString("Non-developer Apple IDs are limited to 3 active apps and app extensions. Please choose an app to deactivate.", comment: "")
            } else {
                title = NSLocalizedString("Cannot Activate More than 3 Apps and App Extensions", comment: "")
                let extCount = installedApp.appExtensions.count
                let extText = extCount == 1 ? NSLocalizedString("app extension", comment: "") : NSLocalizedString("app extensions", comment: "")
                message = String(format: NSLocalizedString("Non-developer Apple IDs are limited to 3 active apps and app extensions, and \"%@\" contains %@ %@. Please choose an app to deactivate.", comment: ""), installedApp.name, NSNumber(value: extCount), extText)
            }
        } else {
            title = NSLocalizedString("Cannot Activate More than 3 Apps", comment: "")
            message = NSLocalizedString("Non-developer Apple IDs are limited to 3 active apps. Please choose an app to deactivate.", comment: "")
        }

        let alertController = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alertController.addAction(UIAlertAction(title: UIAlertAction.cancel.title, style: UIAlertAction.cancel.style) { _ in
            completion(.failure(OperationError.cancelled))
        })

        for activeApp in deactivationCandidates {
            alertController.addAction(UIAlertAction(title: activeApp.name, style: .default) { [weak self] _ in
                guard let self else { return }
                activeApp.isActive = false

                AppManager.shared.deactivate(activeApp, presentingViewController: self) { result in
                    switch result {
                    case .failure(let error):
                        activeApp.managedObjectContext?.perform {
                            activeApp.isActive = true
                            completion(.failure(error))
                        }
                    case .success:
                        self.promptToDeactivateApp(for: installedApp, completion: completion)
                    }
                }
            })
        }

        self.present(alertController, animated: true)
    }
    
    func deactivate(_ installedApp: InstalledApp, completionHandler: ((Result<InstalledApp, Error>) -> Void)? = nil)
    {
        guard installedApp.isActive else { return }
        
        Task { @MainActor in
            AppManager.shared.deactivate(installedApp, presentingViewController: self) { (result) in
                do
                {
                    let app = try result.get()
                    try? app.managedObjectContext?.save()
                    
                    debugLog("Finished deactivating app: \(app.bundleIdentifier)")
                }
                catch is CancellationError
                {
                    // Ignore
                }
                catch
                {
                    debugLog("Failed to deactivate app: \(error)")
                    
                    DispatchQueue.main.async {
                        ToastView(error: error, opensLog: true).show(in: self)
                    }
                }
                
                completionHandler?(result)
            }
        }
    }
    
    func deleteApp(_ installedApp: InstalledApp, completionHandler: ((Result<InstalledApp, Error>) -> Void)? = nil)
    {
        guard installedApp.isActive else { return }
        
        let appName = installedApp.name
        let title = String(format: NSLocalizedString("Delete “%@”?", comment: ""), appName)
        
        let message = String(format: NSLocalizedString("This will remove “%@” from SideStore and erase any backup data for this app.", comment: ""), appName)
        
        let contentVC = DeleteAppAlertViewController()
        
        let alertController = UIAlertController(
            title: title,
            message: message,
            preferredStyle: .alert
        )
        
        alertController.setValue(contentVC, forKey: "contentViewController")
        
        let cancelAction = UIAlertAction(title: NSLocalizedString("Cancel", comment: ""), style: .cancel, handler: nil)
        
        let actionTitleForState: (Bool) -> String = { isChecked in
            isChecked ? NSLocalizedString("Delete", comment: "") : NSLocalizedString("Remove", comment: "")
        }
        
        let confirmAction = UIAlertAction(title: actionTitleForState(contentVC.isChecked), style: .destructive) { [weak self] _ in
            guard let self else { return }
            let deleteFromDevice = contentVC.isChecked
            
            Task { @MainActor in
                if deleteFromDevice {
                    AppManager.shared.deleteApp(installedApp, presentingViewController: self) { (result) in
                        do
                        {
                            let app = try result.get()
                            try? app.managedObjectContext?.save()
                            
                            debugLog("Finished deleting app: \(app.bundleIdentifier)")
                        }
                        catch is CancellationError
                        {
                            // Ignore
                        }
                        catch
                        {
                            debugLog("Failed to delete app: \(error)")
                            
                            DispatchQueue.main.async {
                                ToastView(error: error, opensLog: true).show(in: self)
                            }
                        }
                        
                        completionHandler?(result)
                    }
                } else {
                    AppManager.shared.removeApp(installedApp, presentingViewController: self) { (result) in
                        switch result
                        {
                        case .success:
                            debugLog("Finished removing app: \(installedApp.bundleIdentifier)")
                            completionHandler?(.success(installedApp))
                        case .failure(let error):
                            debugLog("Failed to remove app: \(error)")
                            
                            DispatchQueue.main.async {
                                ToastView(error: error, opensLog: true).show(in: self)
                            }
                            completionHandler?(.failure(error))
                        }
                    }
                }
            }
        }
        
        contentVC.onToggle = { [weak confirmAction] isChecked in
            confirmAction?.setValue(actionTitleForState(isChecked), forKey: "title")
        }
        
        alertController.addAction(cancelAction)
        alertController.addAction(confirmAction)
        
        self.present(alertController, animated: true, completion: nil)
    }
    
    func remove(_ installedApp: InstalledApp)
    {
        let title = String(format: NSLocalizedString("Remove “%@” from SideStore?", comment: ""), installedApp.name)
        let message: String
        
        if UserDefaults.standard.isLegacyDeactivationSupported
        {
            message = NSLocalizedString("You must also delete it from the home screen to fully uninstall the app.", comment: "")
        }
        else
        {
            message = NSLocalizedString("This will also erase any backup data for this app.", comment: "")
        }

        let alertController = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alertController.addAction(.cancel)
        alertController.addAction(UIAlertAction(title: NSLocalizedString("Remove", comment: ""), style: .destructive, handler: { (action) in
            AppManager.shared.removeDeactivatedApp(installedApp) { (result) in
                switch result
                {
                case .success: break
                case .failure(let error):
                    DispatchQueue.main.async {
                        ToastView(error: error, opensLog: true).show(in: self)
                    }
                }
            }
        }))
        
        self.present(alertController, animated: true, completion: nil)
    }
    
    func backup(_ installedApp: InstalledApp)
    {
        debugLog("[UI] User clicked 'Back Up' for app: \(installedApp.bundleIdentifier)")
        Task { @MainActor in
            let title = NSLocalizedString("Start Backup?", comment: "")
            let message = NSLocalizedString("This will replace any previous backups. Please leave SideStore open until the backup is complete.", comment: "")

            let alertController = UIAlertController(title: title, message: message, preferredStyle: .actionSheet)
            alertController.addAction(.cancel)
            
            let actionTitle = String(format: NSLocalizedString("Back Up %@", comment: ""), installedApp.name)
            alertController.addAction(UIAlertAction(title: actionTitle, style: .default, handler: { (action) in
                debugLog("[UI] User confirmed backup dialog for app: \(installedApp.bundleIdentifier). Triggering AppManager.shared.backup.")
                AppManager.shared.backup(installedApp, presentingViewController: self) { (result) in
                    do
                    {
                        let app = try result.get()
                        try? app.managedObjectContext?.save()
                        
                        debugLog("Finished backing up app: \(app.bundleIdentifier)")
                    }
                    catch
                    {
                        debugLog("Failed to back up app: \(error)")
                        
                        DispatchQueue.main.async {
                            ToastView(error: error, opensLog: true).show(in: self)

                            self.reconfigureVisibleCells()
                        }
                    }
                }
                
                DispatchQueue.main.async {
                    self.reconfigureVisibleCells()
                }
            }))
            
            if let popoverController = alertController.popoverPresentationController {
                popoverController.sourceView = self.view
                popoverController.sourceRect = CGRect(x: self.view.bounds.midX, y: self.view.bounds.midY, width: 0, height: 0)
            }
            
            self.present(alertController, animated: true, completion: nil)
        }
    }
    
    func importBackup(for installedApp: InstalledApp, isZip: Bool = false){
        ImportExport.importBackup(presentingViewController: self, for: installedApp, isZip: isZip) { result in
            var toast: ToastView
            switch(result){
            case .failure(let error):
                toast = ToastView(error: error, opensLog: false)
                break
            case .success:
                toast = ToastView(text: "Import Backup successful for \(installedApp.name)",
                                  detailText: "Use 'Restore Backup' option to restore data from this imported backup")
            }
            DispatchQueue.main.async {
                toast.show(in: self)
            }
        }
    }
    
    private func getPreviousBackupURL(_ installedApp: InstalledApp) -> URL
    {
        let backupURL = FileManager.default.backupDirectoryURL(for: installedApp)!
        let backupBakURL = ImportExport.getPreviousBackupURL(backupURL)
        return backupBakURL
    }
    
    func restorePreviousBackup(for installedApp: InstalledApp){
        let backupURL = FileManager.default.backupDirectoryURL(for: installedApp)!
        let backupBakURL = ImportExport.getPreviousBackupURL(backupURL)
        
        // backupBakURL is expected to exist at this point, this needs to be ensured by caller logic
        // or invoke this action only when backupBakURL exists
        
        // delete the current backup
        if(FileManager.default.fileExists(atPath: backupURL.path)){
            try! FileManager.default.removeItem(at: backupURL)
        }
        
        // restore the previously saved backup as current backup
        // (don't delete the N-1 backup yet so copy instead of move)
        try! FileManager.default.copyItem(at: backupBakURL, to: backupURL)
        
        //perform restore of data from the backup
        restore(installedApp)
    }
    
    func restore(_ installedApp: InstalledApp)
    {
        Task { @MainActor in
            let message = String(format: NSLocalizedString("This will replace all data you currently have in %@.", comment: ""), installedApp.name)
            let alertController = UIAlertController(title: NSLocalizedString("Are you sure you want to restore this backup?", comment: ""), message: message, preferredStyle: .actionSheet)
            alertController.addAction(.cancel)
            alertController.addAction(UIAlertAction(title: NSLocalizedString("Restore Backup", comment: ""), style: .destructive, handler: { (action) in
                AppManager.shared.restore(installedApp, presentingViewController: self) { (result) in
                    do
                    {
                        let app = try result.get()
                        try? app.managedObjectContext?.save()
                        
                        debugLog("Finished restoring app: \(app.bundleIdentifier)")
                    }
                    catch
                    {
                        debugLog("Failed to restore app: \(error)")
                        
                        DispatchQueue.main.async {
                            ToastView(error: error, opensLog: true).show(in: self)
                        }
                    }
                }
                
                DispatchQueue.main.async {
                    self.collectionView.reloadSections([Section.activeApps.rawValue])
                }
            }))
            
            if let popoverController = alertController.popoverPresentationController {
                popoverController.sourceView = self.view
                popoverController.sourceRect = CGRect(x: self.view.bounds.midX, y: self.view.bounds.midY, width: 0, height: 0)
            }
            
            self.present(alertController, animated: true, completion: nil)
        }
    }
    
    func exportBackup(for installedApp: InstalledApp, asZip: Bool = false)
    {
        guard let backupURL = FileManager.default.backupDirectoryURL(for: installedApp) else { return }
        
        #if !os(tvOS)
        let exportURL: URL
        if asZip {
            let zipURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(installedApp.name) Backup.zip")
            do {
                try FileManager.default.zipDirectory(at: backupURL, to: zipURL)
                exportURL = zipURL
            } catch {
                ToastView(error: error, opensLog: true).show(in: self)
                return
            }
        } else {
            exportURL = backupURL
        }
        
        let documentPicker = UIDocumentPickerViewController(forExporting: [exportURL], asCopy: true)
        
        // Don't set delegate to avoid conflicting with import callbacks.
        // documentPicker.delegate = self
        
        self.present(documentPicker, animated: true, completion: nil)
        #else
        TVWebFileTransferManager.shared.startExport(fileURL: backupURL, title: "Export App Backup", presentingVC: self)
        #endif
    }
    
    func deleteBackup(for installedApp: InstalledApp)
    {
        let alertController = UIAlertController(
            title: String(format: NSLocalizedString("Delete Backup for “%@”?", comment: ""), installedApp.name),
            message: NSLocalizedString("Are you sure you want to delete the backup for this app? This action cannot be undone.", comment: ""),
            preferredStyle: .alert
        )
        alertController.addAction(UIAlertAction(title: UIAlertAction.cancel.title, style: UIAlertAction.cancel.style))
        alertController.addAction(UIAlertAction(title: NSLocalizedString("Delete Backup", comment: ""), style: .destructive) { [weak self] _ in
            guard let self = self else { return }
            do
            {
                try FileManager.default.deleteBackup(for: installedApp)
                self.collectionView.reloadData()
            }
            catch
            {
                debugLog("Failed to delete backup for \(installedApp.bundleIdentifier): \(error)")
                ToastView(error: error, opensLog: true).show(in: self)
            }
        })
        self.present(alertController, animated: true)
    }
    
    func showAppInfo(_ installedApp: InstalledApp)
    {
        let appInfoView = AppInfoView(installedApp: installedApp)
        let hostingController = UIHostingController(rootView: appInfoView)
        self.present(hostingController, animated: true, completion: nil)
    }
    
    func chooseIcon(for installedApp: InstalledApp)
    {
        #if !os(tvOS)
        self._imagePickerInstalledApp = installedApp
        
        let imagePicker = UIImagePickerController()
        imagePicker.delegate = self
        imagePicker.allowsEditing = true
        self.present(imagePicker, animated: true, completion: nil)
        #else
        TVWebFileTransferManager.shared.startImport(
            acceptedExtensions: ["png", "jpg", "jpeg"],
            title: "Upload Custom App Icon",
            presentingVC: self
        ) { [weak self] fileURL in
            guard let self = self, let fileURL = fileURL else { return }
            if let data = try? Data(contentsOf: fileURL), let image = UIImage(data: data) {
                DispatchQueue.main.async {
                    self.changeIcon(for: installedApp, to: image)
                }
            }
        }
        #endif
    }
    
    func changeIcon(for installedApp: InstalledApp, to image: UIImage?)
    {
        // Remove previous icon from cache.
        self.activeAppsDataSource.prefetchItemCache.removeObject(forKey: installedApp)
        self.inactiveAppsDataSource.prefetchItemCache.removeObject(forKey: installedApp)
        
        if let image = image
        {
            guard let icon = image.resizing(toFill: CGSize(width: 256, height: 256)),
                  let iconData = icon.pngData()
            else { return }
            
            let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("Staged_\(installedApp.bundleIdentifier)_Icon.png")
            do
            {
                try iconData.write(to: tempURL, options: .atomic)
                self.resign(installedApp, alternateIconMode: .set(tempURL))
            }
            catch
            {
                debugLog("Failed to write temporary icon file: \(error)")
                ToastView(error: error, opensLog: true).show(in: self)
                return
            }
        }
        else
        {
            self.resign(installedApp, alternateIconMode: .remove)
        }
    }
    
    func enableJIT(for installedApp: InstalledApp) {
        AppManager.shared.enableJIT(for: installedApp) { result in
            DispatchQueue.main.async {
                switch result {
                case .success:
                    break
                case .failure(let error):
                    ToastView(error: error, opensLog: true).show(in: self)
                    AppManager.shared.log(error, operation: .enableJIT, app: installedApp)
                }
            }
        }
    }
}

private extension MyAppsViewController
{
    @objc func themeColorDidChange(_ notification: Notification)
    {
        // The progress bar tint is captured once in viewDidLoad, and
        // every cell/header on this page reads .altPrimary when it is
        // configured, so a theme change would otherwise leave this
        // page showing the old color until the app is relaunched.
        // Re-apply the progress tint and reload so all of them
        // re-read the new color.
        self.collectionView.reloadData()
    }
    
    @objc func didFetchSource(_ notification: Notification)
    {
        DispatchQueue.main.async {
            self.update()
        }
    }
    
    @objc func importApp(_ notification: Notification)
    {
        // Make sure left UIBarButtonItem has been set.
        self.loadViewIfNeeded()

        guard let url = notification.userInfo?[AppDelegate.importAppDeepLinkURLKey] as? URL else { return }

        // Identity handed over with the link
        // (Ann 2026-12-14), when the sender knew it.
        var expected: LinkExpectedIdentity?
        if let bundleID = notification.userInfo?[AppDelegate.importAppDeepLinkBundleIDKey] as? String, !bundleID.isEmpty
        {
            expected = LinkExpectedIdentity(
                bundleID: bundleID,
                name: notification.userInfo?[AppDelegate.importAppDeepLinkNameKey] as? String,
                version: notification.userInfo?[AppDelegate.importAppDeepLinkVersionKey] as? String
            )
        }

        // If view is not yet attached to the active window hierarchy, queue it for viewDidAppear
        guard self.view.window != nil && self._viewDidAppear else {
            self.pendingImportURL = url
            self.pendingImportExpected = expected
            return
        }

        self.presentImportDialog(for: url, expected: expected)
    }

    private func presentImportDialog(for url: URL, expected: LinkExpectedIdentity? = nil)
    {
        InstallAppDialog.present(
            ipaURL: url,
            expectedName: expected?.name,
            expectedVersion: expected?.version,
            from: self,
            onConfirm: { [weak self] in
                self?.confirmedDeepLinkURL = url
                self?.sideloadApp(at: url, expected: expected) { _ in }
            },
            onCancel: {}
        )
    }

    // MARK: - Clipboard IPA link (Ann 2026-12-12)

    /// Entering this page (or returning to the foreground
    /// on it) checks the clipboard for an .ipa link and
    /// offers to download and install it. The clipboard
    /// is cleared once the alert is shown (Ann 2026-12-12),
    /// so the same link is not offered again on re-entry
    /// and no prompted-link record is kept. The alert itself is
    /// the confirmation — confirming goes straight into
    /// the download-first pipeline, no second dialog.
    private func checkClipboardForIPAURL()
    {
        #if !os(tvOS)
        guard self.isViewLoaded, self.view.window != nil,
              self.navigationController?.visibleViewController == self,
              self.presentedViewController == nil,
              self.pendingImportURL == nil
        else { return }

        // Privacy-preserving pattern check first: only
        // actually read the clipboard when it likely
        // holds a web link, so entering this page does
        // not trigger the system paste banner every time.
        UIPasteboard.general.detectPatterns(for: [.probableWebURL]) { [weak self] result in
            guard case .success(let patterns) = result,
                  patterns.contains(.probableWebURL)
            else { return }

            DispatchQueue.main.async {
                guard let self,
                      self.view.window != nil,
                      self.navigationController?.visibleViewController == self,
                      self.presentedViewController == nil,
                      self.pendingImportURL == nil,
                      let url = Self.clipboardIPAURL()
                else { return }

                // Same link the user just confirmed via
                // deep link: clear the fallback copy
                // silently, no second offer.
                if url == self.confirmedDeepLinkURL
                {
                    self.confirmedDeepLinkURL = nil
                    UIPasteboard.general.items = []
                    return
                }

                let alert = UIAlertController(
                    title: "检测到 IPA 链接",
                    message: "剪贴板里有 \(url.lastPathComponent)，要下载并安装吗？",
                    preferredStyle: .alert
                )
                alert.addAction(UIAlertAction(title: "取消", style: .cancel))
                alert.addAction(UIAlertAction(title: "下载并安装", style: .default) { [weak self] _ in
                    self?.sideloadApp(at: url) { _ in }
                })
                self.present(alert, animated: true)
                // Clear the clipboard once the alert is up:
                // re-entering this page will not offer the
                // link again, and copying it again will.
                UIPasteboard.general.items = []
                UserDefaults.standard.removeObject(forKey: "vaeann.promptedClipboardIPAURLs")
            }
        }
        #endif
    }

    /// First http(s) link in the clipboard whose path
    /// ends in .ipa (query and fragment ignored), whether
    /// the clipboard holds the bare link or text around it.
    private static func clipboardIPAURL() -> URL?
    {
        #if !os(tvOS)
        func isIPAURL(_ url: URL) -> Bool
        {
            guard let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  url.host != nil
            else { return false }
            return url.pathExtension.lowercased() == "ipa"
        }

        if let url = UIPasteboard.general.url, isIPAURL(url)
        {
            return url
        }

        guard let text = UIPasteboard.general.string, !text.isEmpty,
              let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        else { return nil }

        let range = NSRange(text.startIndex..., in: text)
        for match in detector.matches(in: text, options: [], range: range)
        {
            if let url = match.url, isIPAURL(url)
            {
                return url
            }
        }
        return nil
        #else
        return nil
        #endif
    }
    
    #if !os(tvOS)
    @objc func checkForUpdates(_ sender: UIRefreshControl)
    {
        // Ann's fork: a manual check is the user explicitly asking
        // to see everything again, so ignored updates come back.
        // Automatic checks never clear the ignore marks.
        InstalledApp.clearIgnoredUpdates()
        // Pull-to-refresh also re-probes the server,
        // bypassing the minute throttle (Ann 2026-12-09).
        self.refreshServerStatus(manual: true)

        self.performCheckForUpdates {
            sender.endRefreshing()
        }
    }
    #else
    @objc func checkForUpdates()
    {
        InstalledApp.clearIgnoredUpdates()
        
        self.performCheckForUpdates(completion: nil)
    }
    #endif
    
    private func performCheckForUpdates(completion: (() -> Void)? = nil)
    {
        guard !self.isCheckingForUpdates else { return }
        self.isCheckingForUpdates = true

        // Stamp every check so the automatic one stays throttled
        // to once per hour (see autoCheckForUpdatesIfNeeded).
        UserDefaults.standard.set(Date(), forKey: Self.lastUpdateCheckKey)

        Task.detached {
            do
            {
                // async-let so the for-loop below runs first, ensuring we catch didFetchSourceNotification.
                async let result = try await AppManager.shared.fetchSources()
                                
                // .map { $0.name } to avoid "non-sendable type 'Notification?' cannot cross actor boundary" warning.
                for await _ in NotificationCenter.default.notifications(named: AppManager.didFetchSourceNotification).map({ $0.name })
                {
                    // Wait until _after_ didFetchSourceNotification
                    // to prevent incorrect update() animations.
                    break
                }
                
                do
                {
                    do
                    {
                        let (_, context) = try await result
                        
                        try await context.performAsync {
                            try context.save()
                        }
                    }
                    catch let error as AppManager.FetchSourcesError
                    {
                        debugLog("\(error)")
                        try await error.managedObjectContext?.performAsync {
                            try error.managedObjectContext?.save()
                        }
                        
                        throw error
                    }
                }
                catch let mergeError as MergeError
                {
                    guard let sourceID = mergeError.sourceID else { throw mergeError }
                    
                    let sanitizedError = (mergeError as NSError).sanitizedForSerialization()
                    await DatabaseManager.shared.persistentContainer.performBackgroundTask { context in
                        do
                        {
                            guard let source = Source.first(satisfying: NSPredicate(format: "%K == %@", #keyPath(Source.identifier), sourceID), in: context) else { return }
                            
                            source.error = sanitizedError
                            try context.save()
                        }
                        catch
                        {
                            debugLog("[SideStore] Failed to assign error \(sanitizedError.localizedErrorCode) to source \(sourceID). \(error)")
                        }
                    }
                    
                    throw mergeError
                }
            }
            catch let error as NSError
            {
                debugLog("\(error)")
                await MainActor.run {
                    let toastView = ToastView(error: error.withLocalizedTitle(NSLocalizedString("Unable to Check for Updates", comment: "")))
                    toastView.addTarget(nil, action: #selector(TabBarController.presentSources), for: .touchUpInside)
                    toastView.show(in: self)
                }
            }
            
            await MainActor.run {
                self.isCheckingForUpdates = false
                
                // Call update() _after_ setting isCheckingForUpdates to false so it will actually update collection view,
                // but _before_ calling sender.endRefreshing() to avoid weird animation.
                self.update()
                
                completion?()
            }
        }
    }
    
    @objc func didChangeAppIcon(_ notification: Notification)
    {
        guard let altStoreApp = InstalledApp.fetchAltStore(in: DatabaseManager.shared.viewContext) else { return }
        
        // Remove previous icon from cache.
        self.activeAppsDataSource.prefetchItemCache.removeObject(forKey: altStoreApp)
        self.inactiveAppsDataSource.prefetchItemCache.removeObject(forKey: altStoreApp)
        
        if let indexPath = self.activeAppsDataSource.fetchedResultsController.indexPath(forObject: altStoreApp)
        {
            let indexPath = IndexPath(item: indexPath.item, section: Section.activeApps.rawValue)
            
            self.collectionView.reconfigureItems(at: [indexPath])
        }
        
        if let indexPath = self.inactiveAppsDataSource.fetchedResultsController.indexPath(forObject: altStoreApp)
        {
            let indexPath = IndexPath(item: indexPath.item, section: Section.inactiveApps.rawValue)
            
            self.collectionView.reconfigureItems(at: [indexPath])
        }
    }
}

extension MyAppsViewController
{
    override func collectionView(_ collectionView: UICollectionView, viewForSupplementaryElementOfKind kind: String, at indexPath: IndexPath) -> UICollectionReusableView
    {
        let section = Section(rawValue: indexPath.section)!
        
        switch section
        {
        case .noUpdates: return UICollectionReusableView()
        case .activeApps where kind == UICollectionView.elementKindSectionHeader:
            let headerView = collectionView.dequeueReusableSupplementaryView(ofKind: UICollectionView.elementKindSectionHeader, withReuseIdentifier: "ActiveAppsHeader", for: indexPath) as! InstalledAppsCollectionHeaderView
            
            UIView.performWithoutAnimation {
                headerView.layoutMargins.left = self.view.layoutMargins.left
                headerView.layoutMargins.right = self.view.layoutMargins.right
                
                let baseTitle: String
                if UserDefaults.standard.activeAppsLimit == nil || UserDefaults.standard.isAppLimitDisabled
                {
                    baseTitle = NSLocalizedString("Installed", comment: "")
                }
                else
                {
                    baseTitle = NSLocalizedString("Active", comment: "")
                }
                headerView.textLabel.text = baseTitle + " · \(self.activeAppsDataSource.itemCount)"
                self.applyServerStatus(to: headerView)
                headerView.onServerStatusTap = { [weak self] in
                    guard let self else { return }
                    let hosting = UIHostingController(rootView: NavigationView { AnisetteServersView() })
                    hosting.presentationController?.delegate = self
                    self.present(hosting, animated: true)
                }
                
                headerView.applyTextStyle()
                headerView.button.isIndicatingActivity = false
                headerView.button.activityIndicatorView.color = .altPrimary
                headerView.button.setTitle(NSLocalizedString("Refresh All", comment: ""), for: .normal)
                headerView.button.addTarget(self, action: #selector(MyAppsViewController.refreshAllApps(_:)), for: .primaryActionTriggered)
                
                headerView.button.layoutIfNeeded()
                
                if self.isRefreshingAllApps
                {
                    headerView.button.isIndicatingActivity = true
                    headerView.button.accessibilityLabel = NSLocalizedString("Refreshing", comment: "")
                    headerView.button.accessibilityTraits.remove(.notEnabled)
                }
                else
                {
                    headerView.button.isIndicatingActivity = false
                    headerView.button.accessibilityLabel = nil
                }
            }
            
            return headerView
            
        case .inactiveApps where kind == UICollectionView.elementKindSectionHeader:
            let headerView = collectionView.dequeueReusableSupplementaryView(ofKind: UICollectionView.elementKindSectionHeader, withReuseIdentifier: "InactiveAppsHeader", for: indexPath) as! InstalledAppsCollectionHeaderView
            
            UIView.performWithoutAnimation {
                headerView.layoutMargins.left = self.view.layoutMargins.left
                headerView.layoutMargins.right = self.view.layoutMargins.right
                
                headerView.textLabel.text = NSLocalizedString("Inactive", comment: "") + " · \(self.inactiveAppsDataSource.itemCount)"
                headerView.serverStatusLabel.isHidden = true
                headerView.serverStatusSpinner.stopAnimating()
                headerView.button.tintColor = .altPrimary
                headerView.button.setTitle(nil, for: .normal)
                headerView.button.setImage(UIImage(systemName: "questionmark.circle"), for: .normal)
                headerView.button.addTarget(self, action: #selector(MyAppsViewController.presentInactiveAppsAlert), for: .primaryActionTriggered)
                
                headerView.isHidden = (self.inactiveAppsDataSource.itemCount == 0)
            }
            
            return headerView
            
        case .activeApps where kind == UICollectionView.elementKindSectionFooter:
            // Ann's fork (2026-12-06): the temporary
            // install cards, with the App IDs footer
            // stacked below them when this section is
            // the last one. This footer now serves the
            // Active section ALWAYS, cards or no cards:
            // a supplementary view already on screen is
            // never re-vended when only its size
            // changes, so with two footer classes an
            // install starting while the plain App IDs
            // footer was displayed just stretched that
            // footer's frame by a card's height and the
            // card footer never swapped in — the space
            // was reserved and the card never appeared
            // (Ann's screenshot, 2026-12-06 21:49).
            let footerView = collectionView.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: "PendingInstallsFooter", for: indexPath) as! PendingInstallsFooterView
            footerView.layoutMargins.left = self.view.layoutMargins.left
            footerView.layoutMargins.right = self.view.layoutMargins.right
            footerView.setCardIDs(self.visiblePendingCardIDs) { bundleID in
                self.makePendingCardView(bundleID: bundleID)
            }
            // The App IDs strip under the cards is the
            // footer's own replicated strip, NOT the
            // real footer view — a dequeued view must
            // be returned to the collection view, and
            // embedding one here crashed the app
            // (2026-12-06).
            let showsStrip = self.inactiveAppsDataSource.itemCount == 0 && self.activeTeam != nil
            footerView.showsAppIDsStrip = showsStrip
            if showsStrip
            {
                self.configureAppIDsStrip(footerView)
                footerView.onAppIDsButtonTapped = { [weak self] in
                    self?.performSegue(withIdentifier: "showAppIDs", sender: nil)
                }
            }
            else
            {
                footerView.onAppIDsButtonTapped = nil
            }
            self.pendingFooterView = footerView
            self.refreshPendingCards()
            return footerView

        case .activeApps, .inactiveApps:
            let footerView = collectionView.dequeueReusableSupplementaryView(ofKind: UICollectionView.elementKindSectionFooter, withReuseIdentifier: "InstalledAppsFooter", for: indexPath) as! InstalledAppsCollectionFooterView
            self.configureAppIDsFooter(footerView)
            return footerView
        }
    }
    
}

extension MyAppsViewController
{
    private func contextMenu(for installedApp: InstalledApp) -> UIMenu
    {
        var actions = [UIMenuElement]()
        
        let openAction = UIAction(title: NSLocalizedString("Open", comment: ""), image: UIImage(systemName: "arrow.up.forward.app")) { (action) in
            self.open(installedApp)
        }
        
        let openMenu = UIMenu(title: "", options: .displayInline, children: [openAction])
        
        let refreshAction = UIAction(title: NSLocalizedString("Refresh", comment: ""), image: UIImage(systemName: "arrow.clockwise")) { (action) in
            // Defer until the context menu's dismissal
            // animation completes (willEndFor below): the
            // row reconfiguring into its progress state
            // mid-dismissal made the card flash blank for
            // a beat — a fixed 0.35s delay and a snapshot
            // dismissal preview both left the flash
            // (Ann's frame capture 2026-12-09: menu gone,
            // card normal, card blank, card at 6%).
            self.deferUntilContextMenuDismissed { self.refresh(installedApp) }
        }
        
        let resignAction = UIAction(title: NSLocalizedString("Resign", comment: ""), image: UIImage(systemName: "signature")) { (action) in
            self.deferUntilContextMenuDismissed { self.resign(installedApp) }
        }
        
        let reinstallFromCacheAction = UIAction(title: NSLocalizedString("From Cache", comment: ""), image: UIImage(systemName: "signature")) { (action) in
            self.reinstallFromCache(installedApp)
        }
        
        var reinstallSubmenuActions: [UIMenuElement] = [reinstallFromCacheAction]
        if let storeApp = installedApp.storeApp
        {
            let reinstallFromSourceAction = UIAction(title: NSLocalizedString("From Source", comment: ""), image: UIImage(systemName: "icloud.and.arrow.down")) { [weak self] (action) in
                self?.reinstallFromSource(storeApp)
            }
            reinstallSubmenuActions.append(reinstallFromSourceAction)
        }
        let reinstallMenu = UIMenu(title: NSLocalizedString("Reinstall", comment: ""), image: UIImage(systemName: "arrow.triangle.2.circlepath"), children: reinstallSubmenuActions)
        
        let activateAction = UIAction(title: NSLocalizedString("Activate", comment: ""), image: UIImage(systemName: "checkmark.circle")) { (action) in
            self.activate(installedApp)
        }
        
        let deactivateAction = UIAction(title: NSLocalizedString("Deactivate", comment: ""), image: UIImage(systemName: "xmark.circle"), attributes: .destructive) { (action) in
            self.deactivate(installedApp)
        }
        
        let deleteAppAction = UIAction(title: NSLocalizedString("Delete App", comment: ""), image: UIImage(systemName: "trash"), attributes: .destructive) { (action) in
            self.deleteApp(installedApp)
        }
        
        let removeAction = UIAction(title: NSLocalizedString("Remove", comment: ""), image: UIImage(systemName: "trash"), attributes: .destructive) { (action) in
            self.remove(installedApp)
        }
        
        let jitAction = UIAction(title: NSLocalizedString("Enable JIT", comment: ""), image: UIImage(systemName: "bolt")) { (action) in
            self.enableJIT(for: installedApp)
        }
        
        let backupAction = UIAction(title: NSLocalizedString("Create Backup", comment: ""), image: UIImage(systemName: "doc.on.doc")) { (action) in
            self.backup(installedApp)
        }
        
        let exportRawBackupAction = UIAction(title: NSLocalizedString("Export (Raw)", comment: ""), image: UIImage(systemName: "folder")) { (action) in
            self.exportBackup(for: installedApp, asZip: false)
        }
        
        let exportZipBackupAction = UIAction(title: NSLocalizedString("Export (ZIP)", comment: ""), image: UIImage(systemName: "doc.zipper") ?? UIImage(systemName: "archivebox")) { (action) in
            self.exportBackup(for: installedApp, asZip: true)
        }
        
        let exportBackupMenu = UIMenu(title: NSLocalizedString("Export Backup", comment: ""), image: UIImage(systemName: "arrow.up.doc"), children: [exportRawBackupAction, exportZipBackupAction])
        
        let importRawBackupAction = UIAction(title: NSLocalizedString("Import (Raw)", comment: ""), image: UIImage(systemName: "folder")) { (action) in
            self.importBackup(for: installedApp, isZip: false)
        }
        
        let importZipBackupAction = UIAction(title: NSLocalizedString("Import (ZIP)", comment: ""), image: UIImage(systemName: "doc.zipper") ?? UIImage(systemName: "archivebox")) { (action) in
            self.importBackup(for: installedApp, isZip: true)
        }
        
        let importBackupMenu = UIMenu(title: NSLocalizedString("Import Backup", comment: ""), image: UIImage(systemName: "arrow.down.doc"), children: [importRawBackupAction, importZipBackupAction])
        
        let restoreBackupAction = UIAction(title: NSLocalizedString("Restore Backup", comment: "Restores the last or current backup of this app"), image: UIImage(systemName: "arrow.down.doc")) { (action) in
            self.restore(installedApp)
        }

        let restorePreviousBackupAction = UIAction(title: NSLocalizedString("Restore Previous Backup", comment: "Restores the backup saved before the current backup was created."), image: UIImage(systemName: "arrow.down.doc")) { (action) in
            self.restorePreviousBackup(for: installedApp)
        }
        
        let deleteBackupAction = UIAction(title: NSLocalizedString("Delete Backup", comment: ""), image: UIImage(systemName: "trash"), attributes: .destructive) { (action) in
            self.deleteBackup(for: installedApp)
        }
        
        let chooseIconAction = UIAction(title: NSLocalizedString("Photos", comment: ""), image: UIImage(systemName: "photo")) { (action) in
            self.chooseIcon(for: installedApp)
        }
        
        let removeIconAction = UIAction(title: NSLocalizedString("Remove Icon", comment: ""), image: UIImage(systemName: "trash"), attributes: [.destructive]) { (action) in
            self.changeIcon(for: installedApp, to: nil)
        }
        
        let infoAction = UIAction(title: NSLocalizedString("Info", comment: ""), image: UIImage(systemName: "info.circle")) { [weak self] (action) in
            self?.showAppInfo(installedApp)
        }
        
        var changeIconActions = [chooseIconAction]
        if installedApp.hasAlternateIcon
        {
            changeIconActions.append(removeIconAction)
        }
        
        let changeIconMenu = UIMenu(title: NSLocalizedString("Change Icon", comment: ""), image: UIImage(systemName: "photo"), children: changeIconActions)
        
        var backupSubmenuActions = [UIMenuElement]()
        
        if installedApp.isActive
        {
            backupSubmenuActions.append(backupAction)
        }
        else if UTType(installedApp.installedAppUTI) != nil, !UserDefaults.standard.isLegacyDeactivationSupported
        {
            // Allow backing up inactive apps if they are still installed,
            // but on an iOS version that no longer supports legacy deactivation.
            // This handles edge case where you can't install more apps until you
            // delete some, but can't activate inactive apps again to back them up first.
            backupSubmenuActions.append(backupAction)
        }
                
        if let backupDirectoryURL = FileManager.default.backupDirectoryURL(for: installedApp)
        {
            var backupExists = false
            var outError: NSError? = nil
            
            self.coordinator.coordinate(readingItemAt: backupDirectoryURL, options: [.withoutChanges], error: &outError) { (backupDirectoryURL) in

                #if DEBUG && targetEnvironment(simulator)
                backupExists = true
                #else
                backupExists = FileManager.default.fileExists(atPath: backupDirectoryURL.path)
                #endif
            }
            
            if backupExists
            {
                backupSubmenuActions.append(exportBackupMenu)
                
                if installedApp.isActive
                {
                    backupSubmenuActions.append(restoreBackupAction)
                }
                
                backupSubmenuActions.append(deleteBackupAction)
            }
            else if let error = outError
            {
                debugLog("Unable to check if backup exists: \(error)")
            }
        }
        
        if installedApp.isActive
        {
            // import backup into shared backups dir is allowed
            backupSubmenuActions.append(importBackupMenu)
        }
        
        // have an option to restore the n-1 backup
        if FileManager.default.fileExists(atPath: getPreviousBackupURL(installedApp).path){
            backupSubmenuActions.append(restorePreviousBackupAction)
        }
        
        let backupMenu = UIMenu(title: NSLocalizedString("Backup", comment: ""), image: UIImage(systemName: "archivebox"), children: backupSubmenuActions)
        
        let setProfileAction = UIAction(title: NSLocalizedString("Change Provisioning Profile", comment: ""), image: UIImage(systemName: "doc.badge.gearshape")) { [weak self] _ in
            self?.presentSetProfileAlert(for: installedApp)
        }
        
        let resetProfileAction = UIAction(title: NSLocalizedString("Reset Provisioning Profile", comment: ""), image: UIImage(systemName: "arrow.counterclockwise")) { [weak self] _ in
            self?.resetProfile(for: installedApp)
        }
        
        var profileSubmenuActions: [UIMenuElement] = [setProfileAction]
        if ProfileManager.shared.getAssignedProfile(for: installedApp.bundleIdentifier) != nil || installedApp.certificateSerialNumber != nil {
            profileSubmenuActions.append(resetProfileAction)
        }
        let profileMenu = UIMenu(title: NSLocalizedString("Provisioning Profile", comment: ""), image: UIImage(systemName: "doc.plaintext"), children: profileSubmenuActions)
        
        if installedApp.resignedBundleIdentifier.isAltStoreAppID
        {
            actions = [refreshAction, resignAction, reinstallMenu, profileMenu, changeIconMenu]
        }
        else
        {
            if installedApp.isActive
            {
                actions.append(openMenu)
                actions.append(refreshAction)
                actions.append(resignAction)
                actions.append(reinstallMenu)
                actions.append(profileMenu)
            }
            else
            {
                actions.append(activateAction)
                actions.append(resignAction)
                actions.append(reinstallMenu)
                actions.append(profileMenu)
            }
            
            if installedApp.isActive
            {
                actions.append(jitAction)
            }
            
            actions.append(changeIconMenu)
            
            if !backupSubmenuActions.isEmpty
            {
                actions.append(backupMenu)
            }
            
            if installedApp.isActive
            {
                if installedApp.bundleIdentifier != StoreApp.altstoreAppID
                {
                    actions.append(deactivateAction)
                    actions.append(deleteAppAction)
                }
            }
            
            #if DEBUG && targetEnvironment(simulator)
            if installedApp.bundleIdentifier != StoreApp.altstoreAppID
            {
                actions.append(removeAction)
            }
            #else
            
            if (UserDefaults.standard.legacySideloadedApps ?? []).contains(installedApp.bundleIdentifier)
            {
                // Legacy sideloaded app, so can't detect if it's deleted.
                actions.append(removeAction)
            }
            else if !UserDefaults.standard.isLegacyDeactivationSupported && !installedApp.isActive
            {
                // Inactive apps are actually deleted, so we need another way
                // for user to remove them from AltStore.
                actions.append(removeAction)
            }
            
            #endif
        }
        
        actions.append(infoAction)
        
        // Change the order of entries to make changes to how the context menu is displayed
        let orderedActions = [
            openMenu,
            refreshAction,
            resignAction,
            reinstallMenu,
            profileMenu,
            activateAction,
            jitAction,
            changeIconMenu,
            backupMenu,
            infoAction,
            deactivateAction,
            deleteAppAction,
            removeAction,
        ]
        
        // remove non-selected actions from the all-actions ordered list
        // this way the declaration of the action in the above code doesn't determine the context menu order
        actions = orderedActions.filter{ action in actions.contains(action)}
        
        var title: String?
                
        if let storeApp = installedApp.storeApp, storeApp.isPledgeRequired, !storeApp.isPledged
        {
            let error = OperationError.pledgeInactive(appName: installedApp.name)
            title = error.localizedDescription
            
            let allowedActions: Set<UIMenuElement> = [
                openMenu,
                deactivateAction,
                removeAction,
                backupMenu,
                infoAction
            ]
            
            for action in actions where !allowedActions.contains(action)
            {
                if let action = action as? UIAction
                {
                    action.attributes = .disabled
                }
                else if let menu = action as? UIMenu
                {
                    for case let action as UIAction in menu.children
                    {
                        action.attributes = .disabled
                    }
                }
            }
        }
        
        let menu = UIMenu(title: title ?? "", children: actions)
        return menu
    }
    
    #if !os(tvOS)
    override func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration?
    {
        guard !self.isRefreshingAllApps else { return nil }
        
        let section = Section(rawValue: indexPath.section)!
        switch section
        {
        case .noUpdates: return nil
        case .activeApps, .inactiveApps:
            let installedApp = self.dataSource.item(at: indexPath)
            // No menu while a live job owns the row —
            // preparing phase and link-covered rows
            // included, same口径 as the card tap
            // (Ann 2026-12-20 audit). Failure marks
            // keep their menu, as before.
            guard !self.hasLiveJob(for: installedApp.bundleIdentifier)
            else { return nil }
            
            return UIContextMenuConfiguration(identifier: indexPath as NSIndexPath, previewProvider: nil) { (suggestedActions) -> UIMenu? in
                let menu = self.contextMenu(for: installedApp)
                return menu
            }
        }
    }
    
    override func collectionView(_ collectionView: UICollectionView, previewForHighlightingContextMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview?
    {
        guard let indexPath = configuration.identifier as? NSIndexPath else { return nil }
        guard let cell = collectionView.cellForItem(at: indexPath as IndexPath) as? InstalledAppCollectionViewCell else { return nil }
        
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = .systemBackground
        parameters.visiblePath = UIBezierPath(roundedRect: cell.bannerView.bounds, cornerRadius: cell.bannerView.layer.cornerRadius)

        // Opaque snapshot preview (Ann 2026-12-10): the
        // real translucent card lets the system dimming
        // show through and darkens with the background.
        let renderer = UIGraphicsImageRenderer(bounds: cell.bannerView.bounds)
        let snapshot = renderer.image { _ in
            UIColor.systemBackground.setFill()
            UIRectFill(cell.bannerView.bounds)
            cell.bannerView.drawHierarchy(in: cell.bannerView.bounds, afterScreenUpdates: false)
        }
        let snapshotView = UIImageView(image: snapshot)
        snapshotView.frame = cell.bannerView.bounds
        let target = UIPreviewTarget(container: cell, center: cell.bannerView.center)
        return UITargetedPreview(view: snapshotView, parameters: parameters, target: target)
    }

    /// Dismissal preview reuses the highlighting
    /// preview, upstream's one-line form (Ann
    /// 2026-12-10): the real card lands in place
    /// instead of flying out and back.
    override func collectionView(_ collectionView: UICollectionView, previewForDismissingContextMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview?
    {
        guard let indexPath = configuration.identifier as? NSIndexPath else { return nil }
        guard let cell = collectionView.cellForItem(at: indexPath as IndexPath) as? InstalledAppCollectionViewCell else { return nil }

        let parameters = UIPreviewParameters()
        parameters.backgroundColor = .clear
        parameters.visiblePath = UIBezierPath(roundedRect: cell.bannerView.bounds, cornerRadius: cell.bannerView.layer.cornerRadius)
        return UITargetedPreview(view: cell.bannerView, parameters: parameters)
    }
    
    /// Runs `action` after the context menu dismissal
    /// animation completes. Fallback timer covers the
    /// menu already being gone when the action fires.
    private func deferUntilContextMenuDismissed(_ action: @escaping () -> Void)
    {
        self.pendingContextMenuAction = action
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let pending = self?.pendingContextMenuAction else { return }
            self?.pendingContextMenuAction = nil
            pending()
        }
    }

    func collectionView(_ collectionView: UICollectionView, willEndContextMenuInteractionWithConfiguration configuration: UIContextMenuConfiguration, animator: UIContextMenuInteractionAnimating?)
    {
        // Dismissal fade-in (Ann 2026-12-10): the real
        // card fades in as the lifted preview lands,
        // softening the shrink ghost. Expansion keeps
        // the system lift untouched.
        if let indexPath = configuration.identifier as? NSIndexPath,
           let cell = collectionView.cellForItem(at: indexPath as IndexPath) as? InstalledAppCollectionViewCell
        {
            cell.bannerView.alpha = 0
            UIView.animate(withDuration: 0.4) { cell.bannerView.alpha = 1 }
        }
        guard let pending = self.pendingContextMenuAction else { return }
        self.pendingContextMenuAction = nil
        if let animator
        {
            animator.addCompletion { pending() }
        }
        else
        {
            pending()
        }
    }

    #endif
}

extension MyAppsViewController: UIAdaptivePresentationControllerDelegate
{
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController)
    {
        // Returning from the server list: the selection
        // may have changed, re-probe past the throttle.
        self.refreshServerStatus(manual: true)
    }
}

extension MyAppsViewController: UICollectionViewDelegateFlowLayout
{
    func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout, sizeForItemAt indexPath: IndexPath) -> CGSize
    {
        let section = Section.allCases[indexPath.section]
        switch section
        {
        case .noUpdates:
            let size = CGSize(width: collectionView.bounds.width, height: 44)
            return size

        case .activeApps, .inactiveApps:
            return CGSize(width: collectionView.bounds.width, height: 88)
        }
    }
    
    func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout, referenceSizeForHeaderInSection section: Int) -> CGSize
    {
        let section = Section.allCases[section]
        switch section
        {
        case .noUpdates: return .zero

        case .activeApps: return CGSize(width: collectionView.bounds.width, height: 48)
        case .inactiveApps where self.inactiveAppsDataSource.itemCount == 0: return .zero
        case .inactiveApps: return CGSize(width: collectionView.bounds.width, height: 48)
        }
    }
    
    func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout, referenceSizeForFooterInSection section: Int) -> CGSize
    {
        let section = Section.allCases[section]
        
        func appIDsFooterSize() -> CGSize
        {
            guard let _ = self.activeTeam else { return .zero }
            
            // let indexPath = IndexPath(row: 0, section: section.rawValue)
            // let footerView = self.collectionView(collectionView, viewForSupplementaryElementOfKind: UICollectionView.elementKindSectionFooter, at: indexPath) as! InstalledAppsCollectionFooterView
                        
            // let size = footerView.systemLayoutSizeFitting(CGSize(width: collectionView.frame.width, height: UIView.layoutFittingExpandedSize.height),
            //                                               withHorizontalFittingPriority: .required,
            //                                               verticalFittingPriority: .fittingSizeLevel)
            // return size

            // NOTE: double dequeue of cell has been discontinued
            // TODO: Using harcoded value until this is fixed
            return CGSize(width: collectionView.bounds.width, height: 60.5)
        }
        
        switch section
        {
        case .noUpdates: return .zero

        case .activeApps:
            // Ann's fork (2026-12-06): the temporary
            // install cards live in this footer; when
            // this is also the last section, the App
            // IDs footer stacks below them.
            let cardsHeight = CGFloat(self.visiblePendingCardIDs.count) * PendingInstallsFooterView.cardHeight
            let appIDsHeight = (self.inactiveAppsDataSource.itemCount == 0) ? appIDsFooterSize().height : 0
            return CGSize(width: collectionView.bounds.width, height: cardsHeight + appIDsHeight)

        case .inactiveApps where self.inactiveAppsDataSource.itemCount == 0: return .zero
        case .inactiveApps: return appIDsFooterSize()
        }
    }
    
    func collectionView(_ myCV: UICollectionView, layout collectionViewLayout: UICollectionViewLayout, insetForSectionAt section: Int) -> UIEdgeInsets
    {
        let section = Section.allCases[section]
        switch section
        {
        case .noUpdates: return .zero
        case .activeApps where !self.visiblePendingCardIDs.isEmpty:
            // Temporary cards ride in this section's
            // footer; match the 15pt line spacing
            // between real rows (Ann 2026-12-15).
            return UIEdgeInsets(top: 12, left: 0, bottom: 15, right: 0)
        default: return UIEdgeInsets(top: 12, left: 0, bottom: 20, right: 0)
        }
    }
}

#if !os(tvOS)
extension MyAppsViewController: UICollectionViewDragDelegate
{
    func collectionView(_ collectionView: UICollectionView, itemsForBeginning session: UIDragSession, at indexPath: IndexPath) -> [UIDragItem]
    {
        return []
    }
    
    func collectionView(_ collectionView: UICollectionView, dragPreviewParametersForItemAt indexPath: IndexPath) -> UIDragPreviewParameters?
    {
        guard let cell = collectionView.cellForItem(at: indexPath as IndexPath) as? InstalledAppCollectionViewCell else { return nil }
        
        let parameters = UIDragPreviewParameters()
        parameters.backgroundColor = .clear
        parameters.visiblePath = UIBezierPath(roundedRect: cell.bannerView.frame, cornerRadius: cell.bannerView.layer.cornerRadius)
        
        return parameters
    }
    
    func collectionView(_ collectionView: UICollectionView, dragSessionDidEnd session: UIDragSession)
    {
        let previousDestinationIndexPath = self.dropDestinationIndexPath
        self.dropDestinationIndexPath = nil
        
        if let indexPath = previousDestinationIndexPath
        {
            // Access cell directly to prevent UI glitches due to race conditions when refreshing
            self.updateCell(at: indexPath)
        }
    }
}

extension MyAppsViewController: UICollectionViewDropDelegate
{
    func collectionView(_ collectionView: UICollectionView, canHandle session: UIDropSession) -> Bool
    {
        return session.localDragSession != nil
    }
    
    func collectionView(_ collectionView: UICollectionView, dropSessionDidUpdate session: UIDropSession, withDestinationIndexPath destinationIndexPath: IndexPath?) -> UICollectionViewDropProposal
    {
        guard
            !UserDefaults.standard.isAppLimitDisabled,
            let activeAppsLimit = UserDefaults.standard.activeAppsLimit,
            let installedApp = session.items.first?.localObject as? InstalledApp
        else { return UICollectionViewDropProposal(operation: .cancel) }
        
        // Retrieve header attributes for location calculations.
        guard
            let activeAppsHeaderAttributes = collectionView.layoutAttributesForSupplementaryElement(ofKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: Section.activeApps.rawValue)),
            let inactiveAppsHeaderAttributes = collectionView.layoutAttributesForSupplementaryElement(ofKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: Section.inactiveApps.rawValue))
        else { return UICollectionViewDropProposal(operation: .cancel) }
        
        var dropDestinationIndexPath: IndexPath? = nil
        
        defer
        {
            // Animate selection changes.
            
            if dropDestinationIndexPath != self.dropDestinationIndexPath
            {
                let previousIndexPath = self.dropDestinationIndexPath
                self.dropDestinationIndexPath = dropDestinationIndexPath
                
                let indexPaths = [previousIndexPath, dropDestinationIndexPath].compactMap { $0 }
                
                let propertyAnimator = UIViewPropertyAnimator(springTimingParameters: UISpringTimingParameters()) {
                    for indexPath in indexPaths
                    {
                        // Access cell directly so we can animate it correctly.
                        self.updateCell(at: indexPath)
                    }
                }
                propertyAnimator.startAnimation()
            }
        }
        
        let point = session.location(in: collectionView)
        
        if installedApp.isActive
        {
            // Deactivating
            
            if point.y > inactiveAppsHeaderAttributes.frame.minY
            {
                // Inactive apps section.
                return UICollectionViewDropProposal(operation: .copy, intent: .insertAtDestinationIndexPath)
            }
            else if point.y > activeAppsHeaderAttributes.frame.minY
            {
                // Active apps section.
                return UICollectionViewDropProposal(operation: .move, intent: .insertAtDestinationIndexPath)
            }
            else
            {
                return UICollectionViewDropProposal(operation: .cancel)
            }
        }
        else
        {
            // Activating
            
            guard point.y > activeAppsHeaderAttributes.frame.minY else {
                // Above active apps section.
                return UICollectionViewDropProposal(operation: .cancel)
            }
            
            guard point.y < inactiveAppsHeaderAttributes.frame.minY else {
                // Inactive apps section.
                return UICollectionViewDropProposal(operation: .move, intent: .insertAtDestinationIndexPath)
            }
            
            let activeAppsCount = (self.activeAppsDataSource.fetchedResultsController.fetchedObjects ?? []).map { $0.requiredActiveSlots }.reduce(0, +)
            let availableActiveApps = max(activeAppsLimit - activeAppsCount, 0)
            
            if installedApp.requiredActiveSlots <= availableActiveApps
            {
                // Enough active app slots, so no need to deactivate app first.
                return UICollectionViewDropProposal(operation: .copy, intent: .insertAtDestinationIndexPath)
            }
            else
            {
                // Not enough active app slots, so we need to deactivate an app.
                
                // Provided destinationIndexPath is inaccurate.
                guard let indexPath = collectionView.indexPathForItem(at: point), indexPath.section == Section.activeApps.rawValue else {
                    // Invalid destination index path.
                    return UICollectionViewDropProposal(operation: .cancel)
                }
                
                let installedApp = self.dataSource.item(at: indexPath)
                guard installedApp.bundleIdentifier != StoreApp.altstoreAppID else {
                    // Can't deactivate AltStore.
                    return UICollectionViewDropProposal(operation: .forbidden, intent: .insertIntoDestinationIndexPath)
                }
                
                // This app can be deactivated!
                dropDestinationIndexPath = indexPath
                return UICollectionViewDropProposal(operation: .move, intent: .insertIntoDestinationIndexPath)
            }
        }
    }
    
    func collectionView(_ collectionView: UICollectionView, performDropWith coordinator: UICollectionViewDropCoordinator)
    {
        guard let installedApp = coordinator.session.items.first?.localObject as? InstalledApp else { return }
        guard let destinationIndexPath = coordinator.destinationIndexPath else { return }
        
        if installedApp.isActive
        {
            guard destinationIndexPath.section == Section.inactiveApps.rawValue else { return }
            self.deactivate(installedApp)
        }
        else
        {
            guard destinationIndexPath.section == Section.activeApps.rawValue else { return }
            
            switch coordinator.proposal.intent
            {
            case .insertIntoDestinationIndexPath:
                installedApp.isActive = true
                
                let previousInstalledApp = self.dataSource.item(at: destinationIndexPath)
                self.deactivate(previousInstalledApp) { (result) in
                    installedApp.managedObjectContext?.perform {
                        switch result
                        {
                        case .failure: installedApp.isActive = false
                        case .success: self.activate(installedApp)
                        }
                    }
                }
                
            case .insertAtDestinationIndexPath:
                self.activate(installedApp)
                
            case .unspecified: break
            @unknown default: break
            }
        }
    }
}
#endif

extension MyAppsViewController: NSFetchedResultsControllerDelegate
{
    func controllerWillChangeContent(_ controller: NSFetchedResultsController<NSFetchRequestResult>)
    {
        guard let dataSource = self.dataSource(for: controller) else { return }
        
        if self.collectionView.window != nil
        {
            switch dataSource
            {
            case self.activeAppsDataSource: self.didChangeActiveApps = false

            default: break
            }
        }
        
        dataSource.controllerWillChangeContent(controller)
    }
    
    func controller(_ controller: NSFetchedResultsController<NSFetchRequestResult>, didChange sectionInfo: NSFetchedResultsSectionInfo, atSectionIndex sectionIndex: Int, for type: NSFetchedResultsChangeType)
    {
        guard let dataSource = self.dataSource(for: controller) else { return }
        
        dataSource.controller(controller, didChange: sectionInfo, atSectionIndex: sectionIndex, for: type)
    }
    
    func controller(_ controller: NSFetchedResultsController<NSFetchRequestResult>, didChange anObject: Any, at indexPath: IndexPath?, for type: NSFetchedResultsChangeType, newIndexPath: IndexPath?)
    {
        guard let dataSource = self.dataSource(for: controller) else { return }
        
        switch dataSource
        {
        case self.activeAppsDataSource where type == .insert || type == .delete:
            // Update unsupportedUpdates if there is insertion or deletion in active apps section.
            self.didChangeActiveApps = true
            
        default: break
        }
        
        dataSource.controller(controller, didChange: anObject, at: indexPath, for: type, newIndexPath: newIndexPath)
    }
    
    func controllerDidChangeContent(_ controller: NSFetchedResultsController<NSFetchRequestResult>)
    {
        guard let dataSource = self.dataSource(for: controller) else { return }
        
        if self.collectionView.window != nil
        {
            switch dataSource
            {
            case self.activeAppsDataSource, self.inactiveAppsDataSource:
                DispatchQueue.main.async {
                    let inactiveAppsCount = self.inactiveAppsDataSource.itemCount
                    if (inactiveAppsCount == 0) != (self.previousInactiveAppsCount == 0)
                    {
                        self.previousInactiveAppsCount = inactiveAppsCount
                        if let headerView = self.collectionView.supplementaryView(forElementKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: Section.inactiveApps.rawValue)) {
                            headerView.isHidden = (inactiveAppsCount == 0)
                        }
                        self.collectionView.collectionViewLayout.invalidateLayout()
                    }
                    else
                    {
                        self.previousInactiveAppsCount = inactiveAppsCount
                    }
                    
                    if dataSource == self.activeAppsDataSource && self.didChangeActiveApps {
                        self.update()
                    }
                }

            default: break
            }
        }
        
        dataSource.controllerDidChangeContent(controller)
    }
    
    private func dataSource(for controller: NSFetchedResultsController<NSFetchRequestResult>) -> FetchedResultsCollectionViewPrefetchingDataSource<InstalledApp, UIImage>?
    {
        switch controller
        {
        case self.activeAppsDataSource.fetchedResultsController: return self.activeAppsDataSource
        case self.inactiveAppsDataSource.fetchedResultsController: return self.inactiveAppsDataSource
        default: return nil
        }
    }
}

#if !os(tvOS)
extension MyAppsViewController: UIDocumentPickerDelegate
{
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL])
    {
        guard let fileURL = urls.first else { return }
        
        InstallAppDialog.present(ipaURL: fileURL, from: self) { [weak self] in
            self?.sideloadApp(at: fileURL) { (result) in
                debugLog("Sideloaded app at \(fileURL) with result: \(result)")
            }
        }
    }
}
#endif

extension MyAppsViewController: UIViewControllerPreviewingDelegate
{
    @available(iOS, deprecated: 13.0)
    func previewingContext(_ previewingContext: UIViewControllerPreviewing, viewControllerForLocation location: CGPoint) -> UIViewController?
    {
        // Ann's fork: this used to preview update cells; the
        // updates section is gone, so no previews remain.
        return nil
    }

    @available(iOS, deprecated: 13.0)
    func previewingContext(_ previewingContext: UIViewControllerPreviewing, commit viewControllerToCommit: UIViewController)
    {
    }
}

#if !os(tvOS)
extension MyAppsViewController: UIImagePickerControllerDelegate, UINavigationControllerDelegate
{
    func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey : Any])
    {
        defer {
            picker.dismiss(animated: true, completion: nil)
            self._imagePickerInstalledApp = nil
        }
        
        guard let image = info[.editedImage] as? UIImage, let installedApp = self._imagePickerInstalledApp else { return }
        self.changeIcon(for: installedApp, to: image)
    }
    
    func imagePickerControllerDidCancel(_ picker: UIImagePickerController)
    {
        picker.dismiss(animated: true, completion: nil)
        self._imagePickerInstalledApp = nil
    }
}
#endif

extension MyAppsViewController {
    private func presentSetProfileAlert(for installedApp: InstalledApp) {
        let picker = SelectProfileViewController(installedApp: installedApp)
        picker.onSelectProfile = { [weak self] profile in
            self?.setProfile(profile, for: installedApp)
        }
        picker.present(from: self)
    }

    private func setProfile(_ profile: ALTProvisioningProfile, for installedApp: InstalledApp) {
        ProfileManager.shared.setAssignedProfile(profile, for: installedApp.bundleIdentifier)
        let matchingCert = ProfileManager.shared.getMatchingCertificate(for: profile)
        let context = DatabaseManager.shared.viewContext
        context.performAndWait {
            installedApp.certificateSerialNumber = matchingCert?.serialNumber
            try? context.save()
        }
        self.resign(installedApp)
    }

    private func resetProfile(for installedApp: InstalledApp) {
        ProfileManager.shared.setAssignedProfile(nil, for: installedApp.bundleIdentifier)
        let context = DatabaseManager.shared.viewContext
        context.performAndWait {
            installedApp.certificateSerialNumber = nil
            try? context.save()
        }
        self.resign(installedApp)
    }
}
