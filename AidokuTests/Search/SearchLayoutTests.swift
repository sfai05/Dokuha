//
//  SearchLayoutTests.swift
//  AidokuTests
//
//  Created by Dokuha on 11/28/26.
//

@testable import Aidoku
import Testing
import UIKit

struct SearchLayoutTests {
    @Test func searchBarLayoutPolicyDefaultsPreventCollapseAndPresentationOverlap() {
        #expect(SearchBarLayoutPolicy.hidesSearchBarWhenScrolling == false)
        #expect(SearchBarLayoutPolicy.hidesNavigationBarDuringPresentation == false)
    }

    @MainActor
    @Test func searchViewControllerAppliesNonCollapsingSearchBarPolicyBeforeAndAfterViewLoad() {
        let vc = SearchViewController()

        #expect(vc.navigationItem.hidesSearchBarWhenScrolling == false)
        #expect(vc.navigationItem.searchController?.hidesNavigationBarDuringPresentation == false)

        vc.loadViewIfNeeded()

        #expect(vc.navigationItem.hidesSearchBarWhenScrolling == false)
        #expect(vc.navigationItem.searchController?.hidesNavigationBarDuringPresentation == false)
        #expect(vc.navigationItem.searchController?.searchBar.showsScopeBar == true)
    }

    @MainActor
    @Test func searchViewControllerKeepsSearchFieldAndScopeContainerSeparatedInNavigationBar() throws {
        let vc = SearchViewController()
        let nav = NavigationController(rootViewController: vc)
        nav.navigationBar.prefersLargeTitles = true

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 820, height: 1180))
        window.rootViewController = nav
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        vc.loadViewIfNeeded()
        window.layoutIfNeeded()
        nav.navigationBar.layoutIfNeeded()

        let searchBar = try #require(vc.navigationItem.searchController?.searchBar)
        #expect(searchBar.frame.height > 0)
        #expect(searchBar.searchTextField.frame.height >= 36)

        if let scopeContainer = searchBar.value(forKey: "_scopeBarContainerView") as? UIView {
            let textFieldFrame = searchBar.convert(searchBar.searchTextField.frame, from: searchBar.searchTextField.superview)
            let scopeFrame = searchBar.convert(scopeContainer.frame, from: scopeContainer.superview)

            #expect(scopeFrame.height > 0)
            #expect(scopeFrame.minY >= textFieldFrame.maxY - 1)
        }
    }
}
