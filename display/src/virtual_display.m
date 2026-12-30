// A minimal CGVirtualDisplay (private CoreGraphics API) wrapper: creates a
// virtual monitor at the requested size so macOS treats the phone session as a
// real second display (like an HDMI dummy plug), and releases it on stop.
// The class/method shapes were verified against the runtime on macOS 26
// (method type encodings probed from the private classes).

#import <Foundation/Foundation.h>
#include <dispatch/dispatch.h>

typedef struct {
    double x, y;
} VDPoint;
typedef struct {
    double width, height;
} VDSize;

@interface CGVirtualDisplayDescriptor : NSObject
@property (nonatomic) unsigned int vendorID;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int serialNumber;
@property (nonatomic, copy) NSString *name;
@property (nonatomic) VDSize sizeInMillimeters;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) VDPoint redPrimary;
@property (nonatomic) VDPoint greenPrimary;
@property (nonatomic) VDPoint bluePrimary;
@property (nonatomic) VDPoint whitePoint;
@property (nonatomic, copy) void (^terminationHandler)(id display);
@property (nonatomic) dispatch_queue_t queue;
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)w height:(unsigned int)h refreshRate:(double)r;
@property (readonly) unsigned int width;
@property (readonly) unsigned int height;
@property (readonly) double refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (nonatomic, copy) NSArray<CGVirtualDisplayMode *> *modes;
@property (nonatomic) unsigned int hiDPI;
@property (nonatomic) unsigned int rotation;
@property (nonatomic) double refreshDeadline;
@property (nonatomic) BOOL isReference;
@end

@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property (readonly) unsigned int displayID;
@end

/// Creates a virtual display with a single mode; the caller owns the returned
/// retained object (release with sc_release_virtual_display). NULL on failure.
void *sc_virtual_display_create(unsigned int width, unsigned int height, double refreshRate) {
    @autoreleasepool {
        CGVirtualDisplayDescriptor *desc = [[CGVirtualDisplayDescriptor alloc] init];
        if (!desc) return NULL;
        desc.vendorID = 0x4d48;
        desc.productID = 0x0001;
        desc.serialNumber = 0x2712;
        desc.name = @"SmartConnect Phone";
        double hmm = 73.0;
        double wmm = height > 0 ? hmm * (double)width / (double)height : 162.0;
        desc.sizeInMillimeters = (VDSize){wmm, hmm};
        desc.maxPixelsWide = width;
        desc.maxPixelsHigh = height;
        desc.redPrimary = (VDPoint){0.64, 0.33};
        desc.greenPrimary = (VDPoint){0.30, 0.60};
        desc.bluePrimary = (VDPoint){0.15, 0.06};
        desc.whitePoint = (VDPoint){0.3127, 0.3290};
        desc.terminationHandler = ^(id display) {
            NSLog(@"smartconnect-display: virtual display terminated %@", display);
        };

        CGVirtualDisplay *display = [[CGVirtualDisplay alloc] initWithDescriptor:desc];
        if (!display) return NULL;

        CGVirtualDisplayMode *mode = [[CGVirtualDisplayMode alloc] initWithWidth:width height:height refreshRate:refreshRate];
        CGVirtualDisplaySettings *settings = [[CGVirtualDisplaySettings alloc] init];
        settings.modes = @[mode];
        settings.hiDPI = 0;
        settings.rotation = 0;
        if (![display applySettings:settings]) return NULL;
        return (void *)CFBridgingRetain(display);
    }
}

unsigned int sc_virtual_display_id(void *ptr) {
    if (!ptr) return 0;
    return [(__bridge CGVirtualDisplay *)ptr displayID];
}

void sc_release_virtual_display(void *ptr) {
    if (!ptr) return;
    id display = CFBridgingRelease(ptr);
    display = nil;
    (void)display;
}
