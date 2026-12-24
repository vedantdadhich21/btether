#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <UserNotifications/UserNotifications.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>
#include <malloc/malloc.h>

static NSImage *bt_sym(NSString *name, CGFloat pt, NSFontWeight weight, NSColor *color) {
    NSImage *base = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
    if (!base) return nil;
    NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:pt weight:weight];
    NSImageSymbolConfiguration *col = [NSImageSymbolConfiguration configurationWithHierarchicalColor:color];
    cfg = [cfg configurationByApplyingConfiguration:col];
    return [base imageWithSymbolConfiguration:cfg];
}

static void bt_draw_text(NSString *text, NSPoint pt, CGFloat size, NSFontWeight weight, NSColor *color, CGFloat maxWidth) {
    if (!text.length) return;
    NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
    ps.lineBreakMode = NSLineBreakByTruncatingTail;
    NSDictionary *attrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:size weight:weight],
        NSForegroundColorAttributeName: color,
        NSParagraphStyleAttributeName: ps
    };
    [text drawInRect:NSMakeRect(pt.x, pt.y, maxWidth, size * 1.35) withAttributes:attrs];
}

static void bt_draw_card(NSRect r, CGFloat radius) {
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:r xRadius:radius yRadius:radius];
    [[NSColor.labelColor colorWithAlphaComponent:0.055] setFill];
    [p fill];
    [[NSColor.labelColor colorWithAlphaComponent:0.10] setStroke];
    p.lineWidth = 0.8;
    [p stroke];
}

static void bt_draw_circle_icon(NSString *symbol, NSPoint center, CGFloat radius, NSColor *tint, NSColor *bg, NSColor *fg, CGFloat pt) {
    NSBezierPath *c = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(center.x - radius, center.y - radius, radius * 2, radius * 2)];
    [bg setFill];
    [c fill];
    NSImage *img = bt_sym(symbol, pt, NSFontWeightSemibold, fg);
    if (img) {
        NSSize sz = img.size;
        [img drawInRect:NSMakeRect(center.x - sz.width / 2, center.y - sz.height / 2, sz.width, sz.height) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
    }
}

@class BtPopoverView;
@class BtPopoverPanel;

@interface BTUI : NSObject <NSPopoverDelegate, UNUserNotificationCenterDelegate>
- (void)performUIKey:(NSString *)key;
- (void)sendCtl:(NSString *)cmd;
- (void)showPopover:(id)sender;
- (void)runStandalonePopoverAtX:(CGFloat)x topY:(CGFloat)topY;
- (void)refreshFromDaemon;
- (void)closePopoverAnimated;
@property (nonatomic, assign) BOOL closing;
@property (nonatomic, strong) NSTimer *fadeTimer;
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSPopover *popover;
@property (nonatomic, strong) BtPopoverView *popoverView;
@property (nonatomic, strong) NSTask *popoverTask;
@property (nonatomic, strong) BtPopoverPanel *panel;
@property (nonatomic, assign) BOOL standalone;
@property (nonatomic, assign) CGFloat anchorX;
@property (nonatomic, assign) CGFloat anchorTopY;
@property (nonatomic, strong) NSString *lastSymbol;
@property (nonatomic, strong) NSString *lastArtPath;
@property (nonatomic, assign) BOOL active;
@property (nonatomic, assign) BOOL connected;
@property (nonatomic, assign) BOOL playing;
@property (nonatomic, strong) NSString *peerName;
@property (nonatomic, strong) NSString *peerIP;
@property (nonatomic, strong) NSString *batteryText;
@property (nonatomic, strong) NSString *signalText;
@property (nonatomic, strong) NSString *mediaTitleText;
@property (nonatomic, strong) NSString *mediaArtistText;
@property (nonatomic, strong) NSString *callWho;
@property (nonatomic, assign) int callState;
@property (nonatomic, assign) BOOL canLock;
@property (nonatomic, assign) BOOL hasState;
@end

@interface BtPopoverPanel : NSPanel
@end
@implementation BtPopoverPanel
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

@interface BtPopoverView : NSView
@property (nonatomic, weak) BTUI *controller;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSValue *> *hitRects;
@property (nonatomic, copy) NSString *hoverKey;
@end

@implementation BtPopoverView
- (BOOL)isFlipped { return YES; }
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) { _hitRects = [NSMutableDictionary dictionary]; }
    return self;
}
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *ta in self.trackingAreas) [self removeTrackingArea:ta];
    NSTrackingArea *area = [[NSTrackingArea alloc] initWithRect:self.bounds options:(NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect) owner:self userInfo:nil];
    [self addTrackingArea:area];
}
- (void)mouseMoved:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    NSString *found = nil;
    for (NSString *key in self.hitRects) {
        NSRect r = [self.hitRects[key] rectValue];
        if (NSPointInRect(p, r)) { found = key; break; }
    }
    if (found != self.hoverKey && ![found isEqualToString:self.hoverKey]) {
        self.hoverKey = found;
        [self setNeedsDisplay:YES];
    }
}
- (void)mouseExited:(NSEvent *)event {
    if (self.hoverKey) { self.hoverKey = nil; [self setNeedsDisplay:YES]; }
}
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (void)keyDown:(NSEvent *)event {
    if (event.keyCode == 53) { [self.controller closePopoverAnimated]; return; }
    [super keyDown:event];
}
- (void)mouseDown:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    for (NSString *key in self.hitRects) {
        NSRect r = [self.hitRects[key] rectValue];
        if (NSPointInRect(p, r)) {
            [self.controller performUIKey:key];
            return;
        }
    }
}
- (void)drawRect:(NSRect)dirtyRect {
    BTUI *ui = self.controller;
    if (!ui) return;
    const CGFloat W = self.bounds.size.width;
    [self.hitRects removeAllObjects];
    NSColor *primary = NSColor.labelColor;
    NSColor *secondary = NSColor.secondaryLabelColor;
    NSColor *accent = NSColor.controlAccentColor;
    if (ui.standalone) {
        NSRect bg = NSInsetRect(self.bounds, 0.5, 0.5);
        NSBezierPath *bp = [NSBezierPath bezierPathWithRoundedRect:bg xRadius:14 yRadius:14];
        [[NSColor.windowBackgroundColor colorWithAlphaComponent:0.985] setFill];
        [bp fill];
        [[NSColor.labelColor colorWithAlphaComponent:0.14] setStroke];
        bp.lineWidth = 1.0;
        [bp stroke];
    }

    // Header
    bt_draw_text(@"btether", NSMakePoint(16, 11), 17, NSFontWeightBold, primary, 140);
    NSString *statusText = ui.connected ? @"Connected" : @"Not Connected";
    NSColor *stColor = ui.connected ? NSColor.systemGreenColor : secondary;
    NSDictionary *stAttrs = @{NSFontAttributeName:[NSFont systemFontOfSize:12 weight:NSFontWeightRegular], NSForegroundColorAttributeName:secondary};
    NSSize stSize = [statusText sizeWithAttributes:stAttrs];
    CGFloat sx = W - 16 - stSize.width;
    bt_draw_text(statusText, NSMakePoint(sx, 15), 12, NSFontWeightRegular, secondary, stSize.width + 2);
    [[stColor colorWithAlphaComponent:0.95] setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(sx - 13, 20, 7, 7)] fill];

    CGFloat y = 40;

    // Call card
    if (ui.connected && ui.callState == 1) {
        NSRect card = NSMakeRect(12, y, W - 24, 44);
        NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:card xRadius:14 yRadius:14];
        [[NSColor.systemOrangeColor colorWithAlphaComponent:0.14] setFill]; [p fill];
        [[NSColor.systemOrangeColor colorWithAlphaComponent:0.30] setStroke]; p.lineWidth = 0.8; [p stroke];
        bt_draw_circle_icon(@"phone.arrow.down.left.fill", NSMakePoint(card.origin.x + 24, card.origin.y + 22), 15, nil, [NSColor.systemOrangeColor colorWithAlphaComponent:0.22], NSColor.systemOrangeColor, 14);
        NSString *who = ui.callWho.length ? [NSString stringWithFormat:@"Incoming call — %@", ui.callWho] : @"Incoming call";
        bt_draw_text(who, NSMakePoint(card.origin.x + 46, card.origin.y + 8), 12.5, NSFontWeightSemibold, primary, card.size.width - 150);
        bt_draw_text(@"Ringing on your phone", NSMakePoint(card.origin.x + 46, card.origin.y + 24), 10.5, NSFontWeightRegular, secondary, card.size.width - 150);
        NSRect muteR = NSMakeRect(card.origin.x + card.size.width - 94, card.origin.y + 10, 82, 24);
        NSBezierPath *mb = [NSBezierPath bezierPathWithRoundedRect:muteR xRadius:7 yRadius:7];
        [[NSColor.systemOrangeColor colorWithAlphaComponent:0.9] setFill]; [mb fill];
        bt_draw_text(@"Mute Ringer", NSMakePoint(muteR.origin.x + 9, muteR.origin.y + 4.5), 11.5, NSFontWeightSemibold, NSColor.whiteColor, 70);
        self.hitRects[@"mute"] = [NSValue valueWithRect:muteR];
        y += 54;
    }

    // Device card
    NSRect dev = NSMakeRect(12, y, W - 24, 126);
    bt_draw_card(dev, 16);
    NSRect iconBg = NSMakeRect(dev.origin.x + 12, dev.origin.y + 12, 38, 38);
    [[accent colorWithAlphaComponent:0.14] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:iconBg xRadius:10 yRadius:10] fill];
    NSImage *phoneImg = bt_sym(ui.connected ? @"iphone.gen3" : @"iphone.slash", 22, NSFontWeightRegular, accent);
    if (phoneImg) {
        NSSize ps = phoneImg.size;
        [phoneImg drawInRect:NSMakeRect(iconBg.origin.x + (38 - ps.width)/2, iconBg.origin.y + (38 - ps.height)/2, ps.width, ps.height) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
    }
    bt_draw_text(ui.connected ? (ui.peerName.length ? ui.peerName : @"Phone") : @"Not Connected", NSMakePoint(dev.origin.x + 60, dev.origin.y + 13), 14.5, NSFontWeightSemibold, primary, dev.size.width - 74);
    NSMutableArray *bits = [NSMutableArray array];
    if (ui.connected) {
        if (ui.batteryText.length) [bits addObject:ui.batteryText];
        if (ui.signalText.length) [bits addObject:ui.signalText];
        if (!bits.count && ui.peerIP.length) [bits addObject:ui.peerIP];
    } else {
        [bits addObject:@"Waiting for your phone on Wi-Fi…"];
    }
    bt_draw_text([bits componentsJoinedByString:@"  ·  "], NSMakePoint(dev.origin.x + 60, dev.origin.y + 33), 11, NSFontWeightRegular, secondary, dev.size.width - 74);

    // Device actions
    NSMutableArray *actions = [NSMutableArray array];
    if (ui.connected) {
        [actions addObject:@[@"find", @"speaker.wave.3.fill", @"Find"]];
        [actions addObject:@[@"clip", @"doc.on.clipboard", @"Clipboard"]];
        [actions addObject:@[@"sendfiles", @"arrow.up.doc", @"Send Files"]];
        if (ui.canLock) [actions addObject:@[@"lock", @"lock.fill", @"Lock"]];
    }
    CGFloat actionTop = dev.origin.y + 62;
    if (actions.count) {
        CGFloat colW = (dev.size.width - 16) / (CGFloat)actions.count;
        for (NSUInteger i = 0; i < actions.count; i++) {
            NSArray *a = actions[i];
            NSPoint center = NSMakePoint(dev.origin.x + 8 + colW * (i + 0.5), actionTop + 19);
            NSString *key = a[0];
            BOOL hover = [self.hoverKey isEqualToString:key];
            NSColor *bg = [accent colorWithAlphaComponent:(hover ? 0.28 : 0.14)];
            bt_draw_circle_icon(a[1], center, 19, accent, bg, accent, 16);
            NSDictionary *lattrs = @{NSFontAttributeName:[NSFont systemFontOfSize:10 weight:NSFontWeightRegular], NSForegroundColorAttributeName:secondary};
            NSSize ls = [a[2] sizeWithAttributes:lattrs];
            bt_draw_text(a[2], NSMakePoint(center.x - ls.width/2, actionTop + 43), 10, NSFontWeightRegular, secondary, colW);
            self.hitRects[key] = [NSValue valueWithRect:NSMakeRect(center.x - colW/2, actionTop, colW, 64)];
        }
    } else {
        bt_draw_text(@"Waiting to connect…", NSMakePoint(dev.origin.x + 12, actionTop + 16), 11, NSFontWeightRegular, secondary, dev.size.width - 24);
    }
    y += dev.size.height + 10;

    // Now Playing card
    if (ui.connected && ui.mediaTitleText.length) {
        NSRect mc = NSMakeRect(12, y, W - 24, 62);
        bt_draw_card(mc, 14);
        NSRect artRect = NSMakeRect(mc.origin.x + 11, mc.origin.y + 11, 40, 40);
        NSImage *art = (ui.lastArtPath.length && [[NSFileManager defaultManager] fileExistsAtPath:ui.lastArtPath]) ? [[NSImage alloc] initWithContentsOfFile:ui.lastArtPath] : nil;
        [NSGraphicsContext saveGraphicsState];
        [[NSBezierPath bezierPathWithRoundedRect:artRect xRadius:7 yRadius:7] addClip];
        if (art) {
            [art drawInRect:artRect fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
        } else {
            [[NSColor.labelColor colorWithAlphaComponent:0.08] setFill];
            NSRectFill(artRect);
            NSImage *note = bt_sym(@"music.note", 17, NSFontWeightMedium, secondary);
            if (note) [note drawInRect:NSMakeRect(artRect.origin.x + 12, artRect.origin.y + 11, note.size.width, note.size.height) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
        }
        [NSGraphicsContext restoreGraphicsState];
        bt_draw_text(ui.mediaTitleText, NSMakePoint(mc.origin.x + 60, mc.origin.y + 12), 13, NSFontWeightMedium, primary, mc.size.width - 150);
        bt_draw_text(ui.mediaArtistText.length ? ui.mediaArtistText : @"Playing", NSMakePoint(mc.origin.x + 60, mc.origin.y + 31), 11, NSFontWeightRegular, secondary, mc.size.width - 150);
        NSPoint playC = NSMakePoint(mc.origin.x + mc.size.width - 68, mc.origin.y + 31);
        bt_draw_circle_icon(ui.playing ? @"pause.fill" : @"play.fill", playC, 15, accent, accent, NSColor.whiteColor, 13);
        self.hitRects[@"play"] = [NSValue valueWithRect:NSMakeRect(playC.x - 22, playC.y - 22, 44, 44)];
        NSPoint nextC = NSMakePoint(mc.origin.x + mc.size.width - 32, mc.origin.y + 31);
        bt_draw_circle_icon(@"forward.fill", nextC, 15, primary, [primary colorWithAlphaComponent:0.0], primary, 13);
        self.hitRects[@"next"] = [NSValue valueWithRect:NSMakeRect(nextC.x - 20, nextC.y - 20, 40, 40)];
        y += mc.size.height + 8;
    }

    // Menu rows
    NSArray *rows = @[
        @[@"open", @"macwindow", @"Open btether"],
        @[@"settings", @"gearshape", @"Open Settings / Window"],
        @[@"quit", @"power", @"Quit btether"]
    ];
    for (NSArray *row in rows) {
        NSRect rr = NSMakeRect(8, y, W - 16, 30);
        if ([self.hoverKey isEqualToString:row[0]]) {
            [[accent colorWithAlphaComponent:0.20] setFill];
            [[NSBezierPath bezierPathWithRoundedRect:rr xRadius:7 yRadius:7] fill];
        }
        NSImage *ic = bt_sym(row[1], 13.5, NSFontWeightMedium, [self.hoverKey isEqualToString:row[0]] ? accent : primary);
        if (ic) [ic drawInRect:NSMakeRect(16, y + 8, ic.size.width, ic.size.height) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
        bt_draw_text(row[2], NSMakePoint(40, y + 7), 13, NSFontWeightRegular, primary, W - 60);
        self.hitRects[row[0]] = [NSValue valueWithRect:rr];
        y += 31;
    }
    (void)y;
}
@end



static BTUI *g_bt_ui = nil;

@implementation BTUI
+ (instancetype)shared { if (!g_bt_ui) g_bt_ui = [[BTUI alloc] init]; return g_bt_ui; }

- (void)performUIKey:(NSString *)key {
    if ([key isEqualToString:@"find"]) [self sendCtl:@"ring"];
    else if ([key isEqualToString:@"clip"]) [self sendClipboard:nil];
    else if ([key isEqualToString:@"sendfiles"]) [self sendFiles:nil];
    else if ([key isEqualToString:@"lock"]) [self sendCtl:@"lock"];
    else if ([key isEqualToString:@"mute"]) [self sendCtl:@"mute"];
    else if ([key isEqualToString:@"play"]) [self sendCtl:@"media\ttoggle"];
    else if ([key isEqualToString:@"next"]) [self sendCtl:@"media\tnext"];
    else if ([key isEqualToString:@"open"]) { [self openMainWindow:nil]; [self closePopoverAnimated]; }
    else if ([key isEqualToString:@"settings"]) { [self openSettingsWindow:nil]; [self closePopoverAnimated]; }
    else if ([key isEqualToString:@"quit"]) { [self quitApp:nil]; [self closePopoverAnimated]; }
}

- (void)sendCtl:(NSString *)cmd {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) return;
        int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        struct timeval tv = { 5, 0 };
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        struct sockaddr_in a; memset(&a, 0, sizeof(a));
        a.sin_family = AF_INET; a.sin_port = htons(17416); a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (connect(fd, (struct sockaddr *)&a, sizeof(a)) == 0) {
            NSData *d = [[cmd stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
            send(fd, d.bytes, d.length, 0);
            char buf[1024];
            while (read(fd, buf, sizeof(buf)) > 0) {}
        }
        close(fd);
    });
}

- (void)launchHelperWithArgs:(NSArray<NSString *> *)args {
    NSString *app = [[[[[NSBundle mainBundle].executablePath stringByDeletingLastPathComponent] stringByDeletingLastPathComponent] stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
    NSString *helper = [app stringByAppendingPathComponent:@"Contents/Library/Helpers/BtetherWindow.app"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:helper]) return;
    NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
    if (args.count) cfg.arguments = args;
    [[NSWorkspace sharedWorkspace] openApplicationAtURL:[NSURL fileURLWithPath:helper] configuration:cfg completionHandler:nil];
}
- (void)openMainWindow:(id)sender { [self launchHelperWithArgs:@[]]; }
- (void)openSettingsWindow:(id)sender { [self launchHelperWithArgs:@[@"--section", @"settings"]]; }
- (void)quitApp:(id)sender {
    [self sendCtl:@"stop"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ exit(0); });
}
- (void)sendClipboard:(id)sender {
    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    NSString *s = [pb stringForType:NSPasteboardTypeString];
    if (!s.length) return;
    [pb clearContents];
    [pb setString:s forType:NSPasteboardTypeString];
}
- (void)sendFiles:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES; panel.canChooseDirectories = NO; panel.allowsMultipleSelection = YES; panel.prompt = @"Send";
    [NSApp activateIgnoringOtherApps:YES];
    if ([panel runModal] == NSModalResponseOK) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            for (NSURL *u in panel.URLs) {
                int fd = socket(AF_INET, SOCK_STREAM, 0);
                if (fd < 0) continue;
                struct timeval tv = { 10, 0 };
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
                struct sockaddr_in a; memset(&a, 0, sizeof(a));
                a.sin_family = AF_INET; a.sin_port = htons(17416); a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
                if (connect(fd, (struct sockaddr *)&a, sizeof(a)) == 0) {
                    NSData *d = [[NSString stringWithFormat:@"sendfile\t%@\n", u.path] dataUsingEncoding:NSUTF8StringEncoding];
                    send(fd, d.bytes, d.length, 0);
                    char buf[512]; while (read(fd, buf, sizeof(buf)) > 0) {}
                }
                close(fd);
            }
        });
    }
}

- (void)setupStatusItem {
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [NSApp finishLaunching];
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    NSImage *sym = bt_sym(@"antenna.radiowaves.left.and.right", 15, NSFontWeightRegular, NSColor.labelColor);
    sym.template = YES;
    self.statusItem.button.image = sym;
    self.statusItem.button.toolTip = @"btether";
    self.statusItem.button.target = self;
    self.statusItem.button.action = @selector(showPopover:);
    self.lastSymbol = @"antenna.radiowaves.left.and.right";
    self.active = YES;
}

- (void)showPopover:(id)sender {
    NSString *pidPath = [NSHomeDirectory() stringByAppendingPathComponent:@".cache/btether/popover.pid"];
    NSString *closePath = [NSHomeDirectory() stringByAppendingPathComponent:@".cache/btether/popover.close"];
    int existingPid = 0;
    NSString *pidRaw = [NSString stringWithContentsOfFile:pidPath encoding:NSUTF8StringEncoding error:nil];
    if (pidRaw.length) existingPid = pidRaw.intValue;
    if (existingPid > 0 && kill((pid_t)existingPid, 0) == 0) {
        [@"1" writeToFile:closePath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        return;
    }
    [[NSFileManager defaultManager] removeItemAtPath:pidPath error:nil];
    [[NSFileManager defaultManager] removeItemAtPath:closePath error:nil];
    // Snapshot current state so the popover paints immediately on launch.
    NSMutableString *snap = [NSMutableString string];
    [snap appendFormat:@"connected\t%d\n", self.connected ? 1 : 0];
    [snap appendFormat:@"peer_name\t%@\n", self.peerName ?: @""];
    [snap appendFormat:@"peer_ip\t%@\n", self.peerIP ?: @""];
    [snap appendFormat:@"battery\t%@\n", self.batteryText ?: @""];
    [snap appendFormat:@"signal\t%@\n", self.signalText ?: @""];
    [snap appendFormat:@"media_title\t%@\n", self.mediaTitleText ?: @""];
    [snap appendFormat:@"media_artist\t%@\n", self.mediaArtistText ?: @""];
    [snap appendFormat:@"media_playing\t%d\n", self.playing ? 1 : 0];
    [snap appendFormat:@"media_art\t%@\n", self.lastArtPath ?: @""];
    [snap appendFormat:@"call_who\t%@\n", self.callWho ?: @""];
    [snap appendFormat:@"call_state\t%d\n", self.callState];
    [snap appendFormat:@"can_lock\t%d\n", self.canLock ? 1 : 0];
    NSString *snapPath = [NSHomeDirectory() stringByAppendingPathComponent:@".cache/btether/popover_snapshot.tsv"];
    [snap writeToFile:snapPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    NSRect b = self.statusItem.button.bounds;
    NSRect wr = [self.statusItem.button.window convertRectToScreen:[self.statusItem.button convertRect:b toView:nil]];
    CGFloat x = NSMidX(wr);
    CGFloat topY = NSMinY(wr) - 4.0;
    NSString *exe = NSBundle.mainBundle.executablePath;
    NSTask *t = [[NSTask alloc] init];
    t.executableURL = [NSURL fileURLWithPath:exe];
    t.arguments = @[@"--popover", [NSString stringWithFormat:@"%.1f", x], [NSString stringWithFormat:@"%.1f", topY]];
    t.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    t.standardError = [NSFileHandle fileHandleWithNullDevice];
    __weak BTUI *weakSelf = self;
    t.terminationHandler = ^(NSTask *task) {
        dispatch_async(dispatch_get_main_queue(), ^{ if (weakSelf) weakSelf.popoverTask = nil; });
    };
    NSError *err = nil;
    if ([t launchAndReturnError:&err]) self.popoverTask = t;
}

- (CGFloat)preferredHeight {
    CGFloat h = 40.0 + 136.0 + 93.0 + 8.0;
    if (self.connected && self.callState == 1) h += 54.0;
    if (self.connected && self.mediaTitleText.length > 0) h += 70.0;
    return h;
}

- (void)refreshPopover {
    if (!self.popoverView) return;
    CGFloat h = [self preferredHeight];
    NSRect vf = NSMakeRect(0, 0, 344.0, h);
    [self.popoverView setFrame:vf];
    [self.popoverView setNeedsDisplay:YES];
    [self.popoverView displayIfNeeded];
    if (self.standalone && self.panel) {
        NSRect f = NSMakeRect(self.anchorX - 172.0, self.anchorTopY - h, 344.0, h);
        [self.panel setFrame:f display:YES];
    }
}

- (void)updateUI {
    if (!self.active) return;
    NSString *sym0 = self.connected ? @"antenna.radiowaves.left.and.right" : @"iphone.slash";
    if (self.statusItem && ![self.lastSymbol isEqualToString:sym0]) {
        self.lastSymbol = sym0;
        NSImage *bar0 = bt_sym(sym0, 15, NSFontWeightRegular, NSColor.labelColor);
        bar0.template = YES;
        self.statusItem.button.image = bar0;
    }
    if (!self.popoverView) return;
    [self refreshPopover];
}

- (void)popoverDidClose:(NSNotification *)notification {
}

- (NSString *)ctlRequest:(NSString *)req {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return @"";
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    struct timeval tv = { 1, 200000 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    struct sockaddr_in a; memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET; a.sin_port = htons(17416); a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&a, sizeof(a)) != 0) { close(fd); return @""; }
    NSData *d = [[req stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    send(fd, d.bytes, d.length, 0);
    NSMutableData *out = [NSMutableData data];
    char buf[4096];
    ssize_t n;
    while ((n = read(fd, buf, sizeof(buf))) > 0) [out appendBytes:buf length:(size_t)n];
    close(fd);
    return [[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding] ?: @"";
}

- (void)loadSnapshot {
    NSString *snapPath = [NSHomeDirectory() stringByAppendingPathComponent:@".cache/btether/popover_snapshot.tsv"];
    NSString *raw = [NSString stringWithContentsOfFile:snapPath encoding:NSUTF8StringEncoding error:nil];
    if (!raw.length) return;
    NSMutableDictionary *kv = [NSMutableDictionary dictionary];
    for (NSString *line in [raw componentsSeparatedByString:@"\n"]) {
        NSRange r = [line rangeOfString:@"\t"];
        if (r.location != NSNotFound) kv[[line substringToIndex:r.location]] = [line substringFromIndex:r.location + 1];
    }
    self.connected = [kv[@"connected"] intValue] != 0;
    self.peerName = kv[@"peer_name"] ?: @"";
    self.peerIP = kv[@"peer_ip"] ?: @"";
    self.batteryText = kv[@"battery"] ?: @"";
    self.signalText = kv[@"signal"] ?: @"";
    self.mediaTitleText = kv[@"media_title"] ?: @"";
    self.mediaArtistText = kv[@"media_artist"] ?: @"";
    self.playing = [kv[@"media_playing"] intValue] != 0;
    self.lastArtPath = kv[@"media_art"] ?: @"";
    self.callWho = kv[@"call_who"] ?: @"";
    self.callState = [kv[@"call_state"] intValue];
    self.canLock = [kv[@"can_lock"] intValue] != 0;
    self.hasState = YES;
}

- (void)fadeTo:(CGFloat)target duration:(NSTimeInterval)duration terminateOnEnd:(BOOL)terminateOnEnd {
    [self.fadeTimer invalidate];
    CGFloat start = self.panel.alphaValue;
    int steps = MAX(1, (int)(duration / 0.016));
    __block int step = 0;
    __weak BTUI *weakSelf = self;
    self.fadeTimer = [NSTimer timerWithTimeInterval:0.016 repeats:YES block:^(NSTimer *timer) {
        BTUI *strong = weakSelf;
        if (!strong || !strong.panel) { [timer invalidate]; return; }
        step++;
        CGFloat f = MIN(1.0, (CGFloat)step / (CGFloat)steps);
        strong.panel.alphaValue = start + (target - start) * f;
        if (step >= steps) {
            [timer invalidate];
            strong.fadeTimer = nil;
            if (terminateOnEnd) {
                NSString *pidPath = [NSHomeDirectory() stringByAppendingPathComponent:@".cache/btether/popover.pid"];
                [[NSFileManager defaultManager] removeItemAtPath:pidPath error:nil];
                [NSApp terminate:nil];
            }
        }
    }];
    [[NSRunLoop mainRunLoop] addTimer:self.fadeTimer forMode:NSRunLoopCommonModes];
}

- (void)closePopoverAnimated {
    if (!self.standalone || !self.panel || self.closing) { [NSApp terminate:nil]; return; }
    self.closing = YES;
    self.panel.ignoresMouseEvents = YES;
    [self fadeTo:0.0 duration:0.12 terminateOnEnd:YES];
}

- (void)refreshFromDaemon {
    NSString *statusRaw = [self ctlRequest:@"status"];
    NSString *stateRaw = [self ctlRequest:@"state"];
    NSArray<NSString *> *slines = [statusRaw componentsSeparatedByString:@"\n"];
    BOOL newConnected = slines.count > 0 && [slines[0] hasPrefix:@"connected"];
    NSMutableDictionary *kv = [NSMutableDictionary dictionary];
    for (NSString *line in slines) {
        NSRange r = [line rangeOfString:@"\t"];
        if (r.location != NSNotFound) kv[[line substringToIndex:r.location]] = [line substringFromIndex:r.location + 1];
    }
    for (NSString *line in [stateRaw componentsSeparatedByString:@"\n"]) {
        NSRange r = [line rangeOfString:@"\t"];
        if (r.location != NSNotFound) kv[[line substringToIndex:r.location]] = [line substringFromIndex:r.location + 1];
    }
    NSString *newPeerName = kv[@"peer_name"] ?: @"";
    NSString *newPeerIP = kv[@"peer_ip"] ?: @"";
    NSString *newBattery = kv[@"battery"] ?: @"";
    NSString *sig = kv[@"signal"] ?: @"";
    NSString *newSignal = @"";
    if (sig.length) {
        NSArray *sp = [sig componentsSeparatedByString:@" "];
        newSignal = sp.count ? sp[0] : sig;
    }
    NSString *newTitle = kv[@"media_title"] ?: @"";
    NSString *newArtist = kv[@"media_artist"] ?: @"";
    BOOL newPlaying = [kv[@"media_playing"] isEqualToString:@"true"];
    NSString *newArt = kv[@"media_art"] ?: @"";
    NSString *newCallWho = kv[@"call_who"] ?: @"";
    NSString *call = kv[@"call"] ?: @"";
    int newCallState = [call isEqualToString:@"ringing"] ? 1 : ([call isEqualToString:@"talking"] ? 2 : 0);
    NSString *caps = kv[@"peer_incoming_caps"] ?: @"";
    BOOL newCanLock = [caps containsString:@"kdeconnect.lock.request"];
    BOOL changed = !self.hasState || newConnected != self.connected ||
        ![newPeerName isEqualToString:self.peerName] || ![newPeerIP isEqualToString:self.peerIP] ||
        ![newBattery isEqualToString:self.batteryText] || ![newSignal isEqualToString:self.signalText] ||
        ![newTitle isEqualToString:self.mediaTitleText] || ![newArtist isEqualToString:self.mediaArtistText] ||
        newPlaying != self.playing || ![newArt isEqualToString:self.lastArtPath] ||
        ![newCallWho isEqualToString:self.callWho] || newCallState != self.callState || newCanLock != self.canLock;
    if (!changed) return;
    self.hasState = YES;
    self.connected = newConnected;
    self.peerName = newPeerName;
    self.peerIP = newPeerIP;
    self.batteryText = newBattery;
    self.signalText = newSignal;
    self.mediaTitleText = newTitle;
    self.mediaArtistText = newArtist;
    self.playing = newPlaying;
    self.lastArtPath = newArt;
    self.callWho = newCallWho;
    self.callState = newCallState;
    self.canLock = newCanLock;
    [self updateUI];
}

- (void)timerTick:(NSTimer *)timer {
    [self refreshFromDaemon];
}


- (void)runStandalonePopoverAtX:(CGFloat)x topY:(CGFloat)topY {
    self.standalone = YES;
    self.anchorX = x;
    self.anchorTopY = topY;
    self.active = YES;
    NSString *pidPath = [NSHomeDirectory() stringByAppendingPathComponent:@".cache/btether/popover.pid"];
    [[NSString stringWithFormat:@"%d", getpid()] writeToFile:pidPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    self.popoverView = [[BtPopoverView alloc] initWithFrame:NSMakeRect(0, 0, 344, 320)];
    self.popoverView.controller = self;
    [self loadSnapshot];
    if (!self.hasState) [self refreshFromDaemon];
    [self updateUI];
    CGFloat h = [self preferredHeight];
    [self.popoverView setFrame:NSMakeRect(0, 0, 344.0, h)];
    NSRect f = NSMakeRect(x - 172.0, topY - h, 344.0, h);
    self.panel = [[BtPopoverPanel alloc] initWithContentRect:f styleMask:(NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel) backing:NSBackingStoreBuffered defer:NO];
    self.panel.opaque = NO;
    self.panel.backgroundColor = NSColor.clearColor;
    self.panel.hasShadow = YES;
    self.panel.level = NSStatusWindowLevel;
    self.panel.animationBehavior = NSWindowAnimationBehaviorNone;
    self.panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
    self.panel.contentView = self.popoverView;
    [self.popoverView setFrame:NSMakeRect(0, 0, 344.0, h)];
    [self.panel setFrame:f display:YES];
    self.panel.delegate = self;
    self.panel.hidesOnDeactivate = NO;
    self.panel.becomesKeyOnlyIfNeeded = NO;
    __weak BTUI *weakSelf = self;
    NSEvent *mon = [NSEvent addGlobalMonitorForEventsMatchingMask:(NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown) handler:^(NSEvent *event) {
        BTUI *strong = weakSelf;
        if (!strong || !strong.panel) return;
        NSPoint p = NSEvent.mouseLocation;
        CGFloat screenH = NSScreen.mainScreen.frame.size.height;
        if (p.y > screenH - 46.0) return; // menu-bar/status-item clicks are toggled by the main process
        if (!NSPointInRect(p, strong.panel.frame)) {
            dispatch_async(dispatch_get_main_queue(), ^{ [strong closePopoverAnimated]; });
        }
    }];
    (void)mon;
    self.panel.alphaValue = 0.0;
    [self.panel orderFrontRegardless];
    [self.panel makeKeyWindow];
    [self fadeTo:1.0 duration:0.12 terminateOnEnd:NO];
    NSTimer *timer = [NSTimer timerWithTimeInterval:0.5 target:self selector:@selector(timerTick:) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    NSTimer *closeTimer = [NSTimer timerWithTimeInterval:0.06 target:self selector:@selector(checkCloseRequest:) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:closeTimer forMode:NSRunLoopCommonModes];
}

- (void)checkCloseRequest:(NSTimer *)timer {
    NSString *closePath = [NSHomeDirectory() stringByAppendingPathComponent:@".cache/btether/popover.close"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:closePath]) {
        [[NSFileManager defaultManager] removeItemAtPath:closePath error:nil];
        [timer invalidate];
        [self closePopoverAnimated];
    }
}

- (void)processAlerts {
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@".cache/btether/alerts.tsv"];
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    if (!attrs || [attrs[NSFileSize] unsignedLongLongValue] == 0) return;
    if (NSBundle.mainBundle.bundleIdentifier == nil) return;
    NSString *raw = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!raw.length) return;
    [@"" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    NSString *exe = NSBundle.mainBundle.executablePath;
    if (!exe.length) return;
    for (NSString *line in [raw componentsSeparatedByString:@"\n"]) {
        if (!line.length) continue;
        NSArray<NSString *> *parts = [line componentsSeparatedByString:@"\t"];
        if (parts.count < 2) continue;
        NSString *title = parts[1].length ? parts[1] : @"btether";
        NSString *body = parts.count > 2 ? [[parts subarrayWithRange:NSMakeRange(2, parts.count - 2)] componentsJoinedByString:@"\t"] : @"";
        NSTask *t = [[NSTask alloc] init];
        t.executableURL = [NSURL fileURLWithPath:exe];
        t.arguments = @[@"--notify", title, body ?: @""];
        t.standardOutput = [NSFileHandle fileHandleWithNullDevice];
        t.standardError = [NSFileHandle fileHandleWithNullDevice];
        t.terminationHandler = ^(NSTask *task) {};
        [t launchAndReturnError:nil];
    }
}

- (void)pump {
    if (!self.active) return;
    int n = 0;
    while (n < 40) {
        NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:[NSDate distantPast] inMode:NSDefaultRunLoopMode dequeue:YES];
        if (!e) break;
        [NSApp sendEvent:e];
        n++;
    }
    [NSApp updateWindows];
    static CFAbsoluteTime lastAlertCheck = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - lastAlertCheck > 0.35) { lastAlertCheck = now; [self processAlerts]; }
}
@end


int main(int argc, const char *argv[]) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];
        double x = argc > 1 ? atof(argv[1]) : 900.0;
        double y = argc > 2 ? atof(argv[2]) : 900.0;
        BTUI *ui = [BTUI shared];
        [ui runStandalonePopoverAtX:(CGFloat)x topY:(CGFloat)y];
        [NSApp run];
    }
    return 0;
}
