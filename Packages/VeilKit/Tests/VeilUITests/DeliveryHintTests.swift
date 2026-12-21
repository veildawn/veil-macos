import Testing
import VeilProtocol
@testable import VeilUI

@Suite struct DeliveryHintTests {
    @Test func guidanceReflectsTheAdvertisedTransport() {
        let photo = ["image/png"]
        #expect(DeliveryHint.attachment(media: .reference, types: [], steering: true) == nil)
        #expect(DeliveryHint.attachment(media: .reference, types: photo, steering: false) == nil)
        #expect(DeliveryHint.attachment(media: .reference, types: photo, steering: true) == .file)
        #expect(DeliveryHint.attachment(media: .image, types: photo, steering: true) == nil)
        #expect(DeliveryHint.attachment(media: .conditionalImage, types: photo, steering: true) == .image)
        #expect(DeliveryHint.attachment(media: .image, types: photo + ["text/plain"], steering: true) == .file)
    }

    @Test(arguments: [false, true])
    func videoIsExplainedForBothDeliveryModes(steering: Bool) {
        let types = ["image/jpeg", "video/quicktime"]
        #expect(DeliveryHint.attachment(media: .sampledVideo, types: types, steering: steering) == .samples)
        #expect(DeliveryHint.attachment(media: .video, types: types, steering: steering) == .video)
        #expect(DeliveryHint.attachment(media: .image, types: types, steering: steering) == .file)
    }
}
