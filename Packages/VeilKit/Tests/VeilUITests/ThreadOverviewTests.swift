import Testing
import VeilProtocol
import VeilUI

@Suite struct ThreadOverviewTests {
    @Test func quotaTracksTheSelectedModelAndItsSharedLimits() {
        let provider = VPProviderInstance.with {
            $0.models = [.with {
                $0.id = "claude-sonnet-4-6"
                $0.displayName = "Sonnet 4.6"
                $0.isDefault = true
            }]
        }
        let windows: [VPUsageWindow] = [
            .with { $0.windowMinutes = 300; $0.usedPercent = 80 },
            .with { $0.scope = "Opus"; $0.usedPercent = 100 },
            .with { $0.scope = "Sonnet"; $0.usedPercent = 60 },
            .with { $0.scope = "Son"; $0.usedPercent = 95 }
        ]
        let quota = ModelQuota(selection: .init(), provider: provider, windows: windows)
        #expect(quota.windows.map(\.scope) == ["Sonnet", ""])
        #expect(quota.summary(preferModel: false)?.scope == "")
        #expect(quota.summary(preferModel: true)?.scope == "Sonnet")
        let switched = ModelQuota(selection: .with { $0.model = "opus" }, provider: provider, windows: windows)
        #expect(switched.windows.map(\.scope) == ["Opus", ""])
        #expect(switched.summary(preferModel: false)?.usedPercent == 100)
    }

    @Test func customizationSurvivesReloadAndConditionalSectionsKeepTheirPlace() throws {
        var layout = ThreadOverviewLayout()
        layout.button = .modelName
        layout.move(.sources, by: -1)
        layout.hidden.insert(.workspace)
        let saved = try #require(ThreadOverviewLayout(rawValue: layout.rawValue))
        #expect(saved.button == .modelName)
        #expect(saved.visible(hasTools: true, hasOverlap: true) == [.quota, .tools, .sources, .overlap])
        #expect(saved.visible(hasTools: false, hasOverlap: false) == [.quota, .sources])
        layout.hidden = Set(layout.order)
        #expect(ThreadOverviewLayout(rawValue: layout.rawValue)?.visible(hasTools: true, hasOverlap: true) == [])
        #expect(ThreadOverviewLayout().visible(hasTools: true, hasOverlap: true) == [.quota, .workspace, .tools, .overlap, .sources])
        #expect(ThreadOverviewLayout(rawValue: "lowestQuota|quota,workspace,tools,overlap,sources|")?.button == .icon)
    }

    @Test func draggingAcrossMultipleRowsPreservesTheOrderOfOtherSections() throws {
        var layout = ThreadOverviewLayout()
        layout.hidden.insert(.tools)
        layout.move(.sources, by: -4)
        #expect(layout.order == [.sources, .quota, .workspace, .tools, .overlap])
        layout.move(.quota, by: 3)
        let restored = try #require(ThreadOverviewLayout(rawValue: layout.rawValue))
        #expect(restored.order == [.sources, .workspace, .tools, .overlap, .quota])
        #expect(restored.hidden == [.tools])
    }

    @Test func onlyApplicableLimitsAffectTheBadge() {
        let selection = VPModelSelection.with { $0.model = "atlas-2.1" }
        let windows: [VPUsageWindow] = [
            .with { $0.windowMinutes = 300; $0.preciseUsedPercent = 70.3 },
            .with { $0.windowMinutes = 10080; $0.preciseUsedPercent = 70.6 },
            .with { $0.scope = "Atlas 2.10"; $0.usedPercent = 100 },
            .with { $0.scope = "weekly"; $0.usedPercent = 100 },
            .with { $0.scope = "2"; $0.usedPercent = 100 },
            .with { $0.isBonus = true; $0.usedPercent = 100 }
        ]
        let quota = ModelQuota(selection: selection, provider: nil, windows: windows)
        #expect(quota.windows.count == 2)
        #expect(quota.summary(preferModel: true)?.windowMinutes == 10080)
        #expect(quota.summary(preferModel: true)?.scope == "")
        #expect(ModelQuota(selection: selection, provider: nil, windows: []).summary(preferModel: false) == nil)
    }
}
