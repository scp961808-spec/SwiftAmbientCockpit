#import "BTstackBridge.h"
#import "BTstackWireProtocol.h"

#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

static void *const kBTstackQueueKey = (void *)&kBTstackQueueKey;
static const int kBTstackConnectTimeoutMs = 3000;
static const int kBTstackConnectPollSliceMs = 150;
static const int kBTstackWriteTimeoutMs = 100;
static const uint16_t kBTstackDefaultMTU = 512;
static const uint16_t kBTstackMaxChunkBytes = 1024;

@interface BTstackBridge () {
    dispatch_queue_t _queue;
    dispatch_source_t _readSource;
    NSLock *_stateLock;
    NSLock *_txLock;

    int _fd;
    uint16_t _rfcommCID;
    uint16_t _rfcommMTU;
    uint16_t _aclHandle;
    BOOL _rfcommRequested;
    BOOL _channelOpen;
    uint64_t _generation;
    uint64_t _activeNotifiedGen;

    uint8_t _targetAddrBE[6];
    uint8_t _targetChannel;
    NSString *_targetPin;
    NSMutableData *_rxBuffer;
}
@end

@implementation BTstackBridge

- (instancetype)init {
    self = [super init];
    if (self) {
        _queue = dispatch_queue_create("com.swiftambient.btstack", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(_queue, kBTstackQueueKey, kBTstackQueueKey, NULL);
        _stateLock = [[NSLock alloc] init];
        _txLock = [[NSLock alloc] init];
        _fd = -1;
        _rfcommCID = 0;
        _rfcommMTU = kBTstackDefaultMTU;
        _aclHandle = 0xFFFFu;
        _rfcommRequested = NO;
        _channelOpen = NO;
        _generation = 0;
        _activeNotifiedGen = 0;
        _targetChannel = 1;
        _targetPin = @"1234";
        _rxBuffer = [[NSMutableData alloc] initWithCapacity:1024];
    }
    return self;
}

- (void)dealloc {
    dispatch_source_t src = _readSource;
    _readSource = nil;
    if (src != nil) {
        dispatch_source_cancel(src);
    } else if (_fd >= 0) {
        close(_fd);
        _fd = -1;
    }
}

- (BOOL)isChannelOpen {
    [_stateLock lock];
    BOOL open = _channelOpen;
    [_stateLock unlock];
    return open;
}

- (void)setChannelOpenValue:(BOOL)open {
    [_stateLock lock];
    _channelOpen = open;
    [_stateLock unlock];
}

- (uint64_t)currentGeneration {
    [_stateLock lock];
    uint64_t gen = _generation;
    [_stateLock unlock];
    return gen;
}

- (uint64_t)advanceGeneration {
    [_stateLock lock];
    _generation += 1;
    uint64_t gen = _generation;
    _channelOpen = NO;
    [_stateLock unlock];
    return gen;
}

+ (BOOL)isBTstackInstalled {
    if (access(BTSTACK_UNIX_PATH_ROOTFUL, F_OK) == 0 ||
        access(BTSTACK_UNIX_PATH_ROOTLESS, F_OK) == 0) {
        return YES;
    }

    const char *dylibCandidates[] = {
        "/usr/lib/libBTstack.dylib",
        "/var/jb/usr/lib/libBTstack.dylib",
        "/Library/BTstack/libBTstack.dylib"
    };
    const size_t count = sizeof(dylibCandidates) / sizeof(dylibCandidates[0]);
    for (size_t i = 0; i < count; ++i) {
        const char *path = dylibCandidates[i];
        if (access(path, R_OK) == 0) {
            void *handle = dlopen(path, RTLD_LAZY | RTLD_LOCAL);
            if (handle != NULL) {
                dlclose(handle);
                return YES;
            }
        }
    }
    return NO;
}

- (void)emitLog:(NSString *)message {
    id<BTstackBridgeDelegate> delegate = self.delegate;
    if (delegate != nil) {
        [delegate btstackDidLog:message];
    }
}

- (void)emitDisconnectReason:(NSString *)reason forGeneration:(uint64_t)gen {
    BOOL shouldNotify = NO;
    [_stateLock lock];
    if (_activeNotifiedGen != gen) {
        _activeNotifiedGen = gen;
        shouldNotify = YES;
    }
    _channelOpen = NO;
    [_stateLock unlock];

    if (shouldNotify) {
        id<BTstackBridgeDelegate> delegate = self.delegate;
        if (delegate != nil) {
            [delegate btstackDidDisconnectWithReason:reason];
        }
    }
}

- (void)configureSocketOptions:(int)fd {
#ifdef SO_NOSIGPIPE
    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#else
    (void)fd;
#endif
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) {
        (void)fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    }
}

- (int)waitForNonBlockingConnect:(int)fd generation:(uint64_t)gen errorOut:(int *)outErr {
    int elapsed = 0;
    while (elapsed < kBTstackConnectTimeoutMs) {
        if ([self currentGeneration] != gen) {
            if (outErr != NULL) {
                *outErr = ECANCELED;
            }
            return -1;
        }
        struct pollfd pfd;
        memset(&pfd, 0, sizeof(pfd));
        pfd.fd = fd;
        pfd.events = POLLOUT;
        int rc = poll(&pfd, 1, kBTstackConnectPollSliceMs);
        if (rc > 0) {
            int soError = 0;
            socklen_t len = sizeof(soError);
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len) < 0) {
                if (outErr != NULL) {
                    *outErr = errno;
                }
                return -1;
            }
            if (soError != 0) {
                if (outErr != NULL) {
                    *outErr = soError;
                }
                return -1;
            }
            return 0;
        } else if (rc < 0 && errno != EINTR) {
            if (outErr != NULL) {
                *outErr = errno;
            }
            return -1;
        }
        elapsed += kBTstackConnectPollSliceMs;
    }

    if (outErr != NULL) {
        *outErr = ETIMEDOUT;
    }
    return -1;
}

- (int)openUnixSocketAtPath:(const char *)path generation:(uint64_t)gen errorOut:(int *)outErr {
    if (path == NULL) {
        if (outErr != NULL) {
            *outErr = EINVAL;
        }
        return -1;
    }
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    if (strlen(path) >= sizeof(addr.sun_path)) {
        if (outErr != NULL) {
            *outErr = ENAMETOOLONG;
        }
        return -1;
    }

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        if (outErr != NULL) {
            *outErr = errno;
        }
        return -1;
    }

    [self configureSocketOptions:fd];
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, path, sizeof(addr.sun_path) - 1);

    int rc = connect(fd, (struct sockaddr *)&addr, (socklen_t)sizeof(addr));
    if (rc == 0) {
        return fd;
    }
    if (errno == EINPROGRESS) {
        int waitErr = 0;
        if ([self waitForNonBlockingConnect:fd generation:gen errorOut:&waitErr] == 0) {
            return fd;
        }
        close(fd);
        if (outErr != NULL) {
            *outErr = waitErr;
        }
        return -1;
    }

    int err = errno;
    close(fd);
    if (outErr != NULL) {
        *outErr = err;
    }
    return -1;
}

- (int)openTcpSocketHost:(NSString *)host
                    port:(uint16_t)port
              generation:(uint64_t)gen
                errorOut:(int *)outErr {
    const char *hostCStr = [host UTF8String];
    if (hostCStr == NULL || hostCStr[0] == '\0') {
        if (outErr != NULL) {
            *outErr = EINVAL;
        }
        return -1;
    }

    char portStr[16];
    snprintf(portStr, sizeof(portStr), "%u", (unsigned int)port);

    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;

    struct addrinfo *results = NULL;
    int gaiErr = getaddrinfo(hostCStr, portStr, &hints, &results);
    if (gaiErr != 0 || results == NULL) {
        if (outErr != NULL) {
            *outErr = EHOSTUNREACH;
        }
        return -1;
    }

    int lastErr = ECONNREFUSED;
    int connectedFd = -1;

    for (struct addrinfo *ai = results; ai != NULL; ai = ai->ai_next) {
        if ([self currentGeneration] != gen) {
            lastErr = ECANCELED;
            break;
        }
        int fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (fd < 0) {
            lastErr = errno;
            continue;
        }
        [self configureSocketOptions:fd];
        int rc = connect(fd, ai->ai_addr, ai->ai_addrlen);
        if (rc == 0) {
            connectedFd = fd;
            break;
        }
        if (errno == EINPROGRESS) {
            int waitErr = 0;
            if ([self waitForNonBlockingConnect:fd generation:gen errorOut:&waitErr] == 0) {
                connectedFd = fd;
                break;
            }
            lastErr = waitErr;
        } else {
            lastErr = errno;
        }
        close(fd);
    }

    freeaddrinfo(results);
    if (connectedFd < 0 && outErr != NULL) {
        *outErr = lastErr;
    }
    return connectedFd;
}

- (BOOL)writeAllLockedFd:(int)fd bytes:(const uint8_t *)bytes length:(size_t)length {
    if (fd < 0 || bytes == NULL) {
        return NO;
    }
    size_t sent = 0;
    int sendFlags = 0;
#ifndef SO_NOSIGPIPE
#ifdef MSG_NOSIGNAL
    sendFlags = MSG_NOSIGNAL;
#endif
#endif

    while (sent < length) {
        ssize_t n = send(fd, bytes + sent, length - sent, sendFlags);
        if (n > 0) {
            sent += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            struct pollfd pfd;
            memset(&pfd, 0, sizeof(pfd));
            pfd.fd = fd;
            pfd.events = POLLOUT;
            int rc = poll(&pfd, 1, kBTstackWriteTimeoutMs);
            if (rc > 0) {
                continue;
            }
            return NO;
        }
        return NO;
    }
    return YES;
}

- (BOOL)sendRawPacket:(const uint8_t *)packet length:(size_t)length {
    if (packet == NULL || length == 0) {
        return NO;
    }
    [_txLock lock];
    BOOL ok = [self writeAllLockedFd:_fd bytes:packet length:length];
    [_txLock unlock];
    return ok;
}

- (void)connectToMAC:(NSString *)mac
             channel:(uint8_t)channel
                 pin:(NSString *)pin
              useTcp:(BOOL)useTcp
                host:(NSString *)host
                port:(uint16_t)port {
    uint64_t gen = [self advanceGeneration];
    NSString *macCopy = [mac copy];
    NSString *pinCopy = (pin.length > 0) ? [pin copy] : @"1234";
    NSString *hostCopy = (host.length > 0) ? [host copy] : @"127.0.0.1";
    uint16_t effectivePort = (port > 0) ? port : (uint16_t)BTSTACK_DEFAULT_TCP_PORT;

    dispatch_async(_queue, ^{
        [self teardownOnQueueWithReason:nil notify:NO generation:0];
        if ([self currentGeneration] != gen) {
            return;
        }

        uint8_t parsedAddr[6];
        const char *macCStr = [macCopy UTF8String];
        if (!btstack_parse_bd_addr(macCStr, parsedAddr)) {
            NSString *msg = [NSString stringWithFormat:@"MAC inválida para BTstack: %@", macCopy];
            [self emitLog:msg];
            [self emitDisconnectReason:msg forGeneration:gen];
            return;
        }

        memcpy(self->_targetAddrBE, parsedAddr, sizeof(parsedAddr));
        self->_targetChannel = channel;
        self->_targetPin = pinCopy;
        self->_rfcommRequested = NO;
        self->_aclHandle = 0xFFFFu;
        [self->_rxBuffer setLength:0];

        int sockFd = -1;
        NSString *endpointDesc = nil;

        if (useTcp) {
            int tcpErr = 0;
            [self emitLog:[NSString stringWithFormat:@"Conectando a BTstack daemon TCP %@:%u...",
                           hostCopy, (unsigned int)effectivePort]];
            sockFd = [self openTcpSocketHost:hostCopy port:effectivePort generation:gen errorOut:&tcpErr];
            if (sockFd < 0) {
                NSString *msg = [NSString stringWithFormat:@"BTstack TCP falló (%@:%u): errno=%d (%s)",
                                 hostCopy, (unsigned int)effectivePort, tcpErr, strerror(tcpErr)];
                [self emitLog:msg];
                [self emitDisconnectReason:msg forGeneration:gen];
                return;
            }
            endpointDesc = [NSString stringWithFormat:@"TCP %@:%u", hostCopy, (unsigned int)effectivePort];
        } else {
            int errRootful = 0;
            int errRootless = 0;
            sockFd = [self openUnixSocketAtPath:BTSTACK_UNIX_PATH_ROOTFUL generation:gen errorOut:&errRootful];
            if (sockFd >= 0) {
                endpointDesc = @BTSTACK_UNIX_PATH_ROOTFUL;
            } else if ([self currentGeneration] == gen) {
                sockFd = [self openUnixSocketAtPath:BTSTACK_UNIX_PATH_ROOTLESS generation:gen errorOut:&errRootless];
                if (sockFd >= 0) {
                    endpointDesc = @BTSTACK_UNIX_PATH_ROOTLESS;
                }
            }
            if (sockFd < 0) {
                if ([self currentGeneration] != gen) {
                    return;
                }
                NSString *msg = [NSString stringWithFormat:
                                 @"Socket BTstack no disponible (%s: %s | %s: %s)",
                                 BTSTACK_UNIX_PATH_ROOTFUL, strerror(errRootful),
                                 BTSTACK_UNIX_PATH_ROOTLESS, strerror(errRootless)];
                [self emitLog:msg];
                [self emitDisconnectReason:msg forGeneration:gen];
                return;
            }
        }

        if ([self currentGeneration] != gen) {
            close(sockFd);
            return;
        }

        [self->_txLock lock];
        self->_fd = sockFd;
        self->_rfcommCID = 0;
        self->_rfcommMTU = kBTstackDefaultMTU;
        [self->_txLock unlock];

        [self installReadSourceForFd:sockFd generation:gen];
        [self emitLog:[NSString stringWithFormat:@"BTstack socket abierto en %@", endpointDesc]];

        uint8_t powerPkt[10];
        size_t pktLen = btstack_build_power_mode_packet(1u, powerPkt, sizeof(powerPkt));
        if (pktLen == 0 || ![self sendRawPacket:powerPkt length:pktLen]) {
            NSString *msg = @"Error enviando SET_POWER_MODE(1) a BTstack";
            [self emitLog:msg];
            [self teardownOnQueueWithReason:msg notify:YES generation:gen];
        } else {
            [self emitLog:@"Enviado SET_POWER_MODE(1), esperando HCI_STATE_WORKING..."];
        }
    });
}

- (void)installReadSourceForFd:(int)fd generation:(uint64_t)gen {
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, _queue);
    _readSource = source;

    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(source, ^{
        BTstackBridge *strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        if ([strongSelf currentGeneration] != gen) {
            return;
        }

        uint8_t tmp[2048];
        for (;;) {
            ssize_t n = read(fd, tmp, sizeof(tmp));
            if (n > 0) {
                [strongSelf->_rxBuffer appendBytes:tmp length:(NSUInteger)n];
                [strongSelf processIncomingBufferForGeneration:gen];
                if ([strongSelf currentGeneration] != gen || strongSelf->_readSource == nil) {
                    break;
                }
                continue;
            }
            if (n == 0) {
                NSString *msg = @"bt socket closed, read return: 0 (EOF)";
                [strongSelf emitLog:msg];
                [strongSelf teardownOnQueueWithReason:msg notify:YES generation:gen];
                break;
            }
            if (errno == EINTR) {
                continue;
            }
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                break;
            }
            NSString *msg = [NSString stringWithFormat:@"bt socket closed, read return: -1 (errno=%d: %s)",
                             errno, strerror(errno)];
            [strongSelf emitLog:msg];
            [strongSelf teardownOnQueueWithReason:msg notify:YES generation:gen];
            break;
        }
    });

    dispatch_source_set_cancel_handler(source, ^{
        close(fd);
    });

    dispatch_resume(source);
}

- (void)processIncomingBufferForGeneration:(uint64_t)gen {
    const uint8_t *base = (const uint8_t *)_rxBuffer.bytes;
    NSUInteger totalLen = _rxBuffer.length;
    NSUInteger offset = 0;

    while (totalLen - offset >= BTSTACK_HEADER_SIZE) {
        if ([self currentGeneration] != gen) {
            break;
        }
        uint16_t pktType = 0;
        uint16_t channel = 0;
        uint16_t size = 0;
        if (!btstack_parse_header(base + offset, &pktType, &channel, &size)) {
            break;
        }

        NSUInteger frameLen = (NSUInteger)BTSTACK_HEADER_SIZE + (NSUInteger)size;
        if (totalLen - offset < frameLen) {
            break;
        }

        const uint8_t *payload = base + offset + BTSTACK_HEADER_SIZE;
        [self handlePacketType:pktType channel:channel payload:payload length:size generation:gen];
        offset += frameLen;

        if (_readSource == nil) {
            break;
        }
    }

    if (offset > 0 && _rxBuffer.length >= offset) {
        [_rxBuffer replaceBytesInRange:NSMakeRange(0, offset) withBytes:NULL length:0];
    }
}

- (void)handlePacketType:(uint16_t)pktType
                 channel:(uint16_t)channel
                 payload:(const uint8_t *)payload
                  length:(uint16_t)length
              generation:(uint64_t)gen {
    if (pktType == BTSTACK_PKT_RFCOMM_DATA) {
        [_txLock lock];
        uint16_t activeCID = _rfcommCID;
        [_txLock unlock];

        if (length > 0 && (activeCID == 0 || channel == activeCID)) {
            NSData *data = [NSData dataWithBytes:payload length:length];
            id<BTstackBridgeDelegate> delegate = self.delegate;
            if (delegate != nil) {
                [delegate btstackDidReceiveData:data];
            }
        }
        return;
    }

    if (pktType != BTSTACK_PKT_HCI_EVENT || length < 1) {
        return;
    }

    uint8_t eventCode = payload[0];
    switch (eventCode) {
        case BTSTACK_EVT_STATE: {
            if (length < 3) {
                return;
            }
            uint8_t state = payload[2];
            [self emitLog:[NSString stringWithFormat:@"BTstack HCI state: 0x%02X", state]];
            if (state == BTSTACK_HCI_STATE_WORKING && !_rfcommRequested) {
                _rfcommRequested = YES;
                uint8_t req[16];
                size_t reqLen = btstack_build_rfcomm_create_packet(_targetAddrBE, _targetChannel, req, sizeof(req));
                if (reqLen > 0 && [self sendRawPacket:req length:reqLen]) {
                    [self emitLog:[NSString stringWithFormat:@"Solicitando RFCOMM %02X:%02X:%02X:%02X:%02X:%02X ch=%u",
                                   _targetAddrBE[0], _targetAddrBE[1], _targetAddrBE[2],
                                   _targetAddrBE[3], _targetAddrBE[4], _targetAddrBE[5],
                                   (unsigned int)_targetChannel]];
                } else {
                    NSString *msg = @"Error enviando RFCOMM_CREATE_CHANNEL";
                    [self emitLog:msg];
                    [self teardownOnQueueWithReason:msg notify:YES generation:gen];
                }
            }
            break;
        }

        case BTSTACK_EVT_POWERON_FAILED: {
            NSString *msg = @"BTstack POWERON_FAILED (verifica daemon BTstack y chip BT)";
            [self emitLog:msg];
            [self teardownOnQueueWithReason:msg notify:YES generation:gen];
            break;
        }

        case BTSTACK_EVT_PIN_CODE_REQUEST: {
            if (length < 8) {
                return;
            }
            const uint8_t *addrLE = payload + 2;
            const char *pinCStr = (_targetPin.length > 0) ? [_targetPin UTF8String] : "1234";
            uint8_t reply[32];
            size_t replyLen = btstack_build_pin_reply_packet(addrLE, pinCStr, reply, sizeof(reply));
            if (replyLen > 0 && [self sendRawPacket:reply length:replyLen]) {
                [self emitLog:@"BTstack PIN_CODE_REQUEST respondido automáticamente"];
            } else {
                [self emitLog:@"Error enviando HCI PIN Code Reply"];
            }
            break;
        }

        case BTSTACK_EVT_USER_CONFIRM_REQUEST: {
            if (length < 8) {
                return;
            }
            const uint8_t *addrLE = payload + 2;
            uint8_t reply[15];
            size_t replyLen = btstack_build_user_confirm_packet(addrLE, reply, sizeof(reply));
            if (replyLen > 0 && [self sendRawPacket:reply length:replyLen]) {
                [self emitLog:@"BTstack SSP USER_CONFIRM_REQUEST aceptado"];
            } else {
                [self emitLog:@"Error enviando HCI User Confirm Reply"];
            }
            break;
        }

        case BTSTACK_EVT_RFCOMM_OPENED: {
            uint8_t status = 0xFFu;
            uint16_t cid = 0;
            uint16_t mtu = 0;
            if (!btstack_parse_rfcomm_opened(payload, length, &status, &cid, &mtu)) {
                [self emitLog:@"BTstack RFCOMM_OPENED malformado"];
                return;
            }
            if (status == 0) {
                uint16_t effectiveMTU = (mtu > 0) ? mtu : kBTstackDefaultMTU;
                _aclHandle = (uint16_t)((uint16_t)payload[9] | ((uint16_t)payload[10] << 8));
                [_txLock lock];
                _rfcommCID = cid;
                _rfcommMTU = effectiveMTU;
                [_txLock unlock];
                [self setChannelOpenValue:YES];
                [self emitLog:[NSString stringWithFormat:@"RFCOMM abierto CID=0x%04X MTU=%u",
                               (unsigned int)cid, (unsigned int)effectiveMTU]];
                id<BTstackBridgeDelegate> delegate = self.delegate;
                if (delegate != nil) {
                    [delegate btstackDidOpenChannel:cid mtu:effectiveMTU];
                }
            } else {
                NSString *msg = [NSString stringWithFormat:@"RFCOMM open falló (status=0x%02X)", status];
                [self emitLog:msg];
                [self teardownOnQueueWithReason:msg notify:YES generation:gen];
            }
            break;
        }

        case BTSTACK_EVT_RFCOMM_CLOSED: {
            uint16_t closedCID = 0;
            if (length >= 4) {
                closedCID = (uint16_t)((uint16_t)payload[2] | ((uint16_t)payload[3] << 8));
            }
            [_txLock lock];
            uint16_t activeCID = _rfcommCID;
            [_txLock unlock];

            if (activeCID == 0 || closedCID == 0 || closedCID == activeCID) {
                NSString *msg = [NSString stringWithFormat:@"RFCOMM cerrado (CID=0x%04X)", (unsigned int)closedCID];
                [self emitLog:msg];
                [self teardownOnQueueWithReason:msg notify:YES generation:gen];
            }
            break;
        }

        case BTSTACK_EVT_DISCONNECTION_COMPLETE: {
            if (length >= 6) {
                uint8_t status = payload[2];
                uint16_t handle = (uint16_t)((uint16_t)payload[3] | ((uint16_t)payload[4] << 8));
                uint8_t reason = payload[5];
                [self emitLog:[NSString stringWithFormat:@"HCI DISCONNECTION_COMPLETE status=0x%02X handle=0x%04X reason=0x%02X",
                               status, (unsigned int)handle, reason]];
                if (_aclHandle != 0xFFFFu && handle == _aclHandle) {
                    NSString *msg = [NSString stringWithFormat:@"ACL desconectado (reason=0x%02X)", reason];
                    [self teardownOnQueueWithReason:msg notify:YES generation:gen];
                }
            }
            break;
        }

        default:
            break;
    }
}

- (BOOL)sendData:(NSData *)data {
    if (data.length == 0) {
        return self.isChannelOpen;
    }

    [_txLock lock];
    if (_fd < 0 || _rfcommCID == 0 || !self.isChannelOpen) {
        [_txLock unlock];
        return NO;
    }

    uint16_t cid = _rfcommCID;
    uint16_t mtu = (_rfcommMTU > 0 && _rfcommMTU <= kBTstackMaxChunkBytes)
        ? _rfcommMTU
        : kBTstackDefaultMTU;

    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger remaining = data.length;
    NSUInteger offset = 0;
    uint8_t pkt[BTSTACK_HEADER_SIZE + kBTstackMaxChunkBytes];
    BOOL ok = YES;

    while (remaining > 0) {
        uint16_t chunk = (remaining > mtu) ? mtu : (uint16_t)remaining;
        size_t pktLen = btstack_build_rfcomm_data_packet(cid, bytes + offset, chunk, pkt, sizeof(pkt));
        if (pktLen == 0 || ![self writeAllLockedFd:_fd bytes:pkt length:pktLen]) {
            ok = NO;
            break;
        }
        offset += chunk;
        remaining -= chunk;
    }

    [_txLock unlock];
    return ok;
}

- (void)teardownOnQueueWithReason:(nullable NSString *)reason
                           notify:(BOOL)notify
                       generation:(uint64_t)gen {
    uint16_t cidToClose = 0;
    int fdForClose = -1;

    [_txLock lock];
    cidToClose = _rfcommCID;
    fdForClose = _fd;
    _rfcommCID = 0;
    _rfcommMTU = kBTstackDefaultMTU;
    _fd = -1;
    [_txLock unlock];

    if (cidToClose != 0 && fdForClose >= 0) {
        uint8_t discPkt[12];
        size_t discLen = btstack_build_rfcomm_disconnect_packet(cidToClose, 0x13u, discPkt, sizeof(discPkt));
        if (discLen > 0) {
            [_txLock lock];
            (void)[self writeAllLockedFd:fdForClose bytes:discPkt length:discLen];
            [_txLock unlock];
        }
    }

    dispatch_source_t src = _readSource;
    _readSource = nil;
    if (src != nil) {
        // Cancel handler owns close(fd).
        dispatch_source_cancel(src);
    } else if (fdForClose >= 0) {
        close(fdForClose);
    }

    _rfcommRequested = NO;
    _aclHandle = 0xFFFFu;
    [_rxBuffer setLength:0];
    [self setChannelOpenValue:NO];

    if (notify && reason != nil && gen != 0) {
        [self emitDisconnectReason:reason forGeneration:gen];
    }
}

- (void)disconnect {
    (void)[self advanceGeneration];
    if (dispatch_get_specific(kBTstackQueueKey) != NULL) {
        [self teardownOnQueueWithReason:nil notify:NO generation:0];
    } else {
        __weak typeof(self) weakSelf = self;
        dispatch_async(_queue, ^{
            [weakSelf teardownOnQueueWithReason:nil notify:NO generation:0];
        });
    }
}

@end
