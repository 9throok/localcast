#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Creates a virtual display with macOS's CGVirtualDisplay class (undocumented, in
/// CoreGraphics since macOS 11). The display exists for as long as the returned object is
/// alive; release it to remove the display. Returns nil, with a reason in `error`, if the class
/// is missing or macOS refuses the settings.
///
/// - width/height: the display's size in points. With `hiDPI`, it is backed by twice as many
///   pixels each way, like a Retina screen.
/// - productID/serialNumber: the screen's identity. macOS remembers each identity; one that
///   once failed to come online can stay refused, so callers retry with a new one.
/// - widthMM/heightMM: the physical size to declare. macOS 26 keeps some combinations of
///   size and pixel count offline.
/// - queue: where macOS delivers the display's events (Chromium uses the main queue).
/// - onTerminate: called on `queue` if macOS removes the display on its own.
id _Nullable LCVirtualDisplayCreate(NSString *name, unsigned int width, unsigned int height,
                                    double refreshRate, BOOL hiDPI, unsigned int productID,
                                    unsigned int serialNumber, double widthMM, double heightMM,
                                    dispatch_queue_t queue,
                                    void (^_Nullable onTerminate)(void),
                                    NSString *_Nullable *_Nullable error);

/// The CGDirectDisplayID of a display made by LCVirtualDisplayCreate.
unsigned int LCVirtualDisplayID(id display);

NS_ASSUME_NONNULL_END
