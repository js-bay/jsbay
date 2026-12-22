#import "JSBayObjC.h"
#import <Foundation/Foundation.h>
#import <mach/mach_time.h>
#include <stdio.h>
#include <stdlib.h>

static uint64_t NowNs(void) {
    static mach_timebase_info_data_t info = {0, 0};
    if (info.denom == 0)
        mach_timebase_info(&info);
    return mach_continuous_time() * info.numer / info.denom;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        const char *backend = argc > 1 ? argv[1] : "quickjs_ng";
        NSError *error = nil;
        JSBayEngine *engine = [[JSBayEngine alloc] initWithIdentifier:1
                                               allowMainRunLoopAttach:YES
                                                                error:&error];
        if (!engine) {
            NSLog(@"ObjC engine create failed: %@", error);
            return 2;
        }
        JSBayPropertyKey *kx = [engine createKey:@"x" error:&error];
        JSBayPropertyKey *ky = [engine createKey:@"y" error:&error];
        if (!kx || !ky) {
            NSLog(@"ObjC key create failed: %@", error);
            return 3;
        }
        NSArray<JSBayPropertyKey *> *keys = @[kx, ky];
        double *rows = malloc(1024 * 2 * sizeof(double));
        if (!rows)
            return 4;
        for (size_t i = 0; i < 1024 * 2; ++i)
            rows[i] = (double)((i % 97) + 1) * 0.25;

        __block double checksum = 0.0;
        BOOL ok = [engine
            withTurn:^BOOL(JSBayTurnScope *scope, NSError **turnError) {
                if (![scope evaluate:@"globalThis.f2 = function(a, b) { return a + b; };"
                                      "globalThis.r2 = function(o) { return o.x + o.y; };"
                                      "true;"
                            filename:@"batch.js"
                               error:turnError])
                    return NO;
                uint64_t g = [scope globalLocalWithError:turnError];
                uint64_t f2 = [scope getProperty:@"f2" onObject:g error:turnError];
                uint64_t r2 = [scope getProperty:@"r2" onObject:g error:turnError];
                if (!g || !f2 || !r2)
                    return NO;

                const size_t sizes[] = {1, 16, 64, 65, 256, 1024};
                for (size_t si = 0; si < sizeof(sizes) / sizeof(sizes[0]); ++si) {
                    const size_t n = sizes[si];
                    const size_t iters = n <= 16 ? 4000 : (n <= 65 ? 1500 : (n <= 256 ? 600 : 250));
                    const size_t warmup = iters / 5;

                    for (size_t w = 0; w < warmup; ++w) {
                        for (size_t i = 0; i < n; ++i) {
                            uint64_t mark = 0;
                            if (![scope mark:&mark error:turnError])
                                return NO;
                            uint64_t obj = [scope newObjectWithError:turnError];
                            if (!obj)
                                return NO;
                            if (![scope setValue:[JSBayTurnScope numberLocal:rows[i * 2]]
                                          forKey:kx
                                        onObject:obj
                                           error:turnError] ||
                                ![scope setValue:[JSBayTurnScope numberLocal:rows[i * 2 + 1]]
                                          forKey:ky
                                        onObject:obj
                                           error:turnError])
                                return NO;
                            uint64_t res = [scope callFunction:r2
                                                     thisValue:g
                                                     arguments:&obj
                                                         count:1
                                                         error:turnError];
                            double v = 0.0;
                            if (![JSBayTurnScope isNumberLocal:res output:&v] &&
                                ![scope numberValueOfLocal:res output:&v error:turnError])
                                return NO;
                            checksum += v;
                            if (![scope rewindToMark:mark error:turnError])
                                return NO;
                        }
                    }
                    uint64_t bestTurn = UINT64_MAX;
                    for (int s = 0; s < 5; ++s) {
                        uint64_t t0 = NowNs();
                        for (size_t it = 0; it < iters; ++it) {
                            for (size_t i = 0; i < n; ++i) {
                                uint64_t mark = 0;
                                if (![scope mark:&mark error:turnError])
                                    return NO;
                                uint64_t obj = [scope newObjectWithError:turnError];
                                if (!obj)
                                    return NO;
                                if (![scope setValue:[JSBayTurnScope numberLocal:rows[i * 2]]
                                              forKey:kx
                                            onObject:obj
                                               error:turnError] ||
                                    ![scope setValue:[JSBayTurnScope numberLocal:rows[i * 2 + 1]]
                                              forKey:ky
                                            onObject:obj
                                               error:turnError])
                                    return NO;
                                uint64_t res = [scope callFunction:r2
                                                         thisValue:g
                                                         arguments:&obj
                                                             count:1
                                                             error:turnError];
                                double v = 0.0;
                                if (![JSBayTurnScope isNumberLocal:res output:&v] &&
                                    ![scope numberValueOfLocal:res output:&v error:turnError])
                                    return NO;
                                checksum += v;
                                if (![scope rewindToMark:mark error:turnError])
                                    return NO;
                            }
                        }
                        uint64_t dt = NowNs() - t0;
                        if (dt < bestTurn)
                            bestTurn = dt;
                    }
                    printf("{\"runner\":\"objc\",\"backend\":\"%s\",\"mode\":\"turn_loop\",\"n\":%"
                           "zu,\"iters\":%zu,\"ns_per_row\":%.3f}\n",
                           backend, n, iters, (double)bestTurn / ((double)iters * (double)n));

                    double out = 0.0;
                    for (size_t w = 0; w < warmup; ++w) {
                        for (size_t i = 0; i < n; ++i) {
                            if (![scope recordCallFunction:r2
                                                 thisValue:g
                                                      keys:keys
                                                    values:&rows[i * 2]
                                                sloppyThis:YES
                                                 outResult:&out
                                                     error:turnError])
                                return NO;
                            checksum += out;
                        }
                    }
                    uint64_t bestRec = UINT64_MAX;
                    for (int s = 0; s < 5; ++s) {
                        uint64_t t0 = NowNs();
                        for (size_t it = 0; it < iters; ++it) {
                            for (size_t i = 0; i < n; ++i) {
                                if (![scope recordCallFunction:r2
                                                     thisValue:g
                                                          keys:keys
                                                        values:&rows[i * 2]
                                                    sloppyThis:YES
                                                     outResult:&out
                                                         error:turnError])
                                    return NO;
                                checksum += out;
                            }
                        }
                        uint64_t dt = NowNs() - t0;
                        if (dt < bestRec)
                            bestRec = dt;
                    }
                    printf("{\"runner\":\"objc\",\"backend\":\"%s\",\"mode\":\"record_call_loop\","
                           "\"n\":%zu,\"iters\":%zu,\"ns_per_row\":%.3f}\n",
                           backend, n, iters, (double)bestRec / ((double)iters * (double)n));

                    for (size_t w = 0; w < warmup; ++w) {
                        if (![scope recordCallManyFunction:r2
                                                 thisValue:g
                                                      keys:keys
                                                    values:rows
                                                  runCount:n
                                                 f64Stride:2
                                                sloppyThis:YES
                                                 outResult:&out
                                                     error:turnError])
                            return NO;
                        checksum += out;
                    }
                    uint64_t bestRecMany = UINT64_MAX;
                    for (int s = 0; s < 5; ++s) {
                        uint64_t t0 = NowNs();
                        for (size_t it = 0; it < iters; ++it) {
                            if (![scope recordCallManyFunction:r2
                                                     thisValue:g
                                                          keys:keys
                                                        values:rows
                                                      runCount:n
                                                     f64Stride:2
                                                    sloppyThis:YES
                                                     outResult:&out
                                                         error:turnError])
                                return NO;
                            checksum += out;
                        }
                        uint64_t dt = NowNs() - t0;
                        if (dt < bestRecMany)
                            bestRecMany = dt;
                    }
                    printf("{\"runner\":\"objc\",\"backend\":\"%s\",\"mode\":\"record_call_many\","
                           "\"n\":%zu,\"iters\":%zu,\"ns_per_row\":%.3f}\n",
                           backend, n, iters, (double)bestRecMany / ((double)iters * (double)n));

                    for (size_t w = 0; w < warmup; ++w) {
                        if (![scope callManyFunction:f2
                                           thisValue:g
                                           arguments:rows
                                           callCount:n
                                         argcPerCall:2
                                          sloppyThis:YES
                                           outResult:&out
                                               error:turnError])
                            return NO;
                        checksum += out;
                    }
                    uint64_t bestCallMany = UINT64_MAX;
                    for (int s = 0; s < 5; ++s) {
                        uint64_t t0 = NowNs();
                        for (size_t it = 0; it < iters; ++it) {
                            if (![scope callManyFunction:f2
                                               thisValue:g
                                               arguments:rows
                                               callCount:n
                                             argcPerCall:2
                                              sloppyThis:YES
                                               outResult:&out
                                                   error:turnError])
                                return NO;
                            checksum += out;
                        }
                        uint64_t dt = NowNs() - t0;
                        if (dt < bestCallMany)
                            bestCallMany = dt;
                    }
                    printf("{\"runner\":\"objc\",\"backend\":\"%s\",\"mode\":\"call_many\",\"n\":%"
                           "zu,\"iters\":%zu,\"ns_per_row\":%.3f}\n",
                           backend, n, iters, (double)bestCallMany / ((double)iters * (double)n));
                }
                return YES;
            }
               error:&error];
        free(rows);
        [kx close:nil];
        [ky close:nil];
        [engine close:nil];
        fprintf(stderr, "objc checksum=%.3f\n", checksum);
        if (!ok) {
            NSLog(@"ObjC batch bench failed: %@", error);
            return 5;
        }
        return 0;
    }
}
