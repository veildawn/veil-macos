import Foundation
import VeilEngine
import VeilProtocol

/// Only registered in the same-user local Gateway. Remote VP does not use
/// this router and has its own fixed, narrow operation switch.
enum MobileRemoteRoutes {
    static func register(_ routes: inout HostRouter.Builder) {
        routes.on(.mobileRemoteStatus) { host, _, _ in
            let status = try await host.mobileAccess.snapshot()
            return VPMobileRemoteStatusResponse.with {
                $0.sidecarAvailable = status.available
                $0.running = status.running
                $0.relayURL = status.relayURL ?? ""
                $0.relayManaged = status.relayManaged
                $0.enrollmentPending = status.enrollmentPending
                $0.relayConnection = status.relayConnection
                $0.relayRegistered = status.relayRegistered
                $0.devices = status.devices.map(wire)
                if let pending = status.pending {
                    $0.pending = .with {
                        $0.approvalID = pending.id.uuidString
                        $0.device = wire(pending.device)
                    }
                }
            }
        }
        routes.on(.mobileRemoteConfigure) { host, request, _ in
            try await host.mobileAccess.configureRelay(host: host, address: request.relayURL, code: request.enrollmentCode)
            return VPEmpty()
        }
        routes.on(.mobileRemoteBegin) { host, request, _ in
            let grant = MobilePairingWire.Grant(threadID: request.threadID, canSend: request.allowSending, allowCreation: request.allowSending)
            guard grant.isValid else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "thread_id"])
            }
            let code = try await host.mobileAccess.begin(host: host, grant: grant)
            return VPMobileRemoteBeginResponse.with { $0.invite = code }
        }
        routes.on(.mobileRemoteDecide) { host, request, _ in
            guard let id = UUID(uuidString: request.approvalID) else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "approval_id"])
            }
            try await host.mobileAccess.approve(id, allow: request.allow)
            return VPEmpty()
        }
        routes.on(.mobileRemoteSetAccess) { host, request, _ in
            guard MobilePairingWire.endpointID(request.endpointID) else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "endpoint_id"])
            }
            do {
                try await host.mobileAccess.setAccess(request.access, for: request.endpointID,
                                                      details: request.hasAllowDetails ? request.allowDetails : nil,
                                                      media: request.hasAllowMedia ? request.allowMedia : nil)
            } catch MobilePairingWire.Failure.unauthorized {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "access"])
            }
            return VPEmpty()
        }
        routes.on(.mobileRemoteRevoke) { host, request, _ in
            guard MobilePairingWire.endpointID(request.endpointID) else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "endpoint_id"])
            }
            try await host.mobileAccess.revoke(request.endpointID)
            return VPEmpty()
        }
        routes.on(.mobileRemoteStop) { host, _, _ in
            await host.mobileAccess.stop()
            return VPEmpty()
        }
    }

    private static func wire(_ device: MobilePairingState.Device) -> VPMobileRemoteDevice {
        VPMobileRemoteDevice.with {
            $0.endpointID = device.endpointID
            $0.deviceName = device.name
            $0.threadID = device.grant.threadID
            $0.canSend = device.grant.canSend
            $0.canCreate = device.grant.canCreate
            $0.canManage = device.grant.canManage
            $0.canViewDetails = device.grant.canViewDetails
            $0.canViewMedia = device.grant.canViewMedia
        }
    }
}
