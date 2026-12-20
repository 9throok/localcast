#import "VirtualDisplayShim.h"
#import <CoreGraphics/CoreGraphics.h>

// The interfaces of macOS's private virtual display classes, as Chromium declares them
// (ui/display/mac/test/virtual_display_mac_util.mm). Only messages are sent to them; the
// classes themselves are looked up at run time, so nothing links against private symbols.

@interface CGVirtualDisplayDescriptor : NSObject
@property(retain, nonatomic, nullable) dispatch_queue_t queue;
@property(retain, nonatomic) NSString *name;
@property(nonatomic) unsigned int maxPixelsHigh;
@property(nonatomic) unsigned int maxPixelsWide;
@property(nonatomic) CGSize sizeInMillimeters;
@property(nonatomic) unsigned int serialNum;
@property(nonatomic) unsigned int productID;
@property(nonatomic) unsigned int vendorID;
@property(copy, nonatomic, nullable) void (^terminationHandler)(id, id);
@property(nonatomic) CGPoint redPrimary;
@property(nonatomic) CGPoint greenPrimary;
@property(nonatomic) CGPoint bluePrimary;
@property(nonatomic) CGPoint whitePoint;
- (void)setDispatchQueue:(dispatch_queue_t)queue;
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property(retain, nonatomic) NSArray *modes;
@property(nonatomic) unsigned int hiDPI;
@end

@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property(readonly, nonatomic) unsigned int displayID;
@end

id LCVirtualDisplayCreate(NSString *name, unsigned int width, unsigned int height, double refreshRate,
                          BOOL hiDPI, unsigned int productID, unsigned int serialNumber,
                          double widthMM, double heightMM, dispatch_queue_t queue,
                          void (^onTerminate)(void),
                          NSString **error) {
    Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class displayClass = NSClassFromString(@"CGVirtualDisplay");
    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
    if (!descriptorClass || !displayClass || !modeClass || !settingsClass) {
        if (error) *error = @"This version of macOS has no virtual display support.";
        return nil;
    }

    unsigned int scale = hiDPI ? 2 : 1;
    CGVirtualDisplayDescriptor *descriptor = [[descriptorClass alloc] init];
    // Chromium and DeskPad set the queue with setDispatchQueue:; fall back to the property.
    if ([descriptor respondsToSelector:@selector(setDispatchQueue:)]) {
        [descriptor setDispatchQueue:queue];
    } else {
        descriptor.queue = queue;
    }
    descriptor.name = name;
    descriptor.maxPixelsWide = width * scale;
    descriptor.maxPixelsHigh = height * scale;
    descriptor.sizeInMillimeters = CGSizeMake(widthMM, heightMM);
    descriptor.vendorID = 0x4C43; // "LC"
    descriptor.productID = productID;
    descriptor.serialNum = serialNumber; // the same number lets macOS remember where the screen goes
    // Standard sRGB / Rec. 709 colour primaries and D65 white. macOS keeps a display without
    // them offline.
    descriptor.redPrimary = CGPointMake(0.640, 0.330);
    descriptor.greenPrimary = CGPointMake(0.300, 0.600);
    descriptor.bluePrimary = CGPointMake(0.150, 0.060);
    descriptor.whitePoint = CGPointMake(0.3127, 0.3290);
    descriptor.terminationHandler = ^(id display, id reason) {
        if (onTerminate) onTerminate();
    };

    CGVirtualDisplay *display = [[displayClass alloc] initWithDescriptor:descriptor];
    if (!display) {
        if (error) *error = @"macOS refused to create the virtual display.";
        return nil;
    }

    CGVirtualDisplaySettings *settings = [[settingsClass alloc] init];
    settings.hiDPI = hiDPI ? 1 : 0;
    settings.modes = @[ [[modeClass alloc] initWithWidth:width height:height refreshRate:refreshRate] ];
    if (![display applySettings:settings]) {
        if (error) *error = @"macOS refused the virtual display's size.";
        return nil;
    }
    return display;
}

unsigned int LCVirtualDisplayID(id display) {
    return ((CGVirtualDisplay *)display).displayID;
}
