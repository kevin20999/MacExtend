#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
// All operations, including release, run on the same serial USB queue.
@interface BooxUSB : NSObject
- (BOOL)requestAccessory;
- (BOOL)openInterface;
- (BOOL)receiveReady;
- (BOOL)sendFrame:(NSData *)data;
- (void)close;
@end
NS_ASSUME_NONNULL_END
