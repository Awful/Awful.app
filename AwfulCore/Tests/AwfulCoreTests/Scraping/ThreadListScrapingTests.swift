//  ThreadListScrapingTests.swift
//
//  Copyright 2013 Awful Contributors. CC BY-NC-SA 3.0 US https://github.com/Awful/Awful.app

@testable import AwfulCore
import HTMLReader
import XCTest

final class ThreadListScrapingTests: XCTestCase {

    override class func setUp() {
        super.setUp()
        testInit()
    }

    func testAskTellThreadList() throws {
        let result = try scrapeHTMLFixture(ThreadListScrapeResult.self, named: "showthread-asktell")
        XCTAssertFalse(result.isBookmarkedThreadsPage)
        let stupidQuestions = result.threads[0]
        let askIconURL = stupidQuestions.secondaryIcon?.url
        XCTAssertEqual(askIconURL.map(ThreadTag.imageName), "ama")
    }
    
    func testBookmarkedThreadList() throws {
        let result = try scrapeHTMLFixture(ThreadListScrapeResult.self, named: "bookmarkthreads")
        XCTAssertEqual(result.threads.count, 11)
        XCTAssert(result.isBookmarkedThreadsPage)
        XCTAssertEqual(result.pageCount, 1)
        XCTAssertEqual(result.pageNumber, 1)

        XCTAssertEqual(result.breadcrumbs?.forums.count, 0)

        var allUsernames: [String] = []
        allUsernames.append(contentsOf: result.announcements.map { $0.authorUsername })
        allUsernames.append(contentsOf: result.threads.map { $0.authorUsername })
        allUsernames.append(contentsOf: result.threads.map { $0.lastPostAuthorUsername})
        allUsernames = allUsernames.filter { !$0.isEmpty }
        allUsernames.sort()
        
        XCTAssertEqual(allUsernames, [
            "Captain Vittles", "Choochacacko", "Dreylad", "Ferg", "Gazpacho", "I am in", "MC Fruit Stripe",
            "ManicJason", "Mug", "Ranma4703", "Salaminizer", "Scaevolus", "Scaevolus", "Sir Davey",
            "Suspicious Dish", "cougar cub", "csammis", "escape artist", "multigl", "pokeyman", "spankmeister",
            "sund"])
        
        let wireThread = result.threads.first { $0.title.hasPrefix("The Wire") }!
        XCTAssertEqual(wireThread.bookmark, .orange)
        XCTAssertEqual(wireThread.icon?.url.map(ThreadTag.imageName), "tava-vintage")
        XCTAssertEqual(wireThread.id.rawValue, "3522091")
        XCTAssertFalse(wireThread.isSticky)
        XCTAssertEqual(wireThread.title, "The Wire: The Rewatch... and all the pieces matter.")
        XCTAssertFalse(wireThread.isUnread)
        XCTAssertNil(wireThread.unreadPostCount)
        XCTAssertEqual(wireThread.authorUsername, "escape artist")
        XCTAssertEqual(wireThread.replyCount, 434)
        XCTAssertNil(wireThread.ratingAverage)
        XCTAssertNil(wireThread.ratingCount)
        XCTAssertEqual(wireThread.lastPostDate?.timeIntervalSince1970, 1357986300)
        XCTAssertEqual(wireThread.lastPostAuthorUsername, "MC Fruit Stripe")
        
        let cocfaq = result.threads.first { $0.title.contains("FAQ") }!
        XCTAssertEqual(cocfaq.bookmark, .orange)
        XCTAssertEqual(cocfaq.icon?.url.map(ThreadTag.imageName), "help")
        XCTAssertEqual(cocfaq.id.rawValue, "2836504")
        XCTAssert(cocfaq.isSticky)
        XCTAssertEqual(cocfaq.title, "Cavern of Cobol FAQ (Read this first)")
        XCTAssertNil(cocfaq.unreadPostCount)
        XCTAssertFalse(cocfaq.isUnread)
        XCTAssertEqual(cocfaq.authorUsername, "Scaevolus")
        XCTAssertEqual(cocfaq.replyCount, 0)
        XCTAssertNil(cocfaq.ratingAverage)
        XCTAssertEqual(cocfaq.lastPostDate?.timeIntervalSince1970, 1209399240)
        XCTAssertEqual(cocfaq.lastPostAuthorUsername, "Scaevolus")
        
        let androidAppThread = result.threads.first { $0.authorUsername == "Ferg" }!
        XCTAssertEqual(androidAppThread.bookmark, .red)
        XCTAssertEqual(androidAppThread.ratingCount, 159)
        XCTAssertEqual(androidAppThread.ratingAverage, 4.79)
    }
    
    func testDebateAndDiscussionThreadList() throws {
        let result = try scrapeHTMLFixture(ThreadListScrapeResult.self, named: "forumdisplay")
        XCTAssertEqual(result.threads.count, 40)
        XCTAssertFalse(result.isBookmarkedThreadsPage)

        XCTAssertEqual(result.breadcrumbs?.forums.count, 2)
        XCTAssertEqual(result.breadcrumbs?.forums[0].name, "Discussion")
        XCTAssertEqual(result.breadcrumbs?.forums[1].name, "Debate & Discussion")
        XCTAssertEqual(result.breadcrumbs?.forums[1].id.rawValue, "46")

        var allUsernames: [String] = []
        allUsernames.append(contentsOf: result.threads.map { $0.authorUsername })
        allUsernames.append(contentsOf: result.threads.map { $0.lastPostAuthorUsername })
        allUsernames.append(contentsOf: result.announcements.map { $0.authorUsername })
        allUsernames = allUsernames.filter { !$0.isEmpty }
        allUsernames.sort { $0.caseInsensitiveCompare($1) == .orderedAscending }
        XCTAssertEqual(allUsernames, [
            ".Edward Penischin", "a bad enough dude", "Amarkov", "Bedlamdan", "BiggerBoat", "blackguy32",
            "CatCannons", "Chamale", "Charliegrs", "Chopstix", "Cleretic", "coolskillrex remix",
            "cougar cub", "d3c0y2", "Delta-Wye", "Deteriorata", "Doc Hawkins", "Dreylad", "evilweasel",
            "Fire", "Fire", "Fluo", "Fluo", "Fried Chicken", "front wing flexing", "FUCK SNEEP", "FViral",
            "GAS CURES KIKES", "hambeet", "Helsing", "Helsing", "Helsing", "Install Gentoo", "Install Gentoo",
            "jeffersonlives", "Job Truniht", "Joementum", "Joementum", "Joementum", "Joementum", "Landsknecht",
            "Lascivious Sloth", "lonelywurm", "Lowtax", "MaterialConceptual", "MiracleMouse",
            "Moist von Lipwig", "MonsterUnderYourBed", "Mr. Wynand", "NovemberMike", "Pesmerga", "Petey",
            "Pobama", "Pobama", "Rexroom", "richardfun", "rudatron", "Salaminizer", "shots shots shots",
            "showbiz_liz", "SilentD", "Sir Kodiak", "Solkanar512", "Stefu", "SubponticatePoster",
            "TerminalSaint", "The Entire Universe", "The Selling Wizard", "thefncrow", "TheOtherContraGuy",
            "tonelok", "UltimoDragonQuest", "UltimoDragonQuest", "Vilerat", "watt par", "Wolfsheim", "WYA",
            "Xachariah", "Xandu", "XyloJW", "Zikan"])

        XCTAssertEqual(result.filterableIcons.count, 106)
        let firstIcon = result.filterableIcons[0]
        XCTAssertEqual(firstIcon.id, "357")
        XCTAssertEqual(firstIcon.url.map(ThreadTag.imageName), "dd-offmeds")
        let lastTag = result.filterableIcons.last!
        XCTAssertEqual(lastTag.id, "245")
        XCTAssertEqual(lastTag.url.map(ThreadTag.imageName), "tcc-weed")
        
        let rulesThread = result.threads.first { $0.title.contains("Improved Rules") }!
        XCTAssertEqual(rulesThread.bookmark, .none)
        XCTAssertEqual(rulesThread.icon?.url.map(ThreadTag.imageName), "icon23-banme")
        XCTAssertEqual(rulesThread.id.rawValue, "3332697")
        XCTAssert(rulesThread.isSticky)
        XCTAssertEqual(rulesThread.title, "The Improved Rules of Debate and Discussion - New Update")
        XCTAssertNil(rulesThread.unreadPostCount)
        XCTAssertEqual(rulesThread.authorUsername, "tonelok")
        XCTAssertEqual(rulesThread.replyCount, 11)
        XCTAssertNil(rulesThread.ratingCount)
        XCTAssertNil(rulesThread.ratingAverage)
        XCTAssertEqual(rulesThread.lastPostDate?.timeIntervalSince1970, 1330220520)
        XCTAssertEqual(rulesThread.lastPostAuthorUsername, "Xandu")
        
        let venezuelanThread = result.threads.first { $0.title.hasPrefix("Venezuelan") }!
        XCTAssertEqual(venezuelanThread.bookmark, .none)
        XCTAssertEqual(venezuelanThread.icon?.url.map(ThreadTag.imageName), "lf-marx")
        XCTAssertEqual(venezuelanThread.id.rawValue, "3510719")
        XCTAssertFalse(venezuelanThread.isSticky)
        XCTAssertEqual(venezuelanThread.title, "Venezuelan elections")
        XCTAssertNil(venezuelanThread.unreadPostCount)
        XCTAssert(venezuelanThread.isUnread)
        XCTAssertEqual(venezuelanThread.authorUsername, "a bad enough dude")
        XCTAssertEqual(venezuelanThread.replyCount, 410)
        XCTAssertNil(venezuelanThread.ratingCount)
        XCTAssertNil(venezuelanThread.ratingAverage)
        XCTAssertEqual(venezuelanThread.lastPostDate?.timeIntervalSince1970, 1357104060)
        XCTAssertEqual(venezuelanThread.lastPostAuthorUsername, "d3c0y2")
    }
    
    func testSubforumHierarchy() throws {
        let result = try scrapeHTMLFixture(ThreadListScrapeResult.self, named: "forumdisplay2")
        let breadcrumbs = result.breadcrumbs!
        XCTAssertEqual(breadcrumbs.forums.count, 3)

        let discussion = breadcrumbs.forums[0]
        XCTAssertEqual(discussion.name, "Discussion")

        let games = breadcrumbs.forums[1]
        XCTAssertEqual(games.name, "Games")

        let lp = breadcrumbs.forums[2]
        XCTAssertEqual(lp.name, "Let's Play!")
    }
    
    func testAcceptsNewThreads() throws {
        do {
            let result = try scrapeHTMLFixture(ThreadListScrapeResult.self, named: "forumdisplay2")
            XCTAssert(result.canPostNewThread)
        }

        do {
            let result = try scrapeHTMLFixture(ThreadListScrapeResult.self, named: "forumdisplay-goldmine")
            XCTAssertFalse(result.canPostNewThread)
        }
    }

    func testSomethingAwfulDiscussion() throws {
        let result = try scrapeHTMLFixture(ThreadListScrapeResult.self, named: "forumdisplay-sad")
        XCTAssertEqual(result.threads.count, 18)
        XCTAssertEqual(result.pageNumber, 1)

        let first = result.threads[0]
        XCTAssertEqual(first.title, "The Small Questions and Topics Thread")
        XCTAssertTrue(first.isSticky)
        XCTAssertEqual(first.authorUsername, "docbeard")

        let last = result.threads.last!
        XCTAssertEqual(last.title, "State of the Forums - July 2021 [From Dec 9, 2022]")
        XCTAssertEqual(last.authorUsername, "Jeffrey of YOSPOS")
    }

    func testClosedStickyWithoutTitleStickyClass() throws {
        // Current markup: a closed sticky's title cell has `sticky_closed` but not `title_sticky`.
        let result = try ThreadListScrapeResult(HTMLDocument(string: threadListHTML(titleClasses: [
            "title title_sticky",
            "title sticky_closed",
            "title",
        ])), url: nil)
        XCTAssertEqual(result.threads.map(\.isSticky), [true, true, false])
    }
}

func threadListHTML(titleClasses: [String]) -> String {
    let rows = titleClasses.enumerated().map { i, titleClass in
        """
        <tr class="thread" id="thread\(1000 + i)">
        <td class="star"></td>
        <td class="\(titleClass)"><div class="title_inner"><div class="info">
        <a href="showthread.php?threadid=\(1000 + i)" class="thread_title">Thread \(i)</a>
        </div></div></td>
        <td class="author"><a href="member.php?action=getinfo&amp;userid=\(2000 + i)">poster\(i)</a></td>
        <td class="replies"><a href="#">0</a></td>
        <td class="lastpost"><div class="date">12:39 Jun 9, 2023</div><a class="author" href="#">poster\(i)</a></td>
        </tr>
        """
    }
    return """
        <body data-forum="219"><table id="forum"><tbody>
        \(rows.joined(separator: "\n"))
        </tbody></table></body>
        """
}
