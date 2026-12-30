#import <Foundation/Foundation.h>

/// Blocking GET over TLS 1.2. iOS 6 can speak it, but NSURLConnection and AVPlayer only offer
/// TLS 1.0, which the stream servers refuse. Call it on a background thread.
NSData *TLS12Get(NSURL *url, NSDictionary *headers, NSError **error);

/// Serves one live media playlist and its segments to AVPlayer on 127.0.0.1.
@interface StreamProxy : NSObject
@property (copy, nonatomic, readonly) NSURL *url;
- (id)initWithPlaylist:(NSURL *)playlist;
- (void)stop;
@end
