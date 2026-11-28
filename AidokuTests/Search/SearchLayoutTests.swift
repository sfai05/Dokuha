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
    @MainActor
    @Test func searchViewControllerAppliesNonCollapsingSearchBarPolicyBeforeAndAfterViewLoad() {
        let restoreDefaults = captureUserDefaults(forKeys: ["Search.filters"])
        defer { restoreDefaults() }

        let vc = SearchViewController()

        #expect(vc.navigationItem.hidesSearchBarWhenScrolling == false)
        #expect(vc.navigationItem.searchController?.hidesNavigationBarDuringPresentation == false)

        vc.loadViewIfNeeded()

        #expect(vc.navigationItem.hidesSearchBarWhenScrolling == false)
        #expect(vc.navigationItem.searchController?.hidesNavigationBarDuringPresentation == false)
        #expect(vc.navigationItem.searchController?.searchBar.showsScopeBar == true)
    }

    @MainActor
    @Test func searchViewControllerKeepsSearchFieldAndScopeContainerSeparatedWhenScrolled() throws {
        let restoreDefaults = captureUserDefaults(forKeys: ["Search.history", "Search.filters"])
        defer { restoreDefaults() }

        UserDefaults.standard.set((1...15).map { "Item \($0)" }, forKey: "Search.history")

        let vc = SearchViewController()
        let nav = NavigationController(rootViewController: vc)
        nav.navigationBar.prefersLargeTitles = true

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 844))
        window.rootViewController = nav
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        vc.loadViewIfNeeded()
        window.layoutIfNeeded()
        nav.navigationBar.layoutIfNeeded()

        if vc.view.firstScrollView() == nil {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        let scrollView = try #require(vc.view.firstScrollView())
        scrollView.contentOffset.y += 35
        window.layoutIfNeeded()
        nav.navigationBar.layoutIfNeeded()

        let searchBar = try #require(vc.navigationItem.searchController?.searchBar)
        let scopeContainer = try #require(searchBar.value(forKey: "_scopeBarContainerView") as? UIView)

        let textFieldFrame = searchBar.convert(
            searchBar.searchTextField.frame,
            from: searchBar.searchTextField.superview
        )
        let scopeFrame = searchBar.convert(
            scopeContainer.frame,
            from: scopeContainer.superview
        )

        #expect(searchBar.frame.height > 0)
        #expect(textFieldFrame.height > 0)
        #expect(scopeFrame.height > 0)
        #expect(scopeFrame.minY >= textFieldFrame.maxY - 1)
    }

    private func captureUserDefaults(forKeys keys: [String]) -> () -> Void {
        let snapshot = keys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        return {
            for (key, value) in snapshot {
                if let value {
                    UserDefaults.standard.set(value, forKey: key)
                } else {
                    UserDefaults.standard.removeObject(forKey: key)
                }
            }
        }
    }
}
