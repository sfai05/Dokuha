//
//  MangaListViewController.swift
//  Aidoku
//
//  Created by Skitty on 11/19/25.
//

import AidokuRunner
import UIKit

class MangaListViewController: MangaCollectionViewController {
    let source: AidokuRunner.Source

    var getEntries: ((Int) async throws -> AidokuRunner.MangaPageResult)?

    private var hashValues: Set<Int> = []
    private var loaded = false
    private var nextPage = 1
    private var hasMore = true
    // Fork: Track and cancel active page load tasks when popping or paginating
    private var loadTask: Task<Void, Never>?

    init(
        source: AidokuRunner.Source,
        title: String = "",
        listingKind: ListingKind = .default
    ) {
        self.source = source
        super.init()

        self.usesListLayout = listingKind == .list
        self.title = title
    }

    deinit {
        loadTask?.cancel()
    }

    override func configure() {
        super.configure()
        navigationItem.largeTitleDisplayMode = .never
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        guard !loaded else { return }
        loaded = true
        loadTask = Task {
            await loadEntries()
            if !Task.isCancelled {
                hideLoadingView()
            }
            loadTask = nil
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent {
            loadTask?.cancel()
            loadTask = nil
        }
    }
}

extension MangaListViewController {
    func loadEntries() async {
        do {
            errorView.hide()

            let page = nextPage
            let result = try await SourceExecutionCoordinator.shared.runForeground {
                try await self.getEntries?(page)
            }
            guard let result, !Task.isCancelled else { return }

            let newBookmarks = await CoreDataManager.shared.container.performBackgroundTask { context in
                var items: Set<String> = []
                for manga in result.entries where CoreDataManager.shared.hasLibraryManga(
                    mangaId: manga.identifier,
                    context: context
                ) {
                    items.insert(manga.key)
                }
                return items
            }
            guard !Task.isCancelled else { return }
            bookmarkedItems.formUnion(newBookmarks)

            hasMore = result.hasNextPage
            entries += result.entries.filter { hashValues.insert($0.hashValue).inserted }
            nextPage += 1
            updateDataSource()
        } catch {
            if Task.isCancelled || error is CancellationError {
                return
            }
            errorView.setError(error)
            errorView.show()
        }
    }
}

// MARK: UICollectionViewDelegate
extension MangaListViewController {
    func collectionView(
        _ collectionView: UICollectionView,
        willDisplay cell: UICollectionViewCell,
        forItemAt indexPath: IndexPath
    ) {
        if indexPath.row == entries.count - 1 && hasMore && loadTask == nil {
            loadTask = Task {
                await loadEntries()
                loadTask = nil
            }
        }
    }
}
