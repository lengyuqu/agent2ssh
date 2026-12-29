import Testing
@testable import Agent2SSHNative

struct M078PalettePresentationTests {
    @Test func navigationCompactsOnlyGenericRows() {
        #expect(!PalettePresentation.showsDetail(group: .pages, destination: .module(.terminal)))
        #expect(PalettePresentation.showsDetail(group: .pages, destination: .page(.terminal)))
        #expect(PalettePresentation.showsDetail(group: .hosts, destination: .hostConnect("long-target")))
        #expect(PalettePresentation.showsDetail(group: .tools, destination: .module(.files)))
    }

    @Test func reduceMotionDisablesAnimationWithoutChangingDestinations() {
        #expect(PalettePresentation.scrollAnimation(reduceMotion: true) == nil)
        #expect(PalettePresentation.scrollAnimation(reduceMotion: false) != nil)
    }
}
