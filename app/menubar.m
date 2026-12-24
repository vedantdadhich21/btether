// btether menu bar: tiny AppKit status item that supervises the Blood daemon.
#import <Cocoa/Cocoa.h>
#import <arpa/inet.h>
#import <netinet/in.h>
#import <sys/socket.h>
#import <sys/time.h>
#import <unistd.h>
#import <string.h>

static NSString *ctl(NSString *req) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return nil;
    struct timeval tv = { 1, 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    struct sockaddr_in a;
    memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET;
    a.sin_port = htons(17416);
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&a, sizeof(a)) != 0) { close(fd); return nil; }
    NSData *d = [[req stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    if (write(fd, d.bytes, d.length) != (ssize_t)d.length) { close(fd); return nil; }
    NSMutableData *out = [NSMutableData data];
    char b[1024];
    ssize_t n;
    while ((n = read(fd, b, sizeof(b))) > 0) [out appendBytes:b length:(NSUInteger)n];
    close(fd);
    NSString *s = [[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding];
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

@interface AppDelegate : NSObject <NSApplicationDelegate>
@property (strong) NSStatusItem *item;
@property (strong) NSMenu *menu;
@property (strong) NSMenuItem *statusItem_entry;
@property (strong) NSMenuItem *pingItem;
@property (strong) NSMenuItem *ringItem;
@property (strong) NSMenuItem *mediaItem;
@property (strong) NSMenuItem *clipItem;
@property (strong) NSTimer *timer;
@property BOOL connected;
@property int state;
@property (copy) NSString *peer;
@property (strong) NSImage *imgOn;
@property (strong) NSImage *imgOff;
@property (strong) NSImage *imgWarn;
@end

@implementation AppDelegate

- (NSString *)daemonPath {
    NSString *p = [[NSBundle mainBundle] pathForResource:@"btether" ofType:nil];
    if (p && [[NSFileManager defaultManager] isExecutableFileAtPath:p]) return p;
    return @"/Users/vedantdadhich/btether/btether";
}

- (void)startDaemon {
    NSString *path = [self daemonPath];
    if (![[NSFileManager defaultManager] isExecutableFileAtPath:path]) return;
    NSTask *t = [[NSTask alloc] init];
    t.launchPath = path;
    t.currentDirectoryPath = [path stringByDeletingLastPathComponent];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:@"/tmp/btether.log"]) [fm createFileAtPath:@"/tmp/btether.log" contents:nil attributes:nil];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:@"/tmp/btether.log"];
    [fh seekToEndOfFile];
    t.standardOutput = fh;
    t.standardError = fh;
    @try { [t launch]; } @catch (NSException *e) { }
}

- (void)ensureDaemon {
    if (ctl(@"status") != nil) return;
    [self startDaemon];
    [NSThread sleepForTimeInterval:0.8];
}

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [self ensureDaemon];
    self.connected = NO;

    self.imgOn = [NSImage imageWithSystemSymbolName:@"iphone.gen3" accessibilityDescription:@"btether connected"];
    self.imgOff = [NSImage imageWithSystemSymbolName:@"iphone.slash" accessibilityDescription:@"btether disconnected"];
    if (!self.imgOff) self.imgOff = [NSImage imageWithSystemSymbolName:@"iphone" accessibilityDescription:@"btether"];
    self.imgWarn = [NSImage imageWithSystemSymbolName:@"exclamationmark.triangle" accessibilityDescription:@"btether daemon down"];
    self.imgOn.template = YES; self.imgOff.template = YES; self.imgWarn.template = YES;
    self.state = -1;
    self.item = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    self.item.button.image = self.imgOff;
    self.item.button.toolTip = @"btether";

    self.menu = [[NSMenu alloc] initWithTitle:@"btether"];
    self.menu.autoenablesItems = NO;
    self.statusItem_entry = [[NSMenuItem alloc] initWithTitle:@"btether — starting…" action:nil keyEquivalent:@""];
    self.statusItem_entry.enabled = NO;
    [self.menu addItem:self.statusItem_entry];
    [self.menu addItem:[NSMenuItem separatorItem]];

    self.pingItem = [[NSMenuItem alloc] initWithTitle:@"Ping Phone…" action:@selector(pingPhone:) keyEquivalent:@""];
    self.pingItem.target = self;
    self.pingItem.enabled = NO;
    [self.menu addItem:self.pingItem];

    self.ringItem = [[NSMenuItem alloc] initWithTitle:@"Ring Phone" action:@selector(ringPhone:) keyEquivalent:@""];
    self.ringItem.target = self;
    self.ringItem.enabled = NO;
    [self.menu addItem:self.ringItem];

    self.mediaItem = [[NSMenuItem alloc] initWithTitle:@"Play/Pause Phone Media" action:@selector(toggleMedia:) keyEquivalent:@""];
    self.mediaItem.target = self;
    self.mediaItem.enabled = NO;
    [self.menu addItem:self.mediaItem];

    self.clipItem = [[NSMenuItem alloc] initWithTitle:@"Send Clipboard to Phone" action:@selector(sendClipboard:) keyEquivalent:@""];
    self.clipItem.target = self;
    self.clipItem.enabled = NO;
    [self.menu addItem:self.clipItem];

    [self.menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *restart = [[NSMenuItem alloc] initWithTitle:@"Restart btether" action:@selector(restartDaemon:) keyEquivalent:@""];
    restart.target = self;
    [self.menu addItem:restart];
    NSMenuItem *quit = [[NSMenuItem alloc] initWithTitle:@"Quit btether" action:@selector(quitApp:) keyEquivalent:@"q"];
    quit.target = self;
    [self.menu addItem:quit];
    self.item.menu = self.menu;

    self.timer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self selector:@selector(refreshStatus:) userInfo:nil repeats:YES];
    [self refreshStatus:nil];
}

- (void)applyState:(int)st peer:(NSString *)peer {
    if (st == self.state && st != 1) return;
    self.state = st;
    if (st == -1) {
        self.statusItem_entry.title = @"Daemon not running — use Restart btether";
        self.item.button.image = self.imgWarn;
        self.item.button.toolTip = @"btether daemon down";
    } else if (st == 1) {
        self.statusItem_entry.title = [NSString stringWithFormat:@"Connected — %@", peer ?: @""];
        self.item.button.image = self.imgOn;
        self.item.button.toolTip = [NSString stringWithFormat:@"btether — %@", self.statusItem_entry.title];
    } else {
        self.statusItem_entry.title = @"Disconnected — waiting for phone on Wi-Fi";
        self.item.button.image = self.imgOff;
        self.item.button.toolTip = @"btether — waiting for phone";
    }
}

- (void)refreshStatus:(NSTimer *)t {
    @autoreleasepool {
        NSString *r = ctl(@"status");
        if (r == nil) {
            self.connected = NO;
            self.peer = @"";
            [self applyState:-1 peer:@""];
        } else if ([r hasPrefix:@"connected"]) {
            self.connected = YES;
            NSString *peer = [r stringByReplacingOccurrencesOfString:@"connected peer=" withString:@""];
            self.peer = peer;
            [self applyState:1 peer:peer];
            self.statusItem_entry.title = [NSString stringWithFormat:@"Connected — %@", peer];
        } else {
            self.connected = NO;
            self.peer = @"";
            [self applyState:0 peer:@""];
        }
        self.pingItem.enabled = self.connected;
        self.ringItem.enabled = self.connected;
        self.mediaItem.enabled = self.connected;
        self.clipItem.enabled = self.connected;
    }
}

- (void)pingPhone:(id)sender {
    if (!self.connected) return;
    [NSApp activateIgnoringOtherApps:YES];
    NSAlert *a = [[NSAlert alloc] init];
    [a setMessageText:@"Ping Phone"];
    [a setInformativeText:@"Send a KDE Connect ping notification to your phone."];
    [a addButtonWithTitle:@"Send"];
    [a addButtonWithTitle:@"Cancel"];
    NSTextField *f = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 260, 24)];
    f.placeholderString = @"Hello from Mac";
    f.stringValue = @"Hello from Mac";
    a.accessoryView = f;
    [a.window setInitialFirstResponder:f];
    if ([a runModal] == NSAlertFirstButtonReturn) {
        NSString *msg = [f.stringValue stringByReplacingOccurrencesOfString:@"\t" withString:@" "];
        msg = [msg stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
        if (msg.length == 0) msg = @"Hello from Mac";
        ctl([@"ping\t" stringByAppendingString:msg]);
    }
}

- (void)ringPhone:(id)sender {
    if (!self.connected) return;
    ctl(@"ring");
}

- (void)toggleMedia:(id)sender {
    if (!self.connected) return;
    ctl(@"media\ttoggle");
}

- (void)sendClipboard:(id)sender {
    if (!self.connected) return;
    NSString *clip = [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
    if (clip.length == 0) return;
    ctl([@"clip\t" stringByAppendingString:clip]);
}

- (void)restartDaemon:(id)sender {
    ctl(@"stop");
    [NSThread sleepForTimeInterval:0.4];
    [self startDaemon];
    [NSThread sleepForTimeInterval:0.7];
    [self refreshStatus:nil];
}

- (void)quitApp:(id)sender {
    ctl(@"stop");
    [NSApp terminate:nil];
}

- (void)applicationWillTerminate:(NSNotification *)note {
    [self.timer invalidate];
}

@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        AppDelegate *d = [[AppDelegate alloc] init];
        app.delegate = d;
        [app run];
    }
    return 0;
}
