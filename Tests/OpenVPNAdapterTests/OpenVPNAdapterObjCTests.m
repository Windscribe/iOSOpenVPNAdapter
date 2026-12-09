#import <XCTest/XCTest.h>
#include <sys/socket.h>
#import "../../Sources/OpenVPNAdapter/include/OpenVPNAdapter.h"
#import "../../Sources/OpenVPNAdapter/include/OpenVPNConfiguration.h"
#import "../../Sources/OpenVPNAdapter/include/OpenVPNCredentials.h"
#import "../../Sources/OpenVPNAdapter/include/OpenVPNLogger.h"
#import "../../Sources/OpenVPNAdapter/include/OpenVPNNetworkSettingsBuilder.h"
#import "../../Sources/OpenVPNAdapter/include/OpenVPNPacketFlowBridge.h"
#import "../../Sources/OpenVPNAdapter/include/OpenVPNAdapterPacketFlow.h"

// Hands out reads only when the test completes them, so it controls when the bridge's read handlers run.
@interface TestPacketFlow : NSObject <OpenVPNAdapterPacketFlow>
@property (nonatomic, readonly) NSUInteger readCount;
- (void)completePendingReadWithPackets:(NSArray<NSData *> *)packets protocols:(NSArray<NSNumber *> *)protocols;
@end

@implementation TestPacketFlow {
    NSMutableArray *_pendingReads;
    NSLock *_lock;
}

- (instancetype)init {
    if (self = [super init]) {
        _pendingReads = [NSMutableArray array];
        _lock = [[NSLock alloc] init];
    }
    return self;
}

- (void)readPacketsWithCompletionHandler:(void (^)(NSArray<NSData *> *, NSArray<NSNumber *> *))completionHandler {
    [_lock lock];
    _readCount += 1;
    [_pendingReads addObject:[completionHandler copy]];
    [_lock unlock];
}

- (BOOL)writePackets:(NSArray<NSData *> *)packets withProtocols:(NSArray<NSNumber *> *)protocols {
    return YES;
}

- (void)completePendingReadWithPackets:(NSArray<NSData *> *)packets protocols:(NSArray<NSNumber *> *)protocols {
    [_lock lock];
    void (^handler)(NSArray<NSData *> *, NSArray<NSNumber *> *) = _pendingReads.firstObject;
    if (handler) { [_pendingReads removeObjectAtIndex:0]; }
    [_lock unlock];
    if (handler) { handler(packets, protocols); }
}

@end

@interface OpenVPNAdapterObjCTests : XCTestCase
@end

@implementation OpenVPNAdapterObjCTests

- (void)testAdapterInitialization {
    OpenVPNAdapter *adapter = [[OpenVPNAdapter alloc] init];
    XCTAssertNotNil(adapter);
}

- (void)testStaticMethods {
    NSString *copyright = [OpenVPNAdapter copyright];
    XCTAssertNotNil(copyright);
    XCTAssertTrue(copyright.length > 0);

    NSString *platform = [OpenVPNAdapter platform];
    XCTAssertNotNil(platform);
    XCTAssertTrue(platform.length > 0);
}

- (void)testConfigurationCreation {
    OpenVPNConfiguration *config = [[OpenVPNConfiguration alloc] init];
    XCTAssertNotNil(config);

    NSString *testConfigString = @"client\ndev tun\nproto udp\nremote test.example.com 1194\n";
    config.fileContent = [testConfigString dataUsingEncoding:NSUTF8StringEncoding];
    XCTAssertNotNil(config.fileContent);
}

- (void)testCredentialsCreation {
    OpenVPNCredentials *credentials = [[OpenVPNCredentials alloc] init];
    credentials.username = @"testuser";
    credentials.password = @"testpass";

    XCTAssertEqualObjects(credentials.username, @"testuser");
    XCTAssertEqualObjects(credentials.password, @"testpass");
}

- (void)testLoggerSingleton {
    OpenVPNLogger *logger = [OpenVPNLogger sharedLogger];
    XCTAssertNotNil(logger);

    logger.minimumLevel = OpenVPNLogLevelDebug;
    XCTAssertEqual(logger.minimumLevel, OpenVPNLogLevelDebug);
}

- (void)testPacketFlowBridge {
    OpenVPNPacketFlowBridge *bridge = [[OpenVPNPacketFlowBridge alloc] init];
    XCTAssertNotNil(bridge);
}

- (void)testNetworkSettingsBuilder {
    OpenVPNNetworkSettingsBuilder *builder = [[OpenVPNNetworkSettingsBuilder alloc] init];
    XCTAssertNotNil(builder);

    [builder.dnsServers addObject:@"8.8.8.8"];
    XCTAssertEqual(builder.dnsServers.count, 1);
    XCTAssertEqualObjects(builder.dnsServers[0], @"8.8.8.8");
}

- (void)testResetEndsTheStaleReadLoop {
    TestPacketFlow *flow = [[TestPacketFlow alloc] init];
    OpenVPNPacketFlowBridge *bridge = [[OpenVPNPacketFlowBridge alloc] init];
    bridge.packetFlow = flow;

    XCTAssertTrue([bridge configureSocketsWithError:nil]);
    [bridge startReading];
    [bridge invalidateSocketsIfNeeded];
    XCTAssertTrue([bridge configureSocketsWithError:nil]);
    [bridge startReading];
    XCTAssertEqual(flow.readCount, 2);

    // The read from before the reset completes: it must not start a second loop next to the new one.
    [flow completePendingReadWithPackets:@[] protocols:@[]];
    XCTAssertEqual(flow.readCount, 2);

    // The current loop keeps reading.
    [flow completePendingReadWithPackets:@[] protocols:@[]];
    XCTAssertEqual(flow.readCount, 3);

    [bridge invalidateSocketsIfNeeded];
}

- (void)testSendingWhileTheSocketsResetDoesNotCrash {
    TestPacketFlow *flow = [[TestPacketFlow alloc] init];
    OpenVPNPacketFlowBridge *bridge = [[OpenVPNPacketFlowBridge alloc] init];
    bridge.packetFlow = flow;
    XCTAssertTrue([bridge configureSocketsWithError:nil]);
    [bridge startReading];

    uint8_t header[20] = {0x45};
    NSData *packet = [NSData dataWithBytes:header length:sizeof(header)];
    NSArray<NSData *> *packets = @[packet, packet, packet, packet];
    NSArray<NSNumber *> *protocols = @[@(AF_INET), @(AF_INET), @(AF_INET), @(AF_INET)];

    // Packets keep arriving on another thread while OpenVPN resets the sockets, as in a reconnect.
    dispatch_group_t group = dispatch_group_create();
    dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (int read = 0; read < 20000; read++) {
            [flow completePendingReadWithPackets:packets protocols:protocols];
        }
    });

    for (int round = 0; round < 2000; round++) {
        [bridge invalidateSocketsIfNeeded];
        XCTAssertTrue([bridge configureSocketsWithError:nil]);
        [bridge startReading];
    }
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    [bridge invalidateSocketsIfNeeded];
}

@end
