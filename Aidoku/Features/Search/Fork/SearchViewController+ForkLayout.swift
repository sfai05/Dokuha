//
//  SearchViewController+ForkLayout.swift
//  Aidoku
//
//  Created by Dokuha on 11/28/26.
//

import UIKit

enum SearchBarLayoutPolicy {
    /// Keep the Search tab's search bar and custom scope filter header expanded while scrolling.
    /// Allowing UIKit's default collapse shrinks `_scopeBarContainerView` to zero height while
    /// `FilterHeaderView` remains unclipped and overflows onto the collapsed search text field.
    static let hidesSearchBarWhenScrolling = false

    /// Keep the navigation bar visible during search presentation to avoid a SwiftUI `List`
    /// top safe-area under-inset (`-54pt`) that pushes list headers behind the search/filter bars.
    static let hidesNavigationBarDuringPresentation = false
}

// MARK: - Fork: Search bar layout adjustments
extension SearchViewController {
    func configureForkSearchBarPresentation() {
        navigationItem.hidesSearchBarWhenScrolling = SearchBarLayoutPolicy.hidesSearchBarWhenScrolling
        navigationItem.searchController?.hidesNavigationBarDuringPresentation =
            SearchBarLayoutPolicy.hidesNavigationBarDuringPresentation
    }
}
