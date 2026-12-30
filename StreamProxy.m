#import "StreamProxy.h"
#import <Security/Security.h>
#import <Security/SecureTransport.h>
#import <arpa/inet.h>
#import <netdb.h>
#import <sys/socket.h>
#import <sys/time.h>
#import <unistd.h>

static const NSUInteger kMaxResponse = 4 * 1024 * 1024;
static const NSUInteger kKeptSegments = 60;

static NSError *Fail(NSURL *url, NSString *message) {
    message = [NSString stringWithFormat:@"%@: %@", url.host, message];
    return [NSError errorWithDomain:@"TinyRadi.TLS" code:1
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

#pragma mark - TLS 1.2 client

static void Configure(int fd) {
    struct timeval timeout = {15, 0};
    int on = 1;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout);
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
}

static OSStatus SocketRead(SSLConnectionRef connection, void *data, size_t *length) {
    size_t done = 0;
    while (done < *length) {
        ssize_t n = recv((int)(intptr_t)connection, (char *)data + done, *length - done, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) {
            *length = done;
            return n == 0 ? errSSLClosedGraceful : errSSLClosedAbort;
        }
        done += n;
    }
    return noErr;
}

static OSStatus SocketWrite(SSLConnectionRef connection, const void *data, size_t *length) {
    size_t done = 0;
    while (done < *length) {
        ssize_t n = send((int)(intptr_t)connection, (const char *)data + done, *length - done, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) {
            *length = done;
            return errSSLClosedAbort;
        }
        done += n;
    }
    return noErr;
}

static int Connect(NSString *host, int port) {
    struct addrinfo hints = {.ai_socktype = SOCK_STREAM}, *list = NULL;
    NSString *service = [NSString stringWithFormat:@"%d", port];
    if (getaddrinfo(host.UTF8String, service.UTF8String, &hints, &list) != 0) return -1;
    int fd = -1;
    for (struct addrinfo *info = list; info; info = info->ai_next) {
        fd = socket(info->ai_family, info->ai_socktype, info->ai_protocol);
        if (fd < 0) continue;
        Configure(fd);
        if (connect(fd, info->ai_addr, info->ai_addrlen) == 0) break;
        close(fd);
        fd = -1;
    }
    freeaddrinfo(list);
    return fd;
}

/// Roots issued after iOS 6; used in addition to the system's own.
static NSArray *ExtraRoots(void) {
    static NSArray *roots;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray *found = [NSMutableArray array];
        for (NSString *path in [[NSBundle mainBundle] pathsForResourcesOfType:@"der" inDirectory:nil]) {
            NSData *data = [NSData dataWithContentsOfFile:path];
            id root = (__bridge_transfer id)SecCertificateCreateWithData(NULL, (__bridge CFDataRef)data);
            if (root) [found addObject:root];
        }
        roots = found;
    });
    return roots;
}

static BOOL IsTrusted(SSLContextRef ssl, NSString *host) {
    SecTrustRef peer = NULL;
    if (SSLCopyPeerTrust(ssl, &peer) != noErr || !peer) return NO;
    NSMutableArray *chain = [NSMutableArray array];
    for (CFIndex i = 0; i < SecTrustGetCertificateCount(peer); i++) {
        [chain addObject:(__bridge id)SecTrustGetCertificateAtIndex(peer, i)];
    }
    BOOL trusted = NO;
    SecPolicyRef policy = SecPolicyCreateSSL(true, (__bridge CFStringRef)host);
    SecTrustRef trust = NULL;
    if (chain.count
        && SecTrustCreateWithCertificates((__bridge CFArrayRef)chain, policy, &trust) == noErr) {
        SecTrustResultType result = kSecTrustResultInvalid;
        trusted = SecTrustSetAnchorCertificates(trust, (__bridge CFArrayRef)ExtraRoots()) == noErr
            && SecTrustSetAnchorCertificatesOnly(trust, false) == noErr
            && SecTrustEvaluate(trust, &result) == noErr
            && (result == kSecTrustResultUnspecified || result == kSecTrustResultProceed);
        if (!trusted) NSLog(@"%@: untrusted certificate, result %d", host, (int)result);
    }
    if (trust) CFRelease(trust);
    CFRelease(policy);
    CFRelease(peer);
    return trusted;
}

static OSStatus Exchange(SSLContextRef ssl, NSURL *url, NSData *request, NSMutableData *response) {
    OSStatus status;
    BOOL verified = NO;
    do {
        status = SSLHandshake(ssl);
        if (status == errSSLServerAuthCompleted) {
            if (!IsTrusted(ssl, url.host)) return errSSLXCertChainInvalid;
            verified = YES;
        }
    } while (status == errSSLServerAuthCompleted || status == errSSLWouldBlock);
    if (status != noErr) return status;
    if (!verified) return errSSLXCertChainInvalid;

    size_t sent = 0;
    while (sent < request.length) {
        size_t n = 0;
        status = SSLWrite(ssl, (const char *)request.bytes + sent, request.length - sent, &n);
        if (status != noErr) return status;
        sent += n;
    }
    char buffer[16384];
    while (response.length < kMaxResponse) {
        // Ask only for what is there: SSLRead blocks until it fills the buffer
        size_t ready = 0, n = 0;
        SSLGetBufferedReadSize(ssl, &ready);
        status = SSLRead(ssl, buffer, ready ? MIN(ready, sizeof buffer) : 1, &n);
        [response appendBytes:buffer length:n];
        if (status != noErr) break;
    }
    return status == errSSLClosedGraceful || status == errSSLClosedNoNotify ? noErr : status;
}

NSData *TLS12Get(NSURL *url, NSDictionary *headers, NSError **error) {
    NSError *__autoreleasing ignored;
    if (!error) error = &ignored;
    if (![url.scheme isEqual:@"https"]) {
        *error = Fail(url, @"httpsではないURLです");
        return nil;
    }
    int fd = Connect(url.host, url.port ? url.port.intValue : 443);
    if (fd < 0) {
        *error = Fail(url, @"接続できません");
        return nil;
    }
    // Cut the path out of the string: -[NSURL path] would decode it
    NSString *text = url.absoluteString;
    NSRange slash = [text rangeOfString:@"/" options:0 range:NSMakeRange(8, text.length - 8)];
    NSMutableString *head = [NSMutableString stringWithFormat:
        @"GET %@ HTTP/1.0\r\nHost: %@\r\nUser-Agent: TinyRadi\r\nConnection: close\r\n",
        slash.length ? [text substringFromIndex:slash.location] : @"/", url.host];
    [headers enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
        [head appendFormat:@"%@: %@\r\n", key, value];
    }];
    [head appendString:@"\r\n"];

    SSLContextRef ssl = SSLCreateContext(NULL, kSSLClientSide, kSSLStreamType);
    SSLSetIOFuncs(ssl, SocketRead, SocketWrite);
    SSLSetConnection(ssl, (SSLConnectionRef)(intptr_t)fd);
    SSLSetPeerDomainName(ssl, url.host.UTF8String, strlen(url.host.UTF8String));
    SSLSetProtocolVersionMin(ssl, kTLSProtocol12);
    SSLSetProtocolVersionMax(ssl, kTLSProtocol12);
    SSLSetSessionOption(ssl, kSSLSessionOptionBreakOnServerAuth, true);
    NSMutableData *response = [NSMutableData data];
    OSStatus status = Exchange(ssl, url, [head dataUsingEncoding:NSUTF8StringEncoding], response);
    SSLClose(ssl);
    CFRelease(ssl);
    close(fd);
    if (status != noErr) {
        *error = Fail(url, [NSString stringWithFormat:@"TLSエラー %d", (int)status]);
        return nil;
    }

    NSRange end = [response rangeOfData:[@"\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding]
                                options:0 range:NSMakeRange(0, response.length)];
    NSString *top = end.length ? [[NSString alloc] initWithData:
        [response subdataWithRange:NSMakeRange(0, end.location)] encoding:NSISOLatin1StringEncoding] : nil;
    NSArray *lines = [top componentsSeparatedByString:@"\r\n"];
    NSArray *words = [lines.count ? lines[0] : @"" componentsSeparatedByString:@" "];
    if (words.count < 2 || [words[1] integerValue] != 200) {
        *error = Fail(url, [NSString stringWithFormat:@"HTTP %@", words.count > 1 ? words[1] : @"?"]);
        return nil;
    }
    NSData *body = [response subdataWithRange:
        NSMakeRange(NSMaxRange(end), response.length - NSMaxRange(end))];
    for (NSString *line in lines) {
        NSString *lower = line.lowercaseString;
        BOOL chunked = [lower hasPrefix:@"transfer-encoding:"]
            && [lower rangeOfString:@"chunked"].length;
        BOOL cut = [lower hasPrefix:@"content-length:"]
            && [[lower substringFromIndex:15] longLongValue] != (long long)body.length;
        if (chunked || cut) {
            *error = Fail(url, @"応答が不完全です");
            return nil;
        }
    }
    return body;
}

#pragma mark - Local server

@interface StreamProxy ()
@property (copy, nonatomic) NSURL *url, *playlist;
@property (strong, nonatomic) NSMutableDictionary *segments; // path -> NSURL
@property (strong, nonatomic) NSMutableArray *order;
@property (nonatomic) int port;
@property (strong, nonatomic) dispatch_source_t listener;
@end

@implementation StreamProxy

- (id)initWithPlaylist:(NSURL *)playlist {
    if (!(self = [super init])) return nil;
    self.playlist = playlist;
    self.segments = [NSMutableDictionary dictionary];
    self.order = [NSMutableArray array];

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = {.sin_len = sizeof address, .sin_family = AF_INET};
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t length = sizeof address;
    if (fd < 0 || bind(fd, (struct sockaddr *)&address, sizeof address) != 0 || listen(fd, 8) != 0
        || getsockname(fd, (struct sockaddr *)&address, &length) != 0) {
        if (fd >= 0) close(fd);
        return nil;
    }
    self.port = ntohs(address.sin_port);
    self.url = [NSURL URLWithString:
        [NSString stringWithFormat:@"http://127.0.0.1:%d/live.m3u8", self.port]];

    dispatch_queue_t queue = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
    dispatch_source_t listener = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, fd, 0, queue);
    __weak StreamProxy *weakSelf = self;
    dispatch_source_set_event_handler(listener, ^{
        int client = accept(fd, NULL, NULL);
        if (client < 0) return;
        StreamProxy *proxy = weakSelf;
        dispatch_async(queue, ^{
            Configure(client);
            [proxy serve:client];
            close(client);
        });
    });
    dispatch_source_set_cancel_handler(listener, ^{ close(fd); });
    dispatch_resume(listener);
    self.listener = listener;
    return self;
}

- (void)stop {
    if (self.listener) dispatch_source_cancel(self.listener);
    self.listener = nil;
}

- (void)dealloc {
    [self stop];
}

- (void)serve:(int)client {
    NSMutableData *request = [NSMutableData data];
    NSData *blank = [@"\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding];
    char buffer[2048];
    while (request.length < 16384
           && ![request rangeOfData:blank options:0 range:NSMakeRange(0, request.length)].length) {
        ssize_t n = recv(client, buffer, sizeof buffer, 0);
        if (n <= 0) return;
        [request appendBytes:buffer length:n];
    }
    NSString *text = [[NSString alloc] initWithData:request encoding:NSISOLatin1StringEncoding];
    NSArray *words = [text componentsSeparatedByString:@" "];
    NSString *path = words.count > 1 ? words[1] : @"";

    NSError *error = nil;
    NSData *body = nil;
    NSString *type = @"audio/aac";
    if ([path isEqual:@"/live.m3u8"]) {
        type = @"application/vnd.apple.mpegurl";
        body = [self rewrite:TLS12Get(self.playlist, nil, &error)];
    } else {
        NSURL *segment;
        @synchronized (self) { segment = self.segments[path]; }
        if (segment) body = TLS12Get(segment, nil, &error);
    }
    if (!body) NSLog(@"proxy %@ failed: %@", path, error);
    NSString *head = [NSString stringWithFormat:
        @"HTTP/1.1 %@\r\nContent-Type: %@\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n",
        body ? @"200 OK" : @"404 Not Found", type, (unsigned long)body.length];
    NSMutableData *response = [[head dataUsingEncoding:NSASCIIStringEncoding] mutableCopy];
    if (body && ![words[0] isEqual:@"HEAD"]) [response appendData:body];
    size_t length = response.length;
    SocketWrite((SSLConnectionRef)(intptr_t)client, response.bytes, &length);
}

/// Points the segments at this server and lowers the playlist to what iOS 6 knows.
- (NSData *)rewrite:(NSData *)data {
    if (!data) return nil;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (![text hasPrefix:@"#EXTM3U"]) return nil;
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *raw in [text componentsSeparatedByString:@"\n"]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:
                          [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([line hasPrefix:@"#EXT-X-VERSION"]) {
            line = @"#EXT-X-VERSION:3";
        } else if ([line hasPrefix:@"#EXT-X-DISCONTINUITY-SEQUENCE"] || [line hasPrefix:@"#EXT-X-START"]) {
            continue;
        } else if (line.length && ![line hasPrefix:@"#"]) {
            NSURL *url = [[NSURL URLWithString:line relativeToURL:self.playlist] absoluteURL];
            if (!url) return nil;
            NSString *path = [NSString stringWithFormat:@"/%@", url.lastPathComponent];
            @synchronized (self) {
                if (!self.segments[path]) {
                    [self.order addObject:path];
                    if (self.order.count > kKeptSegments) {
                        [self.segments removeObjectForKey:self.order[0]];
                        [self.order removeObjectAtIndex:0];
                    }
                }
                self.segments[path] = url;
            }
            line = [NSString stringWithFormat:@"http://127.0.0.1:%d%@", self.port, path];
        }
        [out addObject:line];
    }
    return [[out componentsJoinedByString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
}

@end
