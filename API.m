#import "API.h"
#import "StreamProxy.h"

static NSString *const kAuthKey = @"bcd151073c03b352e1ef2fd66c32209da9ca0afa";
static const NSTimeInterval kTokenLifetime = 70 * 60;

static NSError *Fail(NSString *message) {
    return [NSError errorWithDomain:@"TinyRadi" code:1
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

#pragma mark - XML

@interface Node : NSObject
@property (copy, nonatomic) NSString *name;
@property (copy, nonatomic) NSDictionary *attrs;
@property (strong, nonatomic) NSMutableString *text;
@property (strong, nonatomic) NSMutableArray *children;
@end

@implementation Node
- (NSArray *)all:(NSString *)name {
    NSMutableArray *found = [NSMutableArray array];
    for (Node *child in self.children) {
        if ([child.name isEqualToString:name]) [found addObject:child];
        [found addObjectsFromArray:[child all:name]];
    }
    return found;
}
- (NSString *)value:(NSString *)name {
    for (Node *child in self.children) {
        if ([child.name isEqualToString:name]) {
            return [child.text stringByTrimmingCharactersInSet:
                    [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        }
    }
    return @"";
}
@end

@interface TreeBuilder : NSObject <NSXMLParserDelegate>
@property (strong, nonatomic) NSMutableArray *stack;
@end

@implementation TreeBuilder
+ (Node *)parse:(NSData *)data {
    TreeBuilder *builder = [TreeBuilder new];
    Node *root = [Node new];
    root.children = [NSMutableArray array];
    builder.stack = [NSMutableArray arrayWithObject:root];
    NSXMLParser *parser = [[NSXMLParser alloc] initWithData:data];
    parser.delegate = builder;
    return [parser parse] ? root : nil;
}
- (void)parser:(NSXMLParser *)parser didStartElement:(NSString *)name namespaceURI:(NSString *)ns
 qualifiedName:(NSString *)qname attributes:(NSDictionary *)attrs {
    Node *node = [Node new];
    node.name = name;
    node.attrs = attrs;
    node.text = [NSMutableString string];
    node.children = [NSMutableArray array];
    [[(Node *)[self.stack lastObject] children] addObject:node];
    [self.stack addObject:node];
}
- (void)parser:(NSXMLParser *)parser foundCharacters:(NSString *)string {
    [[(Node *)[self.stack lastObject] text] appendString:string];
}
- (void)parser:(NSXMLParser *)parser didEndElement:(NSString *)name namespaceURI:(NSString *)ns
 qualifiedName:(NSString *)qname {
    [self.stack removeLastObject];
}
@end

#pragma mark - Models

@implementation Program
@end

@implementation Station
- (Program *)currentProgramWithDelay:(NSTimeInterval)delay {
    NSDate *now = [NSDate dateWithTimeIntervalSinceNow:-delay];
    for (Program *program in self.programs) {
        if (!program.to || [now compare:program.to] == NSOrderedAscending) return program;
    }
    return [self.programs lastObject];
}
@end

#pragma mark - API

@interface API ()
@property (copy, nonatomic) NSString *areaId, *areaName, *token;
@property (strong, nonatomic) NSDate *tokenDate;
@end

@implementation API

- (void)get:(NSString *)url headers:(NSDictionary *)headers
       done:(void (^)(NSData *data, NSHTTPURLResponse *response, NSError *error))done {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20];
    [headers enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
        [request setValue:value forHTTPHeaderField:key];
    }];
    [NSURLConnection sendAsynchronousRequest:request queue:[NSOperationQueue mainQueue]
        completionHandler:^(NSURLResponse *response, NSData *data, NSError *error) {
        NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
        if (!error && http.statusCode != 200) {
            error = Fail([NSString stringWithFormat:@"%@: HTTP %ld",
                          request.URL.host, (long)http.statusCode]);
        }
        if (error) NSLog(@"GET %@%@ failed: %@", request.URL.host, request.URL.path, error);
        done(error ? nil : data, http, error);
    }];
}

- (void)authorize:(void (^)(NSError *))done {
    NSDictionary *headers = @{@"X-Radiko-App": @"pc_html5", @"X-Radiko-App-Version": @"0.0.1",
                              @"X-Radiko-User": @"dummy_user", @"X-Radiko-Device": @"pc"};
    [self get:@"https://radiko.jp/v2/api/auth1" headers:headers
         done:^(NSData *data, NSHTTPURLResponse *response, NSError *error) {
        if (error) { done(error); return; }
        // NSHTTPURLResponse normalizes the case of header names
        NSMutableDictionary *fields = [NSMutableDictionary dictionary];
        [response.allHeaderFields enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
            fields[[key lowercaseString]] = value;
        }];
        NSString *token = fields[@"x-radiko-authtoken"];
        NSInteger offset = [fields[@"x-radiko-keyoffset"] integerValue];
        NSInteger length = [fields[@"x-radiko-keylength"] integerValue];
        if (!token || offset < 0 || length <= 0 || offset + length > (NSInteger)kAuthKey.length) {
            done(Fail(@"auth1の応答が不正です"));
            return;
        }
        NSString *partial = [[[kAuthKey substringWithRange:NSMakeRange(offset, length)]
                              dataUsingEncoding:NSUTF8StringEncoding] base64Encoding];
        NSDictionary *headers2 = @{@"X-Radiko-AuthToken": token, @"X-Radiko-PartialKey": partial,
                                   @"X-Radiko-User": @"dummy_user", @"X-Radiko-Device": @"pc"};
        [self get:@"https://radiko.jp/v2/api/auth2" headers:headers2
             done:^(NSData *data, NSHTTPURLResponse *response, NSError *error) {
            if (error) { done(error); return; }
            NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            NSArray *parts = [[text stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]] componentsSeparatedByString:@","];
            if (![parts[0] hasPrefix:@"JP"]) {
                done(Fail(@"サービス提供エリア外のためTinyRadiを利用できません"));
                return;
            }
            self.token = token;
            self.tokenDate = [NSDate date];
            self.areaId = parts[0];
            self.areaName = parts.count > 1 ? parts[1] : @"";
            done(nil);
        }];
    }];
}

- (void)nowPrograms:(void (^)(NSArray *, NSError *))done {
    NSString *url = [NSString stringWithFormat:@"https://api.radiko.jp/program/v3/now/%@.xml", self.areaId];
    [self get:url headers:nil done:^(NSData *data, NSHTTPURLResponse *response, NSError *error) {
        if (error) { done(nil, error); return; }
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            NSArray *stations = [API stationsFromXML:data];
            dispatch_async(dispatch_get_main_queue(), ^{
                done(stations, stations.count ? nil : Fail(@"番組表を読み取れません"));
            });
        });
    }];
}

+ (NSArray *)stationsFromXML:(NSData *)data {
    NSTimeZone *tokyo = [NSTimeZone timeZoneWithName:@"Asia/Tokyo"];
    NSLocale *posix = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
    NSDateFormatter *parse = [NSDateFormatter new];
    parse.locale = posix;
    parse.timeZone = tokyo;
    parse.dateFormat = @"yyyyMMddHHmmss";
    NSDateFormatter *show = [NSDateFormatter new];
    show.locale = posix;
    show.timeZone = tokyo;
    show.dateFormat = @"HH:mm";

    NSMutableArray *stations = [NSMutableArray array];
    for (Node *stationNode in [[TreeBuilder parse:data] all:@"station"]) {
        Station *station = [Station new];
        station.stationId = stationNode.attrs[@"id"];
        station.name = [stationNode value:@"name"];
        if (!station.stationId) continue;
        NSMutableArray *programs = [NSMutableArray array];
        for (Node *node in [stationNode all:@"prog"]) {
            Program *program = [Program new];
            program.programId = node.attrs[@"id"];
            program.from = [parse dateFromString:node.attrs[@"ft"] ?: @""];
            program.to = [parse dateFromString:node.attrs[@"to"] ?: @""];
            program.title = [node value:@"title"];
            program.url = [node value:@"url"];
            program.desc = [node value:@"desc"];
            program.info = [node value:@"info"];
            program.pfm = [node value:@"pfm"];
            program.img = [node value:@"img"];
            program.timeText = program.from && program.to
                ? [NSString stringWithFormat:@"%@ - %@", [show stringFromDate:program.from],
                   [show stringFromDate:program.to]] : @"";
            [programs addObject:program];
        }
        station.programs = programs;
        [stations addObject:station];
    }
    return stations;
}

- (void)getStream:(NSString *)url done:(void (^)(NSData *data, NSError *error))done {
    NSDictionary *headers = @{@"X-Radiko-AuthToken": self.token};
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSError *error = nil;
        NSData *data = TLS12Get([NSURL URLWithString:url], headers, &error);
        dispatch_async(dispatch_get_main_queue(), ^{ done(data, data ? nil : error); });
    });
}

- (void)streamForStation:(NSString *)stationId attempt:(NSUInteger)attempt
                    done:(void (^)(NSURL *, NSError *))done {
    if (!self.token || -[self.tokenDate timeIntervalSinceNow] > kTokenLifetime) {
        [self authorize:^(NSError *error) {
            if (error) done(nil, error);
            else [self streamForStation:stationId attempt:attempt done:done];
        }];
        return;
    }
    NSString *url = [NSString stringWithFormat:@"https://radiko.jp/v3/station/stream/pc_html5/%@.xml", stationId];
    [self get:url headers:nil done:^(NSData *data, NSHTTPURLResponse *response, NSError *error) {
        if (error) { done(nil, error); return; }
        NSMutableArray *bases = [NSMutableArray array];
        for (Node *node in [[TreeBuilder parse:data] all:@"url"]) {
            NSString *base = [node value:@"playlist_create_url"];
            if ([node.attrs[@"timefree"] isEqual:@"0"] && [node.attrs[@"areafree"] isEqual:@"0"]
                && base.length) {
                [bases addObject:base];
            }
        }
        if (!bases.count) { done(nil, Fail(@"配信URLが見つかりません")); return; }
        // Retries go to the next server
        NSString *master = [NSString stringWithFormat:@"%@?station_id=%@&l=15&type=c&lsid=",
                            bases[attempt % bases.count], stationId];
        [self getStream:master done:^(NSData *data, NSError *error) {
            if (error) {
                self.tokenDate = [NSDate distantPast]; // the token may have been rejected
                done(nil, error);
                return;
            }
            NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            for (NSString *raw in [text componentsSeparatedByString:@"\n"]) {
                NSString *line = [raw stringByTrimmingCharactersInSet:
                                  [NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (line.length && ![line hasPrefix:@"#"]) {
                    done([[NSURL URLWithString:line relativeToURL:[NSURL URLWithString:master]] absoluteURL], nil);
                    return;
                }
            }
            done(nil, Fail(@"プレイリストを読み取れません"));
        }];
    }];
}

@end
