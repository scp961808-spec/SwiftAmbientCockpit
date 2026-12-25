#import <Foundation/Foundation.h>
#include <stdint.h>

NS_ASSUME_NONNULL_BEGIN

@protocol BTstackBridgeDelegate <NSObject>
- (void)btstackDidOpenChannel:(uint16_t)rfcommCID mtu:(uint16_t)mtu
    NS_SWIFT_NAME(btstackDidOpenChannel(_:mtu:));
- (void)btstackDidReceiveData:(NSData *)data
    NS_SWIFT_NAME(btstackDidReceive(_:));
- (void)btstackDidDisconnectWithReason:(NSString *)reason
    NS_SWIFT_NAME(btstackDidDisconnect(withReason:));
- (void)btstackDidLog:(NSString *)message
    NS_SWIFT_NAME(btstackDidLog(_:));
@end

@interface BTstackBridge : NSObject

@property (nonatomic, weak, nullable) id<BTstackBridgeDelegate> delegate;
@property (nonatomic, readonly) BOOL isChannelOpen;

+ (BOOL)isBTstackInstalled;

- (void)connectToMAC:(NSString *)mac
             channel:(uint8_t)channel
                 pin:(NSString *)pin
              useTcp:(BOOL)useTcp
                host:(NSString *)host
                port:(uint16_t)port
    NS_SWIFT_NAME(connect(toMAC:channel:pin:useTcp:host:port:));

- (BOOL)sendData:(NSData *)data NS_SWIFT_NAME(send(_:));
- (void)disconnect;

@end

NS_ASSUME_NONNULL_END
