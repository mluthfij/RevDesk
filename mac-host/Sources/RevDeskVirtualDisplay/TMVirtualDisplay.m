#import "TMVirtualDisplay.h"

#import <objc/runtime.h>
#import <string.h>

NSErrorDomain const TMVirtualDisplayErrorDomain = @"TMVirtualDisplay";

// Shapes of the private CoreGraphics classes we talk to (verified on macOS 27.2 by runtime
// introspection). Declared as protocols so the compiler knows the selectors and applies the
// normal ARC init-family ownership rules, while nothing links against the private symbols.
@protocol TMCGVirtualDisplay <NSObject>
- (nullable instancetype)initWithDescriptor:(id)descriptor;
- (BOOL)applySettings:(id)settings;
@end

@protocol TMCGVirtualDisplayMode <NSObject>
- (nullable instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)refreshRate;
@end

static NSError *TMMakeError(TMVirtualDisplayErrorCode code, NSString *detail) {
    return [NSError errorWithDomain:TMVirtualDisplayErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey : detail}];
}

static Class TMRequireClass(NSString *name, NSError **error) {
    Class cls = NSClassFromString(name);
    if (!cls && error) {
        *error = TMMakeError(TMVirtualDisplayErrorUnavailable,
                             [NSString stringWithFormat:@"private class %@ not found in CoreGraphics", name]);
    }
    return cls;
}

static BOOL TMRequireSelector(Class cls, SEL selector, NSError **error) {
    if ([cls instancesRespondToSelector:selector]) {
        return YES;
    }
    if (error) {
        *error = TMMakeError(TMVirtualDisplayErrorUnavailable,
                             [NSString stringWithFormat:@"%@ no longer responds to -%@",
                                                        NSStringFromClass(cls), NSStringFromSelector(selector)]);
    }
    return NO;
}

/// The mode initializer is the only call with scalar arguments that cannot go through KVC, so
/// its runtime type encoding must match what we pass (`unsigned int, unsigned int, double`).
static BOOL TMModeInitializerMatches(Class modeClass, NSError **error) {
    Method method = class_getInstanceMethod(modeClass, @selector(initWithWidth:height:refreshRate:));
    if (!method || method_getNumberOfArguments(method) != 5) {
        if (error) {
            *error = TMMakeError(TMVirtualDisplayErrorUnavailable,
                                 @"CGVirtualDisplayMode -initWithWidth:height:refreshRate: is missing");
        }
        return NO;
    }
    char width[8] = {0}, height[8] = {0}, rate[8] = {0};
    method_getArgumentType(method, 2, width, sizeof width);
    method_getArgumentType(method, 3, height, sizeof height);
    method_getArgumentType(method, 4, rate, sizeof rate);
    if (strcmp(width, @encode(uint32_t)) == 0 && strcmp(height, @encode(uint32_t)) == 0 &&
        strcmp(rate, @encode(double)) == 0) {
        return YES;
    }
    if (error) {
        *error = TMMakeError(TMVirtualDisplayErrorUnavailable,
                             [NSString stringWithFormat:@"CGVirtualDisplayMode initializer changed signature "
                                                        @"(width=%s height=%s refreshRate=%s)",
                                                        width, height, rate]);
    }
    return NO;
}

@implementation TMVirtualDisplay {
    id _display;
}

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
                                error:(NSError **)error {
    self = [super init];
    if (!self) {
        return nil;
    }

    Class descriptorClass = TMRequireClass(@"CGVirtualDisplayDescriptor", error);
    Class displayClass = descriptorClass ? TMRequireClass(@"CGVirtualDisplay", error) : Nil;
    Class modeClass = displayClass ? TMRequireClass(@"CGVirtualDisplayMode", error) : Nil;
    Class settingsClass = modeClass ? TMRequireClass(@"CGVirtualDisplaySettings", error) : Nil;
    if (!settingsClass) {
        return nil;
    }

    const SEL descriptorSetters[] = {
        @selector(setName:), @selector(setMaxPixelsWide:), @selector(setMaxPixelsHigh:),
        @selector(setSizeInMillimeters:), @selector(setVendorID:), @selector(setProductID:),
        @selector(setSerialNum:), @selector(setQueue:), @selector(setTerminationHandler:),
    };
    for (size_t i = 0; i < sizeof descriptorSetters / sizeof descriptorSetters[0]; i++) {
        if (!TMRequireSelector(descriptorClass, descriptorSetters[i], error)) {
            return nil;
        }
    }
    if (!TMRequireSelector(displayClass, @selector(initWithDescriptor:), error) ||
        !TMRequireSelector(displayClass, @selector(applySettings:), error) ||
        !TMRequireSelector(displayClass, NSSelectorFromString(@"displayID"), error) ||
        !TMRequireSelector(settingsClass, @selector(setModes:), error) ||
        !TMRequireSelector(settingsClass, @selector(setHiDPI:), error) ||
        !TMModeInitializerMatches(modeClass, error)) {
        return nil;
    }

    id descriptor = [[descriptorClass alloc] init];
    // KVC converts NSNumber / NSValue to each property's real scalar type.
    [descriptor setValue:name forKey:@"name"];
    [descriptor setValue:@(width) forKey:@"maxPixelsWide"];
    [descriptor setValue:@(height) forKey:@"maxPixelsHigh"];
    [descriptor setValue:[NSValue valueWithBytes:&sizeInMillimeters objCType:@encode(CGSize)]
                  forKey:@"sizeInMillimeters"];
    [descriptor setValue:@(vendorID) forKey:@"vendorID"];
    [descriptor setValue:@(productID) forKey:@"productID"];
    [descriptor setValue:@(serialNumber) forKey:@"serialNum"];
    [descriptor setValue:dispatch_get_main_queue() forKey:@"queue"];
    if (terminationHandler) {
        void (^handler)(void) = [terminationHandler copy];
        id block = ^(id __unused sender, id __unused display) {
            handler();
        };
        [descriptor setValue:block forKey:@"terminationHandler"];
    }

    id<TMCGVirtualDisplay> display = [(id<TMCGVirtualDisplay>)[displayClass alloc] initWithDescriptor:descriptor];
    if (!display) {
        if (error) {
            *error = TMMakeError(TMVirtualDisplayErrorCreationFailed,
                                 @"CGVirtualDisplay -initWithDescriptor: returned nil (WindowServer refused the display)");
        }
        return nil;
    }

    id<TMCGVirtualDisplayMode> mode =
        [(id<TMCGVirtualDisplayMode>)[modeClass alloc] initWithWidth:width height:height refreshRate:refreshRate];
    id settings = [[settingsClass alloc] init];
    if (!mode || !settings) {
        if (error) {
            *error = TMMakeError(TMVirtualDisplayErrorCreationFailed, @"could not build CGVirtualDisplay mode/settings");
        }
        return nil;
    }
    [settings setValue:@(hiDPI ? 1u : 0u) forKey:@"hiDPI"];
    [settings setValue:@[ mode ] forKey:@"modes"];

    if (![display applySettings:settings]) {
        if (error) {
            *error = TMMakeError(TMVirtualDisplayErrorCreationFailed,
                                 [NSString stringWithFormat:@"CGVirtualDisplay -applySettings: rejected %ux%u @ %.0f Hz%@",
                                                            width, height, refreshRate, hiDPI ? @" (HiDPI)" : @""]);
        }
        return nil;
    }

    CGDirectDisplayID displayID = [[(NSObject *)display valueForKey:@"displayID"] unsignedIntValue];
    if (displayID == kCGNullDirectDisplay) {
        if (error) {
            *error = TMMakeError(TMVirtualDisplayErrorCreationFailed, @"CGVirtualDisplay reported display ID 0");
        }
        return nil;
    }

    _display = display;
    _displayID = displayID;
    return self;
}

- (void)invalidate {
    _display = nil;  // dropping the last reference removes the display
}

- (void)dealloc {
    _display = nil;
}

@end
