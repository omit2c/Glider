import GliderState
import Testing

@Suite struct PageHistoryTests {
    @Test func goesBackAndForward() {
        var history = PageHistory("a")
        #expect(!history.canGoBack && !history.canGoForward)
        history.show("b")
        history.show("b")
        history.show("c")
        history.goBack()
        #expect(history.page == "b" && history.canGoBack && history.canGoForward)
        history.goForward()
        #expect(history.page == "c" && !history.canGoForward)
        history.goForward()
        #expect(history.page == "c")
    }

    @Test func aNewPageReplacesTheLaterOnes() {
        var history = PageHistory("a")
        history.show("b")
        history.goBack()
        history.show("c")
        #expect(!history.canGoForward)
        history.goBack()
        #expect(history.page == "a" && !history.canGoBack)
    }

    @Test func aRemovedPageDoesNotComeBack() {
        var history = PageHistory("a")
        history.show("b")
        history.show("a")
        history.show("b")
        history.remove("b", showing: "general")
        #expect(history.page == "a" && !history.canGoBack && !history.canGoForward)
    }

    @Test func removingTheOnlyPageShowsTheOther() {
        var history = PageHistory("b")
        history.remove("b", showing: "general")
        #expect(history.page == "general" && !history.canGoBack)
    }
}
