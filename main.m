#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import <UIKit/UIKit.h>
#import "API.h"
#import "StreamProxy.h"

static const NSUInteger kMaxAttempts = 4;
static const NSTimeInterval kStalePause = 30;

static UIColor *RGB(int hex) {
    return [UIColor colorWithRed:((hex >> 16) & 255) / 255.0 green:((hex >> 8) & 255) / 255.0
                            blue:(hex & 255) / 255.0 alpha:1];
}

static UILabel *Label(UIView *parent, CGRect frame, CGFloat size, BOOL bold) {
    UILabel *label = [[UILabel alloc] initWithFrame:frame];
    label.font = bold ? [UIFont boldSystemFontOfSize:size] : [UIFont systemFontOfSize:size];
    label.backgroundColor = [UIColor clearColor];
    label.textColor = [UIColor whiteColor];
    [parent addSubview:label];
    return label;
}

#pragma mark - Details

@interface DetailsController : UIViewController <UIWebViewDelegate>
@property (copy, nonatomic) NSString *html;
@end

@implementation DetailsController
- (void)loadView {
    UIWebView *web = [[UIWebView alloc] initWithFrame:[UIScreen mainScreen].applicationFrame];
    web.delegate = self;
    [web loadHTMLString:self.html baseURL:nil];
    self.view = web;
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.navigationController setNavigationBarHidden:NO animated:animated];
}
- (BOOL)webView:(UIWebView *)web shouldStartLoadWithRequest:(NSURLRequest *)request
 navigationType:(UIWebViewNavigationType)type {
    if (type != UIWebViewNavigationTypeLinkClicked) return YES;
    [[UIApplication sharedApplication] openURL:request.URL];
    return NO;
}
- (void)dealloc {
    if (self.isViewLoaded) ((UIWebView *)self.view).delegate = nil;
}
@end

#pragma mark - Main screen

@interface MainController : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property (strong, nonatomic) API *api;
@property (copy, nonatomic) NSArray *stations;
@property (strong, nonatomic) UITableView *table;
@property (strong, nonatomic) UIImageView *artView;
@property (strong, nonatomic) UILabel *titleLabel, *stationLabel, *pfmLabel, *timeLabel;
@property (strong, nonatomic) UIButton *playButton, *stopButton, *detailsButton;
@property (copy, nonatomic) NSArray *buttons;
@property (strong, nonatomic) AVPlayer *player;
@property (strong, nonatomic) AVPlayerItem *item;
@property (strong, nonatomic) StreamProxy *proxy;
@property (copy, nonatomic) NSString *stationId, *shownProgramId;
@property (strong, nonatomic) UIImage *artwork;
@property (strong, nonatomic) NSDate *pausedAt;
@property (strong, nonatomic) NSTimer *refreshTimer;
@property (nonatomic) NSTimeInterval delay;
@property (nonatomic) NSUInteger attempt;
@property (nonatomic) NSUInteger generation; // invalidates callbacks of an earlier play
@property (nonatomic) BOOL wantsPlay, loading;
@end

@implementation MainController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"TinyRadi";
    self.api = [API new];
    self.view.backgroundColor = RGB(0x222222);

    self.artView = [[UIImageView alloc] initWithFrame:CGRectZero];
    self.artView.backgroundColor = RGB(0x444444);
    self.artView.contentMode = UIViewContentModeScaleAspectFit;
    [self.view addSubview:self.artView];
    self.titleLabel = Label(self.view, CGRectZero, 14, YES);
    self.stationLabel = Label(self.view, CGRectZero, 12, YES);
    self.pfmLabel = Label(self.view, CGRectZero, 12, NO);
    self.timeLabel = Label(self.view, CGRectZero, 11, NO);

    NSArray *names = @[@"前の局", @"再生", @"次の局", @"停止", @"番組詳細"];
    SEL actions[] = {@selector(previous), @selector(toggle), @selector(next), @selector(stop),
                     @selector(showDetails)};
    NSMutableArray *buttons = [NSMutableArray array];
    for (NSUInteger i = 0; i < names.count; i++) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
        button.backgroundColor = i == 3 ? RGB(0xaf4c4c) : RGB(0x4c7faf);
        [button setTitle:names[i] forState:UIControlStateNormal];
        [button setTitleColor:RGB(0x999999) forState:UIControlStateDisabled];
        [button setTitleColor:RGB(0xcccccc) forState:UIControlStateHighlighted];
        [button addTarget:self action:actions[i] forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:button];
        [buttons addObject:button];
    }
    self.buttons = buttons;
    self.playButton = buttons[1];
    self.stopButton = buttons[3];
    self.detailsButton = buttons[4];

    self.table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.table.rowHeight = 58;
    self.table.dataSource = self;
    self.table.delegate = self;
    [self.view addSubview:self.table];

    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh target:self action:@selector(reload)];

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(interrupted:)
                   name:AVAudioSessionInterruptionNotification object:nil];
    [center addObserver:self selector:@selector(routeChanged:)
                   name:AVAudioSessionRouteChangeNotification object:nil];
    [center addObserver:self selector:@selector(refresh)
                   name:UIApplicationWillEnterForegroundNotification object:nil];
    [self render];
    [self reload];
}

#pragma mark Layout

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskAllButUpsideDown;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.navigationController setNavigationBarHidden:
        UIInterfaceOrientationIsLandscape(self.interfaceOrientation) animated:animated];
}

- (void)willAnimateRotationToInterfaceOrientation:(UIInterfaceOrientation)orientation
                                         duration:(NSTimeInterval)duration {
    [super willAnimateRotationToInterfaceOrientation:orientation duration:duration];
    // The details screen on top needs its back button
    if (self.navigationController.topViewController != self) return;
    [self.navigationController setNavigationBarHidden:UIInterfaceOrientationIsLandscape(orientation)
                                             animated:NO];
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    if (self.view.bounds.size.width > self.view.bounds.size.height) [self layoutLandscape];
    else [self layoutPortrait];
}

/// Now playing above the list of stations.
- (void)layoutPortrait {
    CGSize size = self.view.bounds.size;
    self.table.hidden = self.detailsButton.hidden = NO;
    self.artView.frame = CGRectMake(8, 8, 128, 80);
    CGFloat x = 144, width = size.width - x - 8;
    [self place:self.titleLabel frame:CGRectMake(x, 6, width, 36) size:14 lines:2];
    [self place:self.stationLabel frame:CGRectMake(x, 42, width, 16) size:12 lines:1];
    [self place:self.pfmLabel frame:CGRectMake(x, 58, width, 16) size:12 lines:1];
    [self place:self.timeLabel frame:CGRectMake(x, 74, width, 14) size:11 lines:1];
    [self placeButtons:5 frame:CGRectMake(8, 96, size.width - 16, 36) size:12];
    self.table.frame = CGRectMake(0, 140, size.width, size.height - 140);
}

/// Only what is playing, large.
- (void)layoutLandscape {
    CGSize size = self.view.bounds.size;
    self.table.hidden = self.detailsButton.hidden = YES;
    CGFloat buttonTop = size.height - 16 - 52;
    // Program images are 480x300, which is 240x150 points on a Retina display
    self.artView.frame = CGRectMake(16, floor((buttonTop - 150) / 2), 240, 150);

    // Stack the texts and center them on the image
    CGFloat x = 272, width = size.width - x - 16, total = 0;
    NSArray *labels = @[self.titleLabel, self.stationLabel, self.pfmLabel, self.timeLabel];
    CGFloat sizes[] = {20, 16, 14, 14}, heights[4];
    NSInteger lines[] = {4, 1, 2, 2};
    for (NSUInteger i = 0; i < labels.count; i++) {
        UILabel *label = labels[i];
        [self place:label frame:CGRectZero size:sizes[i] lines:lines[i]];
        CGFloat height = label.text.length
            ? ceil([label sizeThatFits:CGSizeMake(width, CGFLOAT_MAX)].height) + 6 : 0;
        heights[i] = height;
        total += height;
    }
    CGFloat y = MAX(floor((buttonTop - total) / 2), 4);
    for (NSUInteger i = 0; i < labels.count; i++) {
        [labels[i] setFrame:CGRectMake(x, y, width, heights[i])];
        y += heights[i];
    }
    [self placeButtons:4 frame:CGRectMake(16, buttonTop, size.width - 32, 52) size:16];
}

- (void)place:(UILabel *)label frame:(CGRect)frame size:(CGFloat)size lines:(NSInteger)lines {
    label.font = [label.font fontWithSize:size];
    label.numberOfLines = lines;
    label.frame = frame;
}

- (void)placeButtons:(NSUInteger)count frame:(CGRect)frame size:(CGFloat)size {
    CGFloat step = (frame.size.width + 8) / count;
    for (NSUInteger i = 0; i < count; i++) {
        UIButton *button = self.buttons[i];
        button.frame = CGRectIntegral(CGRectMake(frame.origin.x + step * i, frame.origin.y,
                                                 step - 8, frame.size.height));
        button.titleLabel.font = [UIFont boldSystemFontOfSize:size];
    }
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self becomeFirstResponder];
}

- (BOOL)canBecomeFirstResponder { return YES; }

- (void)alert:(NSString *)title error:(NSError *)error {
    [[[UIAlertView alloc] initWithTitle:title message:error.localizedDescription delegate:nil
                      cancelButtonTitle:@"OK" otherButtonTitles:nil] show];
}

#pragma mark Programs

- (void)reload {
    [self.api authorize:^(NSError *error) {
        if (error) { [self alert:@"初期化に失敗しました" error:error]; return; }
        self.title = [NSString stringWithFormat:@"TinyRadi - %@", self.api.areaName];
        [self refresh];
    }];
}

- (void)refresh {
    if (!self.api.areaId) return;
    [self.api nowPrograms:^(NSArray *stations, NSError *error) {
        if (stations.count) self.stations = stations;
        else if (!self.stations) [self alert:@"番組表を取得できません" error:error];
        [self render];
        [self scheduleRefresh];
    }];
}

- (void)scheduleRefresh {
    [self.refreshTimer invalidate];
    NSDate *soonest = nil;
    for (Station *station in self.stations) {
        NSDate *to = [station currentProgramWithDelay:self.delay].to;
        if (to) soonest = soonest ? [soonest earlierDate:to] : to;
    }
    NSTimeInterval wait = soonest ? MAX([soonest timeIntervalSinceNow] + self.delay, 30) : 60;
    self.refreshTimer = [NSTimer scheduledTimerWithTimeInterval:wait target:self
        selector:@selector(refresh) userInfo:nil repeats:NO];
}

- (Station *)currentStation {
    for (Station *station in self.stations) {
        if ([station.stationId isEqual:self.stationId]) return station;
    }
    return nil;
}

#pragma mark Rendering

- (NSString *)status {
    return !self.wantsPlay ? @"一時停止" : self.loading ? @"読み込み中..." : @"再生中";
}

- (void)render {
    [self.table reloadData];
    Station *station = [self currentStation];
    Program *program = [station currentProgramWithDelay:self.delay];
    self.titleLabel.text = station ? program.title : @"再生停止中";
    self.stationLabel.text = station.name;
    self.pfmLabel.text = program.pfm;
    self.timeLabel.text = station
        ? [NSString stringWithFormat:@"%@  %@", program.timeText ?: @"", [self status]] : nil;
    [self.playButton setTitle:self.wantsPlay ? @"一時停止" : @"再生" forState:UIControlStateNormal];
    self.playButton.enabled = self.stopButton.enabled = station != nil;
    self.detailsButton.enabled = program != nil;

    if (program.programId != self.shownProgramId
        && ![program.programId isEqual:self.shownProgramId]) {
        self.shownProgramId = program.programId;
        self.artwork = nil;
        [self loadArtwork:program];
    }
    self.artView.image = self.artwork;
    [self.view setNeedsLayout]; // the landscape layout depends on the texts
    [self renderLockScreen:station program:program];
}

- (void)renderLockScreen:(Station *)station program:(Program *)program {
    if (!station) {
        [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = nil;
        return;
    }
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[MPMediaItemPropertyTitle] = program.title ?: @"";
    info[MPMediaItemPropertyArtist] = station.name ?: @"";
    if (self.artwork) {
        info[MPMediaItemPropertyArtwork] = [[MPMediaItemArtwork alloc] initWithImage:self.artwork];
    }
    [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = info;
}

- (void)loadArtwork:(Program *)program {
    NSURL *url = program.img.length ? [NSURL URLWithString:program.img] : nil;
    if (!url) return;
    NSString *programId = program.programId;
    [NSURLConnection sendAsynchronousRequest:[NSURLRequest requestWithURL:url]
        queue:[NSOperationQueue mainQueue]
        completionHandler:^(NSURLResponse *response, NSData *data, NSError *error) {
        if (error) NSLog(@"artwork failed: %@", error);
        UIImage *image = data ? [UIImage imageWithData:data] : nil;
        if (image && [programId isEqual:self.shownProgramId]) {
            self.artwork = image;
            [self render];
        }
    }];
}

- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    return self.stations.count;
}

- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [table dequeueReusableCellWithIdentifier:@"station"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                      reuseIdentifier:@"station"];
        CGFloat width = table.bounds.size.width - 20;
        Label(cell.contentView, CGRectMake(10, 5, width, 19), 15, YES).tag = 1;
        Label(cell.contentView, CGRectMake(10, 24, width, 15), 12, YES).tag = 2;
        Label(cell.contentView, CGRectMake(10, 39, width, 15), 12, NO).tag = 3;
    }
    Station *station = self.stations[path.row];
    BOOL current = [station.stationId isEqual:self.stationId];
    Program *program = [station currentProgramWithDelay:self.delay];
    NSArray *texts = @[program.title.length ? program.title : @"タイトルなし", station.name,
        [NSString stringWithFormat:@"%@  %@", program.timeText ?: @"",
         current ? [self status] : program.pfm ?: @""]];
    for (NSInteger i = 0; i < 3; i++) {
        UILabel *label = (UILabel *)[cell.contentView viewWithTag:i + 1];
        label.text = texts[i];
        label.textColor = current ? [UIColor whiteColor] : i ? [UIColor darkGrayColor] : [UIColor blackColor];
    }
    return cell;
}

- (void)tableView:(UITableView *)table willDisplayCell:(UITableViewCell *)cell
forRowAtIndexPath:(NSIndexPath *)path {
    BOOL current = [[self.stations[path.row] stationId] isEqual:self.stationId];
    cell.backgroundColor = current ? RGB(0x4c7faf) : [UIColor whiteColor];
}

- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:NO];
    NSString *stationId = [self.stations[path.row] stationId];
    if ([stationId isEqual:self.stationId]) [self toggle];
    else [self play:stationId];
}

- (void)showDetails {
    Station *station = [self currentStation];
    Program *program = [station currentProgramWithDelay:self.delay];
    if (!program) return;
    NSMutableString *html = [NSMutableString stringWithString:
        @"<meta name=viewport content='width=device-width'><style>body{font:14px sans-serif;"
        @"word-wrap:break-word}img{max-width:100%}h2{font-size:18px}</style>"];
    if (program.img.length) [html appendFormat:@"<p><img src=\"%@\"></p>", program.img];
    [html appendFormat:@"<h2>%@</h2><p>%@</p><p>%@</p>", program.title, station.name, program.timeText];
    if (program.pfm.length) [html appendFormat:@"<p>%@</p>", program.pfm];
    [html appendFormat:@"<div>%@%@</div>", program.desc, program.info];
    if (program.url.length) {
        [html appendFormat:@"<p>番組Webサイト: <a href=\"%@\">%@</a></p>", program.url, program.url];
    }
    DetailsController *details = [DetailsController new];
    details.title = @"番組詳細";
    details.html = html;
    [self.navigationController pushViewController:details animated:YES];
}

#pragma mark Playback

- (void)setItem:(AVPlayerItem *)item {
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    if (_item) {
        [_item removeObserver:self forKeyPath:@"status"];
        [_item removeObserver:self forKeyPath:@"playbackLikelyToKeepUp"];
        [center removeObserver:self name:AVPlayerItemFailedToPlayToEndTimeNotification object:_item];
        [center removeObserver:self name:AVPlayerItemDidPlayToEndTimeNotification object:_item];
    }
    _item = item;
    if (item) {
        [item addObserver:self forKeyPath:@"status" options:0 context:NULL];
        [item addObserver:self forKeyPath:@"playbackLikelyToKeepUp" options:0 context:NULL];
        [center addObserver:self selector:@selector(itemEnded:)
                       name:AVPlayerItemFailedToPlayToEndTimeNotification object:item];
        [center addObserver:self selector:@selector(itemEnded:)
                       name:AVPlayerItemDidPlayToEndTimeNotification object:item];
    }
}

- (void)teardown {
    self.generation++;
    [self.player pause];
    self.item = nil;
    self.player = nil;
    [self.proxy stop];
    self.proxy = nil;
    self.delay = 0;
}

- (void)play:(NSString *)stationId {
    self.attempt = 0;
    self.stationId = stationId;
    self.wantsPlay = YES;
    [self startStream];
}

- (void)startStream {
    [self teardown];
    self.loading = YES;
    self.pausedAt = nil;
    [self render];
    NSError *sessionError = nil;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryPlayback error:&sessionError];
    [session setActive:YES error:&sessionError];
    if (sessionError) NSLog(@"audio session: %@", sessionError);

    NSUInteger generation = self.generation;
    // Keeps the app running if the screen locks before the audio starts
    UIApplication *app = [UIApplication sharedApplication];
    __block UIBackgroundTaskIdentifier task = [app beginBackgroundTaskWithExpirationHandler:^{
        [app endBackgroundTask:task];
        task = UIBackgroundTaskInvalid;
    }];
    [self.api streamForStation:self.stationId attempt:self.attempt done:^(NSURL *url, NSError *error) {
        if (generation == self.generation) {
            if (url) self.proxy = [[StreamProxy alloc] initWithPlaylist:url];
            if (self.proxy) {
                self.item = [AVPlayerItem playerItemWithURL:self.proxy.url];
                self.player = [AVPlayer playerWithPlayerItem:self.item];
                if (self.wantsPlay) [self.player play];
            } else {
                [self retry:error];
            }
        }
        if (task != UIBackgroundTaskInvalid) [app endBackgroundTask:task];
    }];
}

- (void)retry:(NSError *)error {
    NSLog(@"stream failed (attempt %lu): %@", (unsigned long)self.attempt, error);
    if (!self.wantsPlay) { [self stop]; return; }
    if (++self.attempt < kMaxAttempts) {
        [self startStream];
    } else {
        [self stop];
        [self alert:@"再生に失敗しました" error:error];
    }
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change
                       context:(void *)context {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (object != self.item) return;
        if (self.item.status == AVPlayerItemStatusFailed) {
            [self retry:self.item.error];
        } else if (self.item.playbackLikelyToKeepUp) {
            self.loading = NO;
            self.attempt = 0;
            NSDate *date = [self.item currentDate];
            if (date) self.delay = MAX(-[date timeIntervalSinceNow], 0);
            NSLog(@"playing, delay %.1f s", self.delay);
            if (self.wantsPlay) [self.player play];
            [self render];
            [self scheduleRefresh];
        }
    });
}

- (void)itemEnded:(NSNotification *)note {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (note.object == self.item) {
            [self retry:note.userInfo[AVPlayerItemFailedToPlayToEndTimeErrorKey]];
        }
    });
}

- (void)pause {
    if (!self.stationId || !self.wantsPlay) return;
    self.wantsPlay = NO;
    self.pausedAt = [NSDate date];
    [self.player pause];
    [self render];
}

- (void)resume {
    if (!self.stationId || self.wantsPlay) return;
    self.wantsPlay = YES;
    // The live playlist only keeps a few segments, so start over after a long pause
    if (!self.player || -[self.pausedAt timeIntervalSinceNow] > kStalePause) {
        self.attempt = 0;
        [self startStream];
    } else {
        [self.player play];
        [self render];
    }
}

- (void)toggle {
    if (self.wantsPlay) [self pause];
    else [self resume];
}

- (void)stop {
    [self teardown];
    self.stationId = nil;
    self.wantsPlay = self.loading = NO;
    [self render];
}

- (void)trackBy:(NSInteger)offset {
    NSInteger count = self.stations.count;
    if (!count) return;
    Station *station = [self currentStation];
    NSInteger index = station ? (NSInteger)[self.stations indexOfObject:station] : (offset > 0 ? -1 : 0);
    [self play:[self.stations[(index + offset + count) % count] stationId]];
}

- (void)next { [self trackBy:1]; }
- (void)previous { [self trackBy:-1]; }

- (void)remoteControlReceivedWithEvent:(UIEvent *)event {
    if (event.type != UIEventTypeRemoteControl) return;
    switch (event.subtype) {
        case UIEventSubtypeRemoteControlPlay: [self resume]; break;
        case UIEventSubtypeRemoteControlPause: [self pause]; break;
        case UIEventSubtypeRemoteControlTogglePlayPause: [self toggle]; break;
        case UIEventSubtypeRemoteControlStop: [self stop]; break;
        case UIEventSubtypeRemoteControlNextTrack: [self next]; break;
        case UIEventSubtypeRemoteControlPreviousTrack: [self previous]; break;
        default: break;
    }
}

- (void)interrupted:(NSNotification *)note {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSUInteger type = [note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
        NSUInteger options = [note.userInfo[AVAudioSessionInterruptionOptionKey] unsignedIntegerValue];
        if (type == AVAudioSessionInterruptionTypeBegan) [self pause];
        else if (options & AVAudioSessionInterruptionOptionShouldResume) [self resume];
    });
}

- (void)routeChanged:(NSNotification *)note {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSUInteger reason = [note.userInfo[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue];
        if (reason == AVAudioSessionRouteChangeReasonOldDeviceUnavailable) [self pause];
    });
}

@end

#pragma mark - App

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
@end

@implementation AppDelegate
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)options {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    UINavigationController *nav = [[UINavigationController alloc]
        initWithRootViewController:[MainController new]];
    nav.navigationBar.barStyle = UIBarStyleBlack;
    self.window.rootViewController = nav;
    [self.window makeKeyAndVisible];
    [app beginReceivingRemoteControlEvents];
    return YES;
}
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, @"AppDelegate");
    }
}
