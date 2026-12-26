#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Used on a single input queue. It never reads or changes the capture state.
NS_SWIFT_SENDABLE
@interface VLSimulatorHID : NSObject
- (instancetype)init NS_UNAVAILABLE;
- (BOOL)touchX:(double)x y:(double)y phase:(NSUInteger)phase NS_SWIFT_NAME(touch(x:y:phase:));
- (BOOL)key:(uint32_t)usage down:(BOOL)down;
- (BOOL)homeDown:(BOOL)down;
@end

/// One booted simulator, main display only. Accessed by the worker's reader.
@interface VLSimulatorDisplay : NSObject
- (instancetype)init NS_UNAVAILABLE;
- (nullable instancetype)initWithDeveloperDirectory:(NSString *)directory udid:(NSUUID *)udid;
@property(nonatomic, readonly, nullable) VLSimulatorHID *input;
@property(nonatomic, readonly) NSString *displayID;
@property(nonatomic, readonly) uint32_t contextID;
@property(nonatomic, readonly) uint32_t width;
@property(nonatomic, readonly) uint32_t height;
- (nullable NSData *)captureWithLayer:(BOOL)layer NS_SWIFT_NAME(capture(layer:));
- (BOOL)isCurrentDisplay:(NSString *)displayID;
@end

NS_ASSUME_NONNULL_END
