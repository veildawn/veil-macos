import Observation
import os
import SwiftUI
import Testing
import VeilProtocol
@testable import VeilUI

/// MA-50/51. A team chat shows the conversation between the user and its
/// members; the bookkeeping of catching a member up stays out of it.
@Suite @MainActor struct ChatTimelineTests {
    @Test func idleCompactionSummaryAndDetailsAreSearchable() throws {
        var suggestion = item("compact", .notice, ordinal: 1, notice: "thread.idle_compaction_suggested")
        suggestion.notice.args = ["used": "928709", "window": "1000000"]
        let usage = try #require(IdleCompactionUsage(suggestion.notice))
        let percent = 0.93.formatted(.percent)
        #expect(usage.summary.contains(percent))
        for needle in [percent, "928709", "1000000", "/compact"] {
            #expect(TimelineSearch.matches(.notice(suggestion), needle: needle))
        }
    }

    @Test func idleCompactionDistinguishesCapacityLimits() throws {
        var notice = VPNotice.with { $0.code = "thread.idle_compaction_suggested" }
        for (used, expected) in [("999", ">" + 0.99.formatted(.percent)),
                                 ("1000", 1.0.formatted(.percent)),
                                 ("1001", ">" + 1.0.formatted(.percent))] {
            notice.args = ["used": used, "window": "1000"]
            let usage = try #require(IdleCompactionUsage(notice))
            #expect(usage.summary == VeilLabels.string("notice.idle_compaction_usage \(expected)"))
        }
        for args in [[:], ["used": "12", "window": "0"], ["used": "?", "window": "1000"]] {
            notice.args = args
            #expect(IdleCompactionUsage(notice) == nil)
            #expect(NoticeRowView.text(notice, status: .completed).contains("/compact"))
        }
    }

    @Test func switchRecommendationUsesDisplayNamesInTimelineSearch() {
        var recommendation = item("switch", .notice, ordinal: 1, notice: "switch.recommended")
        recommendation.notice.args = ["from": "codex", "to": "kiro"]
        let text = NoticeRowView.text(recommendation.notice, status: .completed)
        #expect(text.contains("Codex"))
        #expect(text.contains("Kiro"))
        #expect(TimelineSearch.matches(.notice(recommendation), needle: "Kiro", workspaceRoot: nil))
    }

    @Test func branchNoticesDistinguishSoloAndConcurrentWork() {
        var notice = VPNotice.with { $0.code = "workspace.branch_switch_shared" }
        let warning = NoticeRowView.text(notice, status: .completed)
        #expect(warning != VeilLabels.string("notice.unknown"))
        #expect(!warning.contains("notice.workspace"))
        notice.code = "workspace.branch_changed"
        notice.args = ["from": "main", "to": "feature"]
        let solo = NoticeRowView.text(notice, status: .completed)
        notice.args["concurrent"] = "1"
        let concurrent = NoticeRowView.text(notice, status: .completed)
        #expect(solo != concurrent)
        for text in [solo, concurrent] {
            #expect(text.contains("main"))
            #expect(text.contains("feature"))
        }
    }

    @Test func internalWakeNoticesUseLocalizedTemplates() {
        for code in ["wait.wake", "share.answered"] {
            let notice = VPNotice.with { $0.code = code }
            let text = NoticeRowView.text(notice, status: .completed)
            #expect(text != VeilLabels.string("notice.unknown"))
            #expect(!text.contains("notice."))
            #expect(!text.contains("[veil_"))
        }
    }

    @Test func guardrailNoticeUsesLocalizedTemplate() {
        let notice = VPNotice.with {
            $0.code = "guardrail.blocked"
            $0.args = ["rule": "no-deploy", "command": "deploy example"]
        }
        let text = NoticeRowView.text(notice, status: .completed)
        #expect(!text.contains("notice.guardrail.blocked"))
        #expect(text.contains("no-deploy"))
        #expect(text.contains("deploy example"))
    }

    private func item(_ id: String, _ kind: VPItemKind, ordinal: UInt64, turn: String = "t1", notice: String = "") -> VPItem {
        .with {
            $0.id = id
            $0.ordinal = ordinal
            $0.turnID = turn
            $0.kind = kind
            if !notice.isEmpty { $0.notice = .with { $0.code = notice } }
        }
    }

    @Test func automaticQuotaContinuationKeepsOneSearchableHandoff() {
        var quota = item("quota", .notice, ordinal: 1, notice: "quota.switched")
        quota.notice.args["to"] = "River"
        var marker = item("switch", .agentSwitch, ordinal: 2, turn: "t2", notice: "agent.switched")
        marker.text = "Original request"
        marker.notice.args = ["mode": "full", "request": "1", "attachments": "1"]
        let resume = item("resume", .notice, ordinal: 3, turn: "t2", notice: "quota.continue")
        let turns = ["t2": VPTurn.with { $0.id = "t2"; $0.ordinal = 2 }]
        let view = TimelinePresentation([quota, marker, resume], turns: turns, activeTurnID: "t2")
        #expect(view.rows.map(\.value) == [.agentSwitch(marker, quota: quota.notice)])
        #expect(view.workingAnchorRowID == marker.id)
        #expect(view.sessionBoundaryTurnIDs == ["t2"])
        #expect(view.rows.contains { TimelineSearch.matches($0.value, needle: "River") })

        // A page break between the two turns must trigger regrouping.
        let tail = TimelinePresentation([marker, resume], turns: turns, activeTurnID: "t2")
        #expect(tail.prepending([quota], turns: turns, activeTurnID: "t2", chat: nil) == nil)
        #expect(TimelineLayout.rows([quota, marker]) == [.notice(quota), .agentSwitch(marker)])
        #expect(TimelineLayout.rows([marker, resume]) == [.agentSwitch(marker), .notice(resume)])
    }

    @Test func aChatHidesTheCatchUpRowsAndKeepsTheConversation() {
        let items = [
            item("u1", .userMessage, ordinal: 1),
            item("sync1", .agentSwitch, ordinal: 2, notice: "context.sync"),
            item("m1", .assistantMessage, ordinal: 3),
            item("u2", .userMessage, ordinal: 4, turn: "t2"),
            item("sync2", .agentSwitch, ordinal: 5, turn: "t2", notice: "context.sync"),
            item("m2", .assistantMessage, ordinal: 6, turn: "t2"),
        ]
        // An ordinary thread shows the row ahead of the message it caught up on.
        #expect(TimelinePresentation(items).rows.map(\.id) == ["sync1", "u1", "m1", "sync2", "u2", "m2"])
        let chat = TimelinePresentation(items, chat: ChatTimelineRules())
        #expect(chat.rows.map(\.id) == ["u1", "m1", "u2", "m2"])
        #expect(!chat.sessionBoundaryTurnIDs.contains("t2"))
        #expect(chat.userMessages.map(\.id) == ["u1", "u2"])
    }

    @Test func afterStartFreshTheTimelineContinuesWhereTheMembersBeganAgain() {
        let items = [
            item("u1", .userMessage, ordinal: 1),
            item("m1", .assistantMessage, ordinal: 2),
            item("marker", .notice, ordinal: 3, notice: "chat.reset"),
            item("u2", .userMessage, ordinal: 4, turn: "t3"),
            item("m2", .assistantMessage, ordinal: 5, turn: "t3"),
        ]
        let chat = TimelinePresentation(items, chat: ChatTimelineRules(resetOrdinal: 3))
        #expect(chat.rows.map(\.id) == ["u2", "m2"])
        #expect(chat.userMessages.map(\.id) == ["u2"])
        // Without a reset nothing is cut.
        #expect(TimelinePresentation(items, chat: ChatTimelineRules()).rows.count == 5)
    }

    @Test func aChangeToSomethingTheChatLeavesOutDoesNotRebuildTheRows() {
        let items = [item("u1", .userMessage, ordinal: 1), item("sync", .agentSwitch, ordinal: 2, notice: "context.sync")]
        let chat = TimelinePresentation(items, chat: ChatTimelineRules())
        var current = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        current["sync"]?.status = .completed
        let delta = VPThreadDelta.with { $0.items = [current["sync"]!] }
        // In an ordinary thread the row is there, so the change forces the rows to be built again.
        #expect(TimelinePresentation(items).patchRows(delta, items: current) == nil)
        // In the chat it is nothing: the rows stay as they are.
        #expect(chat.patch(delta, items: current))
        #expect(chat.rows.map(\.id) == ["u1"])
    }

    @Test func eventDetectionIgnoresStreamingRepliesAndActivityButObservesUserChanges() {
        var user = item("u", .userMessage, ordinal: 1)
        user.text = "A scheduled prompt"
        var command = item("c", .command, ordinal: 2)
        command.status = .inProgress
        var reply = item("a", .assistantMessage, ordinal: 3)
        reply.status = .inProgress
        reply.text = "First"
        let notice = item("n", .notice, ordinal: 4, notice: "role.returned")
        let chat = TimelinePresentation([user, command, reply, notice], activeTurnID: "t1", chat: ChatTimelineRules())
        #expect(Set(chat.rows.compactMap(\.chatEventCandidate).map(\.id)) == ["u", "n"])

        let invalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            for row in chat.rows { _ = row.chatEventCandidate }
        } onChange: {
            invalidated.withLock { $0 = true }
        }
        command.text = "more output"
        reply.text = "First streamed reply"
        let streamed = VPThreadDelta.with { $0.items = [command, reply] }
        #expect(chat.patch(streamed, items: ["c": command, "a": reply]))
        #expect(!invalidated.withLock { $0 })

        user.text = "An updated scheduled prompt"
        #expect(chat.patch(.with { $0.items = [user] }, items: ["u": user]))
        #expect(invalidated.withLock { $0 })
        if case let .user(updated)? = chat.rows.first(where: { $0.id == "u" })?.chatEventCandidate {
            #expect(updated.text == user.text)
        } else {
            Issue.record("Updated user message must remain available to the chat event renderer")
        }
    }

    @Test func reusedRowPublishesNewChatEventsAndUpdatedNotices() throws {
        let reply = item("same", .assistantMessage, ordinal: 1)
        var notice = item("same", .notice, ordinal: 1, notice: "role.returned")
        let original = TimelinePresentation([reply], chat: ChatTimelineRules())
        let row = try #require(original.rows.first)
        let invalidations = OSAllocatedUnfairLock(initialState: 0)
        func observeCandidate() {
            withObservationTracking {
                _ = row.chatEventCandidate
            } onChange: {
                invalidations.withLock { $0 += 1 }
            }
        }

        observeCandidate()
        let changed = TimelinePresentation([notice], reusing: original, chat: ChatTimelineRules())
        #expect(changed.rows.first === row)
        #expect(invalidations.withLock { $0 } == 1)

        observeCandidate()
        notice.notice.code = "rule.proposed"
        let updated = TimelinePresentation([notice], reusing: changed, chat: ChatTimelineRules())
        #expect(updated.rows.first === row)
        #expect(invalidations.withLock { $0 } == 2)
        #expect(row.chatEventCandidate == .notice(notice))
    }

    @Test func everyAvatarConfigurationFitsTheExistingMemberRecord() {
        #expect(MemberAvatarStyle.Form.allCases.count == 34)
        #expect(MemberAvatarStyle.Eyes.allCases.count == 19)
        #expect(MemberAvatarStyle.Material.allCases == [.flat, .plush, .jelly, .sticker, .matrix])
        #expect(MemberAvatarStyle.Gaze.allCases == [.auto, .center, .up, .side])
        var ids = Set<String>()
        for form in MemberAvatarStyle.Form.allCases {
            for eyes in MemberAvatarStyle.Eyes.allCases {
                for material in MemberAvatarStyle.Material.allCases {
                    for gaze in MemberAvatarStyle.Gaze.allCases {
                        for animated in [true, false] {
                            let look = MemberAvatarStyle(form: form, eyes: eyes, material: material,
                                                         gaze: gaze, animated: animated)
                            let token = look.token
                            #expect(token.utf8.count <= 32)
                            #expect(ids.insert(token).inserted)
                            #expect(MemberAvatarStyle(token: token) == look)
                        }
                    }
                }
            }
        }
    }

    @Test func onlyVersionedAvatarTokensSelectCustomStyles() {
        #expect(MemberAvatarStyle(token: "v1.fish.round.1") == MemberAvatarStyle(form: .fish, eyes: .round))
        var cat = MemberAvatarStyle(token: "v1.cat.focus.0")
        #expect(cat == MemberAvatarStyle(form: .cat, eyes: .focus, animated: false))
        cat.material = .plush
        #expect(MemberAvatarStyle(token: cat.token) == cat)
        cat.material = .jelly
        #expect(cat.token == "v2.cat.focus.jelly.a.0")
        #expect(MemberAvatarStyle(token: cat.token) == cat)
        cat.material = .flat
        #expect(cat.token == "v1.cat.focus.0")
        for bad in ["", "missing", "cat", "hare", "bird", "fish", "v1.cat..1", "v1.bean.round.2", "v2.bird.glance.1",
                    "v2.cat.grin.fake.a.1", "v2.cat.grin.plush.z.0", "v2.cat.grin.plush.a.2", "v2.cat.grin.plush.a.1.0"] {
            #expect(MemberAvatarStyle(token: bad) == MemberAvatarStyle(form: .bean))
        }
    }

    @Test func avatarEyesStayInsideEverySilhouetteWhenLookingAround() {
        let box = CGRect(x: 0, y: 0, width: 64, height: 64)
        for form in MemberAvatarStyle.Form.allCases {
            let outline = AvatarOutline(form: form).path(in: box)
            for eyes in MemberAvatarStyle.Eyes.allCases {
                for gaze in MemberAvatarStyle.Gaze.allCases {
                    let style = MemberAvatarStyle(form: form, eyes: eyes, gaze: gaze)
                    let face = AvatarEyes(style: style).path(in: box)
                    let dx = box.width * style.eyeMotion.width
                    let dy = box.height * style.eyeMotion.height
                    #expect(!face.cgPath.isEmpty)
                    for pose in [face, face.offsetBy(dx: dx, dy: 0), face.offsetBy(dx: 0, dy: dy),
                                 face.offsetBy(dx: dx, dy: dy / 2)] {
                        #expect(pose.subtracting(outline).cgPath.isEmpty, "Eyes escaped \(style.token)")
                    }
                }
            }
        }
    }
}
