#import "BooxUSB.h"
#import <IOKit/IOCFPlugIn.h>
#import <IOKit/usb/IOUSBLib.h>

// Only switch the named physical BOOX device. After Android re-enumerates,
// require the same hub port and interface zero (never the ADB interface).
static int number(io_service_t service, NSString *key) {
    NSNumber *value = CFBridgingRelease(IORegistryEntryCreateCFProperty(
        service, (__bridge CFStringRef)key, NULL, 0));
    return value ? value.intValue : -1;
}

static void **openPlugin(uint32_t *location, BOOL accessory) {
    io_iterator_t iterator = 0;
    if (IOServiceGetMatchingServices(MACH_PORT_NULL,
        IOServiceMatching(accessory ? "IOUSBHostInterface" : "IOUSBHostDevice"),
        &iterator) != KERN_SUCCESS) return NULL;
    io_service_t service;
    void **result = NULL;
    while (!result && (service = IOIteratorNext(iterator))) {
        int product = number(service, @"idProduct");
        uint32_t port = number(service, @"locationID");
        BOOL match = number(service, @"idVendor") == 0x18d1 && port && port != UINT32_MAX;
        if (accessory) {
            match &= port == *location && (product == 0x2d00 || product == 0x2d01)
                && number(service, @"bInterfaceNumber") == 0;
        } else {
            NSString *vendor = CFBridgingRelease(IORegistryEntryCreateCFProperty(
                service, CFSTR("USB Vendor Name"), NULL, 0));
            match &= (product == 0x4ee1 || product == 0x4ee2) && [vendor isEqual:@"ONYX"];
        }
        if (match) {
            IOCFPlugInInterface **plugin = NULL;
            SInt32 score;
            CFUUIDRef type = accessory ? kIOUSBInterfaceUserClientTypeID : kIOUSBDeviceUserClientTypeID;
            if (IOCreatePlugInInterfaceForService(service, type, kIOCFPlugInInterfaceID,
                                                  &plugin, &score) == kIOReturnSuccess && plugin) {
                CFUUIDRef uuid = accessory ? kIOUSBInterfaceInterfaceID300 : kIOUSBDeviceInterfaceID320;
                (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(uuid), (LPVOID *)&result);
                (*plugin)->Release(plugin);
                if (result) *location = port;
            }
        }
        IOObjectRelease(service);
    }
    IOObjectRelease(iterator);
    return result;
}

@implementation BooxUSB {
    IOUSBInterfaceInterface300 **_interface;
    UInt32 _port;
    UInt8 _inPipe, _outPipe;
    BOOL _ready;
}

- (BOOL)requestAccessory {
    IOUSBDeviceInterface320 **device = (IOUSBDeviceInterface320 **)openPlugin(&_port, NO);
    if (!device) return NO;
    UInt16 version = 0;
    IOUSBDevRequestTO request = { .bmRequestType = 0xc0, .bRequest = 51, .wLength = 2,
        .pData = &version, .noDataTimeout = 1500, .completionTimeout = 2000 };
    BOOL ok = (*device)->DeviceRequestTO(device, &request) == 0 && request.wLenDone == 2 && version >= 1;
    const char *strings[] = {"MacExtend", "Ink Display", "USB display", "1.0"};
    request.bmRequestType = 0x40;
    request.bRequest = 52;
    for (UInt16 index = 0; ok && index < 4; ++index) {
        request.wIndex = index;
        request.pData = (void *)strings[index];
        request.wLength = (UInt16)strlen(strings[index]) + 1;
        ok = (*device)->DeviceRequestTO(device, &request) == 0;
    }
    if (ok) {
        request.bRequest = 53;
        request.wIndex = request.wLength = 0;
        request.pData = NULL;
        IOReturn r = (*device)->DeviceRequestTO(device, &request);
        ok = r == 0 || r == kIOReturnNoDevice;
    }
    (*device)->Release(device);
    return ok;
}

- (BOOL)openInterface {
    if (_interface) return YES;
    IOUSBInterfaceInterface300 **usb = (IOUSBInterfaceInterface300 **)openPlugin(&_port, YES);
    if (!usb) return NO;
    if ((*usb)->USBInterfaceOpen(usb) != 0) {
        (*usb)->Release(usb);
        return NO;
    }
    _interface = usb;
    UInt8 count = 0;
    (*usb)->GetNumEndpoints(usb, &count);
    for (int j = 1; j <= count; j++) {
        UInt8 dir, no, type, interval;
        UInt16 size;
        if (!(*usb)->GetPipeProperties(usb, j, &dir, &no, &type, &size, &interval) && type == kUSBBulk) {
            if (dir == kUSBIn) _inPipe = j;
            else _outPipe = j;
        }
    }
    if (_inPipe && _outPipe) return YES;
    [self close];
    return NO;
}

- (BOOL)readToken:(const char *)expected timeout:(UInt32)timeout {
    UInt8 bytes[512];
    UInt32 length = sizeof(bytes);
    return _interface && (*_interface)->ReadPipeTO(_interface, _inPipe, bytes, &length,
        timeout, timeout) == 0 && length == 4 && memcmp(bytes, expected, 4) == 0;
}

- (BOOL)receiveReady {
    _ready = [self readToken:"INK1" timeout:90000];
    return _ready;
}

- (BOOL)sendFrame:(NSData *)data {
    if (!_interface || data.length > 8 * 1024 * 1024) return NO;
    UInt32 length = CFSwapInt32HostToBig((UInt32)data.length);
    if ((*_interface)->WritePipeTO(_interface, _outPipe, &length, 4, 1500, 3000)) return NO;
    // Android's accessory driver queues 16 KiB reads. End the last transfer
    // with a short packet even when the payload is an exact USB packet multiple.
    NSUInteger offset = 0;
    while (offset < data.length) {
        UInt32 count = (UInt32)MIN(16384, data.length - offset);
        if (count == data.length - offset && count % 64 == 0) --count;
        if ((*_interface)->WritePipeTO(_interface, _outPipe, (UInt8 *)data.bytes + offset,
                                       count, 1500, 3000)) return NO;
        offset += count;
    }
    return [self readToken:"ACK1" timeout:5000];
}

- (void)close {
    if (!_interface) return;
    if (_ready) {
        UInt32 end = UINT32_MAX;
        (*_interface)->WritePipeTO(_interface, _outPipe, &end, 4, 300, 500);
        _ready = NO;
    }
    (*_interface)->USBInterfaceClose(_interface);
    (*_interface)->Release(_interface);
    _interface = NULL;
    _inPipe = _outPipe = 0;
}
- (void)dealloc { [self close]; }
@end
