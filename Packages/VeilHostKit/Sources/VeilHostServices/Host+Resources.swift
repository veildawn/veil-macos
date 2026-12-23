import Darwin
import Foundation
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSurfaces
import VeilSystem

extension HostContext {
    func startResourceMaintenance(_ configuration: VeilHost.Configuration, sessions: SessionManager) -> [Task<Void, Never>] {
        let reapInterval = configuration.sessionReapInterval
        let activeTimeout = configuration.sessionIdleTimeout / .seconds(1)
        let parkedTimeout = configuration.parkedSessionIdleTimeout / .seconds(1)
        let sharedDrivers = Set(drivers.drivers.values.filter { $0.descriptor.sharesSessionProcess }.map(\.kind))
        let idleLimit = configuration.idleProcessLimitPerInstance
        let globalLimit = configuration.globalIdleProcessLimit
        let pressureTask = Task.detached { [self] in
            let (warnings, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
            source.setEventHandler { signal.yield(()) }
            source.activate()
            defer { source.cancel() }
            for await _ in warnings {
                guard !Task.isCancelled else { break }
                let now = Date()
                _ = try? await processor.submit(.reapIdleSessions(activeCutoff: now, parkedCutoff: now, budget: .init(global: 0)),
                                                origin: .system)
                await browser?.trimIdlePages(underPressure: true)
            }
        }
        let reapTask = Task.detached { [self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: reapInterval)
                if Task.isCancelled { break }
                let now = Date()
                let dedicated = (observer as? ProcessLedger)?.activeOwners.values.compactMap { SessionID(validating: $0) } ?? []
                let budget = IdleProcessBudget(perInstance: idleLimit, global: globalLimit, sharedDrivers: sharedDrivers,
                                               dedicatedSessions: await sessions.stdioMCPSessions.union(dedicated))
                _ = try? await processor.submit(
                    .reapIdleSessions(activeCutoff: now.addingTimeInterval(-activeTimeout),
                                      parkedCutoff: now.addingTimeInterval(-parkedTimeout),
                                      budget: budget),
                    origin: .system
                )
                await browser?.trimIdlePages(underPressure: false)
                _ = try? await processor.submit(.evaluateIdleCompactions(idleThreshold: 300), origin: .system)
            }
        }
        return [pressureTask, reapTask]
    }

    func instanceResources() async -> [VPInstanceResources] {
        guard let ledger = observer as? ProcessLedger else { return [] }
        let owners = ledger.activeOwners
        let groups = await processor.read { state in
            var groups = state.instances.mapValues { _ in (sessions: 0, roots: [ProcessStamp]()) }
            for id in state.liveSessions {
                if let instance = state.sessions[id]?.instanceID { groups[instance]?.sessions += 1 }
            }
            for (stamp, owner) in owners {
                // Pooled servers belong to the instance, dedicated processes to a session.
                let id = state.sessions[SessionID(owner)]?.instanceID ?? InstanceID(owner)
                groups[id]?.roots.append(stamp)
            }
            return groups
        }
        return groups.keys.sorted().compactMap { id in
            guard let group = groups[id] else { return nil }
            return VPInstanceResources.with { row in
                row.instanceID = id.rawValue
                row.liveSessions = UInt32(clamping: group.sessions)
                let roots = group.roots.filter(\.isAlive)
                row.processes = UInt32(clamping: roots.count)
                var total: UInt64 = 0
                for root in roots {
                    var usage = rusage_info_v2()
                    let result = withUnsafeMutablePointer(to: &usage) { pointer in
                        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                            proc_pid_rusage(root.pid, RUSAGE_INFO_V2, $0)
                        }
                    }
                    guard result == 0, root.isAlive else { return }
                    total += usage.ri_phys_footprint
                }
                row.footprintBytes = total
            }
        }
    }
}
