//
//  RefreshAttemptsViewController.swift
//  AltStore
//
//  Created by Riley Testut on 7/31/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

@preconcurrency import UIKit
import CoreData
import SwiftUI

@objc(RefreshAttemptTableViewCell)
private final class RefreshAttemptTableViewCell: UITableViewCell
{
    @IBOutlet var successLabel: UILabel!
    @IBOutlet var dateLabel: UILabel!
    @IBOutlet var errorDescriptionLabel: UILabel!
    
    /// Ann's fork: status icon at the head of the first line, added
    /// in code because the storyboard cell predates it. Uses the
    /// same SF Symbols as the Settings health check (see
    /// RefreshAttemptStatusStyle).
    private(set) var statusImageView: UIImageView?
    
    override func awakeFromNib()
    {
        super.awakeFromNib()
        
        // Ann's fork: same card fill as the error log — the page
        // itself is pure white (systemBackground), so the cards
        // are filled light gray to read as cards: the grouped
        // page gray in light mode, the grouped card gray in dark
        // mode (where the page is black).
        var backgroundConfiguration = UIBackgroundConfiguration.listGroupedCell()
        backgroundConfiguration.backgroundColor = UIColor { traits in
            traits.userInterfaceStyle == .dark ? .secondarySystemGroupedBackground : .systemGroupedBackground
        }
        self.backgroundConfiguration = backgroundConfiguration
        
        // Ann's fork: two-line record layout, rearranged from the
        // storyboard's original [result + time / error] shape:
        // line 1 is [status icon] [result · mode], line 2 is the
        // date label moved onto its own row (datetime · counts ·
        // renewed-until). The error label leaves the list — the
        // failure reason now lives on the detail page.
        if let titleStack = self.successLabel.superview as? UIStackView,
           let verticalStack = titleStack.superview as? UIStackView
        {
            let imageView = UIImageView()
            imageView.contentMode = .scaleAspectFit
            imageView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold)
            imageView.setContentHuggingPriority(.required, for: .horizontal)
            imageView.setContentCompressionResistancePriority(.required, for: .horizontal)
            titleStack.insertArrangedSubview(imageView, at: 0)
            titleStack.distribution = .fill
            titleStack.spacing = 6
            titleStack.alignment = .center
            self.statusImageView = imageView
            
            self.dateLabel.removeFromSuperview()
            verticalStack.insertArrangedSubview(self.dateLabel, at: 1)
            self.dateLabel.font = .systemFont(ofSize: 13)
            self.dateLabel.textColor = .secondaryLabel
            
            self.errorDescriptionLabel.isHidden = true
        }
    }
}

final class RefreshAttemptsViewController: UITableViewController
{
    private lazy var dataSource = self.makeDataSource()
    
    // Ann's fork: "12月3日 20:19" — the second line of each row.
    private lazy var dateTimeFormatter: DateFormatter = {
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "zh_CN")
        dateFormatter.dateFormat = "M月d日 HH:mm"
        return dateFormatter
    }()
    
    // Ann's fork: "12月10日" — the 续到 segment of the second line.
    private lazy var expirationFormatter: DateFormatter = {
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "zh_CN")
        dateFormatter.dateFormat = "M月d日"
        return dateFormatter
    }()
    
    override func viewDidLoad()
    {
        super.viewDidLoad()
        
        // Ann's fork: same page treatment as the error log —
        // plain system background (pure white in light mode,
        // matching the navigation bar) instead of the grouped
        // grey, and a large title.
        self.tableView.backgroundColor = .systemBackground
        self.navigationItem.largeTitleDisplayMode = .always
        
        // Ann's fork: the same clear-all button the error log
        // has in its top-right corner. The error log's button
        // comes from its storyboard; this page's scene predates
        // it, so the button is created in code instead — same
        // spot, same confirmation flow (see the private
        // extension below). Swipe-to-delete lives in the
        // table view extension further down.
        let clearButton = UIBarButtonItem(image: UIImage(systemName: "trash"), style: .plain, target: self, action: #selector(RefreshAttemptsViewController.clearRefreshAttempts(_:)))
        self.navigationItem.rightBarButtonItem = clearButton
        
        self.tableView.dataSource = self.dataSource
        self.dataSource.contentView = self.tableView
    }

    override func viewWillAppear(_ animated: Bool)
    {
        super.viewWillAppear(animated)

        // Large title only while this page is on screen; the
        // rest of the settings stack keeps its standard bar.
        self.navigationController?.navigationBar.prefersLargeTitles = true
    }

    override func viewWillDisappear(_ animated: Bool)
    {
        super.viewWillDisappear(animated)

        self.navigationController?.navigationBar.prefersLargeTitles = false
    }
}

private extension RefreshAttemptsViewController
{
    func makeDataSource() -> FetchedResultsTableViewDataSource<RefreshAttempt>
    {
        let fetchRequest = RefreshAttempt.fetchRequest() as NSFetchRequest<RefreshAttempt>
        fetchRequest.sortDescriptors = [NSSortDescriptor(keyPath: \RefreshAttempt.date, ascending: false)]
        fetchRequest.returnsObjectsAsFaults = false
        
        let fetchedResultsController = NSFetchedResultsController(fetchRequest: fetchRequest, managedObjectContext: DatabaseManager.shared.viewContext, sectionNameKeyPath: #keyPath(RefreshAttempt.localizedDateString), cacheName: nil)
        
        let dataSource = FetchedResultsTableViewDataSource(fetchedResultsController: fetchedResultsController)
        dataSource.rowAnimation = .fade
        dataSource.cellConfigurationHandler = { [weak self] (cell, attempt, indexPath) in
            let cell = cell as! RefreshAttemptTableViewCell
            cell.selectionStyle = .default
            cell.accessoryType = .disclosureIndicator
            
            // Ann's fork: line 1 = status icon + result + mode
            // (mode segment omitted for records that never stored
            // one); line 2 = datetime + counts + renewed-until
            // (each segment omitted when the record lacks it, e.g.
            // pre-17_8 records show just the datetime).
            let state = attempt.resultState
            let style = state.statusStyle
            cell.statusImageView?.image = UIImage(systemName: style.symbolName)
            cell.statusImageView?.tintColor = style.uiColor
            
            var title = state.localizedTitle
            if let mode = attempt.modeValue
            {
                title += " · " + mode.displayName
            }
            cell.successLabel.text = title
            cell.successLabel.textColor = style.uiColor
            
            var detailSegments = [self?.dateTimeFormatter.string(from: attempt.date) ?? ""]
            if let successCount = attempt.successCount?.intValue,
               let failureCount = attempt.failureCount?.intValue,
               successCount + failureCount > 0
            {
                if failureCount == 0
                {
                    detailSegments.append("共 \(successCount) 个")
                }
                else
                {
                    detailSegments.append("成功 \(successCount) · 失败 \(failureCount)")
                }
            }
            if let earliestExpirationDate = attempt.earliestExpirationDate
            {
                detailSegments.append("续到 " + (self?.expirationFormatter.string(from: earliestExpirationDate) ?? ""))
            }
            cell.dateLabel.text = detailSegments.joined(separator: " · ")
            cell.errorDescriptionLabel.text = nil
        }
        
        let placeholderView = PlaceholderView()
        placeholderView.textLabel.text = NSLocalizedString("No Refresh Attempts", comment: "")
        placeholderView.detailTextLabel.text = NSLocalizedString("The more you use SideStore, the more often iOS will allow it to refresh apps in the background.", comment: "")
        dataSource.placeholderView = placeholderView
        
        return dataSource
    }
}

private extension RefreshAttemptsViewController
{
    // Ann's fork: same clear-all flow as the error log —
    // action-sheet confirmation, then purge, with an alert
    // if the purge fails.
    @IBAction func clearRefreshAttempts(_ sender: UIBarButtonItem)
    {
        // 中文字面量：这几句是本 fork 新写的措辞，翻译词典里
        // 没有，真机上只会显英文（Ann 2026-12-06 报）。
        let alertController = UIAlertController(title: "确定清空刷新记录吗？", message: nil, preferredStyle: .actionSheet)
        alertController.popoverPresentationController?.barButtonItem = sender
        alertController.addAction(.cancel)
        alertController.addAction(UIAlertAction(title: "清空刷新记录", style: .destructive) { _ in
            Task {
                await self.clearRefreshAttempts()
            }
        })
        self.present(alertController, animated: true)
    }
    
    func clearRefreshAttempts() async
    {
        do
        {
            try await DatabaseManager.shared.purgeRefreshAttempts()
        }
        catch
        {
            let alertController = UIAlertController(
                title: "清空刷新记录失败",
                message: error.localizedDescription,
                preferredStyle: .alert
            )
            alertController.addAction(.ok)
            self.present(alertController, animated: true)
        }
    }
}

extension RefreshAttemptsViewController
{
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String?
    {
        let indexPath = IndexPath(row: 0, section: section)
        let attempt = self.dataSource.item(at: indexPath)
        
        if Calendar.current.isDateInToday(attempt.date)
        {
            return NSLocalizedString("Today", comment: "")
        }
        else
        {
            return attempt.localizedDateString
        }
    }
    
    // Ann's fork: tapping a record opens its detail page (per-app
    // outcomes, mode, source, failure reason).
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath)
    {
        tableView.deselectRow(at: indexPath, animated: true)
        
        let attempt = self.dataSource.item(at: indexPath)
        let snapshot = RefreshAttemptDetailSnapshot(attempt: attempt)
        let detailViewController = UIHostingController(rootView: RefreshAttemptDetailView(snapshot: snapshot))
        self.navigationController?.pushViewController(detailViewController, animated: true)
    }
    
    // Ann's fork: swipe-to-delete a single record, mirroring
    // the error log's implementation (same background-context
    // delete, same full-swipe guard).
    #if !os(tvOS)
    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration?
    {
        let deleteAction = UIContextualAction(style: .destructive, title: NSLocalizedString("Delete", comment: "")) { _, _, completion in
            let attempt = self.dataSource.item(at: indexPath)
            DatabaseManager.shared.persistentContainer.performBackgroundTask { context in
                do
                {
                    let attempt = context.object(with: attempt.objectID) as! RefreshAttempt
                    context.delete(attempt)
                    
                    try context.save()
                    DispatchQueue.main.async {
                        completion(true)
                    }
                }
                catch
                {
                    debugLog("[SideStore] Failed to delete RefreshAttempt \(attempt.objectID): \(error)")
                    DispatchQueue.main.async {
                        completion(false)
                    }
                }
            }
        }
        
        let configuration = UISwipeActionsConfiguration(actions: [deleteAction])
        configuration.performsFirstActionWithFullSwipe = false
        return configuration
    }
    #endif
}
