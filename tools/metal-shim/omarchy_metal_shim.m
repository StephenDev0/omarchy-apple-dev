// Runtime Metal library loader shim for Linux-built Apple apps (omarchy-apple-dev).
//
// When Apple's offline `metal` compiler is unavailable on Linux, `tools/metal`
// bundles preprocessed Metal Shading Language (MSL) into `default.metallib`
// with a 12-byte header:
//   [0..4)  "OMSL"
//   [4..8)  uint32_le version (1)
//   [8..12) uint32_le metadata JSON byte length
//   [12..12+M) UTF-8 JSON metadata (std, math_mode, fast_math, defines)
//   [12+M..)   UTF-8 MSL source
//
// At app startup, this constructor swizzles MTLDevice library-loading methods
// using only public Objective-C runtime + Metal APIs. Real Apple `MTLB`
// libraries pass straight through to Apple's original implementation; `OMSL`
// libraries are compiled natively on-device via `newLibraryWithSource:options:error:`
// and cached per (device, file path).
//
// Compiled with -fno-objc-arc so Cocoa `new*` (+1 retained) ownership matches
// the Objective-C runtime ABI directly with zero ambiguity.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#import <stdint.h>
#import <stdlib.h>
#import <string.h>

typedef id (*OrigNoArgIMP)(id, SEL);
typedef id (*OrigObjErrIMP)(id, SEL, id, NSError **);

typedef struct {
    Class cls;
    SEL sel;
    IMP orig;
} OmarchyMetalHook;

#define OMARCHY_MAX_HOOKS 64
static OmarchyMetalHook g_hooks[OMARCHY_MAX_HOOKS];
static int g_hook_count = 0;
static NSMutableDictionary *g_library_cache = nil;

static IMP omarchy_find_orig(Class cls, SEL sel) {
    for (Class c = cls; c != Nil; c = class_getSuperclass(c)) {
        for (int i = 0; i < g_hook_count; i++) {
            if (g_hooks[i].cls == c && g_hooks[i].sel == sel) {
                return g_hooks[i].orig;
            }
        }
    }
    return NULL;
}

static uint32_t omarchy_read_u32_le(const uint8_t *p) {
    return ((uint32_t)p[0]) |
           ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) |
           ((uint32_t)p[3] << 24);
}

static void omarchy_apply_language_version(MTLCompileOptions *opts, NSString *stdStr) {
    if (![stdStr isKindOfClass:[NSString class]] || stdStr.length == 0) {
        return;
    }
    if ([stdStr containsString:@"3.2"]) {
#if defined(MTLLanguageVersion3_2) || __IPHONE_OS_VERSION_MAX_ALLOWED >= 180000 || __MAC_OS_X_VERSION_MAX_ALLOWED >= 150000
        if (@available(iOS 18.0, macOS 15.0, tvOS 18.0, visionOS 2.0, *)) {
            opts.languageVersion = MTLLanguageVersion3_2;
        }
#endif
    } else if ([stdStr containsString:@"3.1"]) {
        if (@available(iOS 17.0, macOS 14.0, tvOS 17.0, visionOS 1.0, *)) {
            opts.languageVersion = MTLLanguageVersion3_1;
        }
    } else if ([stdStr containsString:@"3.0"]) {
        if (@available(iOS 16.0, macOS 13.0, tvOS 16.0, *)) {
            opts.languageVersion = MTLLanguageVersion3_0;
        }
    } else if ([stdStr containsString:@"2.4"]) {
        if (@available(iOS 15.0, macOS 12.0, tvOS 15.0, *)) {
            opts.languageVersion = MTLLanguageVersion2_4;
        }
    } else if ([stdStr containsString:@"2.3"]) {
        if (@available(iOS 14.0, macOS 11.0, tvOS 14.0, *)) {
            opts.languageVersion = MTLLanguageVersion2_3;
        }
    } else if ([stdStr containsString:@"2.2"]) {
        opts.languageVersion = MTLLanguageVersion2_2;
    } else if ([stdStr containsString:@"2.1"]) {
        opts.languageVersion = MTLLanguageVersion2_1;
    } else if ([stdStr containsString:@"2.0"]) {
        opts.languageVersion = MTLLanguageVersion2_0;
    }
}

// Returns a +1 retained id<MTLLibrary> when the file is OMSL, or nil otherwise.
static id<MTLLibrary> omarchy_try_load_omsl(id<MTLDevice> device, NSURL *url, NSError **outError, BOOL *isOMSL) {
    *isOMSL = NO;
    if (!url || ![url isFileURL]) {
        return nil;
    }
    NSData *data = [NSData dataWithContentsOfURL:url options:0 error:nil];
    if (!data || data.length < 12) {
        return nil;
    }
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    if (memcmp(bytes, "OMSL", 4) != 0) {
        return nil;
    }
    *isOMSL = YES;

    NSString *normPath = url.standardizedURL.path ?: url.path;
    NSString *cacheKey = [NSString stringWithFormat:@"%p:%@", device, normPath];
    @synchronized (g_library_cache) {
        id<MTLLibrary> cached = [g_library_cache objectForKey:cacheKey];
        if (cached) {
            return [cached retain];
        }
    }

    uint32_t version = omarchy_read_u32_le(bytes + 4);
    uint32_t metaLen = omarchy_read_u32_le(bytes + 8);
    if (version != 1 || (NSUInteger)12 + (NSUInteger)metaLen > data.length) {
        if (outError) {
            *outError = [NSError errorWithDomain:@"OmarchyMetalShim"
                                            code:1
                                        userInfo:@{NSLocalizedDescriptionKey: @"Corrupt OMSL metallib header"}];
        }
        return nil;
    }

    MTLCompileOptions *opts = [[MTLCompileOptions alloc] init];
    if (metaLen > 0) {
        NSData *metaData = [NSData dataWithBytesNoCopy:(void *)(bytes + 12)
                                                length:metaLen
                                          freeWhenDone:NO];
        NSDictionary *meta = [NSJSONSerialization JSONObjectWithData:metaData options:0 error:nil];
        if ([meta isKindOfClass:[NSDictionary class]]) {
            omarchy_apply_language_version(opts, meta[@"std"]);

            NSString *mathMode = meta[@"math_mode"];
            NSNumber *fastMath = meta[@"fast_math"];
            BOOL useFast = fastMath ? [fastMath boolValue] : YES;
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 180000 || __MAC_OS_X_VERSION_MAX_ALLOWED >= 150000
            if (@available(iOS 18.0, macOS 15.0, tvOS 18.0, visionOS 2.0, *)) {
                if ([mathMode isKindOfClass:[NSString class]] && [mathMode isEqualToString:@"safe"]) {
                    opts.mathMode = MTLMathModeSafe;
                } else if ([mathMode isKindOfClass:[NSString class]] && [mathMode isEqualToString:@"relaxed"]) {
                    opts.mathMode = MTLMathModeRelaxed;
                } else {
                    opts.mathMode = useFast ? MTLMathModeFast : MTLMathModeSafe;
                }
            } else
#endif
            {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                opts.fastMathEnabled = useFast;
#pragma clang diagnostic pop
            }

            NSDictionary *defines = meta[@"defines"];
            if ([defines isKindOfClass:[NSDictionary class]] && defines.count > 0) {
                opts.preprocessorMacros = defines;
            }
        }
    }

    NSUInteger srcOffset = 12 + (NSUInteger)metaLen;
    NSString *source = [[NSString alloc] initWithBytes:(bytes + srcOffset)
                                                length:(data.length - srcOffset)
                                              encoding:NSUTF8StringEncoding];
    if (!source) {
        [opts release];
        if (outError) {
            *outError = [NSError errorWithDomain:@"OmarchyMetalShim"
                                            code:2
                                        userInfo:@{NSLocalizedDescriptionKey: @"Invalid UTF-8 in OMSL metallib"}];
        }
        return nil;
    }

    NSError *compileErr = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:source options:opts error:&compileErr];
    [source release];
    [opts release];

    if (!lib) {
        NSLog(@"[omarchy-metal] Failed to compile %@: %@", normPath, compileErr);
        if (outError) {
            *outError = compileErr;
        }
        return nil;
    }

    @synchronized (g_library_cache) {
        [g_library_cache setObject:lib forKey:cacheKey];
    }
    return lib; // already +1 retained from newLibraryWithSource:options:error:
}

static id omarchy_newDefaultLibrary(id self, SEL _cmd) {
    NSURL *url = [[NSBundle mainBundle] URLForResource:@"default" withExtension:@"metallib"];
    BOOL isOMSL = NO;
    id<MTLLibrary> lib = omarchy_try_load_omsl((id<MTLDevice>)self, url, NULL, &isOMSL);
    if (isOMSL) {
        return lib;
    }
    OrigNoArgIMP orig = (OrigNoArgIMP)omarchy_find_orig(object_getClass(self), _cmd);
    return orig ? orig(self, _cmd) : nil;
}

static id omarchy_newDefaultLibraryWithBundle(id self, SEL _cmd, NSBundle *bundle, NSError **error) {
    NSBundle *target = bundle ?: [NSBundle mainBundle];
    NSURL *url = [target URLForResource:@"default" withExtension:@"metallib"];
    BOOL isOMSL = NO;
    id<MTLLibrary> lib = omarchy_try_load_omsl((id<MTLDevice>)self, url, error, &isOMSL);
    if (isOMSL) {
        return lib;
    }
    OrigObjErrIMP orig = (OrigObjErrIMP)omarchy_find_orig(object_getClass(self), _cmd);
    return orig ? orig(self, _cmd, bundle, error) : nil;
}

static id omarchy_newLibraryWithURL(id self, SEL _cmd, NSURL *url, NSError **error) {
    BOOL isOMSL = NO;
    id<MTLLibrary> lib = omarchy_try_load_omsl((id<MTLDevice>)self, url, error, &isOMSL);
    if (isOMSL) {
        return lib;
    }
    OrigObjErrIMP orig = (OrigObjErrIMP)omarchy_find_orig(object_getClass(self), _cmd);
    return orig ? orig(self, _cmd, url, error) : nil;
}

static id omarchy_newLibraryWithFile(id self, SEL _cmd, NSString *filepath, NSError **error) {
    NSURL *url = filepath ? [NSURL fileURLWithPath:filepath] : nil;
    BOOL isOMSL = NO;
    id<MTLLibrary> lib = omarchy_try_load_omsl((id<MTLDevice>)self, url, error, &isOMSL);
    if (isOMSL) {
        return lib;
    }
    OrigObjErrIMP orig = (OrigObjErrIMP)omarchy_find_orig(object_getClass(self), _cmd);
    return orig ? orig(self, _cmd, filepath, error) : nil;
}

static void omarchy_hook_method(Class cls, SEL sel, IMP replacement) {
    if (g_hook_count >= OMARCHY_MAX_HOOKS) {
        return;
    }
    unsigned int mcount = 0;
    Method *methods = class_copyMethodList(cls, &mcount);
    if (!methods) {
        return;
    }
    Method found = NULL;
    for (unsigned int i = 0; i < mcount; i++) {
        if (method_getName(methods[i]) == sel) {
            found = methods[i];
            break;
        }
    }
    free(methods);
    if (!found) {
        return;
    }
    IMP orig = method_setImplementation(found, replacement);
    if (orig && orig != replacement) {
        g_hooks[g_hook_count].cls = cls;
        g_hooks[g_hook_count].sel = sel;
        g_hooks[g_hook_count].orig = orig;
        g_hook_count++;
    }
}

__attribute__((constructor))
static void omarchy_metal_shim_init(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        g_library_cache = [[NSMutableDictionary alloc] init];
        Protocol *mtlDeviceProto = @protocol(MTLDevice);
        unsigned int count = 0;
        Class *classes = objc_copyClassList(&count);
        if (!classes) {
            return;
        }
        SEL sDefault = @selector(newDefaultLibrary);
        SEL sBundle = @selector(newDefaultLibraryWithBundle:error:);
        SEL sURL = @selector(newLibraryWithURL:error:);
        SEL sFile = @selector(newLibraryWithFile:error:);
        for (unsigned int i = 0; i < count; i++) {
            Class cls = classes[i];
            if (!class_conformsToProtocol(cls, mtlDeviceProto)) {
                continue;
            }
            omarchy_hook_method(cls, sDefault, (IMP)omarchy_newDefaultLibrary);
            omarchy_hook_method(cls, sBundle, (IMP)omarchy_newDefaultLibraryWithBundle);
            omarchy_hook_method(cls, sURL, (IMP)omarchy_newLibraryWithURL);
            omarchy_hook_method(cls, sFile, (IMP)omarchy_newLibraryWithFile);
        }
        free(classes);
    });
}
