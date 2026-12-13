#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

NSObject * _Nullable CreateExtensionDisplay(
    unsigned int width,
    unsigned int height,
    BOOL highDPI,
    BOOL ink,
    BOOL pad,
    CGDirectDisplayID *displayID
) NS_RETURNS_RETAINED;

CGSize ExtensionNativePixelSize(CGDirectDisplayID displayID);

CGPoint ExtensionDisplayWhitePoint(CGDirectDisplayID displayID);

NS_ASSUME_NONNULL_END
