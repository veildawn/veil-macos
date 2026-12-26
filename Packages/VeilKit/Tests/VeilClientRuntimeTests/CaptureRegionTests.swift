import CoreGraphics
import Foundation
import Testing
import VeilClientRuntime

@Suite struct CaptureRegionTests {
    let display = CGSize(width: 300, height: 180)
    let source = CGSize(width: 900, height: 540)

    @Test func reverseDragClampsAndRoundsInwards() {
        let crop = CaptureRegion.pixels(from: CGPoint(x: 310, y: 88.5), to: CGPoint(x: 12.2, y: -5),
                                        display: display, source: source)
        #expect(crop == CGRect(x: 37, y: 0, width: 863, height: 265))
    }

    @Test func invalidAndTinyDragsCannotAttachTheEntireFrame() {
        for end in [CGPoint(x: 0.5, y: 30), CGPoint(x: -30, y: -40), CGPoint(x: CGFloat.nan, y: 90)] {
            #expect(CaptureRegion.pixels(from: .zero, to: end, display: display, source: source) == nil)
        }
        #expect(CaptureRegion.pixels(from: .zero, to: CGPoint(x: 72, y: 42), display: .zero, source: source) == nil)
    }

    @Test func centeredScreenshotMapsToTheSamePixelsInBothOrientations() {
        for margin in [CGPoint(x: 154, y: 0), CGPoint(x: 0, y: 218), CGPoint(x: 27.5, y: 22.25)] {
            let fitted = CGRect(origin: margin, size: display)
            let start = CGPoint(x: margin.x + 132.5, y: margin.y + 102)
            let end = CGPoint(x: margin.x + 35, y: margin.y + 48)
            let crop = CaptureRegion.pixels(from: start, to: end, fitted: fitted, source: source)
            #expect(crop == CGRect(x: 105, y: 144, width: 292, height: 162))
            let edge = CGPoint(x: fitted.maxX + 21, y: fitted.maxY + 13)
            #expect(CaptureRegion.pixels(from: end, to: edge, fitted: fitted, source: source) ==
                    CGRect(x: 105, y: 144, width: 795, height: 396))
            #expect(CaptureRegion.pixels(from: edge, to: end, fitted: fitted, source: source) == nil)
            #expect(CaptureRegion.pixels(from: start, to: start, fitted: fitted, source: source) == nil)
        }
    }
}
