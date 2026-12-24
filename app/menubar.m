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
@property (strong) NSMenuItem *infoItem;
@property (strong) NSMenuItem *pingItem;
@property (strong) NSMenuItem *ringItem;
@property (strong) NSMenuItem *lockItem;
@property (strong) NSMenuItem *muteItem;
@property (strong) NSMenuItem *mediaItem;
@property (strong) NSMenuItem *fileItem;
@property (strong) NSMenuItem *smsItem;
@property (strong) NSMenuItem *replyItem;
@property (strong) NSMenuItem *dismissItem;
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
    self.infoItem = [[NSMenuItem alloc] initWithTitle:@"" action:nil keyEquivalent:@""];
    self.infoItem.enabled = NO;
    [self.menu addItem:self.infoItem];
    [self.menu addItem:[NSMenuItem separatorItem]];

    self.pingItem = [[NSMenuItem alloc] initWithTitle:@"Ping Phone…" action:@selector(pingPhone:) keyEquivalent:@""];
    self.pingItem.target = self;
    self.pingItem.enabled = NO;
    [self.menu addItem:self.pingItem];

    self.ringItem = [[NSMenuItem alloc] initWithTitle:@"Ring Phone" action:@selector(ringPhone:) keyEquivalent:@""];
    self.ringItem.target = self;
    self.ringItem.enabled = NO;
    [self.menu addItem:self.ringItem];

    self.lockItem = [[NSMenuItem alloc] initWithTitle:@"Lock Phone" action:@selector(lockPhone:) keyEquivalent:@""];
    self.lockItem.target = self;
    self.lockItem.enabled = NO;
    [self.menu addItem:self.lockItem];

    self.muteItem = [[NSMenuItem alloc] initWithTitle:@"Mute Phone Ringer" action:@selector(muteRinger:) keyEquivalent:@""];
    self.muteItem.target = self;
    self.muteItem.enabled = NO;
    [self.menu addItem:self.muteItem];

    self.mediaItem = [[NSMenuItem alloc] initWithTitle:@"Play/Pause Phone Media" action:@selector(toggleMedia:) keyEquivalent:@""];
    self.mediaItem.target = self;
    self.mediaItem.enabled = NO;
    [self.menu addItem:self.mediaItem];

    self.fileItem = [[NSMenuItem alloc] initWithTitle:@"Send File to Phone…" action:@selector(sendFile:) keyEquivalent:@""];
    self.fileItem.target = self;
    self.fileItem.enabled = NO;
    [self.menu addItem:self.fileItem];

    self.smsItem = [[NSMenuItem alloc] initWithTitle:@"Send SMS…" action:@selector(sendSMS:) keyEquivalent:@""];
    self.smsItem.target = self;
    self.smsItem.enabled = NO;
    [self.menu addItem:self.smsItem];

    self.replyItem = [[NSMenuItem alloc] initWithTitle:@"Reply to Latest Notification…" action:@selector(replyLatest:) keyEquivalent:@""];
    self.replyItem.target = self;
    self.replyItem.enabled = NO;
    [self.menu addItem:self.replyItem];

    self.dismissItem = [[NSMenuItem alloc] initWithTitle:@"Dismiss Latest Notification" action:@selector(dismissLatest:) keyEquivalent:@""];
    self.dismissItem.target = self;
    self.dismissItem.enabled = NO;
    [self.menu addItem:self.dismissItem];

    self.clipItem = [[NSMenuItem alloc] initWithTitle:@"Send Clipboard to Phone" action:@selector(sendClipboard:) keyEquivalent:@""];
    self.clipItem.target = self;
    self.clipItem.enabled = NO;
    [self.menu addItem:self.clipItem];

    NSMenuItem *downloads = [[NSMenuItem alloc] initWithTitle:@"Open Downloads Folder" action:@selector(openDownloads:) keyEquivalent:@""];
    downloads.target = self;
    [self.menu addItem:downloads];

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
            NSArray<NSString *> *lines = [r componentsSeparatedByString:@"\n"];
            NSString *first = lines.count > 0 ? lines[0] : @"";
            NSString *peer = [first stringByReplacingOccurrencesOfString:@"connected peer=" withString:@""];
            self.peer = peer;
            [self applyState:1 peer:peer];
            NSString *connectedTitle = [NSString stringWithFormat:@"Connected — %@", peer];
            if (![self.statusItem_entry.title isEqualToString:connectedTitle]) self.statusItem_entry.title = connectedTitle;
            NSMutableArray<NSString *> *extra = [NSMutableArray array];
            for (NSUInteger i = 1; i < lines.count; i++) {
                NSString *l = [lines[i] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (l.length > 0) [extra addObject:l];
            }
            NSString *joined = [extra componentsJoinedByString:@" · "];
            if (![self.infoItem.title isEqualToString:joined]) self.infoItem.title = joined;
            BOOL shouldHide = extra.count == 0;
            if (self.infoItem.hidden != shouldHide) self.infoItem.hidden = shouldHide;
        } else {
            self.connected = NO;
            self.peer = @"";
            [self applyState:0 peer:@""];
            self.infoItem.title = @"";
            self.infoItem.hidden = YES;
        }
        self.pingItem.enabled = self.connected;
        self.ringItem.enabled = self.connected;
        self.lockItem.enabled = self.connected;
        self.muteItem.enabled = self.connected;
        self.mediaItem.enabled = self.connected;
        self.fileItem.enabled = self.connected;
        self.smsItem.enabled = self.connected;
        self.clipItem.enabled = self.connected;
        self.replyItem.enabled = self.connected;
        self.dismissItem.enabled = self.connected;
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

- (void)lockPhone:(id)sender {
    if (!self.connected) return;
    ctl(@"lock");
}

- (void)muteRinger:(id)sender {
    if (!self.connected) return;
    ctl(@"mute");
}

- (void)sendFile:(id)sender {
    if (!self.connected) return;
    [NSApp activateIgnoringOtherApps:YES];
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = NO;
    panel.prompt = @"Send";
    if ([panel runModal] != NSModalResponseOK || !panel.URL) return;
    NSString *path = panel.URL.path;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *resp = ctl([@"sendfile\t" stringByAppendingString:path]);
        if (resp.length == 0 || ![resp hasPrefix:@"sent"]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSAlert *a = [[NSAlert alloc] init];
                a.messageText = @"File transfer";
                a.informativeText = resp.length ? resp : @"No response from btether";
                [a runModal];
            });
        }
    });
}

- (void)sendSMS:(id)sender {
    if (!self.connected) return;
    [NSApp activateIgnoringOtherApps:YES];
    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = @"Send SMS";
    a.informativeText = @"Send a text message through your phone.";
    [a addButtonWithTitle:@"Send"];
    [a addButtonWithTitle:@"Cancel"];
    NSView *v = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 300, 58)];
    NSTextField *num = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 32, 300, 24)];
    num.placeholderString = @"Phone number";
    NSTextField *msg = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 2, 300, 24)];
    msg.placeholderString = @"Message";
    [v addSubview:num];
    [v addSubview:msg];
    a.accessoryView = v;
    [a.window setInitialFirstResponder:num];
    if ([a runModal] != NSAlertFirstButtonReturn) return;
    NSString *number = [num.stringValue stringByReplacingOccurrencesOfString:@"\t" withString:@" "];
    NSString *text = [msg.stringValue stringByReplacingOccurrencesOfString:@"\t" withString:@" "];
    text = [text stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    if (number.length == 0 || text.length == 0) return;
    ctl([NSString stringWithFormat:@"sms\t%@\t%@", number, text]);
}

- (void)replyLatest:(id)sender {
    if (!self.connected) return;
    NSString *pair = ctl(@"latestnotif");
    if (pair.length == 0 || [pair isEqualToString:@"none"]) {
        NSAlert *a = [[NSAlert alloc] init];
        a.messageText = @"No notification to reply to";
        [a runModal];
        return;
    }
    NSArray<NSString *> *parts = [pair componentsSeparatedByString:@"\t"];
    NSString *nid = parts.count > 0 ? parts[0] : @"";
    NSString *rid = parts.count > 1 ? parts[1] : @"";
    if (nid.length == 0 || rid.length == 0) {
        NSAlert *a = [[NSAlert alloc] init];
        a.messageText = @"This notification does not offer an inline reply";
        [a runModal];
        return;
    }
    [NSApp activateIgnoringOtherApps:YES];
    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = @"Reply to Notification";
    a.informativeText = @"Your reply is sent through the phone's app.";
    [a addButtonWithTitle:@"Send"];
    [a addButtonWithTitle:@"Cancel"];
    NSTextField *f = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 280, 24)];
    f.placeholderString = @"Reply";
    a.accessoryView = f;
    [a.window setInitialFirstResponder:f];
    if ([a runModal] != NSAlertFirstButtonReturn) return;
    NSString *text = [f.stringValue stringByReplacingOccurrencesOfString:@"\t" withString:@" "];
    text = [text stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    if (text.length == 0) return;
    ctl([NSString stringWithFormat:@"notifreply\t%@\t%@", nid, text]);
}

- (void)dismissLatest:(id)sender {
    if (!self.connected) return;
    NSString *pair = ctl(@"latestnotif");
    if (pair.length == 0 || [pair isEqualToString:@"none"]) return;
    NSArray<NSString *> *parts = [pair componentsSeparatedByString:@"\t"];
    NSString *nid = parts.count > 0 ? parts[0] : @"";
    if (nid.length == 0) return;
    ctl([@"notifdismiss\t" stringByAppendingString:nid]);
}

- (void)openDownloads:(id)sender {
    NSString *p = [NSHomeDirectory() stringByAppendingPathComponent:@"Downloads"];
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:p]];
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
