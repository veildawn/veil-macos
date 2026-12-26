#import "CVeilSimulator.h"
#import <CoreGraphics/CoreGraphics.h>
#import <IOSurface/IOSurface.h>
#import <IOSurface/IOSurfaceObjC.h>
#import <ImageIO/ImageIO.h>
#import <dlfcn.h>
#import <QuartzCore/QuartzCore.h>

// Private selectors stay in this translation unit. No Xcode library is
// linked into Veil. The worker resolves them only for a live simulator.
@protocol VLDeviceService <NSObject>
+ (id)sharedServiceContextForDeveloperDir:(NSString *)directory error:(NSError **)error;
- (id)defaultDeviceSetWithError:(NSError **)error;
- (NSDictionary<NSUUID *, id> *)devicesByUDID;
@end

@protocol VLDevice <NSObject>
- (NSUInteger)state;
- (id)io;
- (NSArray *)ioPorts;
- (id)descriptor;
- (id)screenProperties;
- (NSUInteger)screenType;
- (uint32_t)uiOrientation;
- (IOSurface *)framebufferSurface;
- (void)registerScreenCallbacksWithUUID:(NSUUID *)token
                          callbackQueue:(dispatch_queue_t)queue
                          frameCallback:(void (^)(void))frame
                surfacesChangedCallback:(void (^)(id, id))surfaces
              propertiesChangedCallback:(void (^)(id))properties;
- (void)unregisterScreenCallbacksWithUUID:(NSUUID *)token;
@end

@protocol VLHIDClient <NSObject>
- (id)initWithDevice:(id)device error:(NSError **)error;
- (void)sendWithMessage:(void *)message freeWhenDone:(BOOL)release
        completionQueue:(dispatch_queue_t)queue completion:(void (^)(NSError *error))completion;
@end

// SimulatorKit owns the wire format. Use its message builders and pass the
// results straight back to the client, without depending on payload offsets.
typedef void *(*VLTouchBuilder)(CGPoint *, CGPoint *, uint32_t, NSUInteger, CGSize, uint32_t);
typedef void *(*VLKeyBuilder)(uint32_t, uint32_t);
typedef void *(*VLButtonBuilder)(uint32_t, uint32_t, uint32_t);

@interface VLSimulatorHID ()
- (instancetype)initWithDevice:(id)device kit:(void *)kit;
@end

@implementation VLSimulatorHID {
    id<VLHIDClient> _client;
    VLTouchBuilder _touch;
    VLKeyBuilder _key;
    VLButtonBuilder _button;
}

- (instancetype)initWithDevice:(id)device kit:(void *)kit {
    if (!(self = [super init]) || !kit) return nil;
    Class cls = NSClassFromString(@"SimulatorKit.SimDeviceLegacyHIDClient")
        ?: NSClassFromString(@"_TtC12SimulatorKit24SimDeviceLegacyHIDClient");
    if (![cls instancesRespondToSelector:@selector(initWithDevice:error:)] ||
        ![cls instancesRespondToSelector:@selector(sendWithMessage:freeWhenDone:completionQueue:completion:)]) return nil;
    _touch = dlsym(kit, "IndigoHIDMessageForMouseNSEvent");
    _key = dlsym(kit, "IndigoHIDMessageForKeyboardArbitrary");
    _button = dlsym(kit, "IndigoHIDMessageForButton");
    if (!_touch || !_key || !_button) return nil;
    _client = [(id<VLHIDClient>)[cls alloc] initWithDevice:device error:NULL];
    return _client ? self : nil;
}

- (BOOL)send:(void *)message {
    if (!message) return NO;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block BOOL sent = NO;
    [_client sendWithMessage:message freeWhenDone:YES completionQueue:dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0)
                  completion:^(NSError *error) {
        sent = error == nil;
        dispatch_semaphore_signal(done);
    }];
    return dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0 && sent;
}

- (BOOL)touchX:(double)x y:(double)y phase:(NSUInteger)phase {
    if (!(x >= 0 && x < 1 && y >= 0 && y < 1) || (phase != 1 && phase != 2 && phase != 6)) return NO;
    CGPoint point = CGPointMake(x, y);
    // Main digitizer, unit-sized display, ordinary (non-edge) contact.
    void *message = _touch(&point, NULL, 0x32, phase, CGSizeMake(1, 1), 0);
    // SimulatorKit coalesces close-together mouse-drag samples by returning
    // NULL. Do not end the contact early. Down and up must always be sent.
    if (!message && phase == 6) return YES;
    return [self send:message];
}

- (BOOL)key:(uint32_t)usage down:(BOOL)down {
    return [self send:_key(usage, down ? 1 : 2)];
}

- (BOOL)homeDown:(BOOL)down {
    return [self send:_button(0, down ? 1 : 2, 0x33)];
}
@end

static void *loadFramework(NSString *directory, NSString *name) {
    NSString *path = [directory stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.framework/%@", name, name]];
    return dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
}

// The worker owns the context. WindowServer reads the simulator IOSurface
// directly. Only a context id and the input geometry cross the worker pipe.
@protocol VLContext <NSObject>
+ (id)contextWithCGSConnection:(uint32_t)connection options:(NSDictionary *)options;
- (uint32_t)contextId;
- (void)setLayer:(CALayer *)layer;
@end

@protocol VLContentLayer <NSObject>
- (void)setContentsChanged;
@end

@interface VLPresenter : NSObject
- (uint32_t)present:(IOSurface *)surface screen:(id<VLDevice>)screen;
@end

@implementation VLPresenter {
    dispatch_queue_t _queue;
    dispatch_source_t _timer;
    dispatch_block_t _unsubscribe;
    id<VLContext> _context;
    CALayer<VLContentLayer> *_layer;
    uint32_t _seed, _surfaceID;
    NSTimeInterval _expires;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _queue = dispatch_queue_create("veil.simulator.display",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    return self;
}

- (void)stop {
    if (_unsubscribe) _unsubscribe();
    _unsubscribe = nil;
    if (_timer) dispatch_source_cancel(_timer);
    _timer = nil;
    _context = nil;
    _layer = nil;
}

- (void)dealloc {
    if (_unsubscribe) _unsubscribe();
    if (_timer) dispatch_source_cancel(_timer);
}

// Follow actual simulator presents, including high-refresh displays. The
// simulator may synchronously wait on its callback queue. Only signal here:
// reading the latest surface and submitting to CA happen on our own queue.
- (BOOL)observe:(id<VLDevice>)screen refresh:(dispatch_block_t)refresh {
    if (![screen respondsToSelector:@selector(registerScreenCallbacksWithUUID:callbackQueue:frameCallback:surfacesChangedCallback:propertiesChangedCallback:)] ||
        ![screen respondsToSelector:@selector(unregisterScreenCallbacksWithUUID:)]) return NO;
    NSUUID *token = NSUUID.UUID;
    dispatch_queue_t callbacks = dispatch_queue_create("veil.simulator.frames",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    dispatch_source_t pending = dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_OR, 0, 0, _queue);
    dispatch_source_set_event_handler(pending, refresh);
    dispatch_activate(pending);
    dispatch_block_t signal = ^{ dispatch_source_merge_data(pending, 1); };
    dispatch_block_t unsubscribe = ^{
        dispatch_source_cancel(pending);
        @try { [screen unregisterScreenCallbacksWithUUID:token]; }
        @catch (NSException *exception) { /* The device may already have shut down. */ }
    };
    @try {
        [screen registerScreenCallbacksWithUUID:token callbackQueue:callbacks frameCallback:signal
                       surfacesChangedCallback:^(id primary, id masked) { signal(); }
                     propertiesChangedCallback:^(id properties) { signal(); }];
    } @catch (NSException *exception) {
        unsubscribe();
        return NO;
    }
    _unsubscribe = unsubscribe;
    return YES;
}

- (void)publish:(IOSurface *)surface {
    IOSurfaceRef ref = (__bridge IOSurfaceRef)surface;
    uint32_t seed = IOSurfaceGetSeed(ref), sid = IOSurfaceGetID(ref);
    BOOL replaced = !_layer.contents || _surfaceID != sid;
    if (!replaced && seed && seed == _seed) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (replaced) _layer.contents = surface;
    else [_layer setContentsChanged];
    [CATransaction commit];
    [CATransaction flush];
    _surfaceID = sid;
    _seed = seed;
}

// A serial dispatch source coalesces missed ticks. Stop even if a client
// disappears without closing the stream or an agent keeps the worker alive.
- (uint32_t)present:(IOSurface *)surface screen:(id<VLDevice>)screen {
    __block uint32_t result = 0;
    dispatch_sync(_queue, ^{
        CGSize size = CGSizeMake(surface.width, surface.height);
        if (self->_context && !CGSizeEqualToSize(size, self->_layer.bounds.size)) [self stop];
        if (!self->_context) {
            Class<VLContext> cls = (Class)NSClassFromString(@"CAContext");
            uint32_t (*connection)(void) = dlsym(RTLD_DEFAULT, "CGSMainConnectionID");
            if (!connection || ![(Class)cls respondsToSelector:@selector(contextWithCGSConnection:options:)] ||
                ![CALayer instancesRespondToSelector:@selector(setContentsChanged)]) return;
            id<VLContext> context = [cls contextWithCGSConnection:connection() options:@{}];
            if (![context respondsToSelector:@selector(setLayer:)] ||
                ![context respondsToSelector:@selector(contextId)] || !context.contextId) return;
            self->_context = context;
            self->_layer = (CALayer<VLContentLayer> *)[CALayer layer];
            self->_layer.frame = (CGRect){CGPointZero, size};
            [context setLayer:self->_layer];
            // After the first frame only the display queue publishes. A lease refresh
            // must not replace a newer surface with one fetched before dispatch.
            [self publish:surface];
            __weak VLPresenter *weak = self;
            dispatch_block_t refresh = ^{
                @autoreleasepool {
                    VLPresenter *owner = weak;
                    if (!owner) return;
                    if (NSProcessInfo.processInfo.systemUptime >= owner->_expires) {
                        [owner stop];
                        return;
                    }
                    IOSurface *latest = screen.framebufferSurface;
                    if (latest && latest.width == size.width && latest.height == size.height) [owner publish:latest];
                }
            };
            // Watch for expiry and missed notifications. Only displays without
            // present callbacks need high-frequency sampling.
            BOOL observing = [self observe:screen refresh:refresh];
            uint64_t period = observing ? NSEC_PER_SEC / 4 : NSEC_PER_SEC / 120;
            uint64_t leeway = observing ? NSEC_PER_MSEC * 10 : NSEC_PER_USEC * 250;
            self->_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self->_queue);
            dispatch_source_set_timer(self->_timer, dispatch_time(DISPATCH_TIME_NOW, period), period, leeway);
            dispatch_source_set_event_handler(self->_timer, refresh);
            dispatch_resume(self->_timer);
        }
        self->_expires = NSProcessInfo.processInfo.systemUptime + 1;
        result = self->_context.contextId;
    });
    return result;
}
@end

// Copy while locked, then encode after unlocking so a slow PNG never holds
// up the simulated device's rendering thread.
static NSData *encodeScreen(IOSurfaceRef surface, size_t width, size_t height) {
    size_t stride = IOSurfaceGetBytesPerRow(surface);
    if (stride < width * 4 || stride > 65536 || height * stride > IOSurfaceGetAllocSize(surface) ||
        IOSurfaceGetPixelFormat(surface) != 'BGRA' || IOSurfaceGetBytesPerElement(surface) != 4 ||
        IOSurfaceLock(surface, kIOSurfaceLockReadOnly, NULL) != 0) return nil;
    const void *bytes = IOSurfaceGetBaseAddress(surface);
    NSData *copy = bytes ? [NSData dataWithBytes:bytes length:stride * height] : nil;
    IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, NULL);
    if (!copy) return nil;

    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)copy);
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3);
    CGImageRef image = CGImageCreate(width, height, 8, 32, stride, space,
        kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst, provider, NULL, NO, kCGRenderingIntentDefault);
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(space);
    if (!image) return nil;
    NSMutableData *encoded = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)encoded,
        CFSTR("public.png"), 1, NULL);
    BOOL ok = NO;
    if (dest) {
        NSDictionary *options = @{(__bridge NSString *)kCGImagePropertyPNGDictionary:
            @{(__bridge NSString *)kCGImagePropertyPNGCompressionFilter: @(IMAGEIO_PNG_FILTER_SUB)}};
        CGImageDestinationAddImage(dest, image, (__bridge CFDictionaryRef)options);
        ok = CGImageDestinationFinalize(dest);
        CFRelease(dest);
    }
    CGImageRelease(image);
    return ok ? encoded : nil;
}

@implementation VLSimulatorDisplay {
    id<VLDevice> _device;
    id<VLDevice> _screen;
    uint32_t _orientation;
    VLPresenter *_presenter;
}

- (instancetype)initWithDeveloperDirectory:(NSString *)directory udid:(NSUUID *)udid {
    if (!(self = [super init]) || !directory.isAbsolutePath || ![directory.lastPathComponent isEqual:@"Developer"]) return nil;
    NSString *libraries = [directory stringByAppendingPathComponent:@"Library/PrivateFrameworks"];
    NSString *shared = [directory.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"SharedFrameworks"];
    if (!loadFramework(@"/Library/Developer/PrivateFrameworks", @"CoreSimulator") &&
        !loadFramework(libraries, @"CoreSimulator")) return nil;
    Class<VLDeviceService> service = (Class)NSClassFromString(@"SimServiceContext");
    if (![(Class)service respondsToSelector:@selector(sharedServiceContextForDeveloperDir:error:)]) return nil;
    id<VLDeviceService> context = [service sharedServiceContextForDeveloperDir:directory error:NULL];
    if (![context respondsToSelector:@selector(defaultDeviceSetWithError:)]) return nil;
    id<VLDeviceService> set = [context defaultDeviceSetWithError:NULL];
    if (![set respondsToSelector:@selector(devicesByUDID)]) return nil;
    _device = set.devicesByUDID[udid];
    if (![_device respondsToSelector:@selector(state)] || _device.state != 3 ||
        ![_device respondsToSelector:@selector(io)]) return nil;
    id<VLDevice> io = _device.io;
    if (![io respondsToSelector:@selector(ioPorts)]) return nil;
    for (id<VLDevice> port in io.ioPorts) {
        if (![port respondsToSelector:@selector(descriptor)]) continue;
        id<VLDevice> screen = port.descriptor;
        if (![screen respondsToSelector:@selector(framebufferSurface)] ||
            ![screen respondsToSelector:@selector(screenProperties)]) continue;
        id<VLDevice> properties = screen.screenProperties;
        // Exclude CarPlay, TV-out and wireless displays, even if connected.
        if ([properties respondsToSelector:@selector(uiOrientation)] &&
            [properties respondsToSelector:@selector(screenType)] && properties.screenType == 0) {
            _screen = screen;
            break;
        }
    }
    if (!_screen) return nil;
    void *kit = loadFramework(shared, @"SimulatorKit") ?: loadFramework(libraries, @"SimulatorKit");
    _input = [[VLSimulatorHID alloc] initWithDevice:_device kit:kit];
    return self;
}

- (BOOL)isCurrentDisplay:(NSString *)displayID {
    if (!_input || _device.state != 3 || ![_displayID isEqual:displayID]) return NO;
    id<VLDevice> properties = _screen.screenProperties;
    IOSurface *frame = _screen.framebufferSurface;
    return properties && properties.uiOrientation == _orientation && frame &&
        frame.width == _width && frame.height == _height;
}

- (NSData *)captureWithLayer:(BOOL)layer {
    if (_device.state != 3) return nil;
    IOSurface *frame = _screen.framebufferSurface;
    id<VLDevice> properties = _screen.screenProperties;
    if (!frame || !properties) return nil;
    size_t w = frame.width, h = frame.height;
    if (!w || !h || w > 8192 || h > 8192 || w * h > 24000000) return nil;
    uint32_t orientation = properties.uiOrientation;
    if (_width != w || _height != h || _orientation != orientation) {
        _width = (uint32_t)w;
        _height = (uint32_t)h;
        _orientation = orientation;
        _displayID = NSUUID.UUID.UUIDString;
    }
    _contextID = 0;
    if (layer) {
        if (!_presenter) _presenter = [VLPresenter new];
        _contextID = [_presenter present:frame screen:_screen];
        if (_contextID) return [NSData data];
    }
    return encodeScreen((__bridge IOSurfaceRef)frame, w, h);
}
@end
