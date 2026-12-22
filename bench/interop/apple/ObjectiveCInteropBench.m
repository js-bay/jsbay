#import "JSBayObjC.h"
#import <Foundation/Foundation.h>
#import <mach/mach_time.h>

enum { kWarmup = 100, kIterations = 1000, kPayloadSize = 4096 };

static uint64_t Now(void) {
    return mach_continuous_time();
}
static uint64_t TicksToNanoseconds(uint64_t ticks) {
    mach_timebase_info_data_t info;
    mach_timebase_info(&info);
    return ticks * info.numer / info.denom;
}
static BOOL Number(JSBayTurnScope *scope, NSString *source, NSError **error) {
    uint64_t mark = 0;
    if (![scope mark:&mark error:error])
        return NO;
    uint64_t value = [scope evaluate:source filename:@"interop.js" error:error];
    if (!value) {
        (void)[scope rewindToMark:mark error:nil];
        return NO;
    }
    double output = 0;
    BOOL ok = ([JSBayTurnScope isNumberLocal:value output:&output] ||
               [scope numberValueOfLocal:value output:&output error:error]) &&
              output == 42;
    NSError *rewindError = nil;
    if (![scope rewindToMark:mark error:&rewindError]) {
        if (error && !*error)
            *error = rewindError;
        return NO;
    }
    return ok;
}
static uint64_t Measure(JSBayEngine *engine, NSString *source, NSError **error) {
    __block uint64_t elapsed = 0;
    BOOL ok = [engine
        withTurn:^BOOL(JSBayTurnScope *scope, NSError **turnError) {
            for (NSUInteger i = 0; i < kWarmup; ++i)
                if (!Number(scope, source, turnError))
                    return NO;
            uint64_t start = Now();
            for (NSUInteger i = 0; i < kIterations; ++i)
                if (!Number(scope, source, turnError))
                    return NO;
            elapsed = TicksToNanoseconds(Now() - start);
            return YES;
        }
           error:error];
    return ok ? elapsed : 0;
}
static void SetInvalidResult(NSError **error) {
    if (error && !*error)
        *error = [NSError errorWithDomain:NSCocoaErrorDomain code:1 userInfo:nil];
}
static BOOL TextJSON(JSBayTurnScope *scope, NSError **error) {
    uint64_t mark = 0;
    if (![scope mark:&mark error:error])
        return NO;
    uint64_t value =
        [scope evaluate:@"({text:'public interop',count:42})" filename:@"text-json.js" error:error];
    NSString *json = value ? [scope jsonValueOfLocal:value error:error] : nil;
    NSError *rewindError = nil;
    BOOL rewound = [scope rewindToMark:mark error:&rewindError];
#if defined(JSBAY_INTEROP_FAULT_EMPTY_JSON)
    json = nil;
#endif
    if (!rewound && error && !*error)
        *error = rewindError;
    if (!json || ![json isEqualToString:@"{\"text\":\"public interop\",\"count\":42}"] || !rewound) {
        SetInvalidResult(error);
        return NO;
    }
    return YES;
}
static BOOL BufferCopy(JSBayTurnScope *scope, NSData *input, NSError **error) {
    uint64_t mark = 0;
    if (![scope mark:&mark error:error])
        return NO;
    uint64_t value = [scope newArrayBuffer:input error:error];
    NSData *copy = value ? [scope dataValueOfLocal:value error:error] : nil;
    NSError *rewindError = nil;
    BOOL rewound = [scope rewindToMark:mark error:&rewindError];
#if defined(JSBAY_INTEROP_FAULT_WRONG_BUFFER)
    copy = [NSData data];
#endif
    if (!rewound && error && !*error)
        *error = rewindError;
    if (!copy || ![copy isEqualToData:input] || !rewound) {
        SetInvalidResult(error);
        return NO;
    }
    return YES;
}
static uint64_t MeasureTextJSON(JSBayEngine *engine, NSError **error) {
    __block uint64_t elapsed = 0;
    BOOL ok = [engine
        withTurn:^BOOL(JSBayTurnScope *scope, NSError **turnError) {
            for (NSUInteger i = 0; i < kWarmup; ++i)
                if (!TextJSON(scope, turnError))
                    return NO;
            uint64_t start = Now();
            for (NSUInteger i = 0; i < kIterations; ++i)
                if (!TextJSON(scope, turnError))
                    return NO;
            elapsed = TicksToNanoseconds(Now() - start);
            return YES;
        }
           error:error];
    return ok ? elapsed : 0;
}
static uint64_t MeasureBuffer(JSBayEngine *engine, NSData *input, NSError **error) {
    __block uint64_t elapsed = 0;
    BOOL ok = [engine
        withTurn:^BOOL(JSBayTurnScope *scope, NSError **turnError) {
            for (NSUInteger i = 0; i < kWarmup; ++i)
                if (!BufferCopy(scope, input, turnError))
                    return NO;
            uint64_t start = Now();
            for (NSUInteger i = 0; i < kIterations; ++i)
                if (!BufferCopy(scope, input, turnError))
                    return NO;
            elapsed = TicksToNanoseconds(Now() - start);
            return YES;
        }
           error:error];
    return ok ? elapsed : 0;
}
static BOOL LifecycleEval(JSBayEngine *engine, NSError **error) {
    return [engine
        withTurn:^BOOL(JSBayTurnScope *scope, NSError **turnError) {
            return Number(scope, @"42", turnError);
        }
           error:error];
}
static uint64_t Lifecycle(NSError **error) {
    for (NSUInteger i = 0; i < kWarmup; ++i) {
        JSBayEngine *engine = [[JSBayEngine alloc] initWithIdentifier:(int32_t)(1600000 + i)
                                              allowMainRunLoopAttach:YES
                                                                error:error];
        if (!engine || !LifecycleEval(engine, error) || ![engine close:error])
            return 0;
    }
    uint64_t start = Now();
    for (NSUInteger i = 0; i < 100; ++i) {
        JSBayEngine *engine = [[JSBayEngine alloc] initWithIdentifier:(int32_t)(1600100 + i)
                                              allowMainRunLoopAttach:YES
                                                                error:error];
        if (!engine || !LifecycleEval(engine, error) || ![engine close:error])
            return 0;
    }
    return TicksToNanoseconds(Now() - start);
}
int main(void) {
    @autoreleasepool {
        NSError *error = nil;
        JSBayEngine *engine = [[JSBayEngine alloc] initWithIdentifier:1500001 allowMainRunLoopAttach:YES error:&error];
        JSBayValue *binding =
            [engine bindLocal:@"benchCallback"
                     callback:^uint64_t(JSBayTurnScope *scope, uint64_t selfValue,
                                        const uint64_t *arguments, size_t argumentCount,
                                        NSError **callbackError) {
                         (void)scope;
                         (void)selfValue;
                         (void)arguments;
                         (void)argumentCount;
                         (void)callbackError;
                         return [JSBayTurnScope int32Local:42];
                     }
                        error:&error];
        if (!engine || !binding) {
            NSLog(@"Objective-C interop setup failed: engine=%@ binding=%@ error=%@", engine, binding, error);
            return 2;
        }
        uint64_t eval =
            error ? 0 : Measure(engine, @"var n=0; for(var i=0;i<64;i++)n+=i; 42", &error);
        uint64_t callback = error ? 0 : Measure(engine, @"benchCallback()", &error);
        uint8_t payload[kPayloadSize];
        memset(payload, 7, sizeof(payload));
        NSData *input = [NSData dataWithBytes:payload length:sizeof(payload)];
        uint64_t text = error ? 0 : MeasureTextJSON(engine, &error);
        uint64_t buffer = error ? 0 : MeasureBuffer(engine, input, &error);
        [binding close:nil];
        [engine close:nil];
        uint64_t life = error ? 0 : Lifecycle(&error);
        if (error || !eval || !callback || !text || !buffer || !life) {
            NSLog(@"Objective-C interop benchmark failed: %@", error);
            return 2;
        }
        printf("%llu %llu %llu %llu %llu\n", eval, callback, text, buffer, life);
        return 0;
    }
}
