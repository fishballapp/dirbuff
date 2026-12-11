import Testing

@testable import DirBuffUI

@Suite struct MainNavigationTests {
  @Test func theSidebarGoesToItsRowWithNothingPushed() {
    var navigation = MainNavigation(opening: .files(3))
    navigation.selection = .buffs
    #expect(navigation == MainNavigation(.buffs))
    navigation.selection = .folder(4)
    #expect(navigation == MainNavigation(.folder(4)))
  }

  @Test func theSidebarShowsTheRowAPageIsPushedOver() {
    #expect(MainNavigation(opening: .files(3)).selection == .folder(3))
    #expect(MainNavigation(opening: .run(7)).selection == .history)
  }

  @Test func theListWritingBackItsRowKeepsThePages() {
    var navigation = MainNavigation(opening: .run(7))
    navigation.selection = .history
    navigation.selection = nil
    #expect(navigation == MainNavigation(.history, path: [.run(7)]))
  }

  /// Show Files… from the shelf's tile, the folder page's card, the menu-bar popover or a
  /// notification opens the page over its folder's row; back, then Show Files… again, opens it once.
  @Test func showFilesOpensOverItsFoldersRowEachTime() {
    var navigation = MainNavigation(opening: .unreadFiles(1))
    #expect(navigation == MainNavigation(.folder(1), path: [.unreadFiles(1)]))
    #expect(navigation.selection == .folder(1))
    navigation.path.removeLast()
    #expect(navigation == MainNavigation(.folder(1)))
    navigation.open(.unreadFiles(1))
    #expect(navigation == MainNavigation(opening: .unreadFiles(1)))
  }

  @Test func aRemovedFolderGoesBackToAllFolders() {
    let navigation = MainNavigation(.folder(1), path: [.files(1)])
    #expect(navigation.keeping(folders: [1]) == navigation)
    #expect(navigation.keeping(folders: [2]) == MainNavigation())
  }

  @Test func aRemovedFoldersPagesGoWithWhatIsOverThem() {
    let navigation = MainNavigation(.history, path: [.run(9), .folderHistory(1), .run(4)])
    #expect(navigation.keeping(folders: [2]) == MainNavigation(.history, path: [.run(9)]))
    let history = MainNavigation(.history, path: [.run(9)])
    #expect(history.keeping(folders: []) == history)
  }
}
