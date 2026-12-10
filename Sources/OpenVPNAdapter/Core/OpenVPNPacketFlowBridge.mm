#import "../include/OpenVPNPacketFlowBridge.h"

#include <sys/socket.h>
#include <arpa/inet.h>
#include <os/lock.h>

#import "../include/OpenVPNError.h"
#import "../include/OpenVPNPacket.h"
#import "../include/OpenVPNAdapter.h"
#import "../include/OpenVPNAdapterPacketFlow.h"
#import "../include/OpenVPNLogger.h"

@implementation OpenVPNPacketFlowBridge {
    // Guards the socket ivars and the read generation: OpenVPN resets the sockets on its own thread
    // while NEPacketTunnelFlow delivers packets on another.
    os_unfair_lock _socketsLock;
    NSUInteger _readGeneration;
}

@synthesize openVPNSocket = _openVPNSocket;
@synthesize packetFlowSocket = _packetFlowSocket;

- (instancetype)init {
    if (self = [super init]) {
        _socketsLock = OS_UNFAIR_LOCK_INIT;
    }
    return self;
}

- (CFSocketRef)openVPNSocket {
    os_unfair_lock_lock(&_socketsLock);
    CFSocketRef socket = _openVPNSocket;
    os_unfair_lock_unlock(&_socketsLock);
    return socket;
}

- (CFSocketRef)packetFlowSocket {
    os_unfair_lock_lock(&_socketsLock);
    CFSocketRef socket = _packetFlowSocket;
    os_unfair_lock_unlock(&_socketsLock);
    return socket;
}

#pragma mark - Sockets Configuration

static void SocketCallback(CFSocketRef socket, CFSocketCallBackType type, CFDataRef address, const void *data, void *obj) {
    if (type != kCFSocketDataCallBack) { return; }

    OpenVPNPacket *packet = [[OpenVPNPacket alloc] initWithVPNData:(__bridge NSData *)data];

    OpenVPNPacketFlowBridge *bridge = (__bridge OpenVPNPacketFlowBridge *)obj;
    [bridge writePackets:@[packet] toPacketFlow:bridge.packetFlow];
}

- (BOOL)configureSocketsWithError:(NSError * __autoreleasing *)error {
    int sockets[2];
    if (socketpair(PF_LOCAL, SOCK_DGRAM, IPPROTO_IP, sockets) == -1) {
        if (error) {
            NSDictionary *userInfo = @{
                NSLocalizedDescriptionKey: @"Failed to create a pair of connected sockets.",
                NSLocalizedFailureReasonErrorKey: [NSString stringWithUTF8String:strerror(errno)],
                OpenVPNAdapterErrorFatalKey: @(YES)
            };

            *error = [NSError errorWithDomain:OpenVPNAdapterErrorDomain
                                         code:OpenVPNAdapterErrorSocketSetupFailed
                                     userInfo:userInfo];
        }

        return NO;
    }

    CFSocketContext socketCtxt = {0, (__bridge void *)self, NULL, NULL, NULL};

    CFSocketRef packetFlowSocket = CFSocketCreateWithNative(kCFAllocatorDefault, sockets[0], kCFSocketDataCallBack,
                                                            SocketCallback, &socketCtxt);
    CFSocketRef openVPNSocket = CFSocketCreateWithNative(kCFAllocatorDefault, sockets[1], kCFSocketNoCallBack, NULL, NULL);

    os_unfair_lock_lock(&_socketsLock);
    _packetFlowSocket = packetFlowSocket;
    _openVPNSocket = openVPNSocket;
    os_unfair_lock_unlock(&_socketsLock);

    if (!(packetFlowSocket && openVPNSocket)) {
        if (error) {
            NSDictionary *userInfo = @{
                NSLocalizedDescriptionKey: @"Failed to create core foundation sockets from native sockets.",
                OpenVPNAdapterErrorFatalKey: @(YES)
            };

            *error = [NSError errorWithDomain:OpenVPNAdapterErrorDomain
                                         code:OpenVPNAdapterErrorSocketSetupFailed
                                     userInfo:userInfo];
        }

        return NO;
    }

    if (!([self configureOptionsForSocket:packetFlowSocket error:error] &&
          [self configureOptionsForSocket:openVPNSocket error:error])) { return NO; }

    CFRunLoopSourceRef packetFlowSocketSource = CFSocketCreateRunLoopSource(kCFAllocatorDefault, packetFlowSocket, 0);
    CFRunLoopAddSource(CFRunLoopGetMain(), packetFlowSocketSource, kCFRunLoopDefaultMode);
    CFRelease(packetFlowSocketSource);

    return YES;
}

- (BOOL)configureOptionsForSocket:(CFSocketRef)socket error:(NSError * __autoreleasing *)error {
    CFSocketNativeHandle socketHandle = CFSocketGetNative(socket);

    // Increase buffer size to 2MB to handle high packet load
    // Original OpenVPNAdapter uses 65536 (64KB) which can cause "No buffer space available" errors
    int buf_value = 2097152; // 2MB instead of 64KB
    socklen_t buf_len = sizeof(buf_value);

    if (setsockopt(socketHandle, SOL_SOCKET, SO_RCVBUF, &buf_value, buf_len) == -1) {
        if (error) {
            NSDictionary *userInfo = @{
                NSLocalizedDescriptionKey: @"Failed to setup buffer size for input.",
                NSLocalizedFailureReasonErrorKey: [NSString stringWithUTF8String:strerror(errno)],
                OpenVPNAdapterErrorFatalKey: @(YES)
            };

            *error = [NSError errorWithDomain:OpenVPNAdapterErrorDomain
                                         code:OpenVPNAdapterErrorSocketSetupFailed
                                     userInfo:userInfo];
        }

        return NO;
    }

    if (setsockopt(socketHandle, SOL_SOCKET, SO_SNDBUF, &buf_value, buf_len) == -1) {
        if (error) {
            NSDictionary *userInfo = @{
                NSLocalizedDescriptionKey: @"Failed to setup buffer size for output.",
                NSLocalizedFailureReasonErrorKey: [NSString stringWithUTF8String:strerror(errno)],
                OpenVPNAdapterErrorFatalKey: @(YES)
            };

            *error = [NSError errorWithDomain:OpenVPNAdapterErrorDomain
                                         code:OpenVPNAdapterErrorSocketSetupFailed
                                     userInfo:userInfo];
        }

        return NO;
    }

    return YES;
}

- (void)invalidateSocketsIfNeeded {
    os_unfair_lock_lock(&_socketsLock);
    CFSocketRef openVPNSocket = _openVPNSocket;
    CFSocketRef packetFlowSocket = _packetFlowSocket;
    _openVPNSocket = NULL;
    _packetFlowSocket = NULL;
    _readGeneration += 1;
    os_unfair_lock_unlock(&_socketsLock);

    // A writer may still hold its own retain on the packet flow socket; invalidating makes its next send fail safely.
    if (openVPNSocket) {
        CFSocketInvalidate(openVPNSocket);
        CFRelease(openVPNSocket);
    }

    if (packetFlowSocket) {
        CFSocketInvalidate(packetFlowSocket);
        CFRelease(packetFlowSocket);
    }
}

- (void)startReading {
    NSAssert(self.packetFlow != nil, @"packetFlow property shouldn't be nil, set it before start reading packets.");

    os_unfair_lock_lock(&_socketsLock);
    NSUInteger generation = _readGeneration;
    os_unfair_lock_unlock(&_socketsLock);

    __weak typeof(self) weakSelf = self;

    [self.packetFlow readPacketsWithCompletionHandler:^(NSArray<NSData *> *packets, NSArray<NSNumber *> *protocols) {
        __strong typeof(self) self = weakSelf;
        if (self == nil) { return; }

        [self writePackets:packets protocols:protocols];

        // A reset started a new read loop; this one ends here instead of running beside it.
        if ([self isReadGenerationCurrent:generation]) {
            [self startReading];
        }
    }];
}

- (BOOL)isReadGenerationCurrent:(NSUInteger)generation {
    os_unfair_lock_lock(&_socketsLock);
    BOOL isCurrent = generation == _readGeneration;
    os_unfair_lock_unlock(&_socketsLock);
    return isCurrent;
}

#pragma mark - TUN -> VPN

- (void)writePackets:(NSArray<NSData *> *)packets protocols:(NSArray<NSNumber *> *)protocols {
    os_unfair_lock_lock(&_socketsLock);
    CFSocketRef socket = _packetFlowSocket;
    if (socket) { CFRetain(socket); }
    os_unfair_lock_unlock(&_socketsLock);

    if (socket == NULL) { return; }

    [packets enumerateObjectsUsingBlock:^(NSData *data, NSUInteger idx, BOOL *stop) {
        if (!CFSocketIsValid(socket)) {
            *stop = YES;
            return;
        }

        NSNumber *protocolFamily = protocols[idx];
        OpenVPNPacket *packet = [[OpenVPNPacket alloc] initWithPacketFlowData:data protocolFamily:protocolFamily];

        CFSocketSendData(socket, NULL, (CFDataRef)packet.vpnData, 0.05);
    }];

    CFRelease(socket);
}

#pragma mark - VPN -> TUN

- (void)writePackets:(NSArray<OpenVPNPacket *> *)packets toPacketFlow:(id<OpenVPNAdapterPacketFlow>)packetFlow {
    NSAssert(packetFlow != nil, @"packetFlow shouldn't be nil, check provided parameter before start writing packets.");

    NSMutableArray<NSData *> *flowPackets = [[NSMutableArray alloc] init];
    NSMutableArray<NSNumber *> *protocols = [[NSMutableArray alloc] init];

    [packets enumerateObjectsUsingBlock:^(OpenVPNPacket * _Nonnull packet, NSUInteger idx, BOOL * _Nonnull stop) {
        [flowPackets addObject:packet.packetFlowData];
        [protocols addObject:packet.protocolFamily];
    }];

    [packetFlow writePackets:flowPackets withProtocols:protocols];
}

#pragma mark -

- (void)dealloc {
    [self invalidateSocketsIfNeeded];
}

@end