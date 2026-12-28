#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSErrorDomain const TMVirtualDisplayErrorDomain;

typedef NS_ERROR_ENUM(TMVirtualDisplayErrorDomain, TMVirtualDisplayErrorCode) {
    /// A private CoreGraphics class or selector is missing (API changed in this macOS release).
    TMVirtualDisplayErrorUnavailable = 1,
    /// The classes exist but the system refused to create or configure the display.
    TMVirtualDisplayErrorCreationFailed = 2,
};

/// Thin wrapper over the private `CGVirtualDisplay` API (macOS 11+).
///
/// Nothing links against the private symbols: classes are resolved with NSClassFromString,
/// every selector is checked first, scalar properties go through KVC (which converts to the
/// real ivar type), and the mode initializer is called with the argument types read from its
/// runtime type encoding. If Apple changes the API, init fails with an error naming exactly
/// which class or selector is missing instead of crashing.
@interface TMVirtualDisplay : NSObject

- (nullable instancetype)initWithName:(NSString *)name
                                width:(uint32_t)width
                               height:(uint32_t)height
                          refreshRate:(double)refreshRate
                                hiDPI:(BOOL)hiDPI
                    sizeInMillimeters:(CGSize)sizeInMillimeters
                             vendorID:(uint32_t)vendorID
                            productID:(uint32_t)productID
                         serialNumber:(uint32_t)serialNumber
                   terminationHandler:(nullable void (^)(void))terminationHandler
                                error:(NSError **)error NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

@property(nonatomic, readonly) CGDirectDisplayID displayID;

/// Releases the display; macOS removes it from the arrangement immediately.
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
