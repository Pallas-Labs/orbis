import Foundation
import Testing

@testable import Orbis

/// Where the Apple TV says why a play failed.
///
/// Ways it could fail:
/// - The person has left the page or scrolled its button away, and the failure is silent.
/// - The reason is said twice on one page, or beside the button of another Set.
/// - A line asks for the press of a tile that is on another page.
/// - "Try Again" stays after the next play began, or shows where asking again cannot help.
@MainActor
struct AskedPlayTests {
  private let home = UUID()
  private let library = UUID()
  private let button = UUID()

  private func asked(_ source: TVAskedPlay.Source = .button) -> TVAskedPlay {
    let asked = TVAskedPlay()
    asked.show(button, for: ["a"])
    asked.ask("a", from: source, on: home)
    return asked
  }

  @Test func theReasonIsBesideAButtonOnScreen() {
    let asked = asked()
    asked.failed("No answer.", mayRetry: true, on: home)
    #expect(asked.beside(["a"], on: home) == "No answer.")
    #expect(asked.line(above: home) == nil)
    #expect(asked.offersRetry("a"))
    #expect(asked.beside(["b"], on: home) == nil)
    #expect(!asked.offersRetry("b"))
  }

  @Test func aPageThatWasLeftSaysItAboveTheNextOne() {
    let asked = asked()
    asked.hide(button)
    asked.failed("No answer.", mayRetry: true, on: library)
    #expect(asked.line(above: library) == "No answer.")
    #expect(asked.line(above: home) == nil)
    // Back on Home, the button says it.
    asked.show(button, for: ["a"])
    #expect(asked.beside(["a"], on: home) == "No answer.")
  }

  @Test func aButtonScrolledAwayLeavesOneReasonOnItsPage() {
    let asked = asked()
    asked.hide(button)
    asked.failed("No answer.", mayRetry: true, on: home)
    asked.show(button, for: ["a"])
    #expect(asked.line(above: home) == "No answer.")
    #expect(asked.beside(["a"], on: home) == nil)
  }

  @Test func aTileAsksForThePressOnlyOnItsOwnPage() {
    let tile = asked(.tile)
    tile.hide(button)
    tile.failed("No answer.", mayRetry: true, on: home)
    #expect(tile.line(above: home) == "No answer. Press again to try again.")
    tile.failed("No answer.", mayRetry: true, on: library)
    #expect(tile.line(above: library) == "No answer.")

    let menu = asked(.menu)
    menu.hide(button)
    menu.failed("No answer.", mayRetry: true, on: home)
    #expect(menu.line(above: home) == "No answer. Hold the Set to try again.")

    let remote = asked(.remote)
    remote.hide(button)
    remote.failed("No answer.", mayRetry: true, on: library)
    #expect(remote.line(above: library) == "No answer. Press Play/Pause to try again.")
  }

  @Test func aRefusalOffersNoOtherTry() {
    let asked = asked(.tile)
    asked.hide(button)
    asked.failed("Signed out.", mayRetry: false, on: home)
    #expect(asked.line(above: home) == "Signed out.")
    #expect(!asked.offersRetry("a"))
  }

  @Test func onlyAPlayCountsAsAFailedPlay() {
    let asked = asked()
    asked.failed("No answer.", mayRetry: false, on: home)
    #expect(asked.isFailedPlay)
    asked.cleared()
    #expect(!asked.isFailedPlay)
    asked.askOther()
    asked.failed("No answer.", mayRetry: false, on: home)
    #expect(!asked.isFailedPlay)
    // The play was still waiting when Play Next was pressed.
    asked.failed("No answer.", mayRetry: true, on: home)
    #expect(asked.isFailedPlay)
    #expect(asked.offersRetry("a"))
  }

  @Test func theNextPlayTakesItAway() {
    let asked = asked()
    asked.failed("No answer.", mayRetry: true, on: home)
    asked.cleared()
    #expect(asked.beside(["a"], on: home) == nil)
    #expect(asked.line(above: home) == nil)
    #expect(!asked.offersRetry("a"))
  }
}
