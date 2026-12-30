import CoreGraphics
import Testing
@testable import VeilUI

@Suite struct AutoScrollTrackerTests {
    private func metrics(content: CGFloat, viewport: CGFloat, minY: CGFloat, width: CGFloat = 0) -> ScrollViewportMetrics {
        ScrollViewportMetrics(
            contentHeight: content,
            viewportHeight: viewport,
            visibleMinY: minY,
            visibleMaxY: minY + viewport,
            viewportWidth: width
        )
    }

    @Test func initialScrollFractionIsBoundedWhileSwitchingDuringOverscroll() {
        var tracker = AutoScrollTracker(following: true)
        #expect(tracker.scrollFraction == 1)
        tracker.reset(following: false)
        #expect(tracker.scrollFraction == 0)
        for (offset, fraction) in [(-12.0, 0.0), (450.0, 0.75), (612.0, 1.0)] {
            _ = tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: offset), now: 1)
            #expect(tracker.scrollFraction == CGFloat(fraction))
        }
    }

    @Test func contentGrowthWhileFollowingTriggersNonAnimatedScroll() {
        var tracker = AutoScrollTracker(following: true)
        #expect(tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 600), now: 1.0) == .none)
        #expect(tracker.isFollowing)

        let action = tracker.handleMetrics(metrics(content: 1120, viewport: 400, minY: 600), now: 1.1)
        #expect(action == .scrollToBottom(animated: false))
        #expect(tracker.isFollowing)
    }

    @Test func selectingTextHoldsTheFirstLineOfOutputUntilAnExplicitJump() {
        var tracker = AutoScrollTracker()
        _ = tracker.handleMetrics(metrics(content: 360, viewport: 400, minY: 0), now: 1)
        _ = tracker.handleLiveScroll(.selectedText, now: 1.1)
        for height: CGFloat in [380, 400, 417, 450, 800] {
            #expect(tracker.handleMetrics(metrics(content: height, viewport: 400, minY: 0), now: 1.2) == .none)
            #expect(tracker.handleContentSignal(now: 1.3) == .none)
            #expect(!tracker.isFollowing)
        }
        #expect(tracker.shouldShowJumpToBottom)
        _ = tracker.requestScrollToBottom(animated: false, now: 1.4)
        _ = tracker.handleMetrics(metrics(content: 800, viewport: 400, minY: 400), now: 1.5)
        let next = tracker.handleMetrics(metrics(content: 850, viewport: 400, minY: 400), now: 1.6)
        #expect(next == .scrollToBottom(animated: false))
    }

    @Test func clearingASelectionOnlyResumesAtAnUnmovedBottom() {
        var tracker = AutoScrollTracker()
        _ = tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 600), now: 1)
        _ = tracker.handleLiveScroll(.selectedText, now: 1.1)
        _ = tracker.handleLiveScroll(.clearedSelection, now: 1.2)
        #expect(tracker.isFollowing)
        _ = tracker.handleLiveScroll(.selectedText, now: 1.3)
        _ = tracker.handleMetrics(metrics(content: 1050, viewport: 400, minY: 600), now: 1.4)
        _ = tracker.handleLiveScroll(.clearedSelection, now: 1.5)
        #expect(!tracker.isFollowing)
        _ = tracker.handleLiveScroll(.began, now: 1.6)
        _ = tracker.handleLiveScroll(.movedDown, now: 1.7)
        _ = tracker.handleMetrics(metrics(content: 1050, viewport: 400, minY: 650), now: 1.8)
        _ = tracker.handleLiveScroll(.ended, now: 1.9)
        #expect(tracker.isFollowing)
    }

    @Test func selectingWithinOneLineOfTheBottomRespectsReadingAndKeyboardNavigation() {
        var tracker = AutoScrollTracker()
        func layout(_ height: CGFloat, y: CGFloat) {
            _ = tracker.handleMetrics(metrics(content: height, viewport: 400, minY: y),
                                      observesScrollPhases: true, now: 1)
        }
        layout(1000, y: 600)
        _ = tracker.handleLiveScroll(.selectedText, now: 1)
        layout(1018, y: 600)
        _ = tracker.handleLiveScroll(.clearedSelection, now: 1)
        layout(1019, y: 600)
        #expect(!tracker.isFollowing)
        layout(1019, y: 619)
        #expect(tracker.isFollowing)
        _ = tracker.handleLiveScroll(.selectedText, now: 1)
        layout(1400, y: 619)
        #expect(!tracker.isFollowing)
        // End moves the clip without a live-scroll notification.
        layout(1400, y: 1000)
        #expect(tracker.isFollowing)
        _ = tracker.handleLiveScroll(.selectedText, now: 1)
        tracker.cancelInteraction()
        #expect(tracker.isFollowing)
    }

    @Test func multiFrameProgrammaticSettlementInsideGuardDoesNotDisengageOrSpam() {
        var tracker = AutoScrollTracker(following: true)
        _ = tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 600), now: 1.0)

        // Large single-frame growth triggers scroll and arms guard.
        #expect(tracker.handleMetrics(metrics(content: 1200, viewport: 400, minY: 600), now: 1.05) == .scrollToBottom(animated: false))
        #expect(tracker.isFollowing)

        // Intermediate settlement frame moving down toward bottom (still > 24pt from bottom).
        #expect(tracker.handleMetrics(metrics(content: 1200, viewport: 400, minY: 720), now: 1.10) == .none)
        #expect(tracker.isFollowing)

        // Reaches bottom -> clears guard cleanly.
        #expect(tracker.handleMetrics(metrics(content: 1200, viewport: 400, minY: 800), now: 1.15) == .none)
        #expect(tracker.isFollowing)
        #expect(tracker.isNearBottom)
    }

    @Test func inspectorReflowPreservesFollowingUnlessUserScrolls() {
        let wide = ScrollViewportMetrics.quantized(contentHeight: 1000, visibleBounds: CGRect(x: 0, y: 600, width: 900, height: 400))
        let narrow = ScrollViewportMetrics.quantized(contentHeight: 1500, visibleBounds: CGRect(x: 0, y: 520, width: 500, height: 400))
        var tracker = AutoScrollTracker()
        _ = tracker.handleMetrics(wide, now: 1)
        #expect(tracker.handleMetrics(narrow, now: 1.1) == .scrollToBottom(animated: false))
        #expect(tracker.isFollowing)

        _ = tracker.handleMetrics(wide, now: 2)
        _ = tracker.handleScrollPhase(interacting: true, now: 2.1)
        #expect(tracker.handleMetrics(narrow, now: 2.2) == .none)
        #expect(!tracker.isFollowing)
        _ = tracker.handleScrollPhase(interacting: false, now: 2.3)
        let reading = ScrollViewportMetrics.quantized(contentHeight: 1000, visibleBounds: CGRect(x: 0, y: 300, width: 900, height: 400))
        #expect(tracker.handleMetrics(reading, now: 2.4) == .none)
        #expect(!tracker.isFollowing)
    }

    @Test func overviewAllowsLazyHeightCorrectionsUntilTheReaderScrolls() {
        var tracker = AutoScrollTracker()
        _ = tracker.handleMetrics(metrics(content: 2000, viewport: 600, minY: 1400), now: 1)
        // The stack revises its height and offset again at the same width.
        let correction = metrics(content: 1800, viewport: 600, minY: 960)
        #expect(tracker.handleMetrics(correction, isResizing: true, now: 1.1) == .scrollToBottom(animated: false))
        #expect(tracker.isFollowing)

        _ = tracker.handleScrollPhase(interacting: true, now: 1.2)
        let reading = metrics(content: 1800, viewport: 600, minY: 900)
        #expect(tracker.handleMetrics(reading, isResizing: true, now: 1.3) == .none)
        #expect(!tracker.isFollowing)
        _ = tracker.handleScrollPhase(interacting: false, now: 1.4)
        #expect(tracker.handleMetrics(correction, isResizing: true, now: 1.5) == .none)
        #expect(!tracker.isFollowing)
    }

    @Test func widthChangesCanClampTheClipToTheBottomWhileReading() {
        var tracker = AutoScrollTracker(following: false)
        let reading = metrics(content: 8000, viewport: 720, minY: 6100, width: 520)
        let clamped = metrics(content: 5700, viewport: 720, minY: 4980, width: 820)
        let revised = metrics(content: 5900, viewport: 720, minY: 5180, width: 820)
        let restored = metrics(content: 5900, viewport: 720, minY: 4100, width: 820)
        _ = tracker.handleMetrics(reading, now: 1)
        #expect(tracker.handleMetrics(clamped, now: 1.1) == .none)
        #expect(!tracker.isFollowing)
        #expect(tracker.handleMetrics(revised, isResizing: true, now: 1.2) == .none)
        #expect(!tracker.isFollowing)
        _ = tracker.handleMetrics(restored, isResizing: true, now: 1.3)
        #expect(!tracker.isFollowing)
        #expect(tracker.distanceFromBottom == 1080)
        _ = tracker.handleLiveScroll(.began, now: 1.4)
        _ = tracker.handleLiveScroll(.movedDown, now: 1.5)
        _ = tracker.handleMetrics(revised, isResizing: true, now: 1.6)
        #expect(tracker.isFollowing)
    }

    @Test func togglingSidebarKeepsFollowingThroughDelayedImageLayout() {
        var tracker = AutoScrollTracker()
        func frame(_ width: CGFloat, _ height: CGFloat, _ y: CGFloat) -> ScrollViewportMetrics {
            .quantized(contentHeight: height, visibleBounds: CGRect(x: 0, y: y, width: width, height: 720))
        }
        _ = tracker.handleMetrics(frame(668, 16293, 15573), now: 1)
        // The lazy stack first shrinks with the old offset, then revises both
        // the image heights and the offset at the already settled width.
        _ = tracker.handleMetrics(frame(404, 8858, 15573), now: 1.1)
        _ = tracker.handleMetrics(frame(404, 10534, 15573), now: 1.12)
        #expect(tracker.handleMetrics(frame(404, 10951, 9186), now: 1.14) == .scrollToBottom(animated: false))
        // Height and offset can also settle on separate frames.
        _ = tracker.handleMetrics(frame(404, 13993, 13273), now: 1.2)
        _ = tracker.handleMetrics(frame(404, 12233, 13273), now: 1.22)
        #expect(tracker.handleMetrics(frame(404, 12233, 9591), now: 1.24) == .scrollToBottom(animated: false))
        _ = tracker.handleMetrics(frame(404, 12930, 12210), now: 1.3)
        _ = tracker.handleMetrics(frame(668, 12864, 12210), now: 2)
        #expect(tracker.handleMetrics(frame(668, 13374, 11431), now: 2.05) == .scrollToBottom(animated: false))
        #expect(tracker.isFollowing)
    }

    @Test func sidebarSettlingDoesNotMaskUserScrollingOrLaterContentUpdates() {
        var tracker = AutoScrollTracker()
        let wide = metrics(content: 1200, viewport: 400, minY: 800, width: 900)
        let narrow = metrics(content: 1600, viewport: 400, minY: 1200, width: 636)
        _ = tracker.handleMetrics(wide, now: 1)
        _ = tracker.handleMetrics(narrow, now: 1.1)

        var wheel = tracker
        let reading = metrics(content: 1600, viewport: 400, minY: 1170, width: 636)
        #expect(wheel.handleMetrics(reading, now: 1.15) == .none)
        #expect(!wheel.isFollowing)

        let growing = metrics(content: 1700, viewport: 400, minY: 1170, width: 636)
        var gesture = tracker
        _ = gesture.handleScrollPhase(interacting: true, now: 1.12)
        #expect(gesture.handleMetrics(growing, now: 1.15) == .none)
        #expect(!gesture.isFollowing)

        #expect(tracker.handleMetrics(growing, now: 2) == .none)
        #expect(!tracker.isFollowing)
    }

    @Test func toolReplacementDoesNotImitateAWheelGestureWhenPhasesAreAvailable() {
        var tracker = AutoScrollTracker()
        _ = tracker.handleMetrics(metrics(content: 2211, viewport: 833, minY: 1378), now: 1)
        let replacement = metrics(content: 2261, viewport: 833, minY: 1271)
        var reader = tracker
        _ = reader.handleScrollPhase(interacting: true, now: 2)
        #expect(reader.handleMetrics(replacement, observesScrollPhases: true, now: 2.1) == .none)
        #expect(!reader.isFollowing)
        #expect(tracker.handleMetrics(replacement, observesScrollPhases: true, now: 2.1) == .scrollToBottom(animated: false))
        #expect(tracker.isFollowing)
        let wheel = metrics(content: 2261, viewport: 833, minY: 1251)
        #expect(tracker.handleMetrics(wheel, observesScrollPhases: true, now: 2.2) == .none)
        #expect(!tracker.isFollowing)
    }

    @Test func initialDockLayoutReplayingOldOffsetKeepsFollowingUnlessReaderScrolls() {
        var tracker = AutoScrollTracker()
        let start = metrics(content: 5736, viewport: 540, minY: 5196)
        let settled = metrics(content: 5756, viewport: 540, minY: 5216)
        let replay = metrics(content: 5756, viewport: 540, minY: 5196)
        _ = tracker.handleMetrics(start, observesScrollPhases: true, now: 1)
        _ = tracker.handleMetrics(settled, observesScrollPhases: true, now: 1.01)
        var reader = tracker
        _ = reader.handleScrollPhase(interacting: true, now: 1.015)
        #expect(reader.handleMetrics(replay, observesScrollPhases: true, now: 1.02) == .none)
        #expect(!reader.isFollowing)

        #expect(tracker.handleMetrics(replay, observesScrollPhases: true, now: 1.02) == .scrollToBottom(animated: false))
        #expect(tracker.isFollowing)
        _ = tracker.handleMetrics(settled, observesScrollPhases: true, now: 1.03)
        #expect(tracker.handleMetrics(replay, observesScrollPhases: true, now: 1.04) == .none)
        #expect(!tracker.isFollowing)
    }

    @Test func staticUpwardUserScrollImmediatelyDisengages() {
        var tracker = AutoScrollTracker(following: true)
        _ = tracker.handleMetrics(metrics(content: 1200, viewport: 400, minY: 800), now: 1.0)

        let action = tracker.handleMetrics(metrics(content: 1200, viewport: 400, minY: 760), now: 1.1)
        #expect(action == .none)
        #expect(!tracker.isFollowing)
    }

    @Test func simultaneousContentGrowthAndUpwardUserScrollImmediatelyDisengages() {
        var tracker = AutoScrollTracker(following: true)
        _ = tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 600), now: 1.0)

        // Streaming adds 80pt at bottom while user scrolls up 30pt.
        let action = tracker.handleMetrics(metrics(content: 1080, viewport: 400, minY: 570), now: 1.05)
        #expect(action == .none)
        #expect(!tracker.isFollowing)
    }

    @Test func contentShrinkageAndViewportExpansionAtBottomDoNotDisengage() {
        var tracker = AutoScrollTracker(following: true)
        _ = tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 600), now: 1.0)

        // Composer shrinks -> viewport expands from 400 to 460; minY clamps down to 540, maxY stays 1000.
        #expect(tracker.handleMetrics(metrics(content: 1000, viewport: 460, minY: 540), now: 1.1) == .none)
        #expect(tracker.isFollowing)

        // Collapsing an activity group shrinks content from 1000 to 850; minY clamps to 390, maxY stays 850.
        #expect(tracker.handleMetrics(metrics(content: 850, viewport: 460, minY: 390), now: 1.2) == .none)
        #expect(tracker.isFollowing)
    }

    @Test func bottomRubberBandOverscrollAndSnapBackDoNotDisengage() {
        var tracker = AutoScrollTracker(following: true)
        _ = tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 600), now: 1.0)

        // Overscroll past bottom (maxY = 1020 -> distanceFromBottom = 0).
        #expect(tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 620), now: 1.05) == .none)
        #expect(tracker.isFollowing)

        // Snap back to 600 (minYDelta = -20, distDelta = 0).
        #expect(tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 600), now: 1.10) == .none)
        #expect(tracker.isFollowing)
    }

    @Test func layoutSettlingFromBeyondTheOldBottomIsNotAnUpwardScroll() {
        var tracker = AutoScrollTracker()
        _ = tracker.handleMetrics(metrics(content: 1370, viewport: 938, minY: 432), now: 1)
        // A lazy stack can report the old offset for a frame after a height correction.
        _ = tracker.handleMetrics(metrics(content: 1370, viewport: 938, minY: 997), now: 1.1)
        let resized = metrics(content: 1887, viewport: 938, minY: 432)
        #expect(tracker.handleMetrics(resized, now: 1.2) == .scrollToBottom(animated: false))
        #expect(tracker.isFollowing)
    }

    @Test func gentleUpwardScrollWithinThresholdStaysDisengagedUntilDownwardScroll() {
        var tracker = AutoScrollTracker(following: true)
        _ = tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 600), now: 1.0)
        #expect(tracker.handleScrollPhase(interacting: true, now: 1.02) == .none)

        // User nudges up 12pt (still within 24pt bottomThreshold).
        #expect(tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 588), now: 1.05) == .none)
        #expect(!tracker.isFollowing)

        // Interaction ends while still within 24pt, but last scroll was upward -> stay disengaged.
        #expect(tracker.handleScrollPhase(interacting: false, now: 1.10) == .none)
        #expect(!tracker.isFollowing)

        // User scrolls back down toward bottom -> re-engages.
        #expect(tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 598), now: 1.20) == .none)
        #expect(tracker.isFollowing)
    }

    @Test func streamingLayoutCorrectionAfterASmallScrollDoesNotResumeFollowing() {
        for phases in [false, true] {
            var tracker = AutoScrollTracker()
            _ = tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 600), now: 0)
            _ = tracker.handleScrollPhase(interacting: true, now: 1)
            _ = tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 592), now: 1.1)
            _ = tracker.handleScrollPhase(interacting: false, now: 1.2)
            #expect(!tracker.isFollowing && !tracker.shouldShowJumpToBottom)
            let wrapped = metrics(content: 1022, viewport: 400, minY: 614)
            #expect(tracker.handleMetrics(wrapped, observesScrollPhases: phases, now: 1.3) == .none)
            #expect(!tracker.isFollowing)
            #expect(tracker.handleContentSignal(now: 1.4) == .none)
            _ = tracker.handleScrollPhase(interacting: true, now: 2)
            _ = tracker.handleMetrics(metrics(content: 1022, viewport: 400, minY: 622), now: 2.1)
            #expect(tracker.isFollowing)
        }
    }

    @Test func nativeWheelStepSurvivesCoalescedLazyLayoutAndStreaming() {
        var tracker = AutoScrollTracker()
        _ = tracker.handleMetrics(metrics(content: 40_000, viewport: 600, minY: 39_400), now: 0)
        _ = tracker.handleLiveScroll(.began, now: 1)
        #expect(tracker.handleContentSignal(now: 1.01) == .none)
        _ = tracker.handleLiveScroll(.movedUp, now: 1.02)
        // The wheel moved up 20pt, but measuring earlier rows added 120pt
        // above the reader. The reported origin actually moved down.
        let measured = metrics(content: 40_120, viewport: 600, minY: 39_500)
        #expect(tracker.handleMetrics(measured, observesScrollPhases: true, now: 1.03) == .none)
        #expect(tracker.handleLiveScroll(.ended, now: 1.04) == .none)
        #expect(!tracker.isFollowing)
        #expect(tracker.handleContentSignal(now: 1.05) == .none)
        let streamed = metrics(content: 40_200, viewport: 600, minY: 39_500)
        #expect(tracker.handleMetrics(streamed, observesScrollPhases: true, now: 1.06) == .none)
        #expect(tracker.shouldShowJumpToBottom)

        _ = tracker.handleLiveScroll(.began, now: 2)
        _ = tracker.handleMetrics(metrics(content: 40_200, viewport: 600, minY: 39_600), now: 2.01)
        #expect(tracker.handleLiveScroll(.ended, now: 2.02) == .none)
        #expect(tracker.isFollowing)
    }

    @Test func reversingDuringLazyMeasurementOnlyFollowsWhenBackNearTheEnd() {
        var tracker = AutoScrollTracker()
        _ = tracker.handleMetrics(metrics(content: 2000, viewport: 400, minY: 1600), now: 0)
        _ = tracker.handleLiveScroll(.began, now: 1)
        _ = tracker.handleLiveScroll(.movedUp, now: 1.01)
        _ = tracker.handleMetrics(metrics(content: 2000, viewport: 400, minY: 1480), now: 1.02)
        _ = tracker.handleLiveScroll(.movedDown, now: 1.03)
        #expect(!tracker.isFollowing)
        _ = tracker.handleMetrics(metrics(content: 2000, viewport: 400, minY: 1570), now: 1.04)
        #expect(!tracker.isFollowing)
        _ = tracker.handleLiveScroll(.movedUp, now: 1.05)
        _ = tracker.handleLiveScroll(.movedDown, now: 1.06)
        // The user scrolled down, but a simultaneous remeasurement removed
        // more content above the clip than the distance the wheel moved.
        _ = tracker.handleMetrics(metrics(content: 1800, viewport: 400, minY: 1400), now: 1.07)
        #expect(tracker.handleLiveScroll(.ended, now: 1.08) == .none)
        #expect(tracker.isFollowing)
    }

    @Test func hidingDuringScrollDoesNotFreezeFollowOrLoseAReadingPosition() {
        for moved in [false, true] {
            var tracker = AutoScrollTracker()
            _ = tracker.handleMetrics(metrics(content: 2000, viewport: 400, minY: 1600), now: 0)
            _ = tracker.handleLiveScroll(.began, now: 1)
            if moved { _ = tracker.handleLiveScroll(.movedUp, now: 1.1) }
            tracker.cancelInteraction()
            #expect(!tracker.isUserInteracting)
            let action = tracker.handleMetrics(metrics(content: 2100, viewport: 400, minY: 1600), now: 1.2)
            #expect(action == (moved ? .none : .scrollToBottom(animated: false)))
            #expect(tracker.isFollowing == !moved)
        }
    }

    @Test func smallWheelStepsDoNotSnapBackBetweenScrollPhases() {
        var tracker = AutoScrollTracker()
        _ = tracker.handleMetrics(metrics(content: 1601, viewport: 938, minY: 663), now: 0)
        // A mouse can deliver a complete interaction for each few-point step.
        for step in 1...10 {
            let now = Double(step)
            _ = tracker.handleScrollPhase(interacting: true, now: now)
            let position = metrics(content: 1601, viewport: 938, minY: 663 - 3 * CGFloat(step))
            #expect(tracker.handleMetrics(position, now: now + 0.01) == .none)
            #expect(tracker.handleScrollPhase(interacting: false, now: now + 0.02) == .none)
            #expect(!tracker.isFollowing)
        }
        #expect(tracker.shouldShowJumpToBottom)
        #expect(tracker.handleContentSignal(now: 11) == .none)
    }

    @Test func preciseTrackpadScrollCanLeaveAndReturnToBottom() {
        var tracker = AutoScrollTracker()
        _ = tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 600), now: 0)
        _ = tracker.handleScrollPhase(interacting: true, now: 1)
        for offset in 1...30 {
            _ = tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: CGFloat(600 - offset)), now: 1.1)
        }
        #expect(tracker.handleScrollPhase(interacting: false, now: 1.2) == .none)
        #expect(!tracker.isFollowing)
        _ = tracker.handleScrollPhase(interacting: true, now: 2)
        for offset in (0..<30).reversed() {
            _ = tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: CGFloat(600 - offset)), now: 2.1)
        }
        #expect(tracker.handleScrollPhase(interacting: false, now: 2.2) == .none)
        #expect(tracker.isFollowing)
        #expect(tracker.handleMetrics(metrics(content: 1050, viewport: 400, minY: 600), now: 3) == .scrollToBottom(animated: false))
    }

    @Test func activeUserInteractionSuppressesProgrammaticScrollUntilIdle() {
        var tracker = AutoScrollTracker(following: true)
        _ = tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 600), now: 1.0)
        #expect(tracker.handleScrollPhase(interacting: true, now: 1.05) == .none)

        // Content arrives while finger/mouse is dragging near bottom -> suppressed during interaction.
        #expect(tracker.handleContentSignal(now: 1.08) == .none)
        #expect(tracker.handleMetrics(metrics(content: 1060, viewport: 400, minY: 600), now: 1.10) == .none)
        #expect(tracker.isFollowing)

        // Interaction finishes while still following and behind bottom -> catches up.
        #expect(tracker.handleScrollPhase(interacting: false, now: 1.20) == .scrollToBottom(animated: false))
        #expect(tracker.isFollowing)
    }

    @Test func pauseFollowingAndAnimatedJumpToBottomWithUpwardCancel() {
        var tracker = AutoScrollTracker(following: true)
        _ = tracker.handleMetrics(metrics(content: 2000, viewport: 400, minY: 1600), now: 1.0)

        tracker.pauseFollowing()
        _ = tracker.handleMetrics(metrics(content: 2000, viewport: 400, minY: 1000), now: 1.05)
        #expect(!tracker.isFollowing)
        #expect(tracker.handleContentSignal(now: 1.10) == .none)

        // Explicit jump to bottom protects mid-animation frames moving downward.
        #expect(tracker.requestScrollToBottom(animated: true, now: 2.0) == .scrollToBottom(animated: true))
        #expect(tracker.isFollowing)
        #expect(tracker.handleMetrics(metrics(content: 2000, viewport: 400, minY: 1200), now: 2.10) == .none)
        #expect(tracker.isFollowing)

        // If user scrolls up mid-animation, immediately cancel following.
        #expect(tracker.handleMetrics(metrics(content: 2000, viewport: 400, minY: 1150), now: 2.15) == .none)
        #expect(!tracker.isFollowing)
    }

    @Test func resetClearsPreviousThreadMetricsAndJumpButtonThresholds() {
        var tracker = AutoScrollTracker(following: true)
        _ = tracker.handleMetrics(metrics(content: 2000, viewport: 400, minY: 1600), now: 0.9)
        _ = tracker.handleMetrics(metrics(content: 2000, viewport: 400, minY: 1000), now: 1.0)
        #expect(!tracker.isFollowing)
        #expect(tracker.shouldShowJumpToBottom)

        // Switch thread -> reset clears old minY=1000 so smaller minY=100 is not mistaken for upward scroll.
        tracker.reset(following: true)
        #expect(tracker.isFollowing)
        #expect(!tracker.shouldShowJumpToBottom)
        #expect(tracker.handleMetrics(metrics(content: 500, viewport: 400, minY: 0), now: 2.0) == .scrollToBottom(animated: false))
        #expect(tracker.isFollowing)

        // Small scrollRange <= 120 never shows jump button even when disengaged.
        _ = tracker.handleMetrics(metrics(content: 500, viewport: 400, minY: 100), now: 2.1)
        _ = tracker.handleMetrics(metrics(content: 500, viewport: 400, minY: 20), now: 2.2)
        #expect(!tracker.isFollowing)
        #expect(!tracker.shouldShowJumpToBottom)
    }

    @Test func autoFollowDisabledDoesNotEmitScrollActions() {
        var tracker = AutoScrollTracker(following: true)
        _ = tracker.handleMetrics(metrics(content: 1000, viewport: 400, minY: 600), now: 1.0)
        #expect(tracker.handleContentSignal(autoFollowEnabled: false, now: 1.05) == .none)
        #expect(tracker.handleMetrics(metrics(content: 1100, viewport: 400, minY: 600), autoFollowEnabled: false, now: 1.1) == .none)
        #expect(!tracker.isFollowing)
    }

    @Test func topOverflowTracksViewportOffsetBeyondThreshold() {
        #expect(!metrics(content: 600, viewport: 280, minY: 0).hasTopOverflow)
        #expect(!metrics(content: 600, viewport: 280, minY: 2).hasTopOverflow)
        #expect(metrics(content: 600, viewport: 280, minY: 3).hasTopOverflow)
        #expect(metrics(content: 600, viewport: 280, minY: 120).hasTopOverflow)
    }
}
