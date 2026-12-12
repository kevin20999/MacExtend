#import "VirtualDisplay.h"
#import <dlfcn.h>
#import <IOKit/graphics/IOGraphicsTypes.h>

// CoreGraphics provides these Objective-C classes at runtime. Keep the private
// entry points in this file so their absence can be reported by the host.
@interface CGVirtualDisplayDescriptor : NSObject
@property(nonatomic, copy) NSString *name;
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic) CGPoint redPrimary;
@property(nonatomic) CGPoint greenPrimary;
@property(nonatomic) CGPoint bluePrimary;
@property(nonatomic) CGPoint whitePoint;
@property(nonatomic) CGSize sizeInMillimeters;
@property(nonatomic) unsigned int maxPixelsWide;
@property(nonatomic) unsigned int maxPixelsHigh;
@property(nonatomic) unsigned int vendorID;
@property(nonatomic) unsigned int productID;
@property(nonatomic) unsigned int serialNum;
@property(nonatomic) unsigned int serialNumber;
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width
                       height:(unsigned int)height
                  refreshRate:(double)rate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property(nonatomic) unsigned int hiDPI;
@property(nonatomic, copy) NSArray<CGVirtualDisplayMode *> *modes;
@end

@interface CGVirtualDisplay : NSObject
@property(nonatomic, readonly) CGDirectDisplayID displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

NSObject *CreateExtensionDisplay(
    unsigned int width,
    unsigned int height,
    BOOL highDPI,
    CGDirectDisplayID *displayID
) {
    *displayID = kCGNullDirectDisplay;
    Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class displayClass = NSClassFromString(@"CGVirtualDisplay");
    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    if (!descriptorClass || !displayClass || !settingsClass || !modeClass) {
        return nil;
    }

    CGVirtualDisplayDescriptor *descriptor = [[descriptorClass alloc] init];
    descriptor.name = @"Mac 扩展屏";
    descriptor.queue = dispatch_get_main_queue();
    descriptor.redPrimary = CGPointMake(0.64, 0.33);
    descriptor.greenPrimary = CGPointMake(0.30, 0.60);
    descriptor.bluePrimary = CGPointMake(0.15, 0.06);
    descriptor.whitePoint = CGPointMake(0.3127, 0.3290);
    double pixelsPerInch = highDPI ? 220.0 : 110.0;
    descriptor.sizeInMillimeters = CGSizeMake(width * 25.4 / pixelsPerInch, height * 25.4 / pixelsPerInch);
    descriptor.maxPixelsWide = width;
    descriptor.maxPixelsHigh = height;
    descriptor.vendorID = 0x1B7C;
    // WindowServer persists the selected mode against the display identity.
    descriptor.productID = highDPI ? 2 : 1;
    unsigned int serialNumber = 1001;
#if defined(MAC_EXTEND_CHECK)
    serialNumber = 1009;
#endif
    if (highDPI) ++serialNumber;
    if ([descriptor respondsToSelector:@selector(setSerialNum:)]) {
        descriptor.serialNum = serialNumber;
    }
    if ([descriptor respondsToSelector:@selector(setSerialNumber:)]) {
        descriptor.serialNumber = serialNumber;
    }

    CGVirtualDisplay *display = [[displayClass alloc] initWithDescriptor:descriptor];
    CGVirtualDisplaySettings *settings = [[settingsClass alloc] init];
    settings.hiDPI = highDPI;
    unsigned int scale = highDPI ? 2 : 1;
    CGVirtualDisplayMode *mode = [[modeClass alloc] initWithWidth:width / scale
                                                         height:height / scale
                                                    refreshRate:60.0];
    if (!display || !settings || !mode) {
        return nil;
    }
    settings.modes = @[mode];
    if (![display applySettings:settings]) {
        return nil;
    }
    *displayID = display.displayID;
    return *displayID == kCGNullDirectDisplay ? nil : display;
}

CGSize ExtensionNativePixelSize(CGDirectDisplayID displayID) {
    CGSize size = CGSizeZero;
    CFArrayRef modes = CGDisplayCopyAllDisplayModes(displayID, NULL);
    for (CFIndex index = 0; modes && index < CFArrayGetCount(modes); ++index) {
        CGDisplayModeRef mode = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, index);
        if ((CGDisplayModeGetIOFlags(mode) & kDisplayModeNativeFlag) != 0) {
            size = CGSizeMake(CGDisplayModeGetPixelWidth(mode), CGDisplayModeGetPixelHeight(mode));
            break;
        }
    }
    if (modes) CFRelease(modes);
    if (!CGSizeEqualToSize(size, CGSizeZero)) return size;

    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(displayID);
    if (!mode) return size;
    size = CGSizeMake(CGDisplayModeGetPixelWidth(mode), CGDisplayModeGetPixelHeight(mode));
    CFRelease(mode);
    return size;
}

@interface NSObject (DisplayColorReadOnly)
- (id)copyPropertyForKey:(NSString *)key andDisplay:(NSUInteger)display;
@end

CGPoint ExtensionDisplayWhitePoint(CGDirectDisplayID displayID) {
    static id client;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY)) {
            client = [NSClassFromString(@"BrightnessSystemClient") new];
        }
    });
    if (![client respondsToSelector:@selector(copyPropertyForKey:andDisplay:)]) return CGPointZero;
    id ramp = [client copyPropertyForKey:@"ColorRamp" andDisplay:displayID];
    if (![ramp isKindOfClass:[NSDictionary class]]) return CGPointZero;
    id target = ramp[@"ColorRampWhitePointTarget"];
    if (![target isKindOfClass:[NSArray class]] || [target count] != 2) return CGPointZero;
    id x = target[0], y = target[1];
    if (![x isKindOfClass:[NSNumber class]] || ![y isKindOfClass:[NSNumber class]]) return CGPointZero;
    return CGPointMake([x doubleValue], [y doubleValue]);
}
