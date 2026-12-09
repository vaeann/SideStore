//
//  FetchedResultsDataSource.swift
//  AltStore
//
//  Created by Magesh K on 8/9/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

@preconcurrency import UIKit
import CoreData

internal final class ProxyPredicate: NSCompoundPredicate {
    convenience init(predicate: NSPredicate?, externalPredicate: NSPredicate?) {
        var subpredicates = [NSPredicate]()
        if let externalPredicate = externalPredicate {
            subpredicates.append(externalPredicate)
        }
        if let predicate = predicate {
            subpredicates.append(predicate)
        }
        self.init(type: .and, subpredicates: subpredicates)
    }
    
    override init(type: NSCompoundPredicate.LogicalType, subpredicates: [NSPredicate]) {
        super.init(type: type, subpredicates: subpredicates)
    }
    
    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }
}

open class FetchedResultsDataSource<ContentType: NSManagedObject, CellType: UIView & CellContentCell, ViewType: UIScrollView, DataSourceType>: CellContentDataSource<ContentType, CellType, ViewType, DataSourceType>, NSFetchedResultsControllerDelegate {
    open var liveFetchLimit: Int = 0 {
        didSet {
            guard liveFetchLimit != oldValue else { return }
            refreshItemCount()
            reload()
        }
    }
    
    open var externalPredicate: NSPredicate?
    private var isObservingPredicate = false
    
    private func setupPredicateObservation() {
        guard !isObservingPredicate else { return }
        fetchedResultsController.fetchRequest.addObserver(self, forKeyPath: "predicate", options: .new, context: nil)
        isObservingPredicate = true
    }
    
    private func teardownPredicateObservation() {
        guard isObservingPredicate else { return }
        fetchedResultsController.fetchRequest.removeObserver(self, forKeyPath: "predicate")
        isObservingPredicate = false
    }
    
    open override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey : Any]?, context: UnsafeMutableRawPointer?) {
        if keyPath == "predicate", let fetchRequest = object as? NSFetchRequest<ContentType> {
            let newPredicate = change?[.newKey] as? NSPredicate
            if !(newPredicate is ProxyPredicate) {
                self.externalPredicate = newPredicate
                let proxyPredicate = ProxyPredicate(predicate: self.predicate, externalPredicate: self.externalPredicate)
                fetchRequest.predicate = proxyPredicate
            }
        } else {
            super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context)
        }
    }
    
    deinit {
        teardownPredicateObservation()
    }
    
    open var fetchedResultsController: NSFetchedResultsController<ContentType> {
        willSet {
            teardownPredicateObservation()
            fetchedResultsController.fetchRequest.predicate = self.externalPredicate
            self.externalPredicate = nil
        }
        didSet {
            if fetchedResultsController.delegate == nil {
                fetchedResultsController.delegate = self
            }
            
            self.externalPredicate = fetchedResultsController.fetchRequest.predicate
            let proxyPredicate = ProxyPredicate(predicate: self.predicate, externalPredicate: self.externalPredicate)
            fetchedResultsController.fetchRequest.predicate = proxyPredicate
            
            setupPredicateObservation()
            reload()
        }
    }
    private var _itemCount: Int = 0
    open override var itemCount: Int {
        get {
            performFetchIfNeeded()
            guard let sections = fetchedResultsController.sections else {
                return 0
            }
            let limit = liveFetchLimit > 0 ? liveFetchLimit : Int.max
            return sections.reduce(0) { partialResult, sectionInfo in
                partialResult + min(sectionInfo.numberOfObjects, limit)
            }
        }
        set {
            _backingItemCount = newValue
        }
    }
    private var _backingItemCount: Int = 0
    
    open override var contentView: ViewType? {
        didSet {
            performFetchIfNeeded()
        }
    }

    public init(fetchedResultsController: NSFetchedResultsController<ContentType>) {
        self.fetchedResultsController = fetchedResultsController
        super.init()
        if fetchedResultsController.delegate == nil {
            fetchedResultsController.delegate = self
        }
        
        self.externalPredicate = fetchedResultsController.fetchRequest.predicate
        let proxyPredicate = ProxyPredicate(predicate: self.predicate, externalPredicate: self.externalPredicate)
        fetchedResultsController.fetchRequest.predicate = proxyPredicate
        
        setupPredicateObservation()
        refreshItemCount()
    }
    public convenience init(fetchRequest: NSFetchRequest<ContentType>, managedObjectContext: NSManagedObjectContext) {
        self.init(fetchedResultsController: NSFetchedResultsController(fetchRequest: fetchRequest, managedObjectContext: managedObjectContext, sectionNameKeyPath: nil, cacheName: nil))
    }
    private func performFetchIfNeeded() {
        guard fetchedResultsController.sections == nil else { return }
        try? fetchedResultsController.performFetch()
        refreshItemCount()
    }
    private func reload() { (contentView as? UICollectionView)?.reloadData(); (contentView as? UITableView)?.reloadData() }

    /// Plan-B reload with a FLIP move animation (Ann
    /// 2026-12-09): the wholesale reload stays (it is
    /// what keeps the batch-update ledger from
    /// crashing), but cards whose position changed
    /// slide from their old spot to the new one
    /// instead of hard-cutting. Capture visible cell
    /// frames by object identity, reload, then offset
    /// moved cells back and animate to identity.
    /// Insert/delete get no animation.
    private func reloadWithMoveAnimation()
    {
        guard let collectionView = contentView as? UICollectionView, collectionView.window != nil else
        {
            reload()
            return
        }
        // Visible index paths are global (composite
        // sections); translate to this child's local
        // space and bounds-check before touching the
        // fetched results — an untranslated section
        // crashed with "no section at index 1"
        // (Ann's device, 2026-12-09).
        func localItem(at globalIndexPath: IndexPath) -> ContentType?
        {
            guard let local = self.localIndexPath(for: globalIndexPath),
                  let sections = fetchedResultsController.sections,
                  local.section < sections.count,
                  local.item < sections[local.section].numberOfObjects
            else { return nil }
            return self.item(at: local)
        }
        var oldFrames: [NSManagedObjectID: CGRect] = [:]
        for indexPath in collectionView.indexPathsForVisibleItems
        {
            guard let cell = collectionView.cellForItem(at: indexPath),
                  let item = localItem(at: indexPath) else { continue }
            oldFrames[item.objectID] = cell.frame
        }
        collectionView.reloadData()
        collectionView.layoutIfNeeded()
        for indexPath in collectionView.indexPathsForVisibleItems
        {
            guard let cell = collectionView.cellForItem(at: indexPath),
                  let item = localItem(at: indexPath) else { continue }
            guard let oldFrame = oldFrames[item.objectID] else { continue }
            let dy = oldFrame.minY - cell.frame.minY
            guard abs(dy) > 1 else { continue }
            cell.transform = CGAffineTransform(translationX: 0, y: dy)
            UIView.animate(withDuration: 0.35, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
                cell.transform = .identity
            }
        }
    }
    private func refreshItemCount() {
        guard let sections = fetchedResultsController.sections else {
            itemCount = 0
            return
        }
        
        let limit = liveFetchLimit > 0 ? liveFetchLimit : Int.max
        itemCount = sections.reduce(0) { partialResult, sectionInfo in
            partialResult + min(sectionInfo.numberOfObjects, limit)
        }
    }
    public override func numberOfSections(in contentView: ViewType) -> Int {
        performFetchIfNeeded()
        refreshItemCount()
        return fetchedResultsController.sections?.count ?? 0
    }
    public override func contentView(_ contentView: ViewType, numberOfItemsInSection section: Int) -> Int {
        performFetchIfNeeded()
        refreshItemCount()
        let count = fetchedResultsController.sections?[section].numberOfObjects ?? 0
        return liveFetchLimit > 0 ? min(count, liveFetchLimit) : count
    }
    public override func item(at indexPath: IndexPath) -> ContentType { fetchedResultsController.object(at: indexPath) }
    public override func filterContent(with predicate: NSPredicate?) {
        let proxyPredicate = ProxyPredicate(predicate: predicate, externalPredicate: self.externalPredicate)
        fetchedResultsController.fetchRequest.predicate = proxyPredicate
        try? fetchedResultsController.performFetch()
        refreshItemCount()
    }

    // Ann's fork (2026-12-06): the two flags below track whether
    // THIS data source opened an update transaction on the view
    // and whether it dropped any change because the view was not
    // in a window. Upstream decides purely from the window state
    // at each callback, which loses changes when the window state
    // flips mid-stream: a stream that starts off-window drops its
    // changes, and if the view is back in a window by the end of
    // the stream, upstream's endUpdates() no-ops against a counter
    // that was never begun — nothing is applied and nothing is
    // reloaded, so the view's cached counts stay stale until some
    // unrelated reload. The next insert/delete then applies
    // against the stale count and UIKit aborts with an invalid
    // batch updates exception (seen on device twice: completing
    // an install, and deactivating an app — both times a record
    // crossing between the active and inactive lists). The mirror
    // image leaks the other way: a stream that begins on-window
    // but ends off-window took upstream's reloadData branch, so
    // its endUpdates() never ran and the shared transaction
    // counter (and its recorded operations) stayed poisoned.
    private var forkBeganUpdates = false
    private var forkDroppedChanges = false

    // Ann's fork (2026-12-06, plan B): when
    // forkReloadsOnContentChange is set, this data source
    // never touches the batch-update bookkeeping at all —
    // a content change simply reloads the view. The My
    // Apps active/inactive lists use this: the incremental
    // ledger kept producing invalid batch updates on
    // device (a lone insert against unchanged counts when
    // an install completed), and the plan-A flags above
    // did not catch that shape — it recurred twice on the
    // build that shipped them, symbolicated to the same
    // four frames (2026-12-06 21:32 and 22:20 crashes).
    // A reload has no ledger to disagree with, so that
    // failure class is gone structurally; the cost is
    // losing the move animation when an app crosses
    // between the two lists. Other data sources keep the
    // upstream incremental path (with plan A above).
    open var forkReloadsOnContentChange = false
    private var forkHasPendingReload = false

    public func controllerWillChangeContent(_ controller: NSFetchedResultsController<NSFetchRequestResult>) {
        if forkReloadsOnContentChange {
            forkHasPendingReload = true
            return
        }

        if (contentView?.window) != nil {
            forkBeganUpdates = true
            (contentView as? CellContentTransactionUpdateable)?.beginUpdates()
        }
    }

    public func controllerDidChangeContent(_ controller: NSFetchedResultsController<NSFetchRequestResult>) {
        refreshItemCount()
        if forkReloadsOnContentChange {
            // Plan B (see forkReloadsOnContentChange):
            // resync wholesale; no transaction to close.
            if forkHasPendingReload {
                forkHasPendingReload = false
                reloadWithMoveAnimation()
            }
            return
        }

        if forkBeganUpdates {
            // Always close the transaction this data source opened,
            // whatever the window state is now: the batch bookkeeping
            // stays balanced and the view's counts stay consistent.
            forkBeganUpdates = false
            forkDroppedChanges = false
            (contentView as? CellContentTransactionUpdateable)?.endUpdates()
        } else if forkDroppedChanges {
            // The stream's changes were dropped while the view was
            // off-window and no transaction was opened. Resync from
            // the fetched results instead of leaving stale counts.
            forkDroppedChanges = false
            (contentView as? UITableView)?.reloadData()
            (contentView as? UICollectionView)?.reloadData()
        } else if (contentView?.window) != nil {
            (contentView as? CellContentTransactionUpdateable)?.endUpdates()
        } else {
            (contentView as? UITableView)?.reloadData()
            (contentView as? UICollectionView)?.reloadData()
        }
    }

    public func controller(_ controller: NSFetchedResultsController<NSFetchRequestResult>, didChange anObject: Any, at indexPath: IndexPath?, for type: NSFetchedResultsChangeType, newIndexPath: IndexPath?) {
        if forkReloadsOnContentChange {
            forkHasPendingReload = true
            return
        }

        guard contentView?.window != nil else {
            forkDroppedChanges = true
            return
        }
        
        let changeType: CellContentChange.ChangeType
        switch type {
        case .insert: changeType = .insert
        case .delete: changeType = .delete
        case .move: changeType = .move
        case .update: changeType = .update
        @unknown default: changeType = .update
        }
        
        var change: CellContentChange? = nil
        if type == .update && indexPath != newIndexPath && indexPath != nil && newIndexPath != nil {
            change = CellContentChange(type: .move, currentIndexPath: indexPath, destinationIndexPath: newIndexPath)
        } else {
            change = CellContentChange(type: changeType, currentIndexPath: indexPath, destinationIndexPath: newIndexPath)
        }
        
        guard let actualChange = change else { return }
        actualChange.rowAnimation = self.rowAnimation
        
        var finalChange: CellContentChange? = actualChange
        
        if self.liveFetchLimit > 0 {
            // Reflects _previous_ section counts.
            var currentSectionCount = -1
            var destinationSectionCount = -1
            
            var currentSection: NSFetchedResultsSectionInfo? = nil
            if let ip = indexPath, ip.section < self.fetchedResultsController.sections?.count ?? 0 {
                currentSection = self.fetchedResultsController.sections?[ip.section]
            }
            
            if let ip = indexPath {
                let globalIndexPath = indexPathTranslator?.dataSource(self, globalIndexPathForLocalIndexPath: ip) ?? ip
                if let tableView = contentView as? UITableView {
                    currentSectionCount = tableView.numberOfRows(inSection: globalIndexPath.section)
                } else if let collectionView = contentView as? UICollectionView {
                    currentSectionCount = collectionView.numberOfItems(inSection: globalIndexPath.section)
                }
            }
            
            if let newIP = newIndexPath {
                let globalIndexPath = indexPathTranslator?.dataSource(self, globalIndexPathForLocalIndexPath: newIP) ?? newIP
                let numberOfSections: Int
                if let tableView = contentView as? UITableView {
                    numberOfSections = tableView.numberOfSections
                } else if let collectionView = contentView as? UICollectionView {
                    numberOfSections = collectionView.numberOfSections
                } else {
                    numberOfSections = 0
                }
                
                if globalIndexPath.section < numberOfSections {
                    if let tableView = contentView as? UITableView {
                        destinationSectionCount = tableView.numberOfRows(inSection: globalIndexPath.section)
                    } else if let collectionView = contentView as? UICollectionView {
                        destinationSectionCount = collectionView.numberOfItems(inSection: globalIndexPath.section)
                    }
                } else {
                    destinationSectionCount = 0
                }
            }
            
            switch actualChange.type {
            case .insert:
                if let newIP = newIndexPath, newIP.item >= self.liveFetchLimit {
                    return
                }
            case .delete:
                if let ip = indexPath, ip.item >= self.liveFetchLimit {
                    return
                }
                if currentSectionCount >= self.liveFetchLimit, let ip = indexPath {
                    let insertedIndexPath = IndexPath(item: self.liveFetchLimit - 1, section: ip.section)
                    if isValidIndexPath(insertedIndexPath) {
                        let balancingChange = CellContentChange(type: .insert, currentIndexPath: nil, destinationIndexPath: insertedIndexPath)
                        balancingChange.rowAnimation = self.rowAnimation
                        self.addChange(balancingChange)
                    }
                }
            case .update:
                if let ip = indexPath, ip.item >= self.liveFetchLimit {
                    return
                }
            case .move:
                guard let ip = indexPath, let newIP = newIndexPath else { break }
                if ip.item >= self.liveFetchLimit && newIP.item >= self.liveFetchLimit {
                    return
                } else if ip.item >= self.liveFetchLimit && newIP.item < self.liveFetchLimit {
                    finalChange = CellContentChange(type: .insert, currentIndexPath: nil, destinationIndexPath: newIP)
                    finalChange?.rowAnimation = self.rowAnimation
                    if destinationSectionCount >= self.liveFetchLimit {
                        let deletedIndexPath = IndexPath(item: self.liveFetchLimit - 1, section: newIP.section)
                        let balancingChange = CellContentChange(type: .delete, currentIndexPath: deletedIndexPath, destinationIndexPath: nil)
                        balancingChange.rowAnimation = self.rowAnimation
                        self.addChange(balancingChange)
                    }
                } else if ip.item < self.liveFetchLimit && newIP.item >= self.liveFetchLimit {
                    finalChange = CellContentChange(type: .delete, currentIndexPath: ip, destinationIndexPath: nil)
                    finalChange?.rowAnimation = self.rowAnimation
                    if currentSectionCount >= self.liveFetchLimit, (currentSection?.numberOfObjects ?? 0) > self.liveFetchLimit {
                        let insertedIndexPath = IndexPath(item: self.liveFetchLimit - 1, section: ip.section)
                        let balancingChange = CellContentChange(type: .insert, currentIndexPath: nil, destinationIndexPath: insertedIndexPath)
                        balancingChange.rowAnimation = self.rowAnimation
                        self.addChange(balancingChange)
                    }
                } else if ip.section != newIP.section {
                    if currentSectionCount >= self.liveFetchLimit, (currentSection?.numberOfObjects ?? 0) > self.liveFetchLimit {
                        let insertedIndexPath = IndexPath(item: self.liveFetchLimit - 1, section: ip.section)
                        let balancingChange = CellContentChange(type: .insert, currentIndexPath: nil, destinationIndexPath: insertedIndexPath)
                        balancingChange.rowAnimation = self.rowAnimation
                        self.addChange(balancingChange)
                    }
                    if destinationSectionCount >= self.liveFetchLimit {
                        let deletedIndexPath = IndexPath(item: self.liveFetchLimit - 1, section: newIP.section)
                        let balancingChange = CellContentChange(type: .delete, currentIndexPath: deletedIndexPath, destinationIndexPath: nil)
                        balancingChange.rowAnimation = self.rowAnimation
                        self.addChange(balancingChange)
                    }
                }
            }
        }
        
        if let changeToDispatch = finalChange {
            addChange(changeToDispatch)
        }
    }

    public func controller(_ controller: NSFetchedResultsController<NSFetchRequestResult>, didChange sectionInfo: NSFetchedResultsSectionInfo, atSectionIndex sectionIndex: Int, for type: NSFetchedResultsChangeType) {
        if forkReloadsOnContentChange {
            forkHasPendingReload = true
            return
        }

        guard contentView?.window != nil else {
            forkDroppedChanges = true
            return
        }
        
        let changeType: CellContentChange.ChangeType
        switch type {
        case .insert: changeType = .insert
        case .delete: changeType = .delete
        case .move: changeType = .move
        case .update: changeType = .update
        @unknown default: changeType = .update
        }
        let change = CellContentChange(type: changeType, sectionIndex: sectionIndex)
        change.rowAnimation = self.rowAnimation
        addChange(change)
    }
}

open class FetchedResultsCollectionViewDataSource<ContentType: NSManagedObject>: FetchedResultsDataSource<ContentType, UICollectionViewCell, UICollectionView, UICollectionViewDataSource> {}
open class FetchedResultsTableViewDataSource<ContentType: NSManagedObject>: FetchedResultsDataSource<ContentType, UITableViewCell, UITableView, UITableViewDataSource> {}
open class FetchedResultsCollectionViewPrefetchingDataSource<ContentType: NSManagedObject, PrefetchContentType>: FetchedResultsCollectionViewDataSource<ContentType>, CellContentPrefetchingDataSource, UICollectionViewDataSourcePrefetching {
    public var prefetchItemCache = NSCache<AnyObject, AnyObject>()
    public var prefetchHandler: ((ContentType, IndexPath) async throws -> PrefetchContentType?)?
    public var prefetchCompletionHandler: ((UICollectionViewCell, PrefetchContentType?, IndexPath, Error?) -> Void)?
    
    private var prefetchTasks: [IndexPath: Task<Void, Never>] = [:]

    public override func configureCell(_ cell: UICollectionViewCell, at indexPath: IndexPath) {
        super.configureCell(cell, at: indexPath)

        prefetchTasks[indexPath]?.cancel()

        let item = self.item(at: indexPath)
        if let cached = prefetchItemCache.object(forKey: item as AnyObject) as? PrefetchContentType {
            self.prefetchCompletionHandler?(cell, cached, indexPath, nil)
            return
        }
        
        guard let prefetchHandler else { return }
        
        prefetchTasks[indexPath] = Task { @MainActor [weak self, weak cell] in
            defer { self?.prefetchTasks.removeValue(forKey: indexPath) }
            do {
                // Ann's fork (2026-12-06): a nil result (e.g. an app
                // icon that can't be read from disk) must still be
                // delivered to the completion handler below - exiting
                // early here left the cell's spinner running forever.
                let content = try await prefetchHandler(item, indexPath)
                guard !Task.isCancelled else { return }

                if let content {
                    self?.prefetchItemCache.setObject(content as AnyObject, forKey: item as AnyObject)
                }

                guard let self, let cell else {
                    return
                }
                if let collectionView = self.contentView,
                   let cellIndexPath = collectionView.indexPath(for: cell) {
                    let localIndexPath = self.localIndexPath(for: cellIndexPath) ?? cellIndexPath
                    if self.isValidIndexPath(localIndexPath) {
                        let currentItem = self.item(at: localIndexPath)
                        if (currentItem as AnyObject) === (item as AnyObject) || localIndexPath == indexPath {
                            self.prefetchCompletionHandler?(cell, content, localIndexPath, nil)
                        } else {
                        }
                    } else {
                    }
                } else {
                    self.prefetchCompletionHandler?(cell, content, indexPath, nil)
                }
            } catch {
                guard !Task.isCancelled else { return }
                guard let self, let cell else { return }
                self.prefetchCompletionHandler?(cell, nil, indexPath, error)
            }
        }
    }

    public func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        guard let prefetchHandler else { return }
        for indexPath in indexPaths {
            guard isValidIndexPath(indexPath) else { continue }
            let item = self.item(at: indexPath)
            if prefetchItemCache.object(forKey: item as AnyObject) != nil {
                continue
            }
            guard prefetchTasks[indexPath] == nil else { continue }
            
            prefetchTasks[indexPath] = Task { [weak self] in
                defer { self?.prefetchTasks.removeValue(forKey: indexPath) }
                let content = try? await prefetchHandler(item, indexPath)
                guard let content else { return }
                guard !Task.isCancelled else { return }
                self?.prefetchItemCache.setObject(content as AnyObject, forKey: item as AnyObject)
            }
        }
    }
    public func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        for indexPath in indexPaths {
            prefetchTasks[indexPath]?.cancel()
            prefetchTasks.removeValue(forKey: indexPath)
        }
    }
}

open class FetchedResultsTableViewPrefetchingDataSource<ContentType: NSManagedObject, PrefetchContentType>: FetchedResultsTableViewDataSource<ContentType>, CellContentPrefetchingDataSource, UITableViewDataSourcePrefetching {
    public var prefetchItemCache = NSCache<AnyObject, AnyObject>()
    public var prefetchHandler: ((ContentType, IndexPath) async throws -> PrefetchContentType?)?
    public var prefetchCompletionHandler: ((UITableViewCell, PrefetchContentType?, IndexPath, Error?) -> Void)?
    
    private var prefetchTasks: [IndexPath: Task<Void, Never>] = [:]

    public override func configureCell(_ cell: UITableViewCell, at indexPath: IndexPath) {
        super.configureCell(cell, at: indexPath)
        
        prefetchTasks[indexPath]?.cancel()
        
        let item = self.item(at: indexPath)
        if let cached = prefetchItemCache.object(forKey: item as AnyObject) as? PrefetchContentType {
            self.prefetchCompletionHandler?(cell, cached, indexPath, nil)
            return
        }
        
        guard let prefetchHandler else { return }
        
        prefetchTasks[indexPath] = Task { @MainActor [weak self, weak cell] in
            defer { self?.prefetchTasks.removeValue(forKey: indexPath) }
            do {
                // Ann's fork (2026-12-06): a nil result (e.g. an app
                // icon that can't be read from disk) must still be
                // delivered to the completion handler below - exiting
                // early here left the cell's spinner running forever.
                let content = try await prefetchHandler(item, indexPath)
                guard !Task.isCancelled else { return }
                
                if let content {
                    self?.prefetchItemCache.setObject(content as AnyObject, forKey: item as AnyObject)
                }
                
                guard let self, let cell else { return }
                if let tableView = self.contentView,
                   let cellIndexPath = tableView.indexPath(for: cell) {
                    let localIndexPath = self.localIndexPath(for: cellIndexPath) ?? cellIndexPath
                    if self.isValidIndexPath(localIndexPath) {
                        let currentItem = self.item(at: localIndexPath)
                        if (currentItem as AnyObject) === (item as AnyObject) || localIndexPath == indexPath {
                            self.prefetchCompletionHandler?(cell, content, localIndexPath, nil)
                        }
                    }
                } else {
                    self.prefetchCompletionHandler?(cell, content, indexPath, nil)
                }
            } catch {
                guard !Task.isCancelled else { return }
                guard let self, let cell else { return }
                self.prefetchCompletionHandler?(cell, nil, indexPath, error)
            }
        }
    }

    public func tableView(_ tableView: UITableView, prefetchRowsAt indexPaths: [IndexPath]) {
        guard let prefetchHandler else { return }
        for indexPath in indexPaths {
            guard isValidIndexPath(indexPath) else { continue }
            let item = self.item(at: indexPath)
            if prefetchItemCache.object(forKey: item as AnyObject) != nil {
                continue
            }
            guard prefetchTasks[indexPath] == nil else { continue }
            
            prefetchTasks[indexPath] = Task { [weak self] in
                defer { self?.prefetchTasks.removeValue(forKey: indexPath) }
                guard let content = try? await prefetchHandler(item, indexPath) else { return }
                guard !Task.isCancelled else { return }
                self?.prefetchItemCache.setObject(content as AnyObject, forKey: item as AnyObject)
            }
        }
    }
    public func tableView(_ tableView: UITableView, cancelPrefetchingForRowsAt indexPaths: [IndexPath]) {
        for indexPath in indexPaths {
            prefetchTasks[indexPath]?.cancel()
            prefetchTasks.removeValue(forKey: indexPath)
        }
    }
}
