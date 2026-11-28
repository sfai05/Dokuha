//
//  SearchContentView+ViewModel.swift
//  Aidoku
//
//  Created by Skitty on 11/14/25.
//

import AidokuRunner
import SwiftUI

extension SearchContentView {
    @MainActor
    class ViewModel: ObservableObject {
        struct SearchResult: Identifiable, Equatable {
            let source: AidokuRunner.Source
            let result: AidokuRunner.MangaPageResult

            var id: String { source.id }

            static func == (lhs: SearchResult, rhs: SearchResult) -> Bool {
                lhs.id == rhs.id
            }
        }

        var sources: [AidokuRunner.Source] = []
        var filters: [FilterValue] = []

        @Published var results: [SearchResult] = []
        @Published var history: [String] = []
        @Published var isLoading: Bool = false

        static let maxHistoryEntries = 20

        // Fork: Coordinate global search concurrency and track search generation across debounce/immediate transitions
        private let executionCoordinator: SourceExecutionCoordinator
        private var searchQuery: String = ""
        private var resultsQuery: String = ""
        private var isSearchDelayed = false
        private var searchGeneration = 0
        private var searchTask: Task<Void, Never>?

        var resultsIsEmpty: Bool {
            !results.contains(where: { !$0.result.entries.isEmpty })
        }

        init(executionCoordinator: SourceExecutionCoordinator = .shared) {
            self.executionCoordinator = executionCoordinator
            history = UserDefaults.standard.stringArray(forKey: "Search.history") ?? []
        }
    }
}

extension SearchContentView.ViewModel {
    func search(query: String, delay: Bool) {
        if !delay {
            updateHistory(query: query)
        }

        if query.isEmpty {
            searchGeneration += 1
            searchTask?.cancel()
            searchTask = nil
            searchQuery = ""
            isSearchDelayed = false
            isLoading = false
            return
        }

        if searchQuery == query {
            if delay {
                return
            }
            if !isSearchDelayed {
                if searchTask == nil {
                    isLoading = false
                }
                return
            }
        }

        searchGeneration += 1
        let generation = searchGeneration
        searchTask?.cancel()
        searchQuery = query
        isSearchDelayed = delay
        isLoading = true
        searchTask = Task {
            if delay {
                try? await Task.sleep(nanoseconds: 3_000_000_000) // wait 1s
            }
            guard !Task.isCancelled, generation == searchGeneration else { return }
            isSearchDelayed = false
            await fetchData(query: query, generation: generation)
            if generation == searchGeneration {
                searchTask = nil
            }
        }
    }

    func clearHistory() {
        UserDefaults.standard.removeObject(forKey: "Search.history")
        withAnimation {
            history = []
        }
    }

    func removeHistory(item: String) {
        if let index = history.firstIndex(of: item) {
            withAnimation {
                _ = history.remove(at: index)
            }
            UserDefaults.standard.set(history, forKey: "Search.history")
        }
    }

    func updateFilters(_ filters: [FilterValue]) {
        self.filters = filters
        if !searchQuery.isEmpty {
            searchGeneration += 1
            let generation = searchGeneration
            isSearchDelayed = false
            searchTask?.cancel()
            searchTask = Task {
                isLoading = true

                // Fork: Do not mix results from an earlier query if filters change during search debounce
                if resultsQuery != searchQuery {
                    results = []
                    resultsQuery = searchQuery
                }

                let filteredSources: [AidokuRunner.Source] = filteredSources()

                // remove filtered out sources
                results.removeAll { result in
                    !filteredSources.contains(where: { $0.key == result.source.key })
                }

                // add sources that weren't included before
                let newSources = filteredSources.filter { source in
                    !results.contains(where: { $0.source.key == source.key })
                }
                await appendFetchedData(query: searchQuery, sources: newSources, generation: generation)
                if generation == searchGeneration {
                    searchTask = nil
                }
            }
        }
    }
}

extension SearchContentView.ViewModel {
    private func updateHistory(query: String) {
        guard !query.isEmpty else { return }

        var newHistory = history

        if let index = newHistory.firstIndex(of: query) {
            newHistory.remove(at: index)
        }
        newHistory.append(query)

        if newHistory.count > Self.maxHistoryEntries {
            newHistory.remove(at: 0)
        }

        UserDefaults.standard.set(newHistory, forKey: "Search.history")
        withAnimation {
            history = newHistory
        }
    }

    private func filteredSources() -> [AidokuRunner.Source] {
        sources.filter { source in
            for filter in filters {
                switch filter {
                    case .multiselect(let id, let included, let excluded):
                        switch id {
                            case "contentRating":
                                let includedRatings = included.compactMap { SourceContentRating(string: $0) }
                                let excludedRatings = excluded.compactMap { SourceContentRating(string: $0) }
                                let sourceRating = source.contentRating
                                if !includedRatings.isEmpty && !includedRatings.contains(sourceRating) {
                                    return false
                                } else if !excludedRatings.isEmpty && excludedRatings.contains(sourceRating) {
                                    return false
                                }
                            case "languages":
                                let sourceLanguages = source.getSelectedLanguages()
                                if !included.isEmpty && !sourceLanguages.contains(where: { included.contains($0) }) {
                                    return false
                                } else if !excluded.isEmpty && sourceLanguages.contains(where: { excluded.contains($0) }) {
                                    return false
                                }
                            case "sources":
                                let sourceKey = source.key
                                if !included.isEmpty && !included.contains(sourceKey) {
                                    return false
                                } else if !excluded.isEmpty && excluded.contains(sourceKey) {
                                    return false
                                }
                            default:
                                continue
                        }
                    default:
                        continue
                }
            }
            return true
        }
    }

    private func fetchData(query: String, generation: Int) async {
        results = []
        resultsQuery = query

        guard !query.isEmpty else { return }

        let sources = filteredSources()
        await appendFetchedData(query: query, sources: sources, generation: generation)
    }

    private func appendFetchedData(
        query: String,
        sources: [AidokuRunner.Source],
        generation: Int
    ) async {
        guard !Task.isCancelled, generation == searchGeneration else { return }

        // Fork: Enforce shared concurrency budget across overlapping searches
        let coordinator = executionCoordinator
        let maxConcurrentTasks = coordinator.bulkSearchLimit

        await withTaskGroup(of: (AidokuRunner.Source, AidokuRunner.MangaPageResult?).self) { group in
            // add the initial tasks to the group
            for i in 0..<min(sources.count, maxConcurrentTasks) {
                let source = sources[i]
                group.addTask {
                    let result = try? await coordinator.runBulkSearch {
                        try await source.getSearchMangaList(query: query, page: 1, filters: [])
                    }
                    return (source, result)
                }
            }

            var index = maxConcurrentTasks
            while let (source, result) = await group.next() {
                if Task.isCancelled || generation != searchGeneration {
                    group.cancelAll()
                    break
                }
                if index < sources.count {
                    // once a task completes, we can start a new one if there are still sources left
                    let nextSource = sources[index]
                    group.addTask {
                        let result = try? await coordinator.runBulkSearch {
                            try await nextSource.getSearchMangaList(query: query, page: 1, filters: [])
                        }
                        return (nextSource, result)
                    }
                    index += 1
                }
                if let result, !Task.isCancelled, generation == searchGeneration {
                    results.append(.init(source: source, result: result))
                }
            }
        }

        if !Task.isCancelled, generation == searchGeneration {
            isLoading = false
        }
    }
}
