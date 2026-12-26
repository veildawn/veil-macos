#import "CVeilSimulator.h"
#import <CoreGraphics/CoreGraphics.h>
#import <IOSurface/IOSurface.h>
#import <IOSurface/IOSurfaceObjC.h>
#import <ImageIO/ImageIO.h>
#import <dlfcn.h>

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

// Copy while locked, then encode after unlocking so a slow PNG never holds
// up the simulated device's rendering thread.
static NSData *encodeScreen(IOSurfaceRef surface, size_t width, size_t height, uint32_t *seed, BOOL live) {
    size_t stride = IOSurfaceGetBytesPerRow(surface);
    if (stride < width * 4 || stride > 65536 || height * stride > IOSurfaceGetAllocSize(surface) ||
        IOSurfaceGetPixelFormat(surface) != 'BGRA' || IOSurfaceGetBytesPerElement(surface) != 4 ||
        IOSurfaceLock(surface, kIOSurfaceLockReadOnly, seed) != 0) return nil;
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
        live ? CFSTR("public.jpeg") : CFSTR("public.png"), 1, NULL);
    BOOL ok = NO;
    if (dest) {
        NSDictionary *options = live
            ? @{(__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @0.87}
            : @{(__bridge NSString *)kCGImagePropertyPNGDictionary:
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
    uint32_t _surfaceID, _seed, _orientation;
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

- (NSData *)captureAfter:(NSString *)imageID live:(BOOL)live {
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
        _imageID = nil;
    }
    IOSurfaceRef surface = (__bridge IOSurfaceRef)frame;
    uint32_t surfaceID = IOSurfaceGetID(surface), seed = IOSurfaceGetSeed(surface);
    if (seed && _surfaceID == surfaceID && _seed == seed && [_imageID isEqual:imageID]) return [NSData data];
    NSData *data = encodeScreen(surface, w, h, &seed, live);
    if (!data) return nil;
    if (!seed || _surfaceID != surfaceID || _seed != seed || !_imageID) _imageID = NSUUID.UUID.UUIDString;
    _surfaceID = surfaceID;
    _seed = seed;
    return data;
}
@end
