#import "jsbay.h"
#import "JSBayObjC.h"
#import "jsbay_sync.h"
#import <pthread.h>
#include <stdlib.h>
#include <string.h>

NSErrorDomain const JSBayErrorDomain = @"com.jsbay.error";
NSErrorUserInfoKey const JSBayExceptionValueKey = @"JSBayExceptionValue";

@class JSBayCallbackScope;
@interface JSBayEngine ()
@property(nonatomic) pthread_t owner;
@property(atomic) BOOL open;
@property(nonatomic) BOOL teardownPending;
@property(nonatomic) BOOL allowMainRunLoopAttach;
@property(nonatomic) BOOL synchronous;
@property(nonatomic) void *loopUserData;
@property(nonatomic) jsbay_status_t loopRestoreFailure;
@property(nonatomic, strong) NSMutableArray<JSBayCallbackScope *> *scopes;
- (nullable JSBayValue *)ownedValue:(uint64_t)handle;
- (BOOL)requireOpen:(NSError **)error;
- (BOOL)requireTurnOpen:(NSError **)error;
- (BOOL)requireOpenCrossThread:(NSError **)error;
- (BOOL)requireSame:(JSBayValue *)value error:(NSError **)error;
- (nullable JSBayValue *)valueResult:(jsbay_status_t)status
                               value:(uint64_t)value
                           exception:(uint64_t)exception
                               error:(NSError **)error;
- (BOOL)voidResult:(jsbay_status_t)status exception:(uint64_t)exception error:(NSError **)error;
- (JSBayCallbackScope *)beginCallbackScope;
- (void)endCallbackScope:(JSBayCallbackScope *)scope;
- (JSBayTurnScope *)borrowTurnScope:(jsbay_scope_t)scope;
- (void)returnTurnScope:(JSBayTurnScope *)turnScope;
@end

@interface JSBaySubmissionBinding : NSObject
@property(nonatomic, copy) JSBaySubmissionCompletion completion;
@end
@implementation JSBaySubmissionBinding
@end

static void JSBaySubmissionComplete(jsbay_engine_t engineHandle, jsbay_submission_status_t status,
                                    const uint8_t *errorData, size_t errorLength, void *userData) {
    (void)engineHandle;
    if (!userData)
        return;
    JSBaySubmissionBinding *binding = CFBridgingRelease(userData);
    NSData *error =
        errorLength ? [NSData dataWithBytes:errorData length:errorLength] : [NSData data];
    @try {
        binding.completion((JSBaySubmissionStatus)status, error);
    } @catch (NSException *unused) {
        (void)unused;
    }
}

@interface JSBayCacheOptions ()
@property(nonatomic) BOOL didHit;
@end

@interface JSBayShutdownStatus ()
@property(nonatomic, readwrite) JSBayShutdownPhase phase;
@property(nonatomic, readwrite) uint64_t remainingMilliseconds;
@end

@interface JSBayValue ()
@property(nonatomic, weak) JSBayEngine *engine;
@property(nonatomic) uint64_t handle;
@property(nonatomic) BOOL borrowed;
@property(nonatomic) BOOL closed;
- (instancetype)initWithEngine:(JSBayEngine *)engine
                        handle:(uint64_t)handle
                      borrowed:(BOOL)borrowed;
- (BOOL)usable:(NSError **)error;
- (BOOL)requireOwnedForConsume:(NSError **)error;
- (uint64_t)callbackHandleForEngine:(JSBayEngine *)engine error:(NSError **)error;
- (void)closeFromCallbackScope;
- (void)invalidateBorrowed;
@end

@interface JSBayCallbackScope : NSObject
@property(nonatomic, strong) NSMutableArray<JSBayValue *> *owned;
@property(nonatomic, strong) NSMutableArray<JSBayValue *> *borrowed;
@property(nonatomic, strong) NSMutableArray<NSNumber *> *borrowedHandles;
- (void)trackOwned:(JSBayValue *)value;
- (void)trackBorrowed:(JSBayValue *)value;
- (void)trackBorrowedHandle:(uint64_t)handle;
- (void)close;
@end

@interface JSBayBinding : NSObject
@property(nonatomic, weak) JSBayEngine *engine;
@property(nonatomic, copy) JSBayNativeCallback callback;
@end
static NSError *JSBayStatusError(jsbay_status_t status);
@implementation JSBayBinding
@end

@interface JSBayLocalBinding : NSObject
@property(nonatomic, weak) JSBayEngine *engine;
@property(nonatomic, copy) JSBayLocalCallback callback;
@end
@implementation JSBayLocalBinding
@end

@interface JSBayNumberBinding : NSObject
@property(nonatomic, copy) JSBayNumberCallback callback;
@end
@implementation JSBayNumberBinding
@end

@interface JSBaySyncBinding : NSObject
@property(nonatomic, weak) JSBayEngine *engine;
@property(nonatomic, copy) JSBaySyncStarter starter;
@end
@implementation JSBaySyncBinding
@end
@class JSBayLoopBinding;
@interface JSBayLoopTicket : NSObject
@property(nonatomic, weak) JSBayLoopBinding *binding;
@property(nonatomic) uint64_t generation;
@property(nonatomic) jsbay_loop_task_t task;
@property(nonatomic) void *taskData;
@end
@implementation JSBayLoopTicket
@end

static void JSBayInvokeLoopTask(void *userData) {
    JSBayLoopTicket *ticket = (__bridge JSBayLoopTicket *)userData;
    ticket.task(ticket.taskData);
}

@interface JSBayLoopBinding : NSObject
@property(nonatomic) CFRunLoopRef runLoop;
@property(nonatomic) NSLock *lock;
@property(nonatomic) CFRunLoopTimerRef timer;
@property(nonatomic) uint64_t generation;
@property(nonatomic) BOOL attached;
@property(nonatomic) uint64_t identifier;
- (instancetype)initWithRunLoop:(CFRunLoopRef)runLoop identifier:(uint64_t)identifier;
- (BOOL)scheduleAfter:(uint64_t)delay task:(jsbay_loop_task_t)task data:(void *)data;
- (void)cancel;
- (void)shutdown;
@end

@implementation JSBayLoopBinding
- (instancetype)initWithRunLoop:(CFRunLoopRef)runLoop identifier:(uint64_t)identifier {
    if ((self = [super init])) {
        _runLoop = (CFRunLoopRef)CFRetain(runLoop);
        _lock = [NSLock new];
        _attached = YES;
        _identifier = identifier;
    }
    return self;
}
- (void)dealloc {
    if (_timer)
        CFRelease(_timer);
    CFRelease(_runLoop);
}
- (BOOL)scheduleAfter:(uint64_t)delay task:(jsbay_loop_task_t)task data:(void *)data {
    [_lock lock];
    if (!_attached) {
        [_lock unlock];
        return NO;
    }
    uint64_t generation = ++_generation;
    [_lock unlock];
    CFRetain((__bridge CFTypeRef)self);
    CFRunLoopPerformBlock(_runLoop, kCFRunLoopCommonModes, ^{
        [self.lock lock];
        if (!self.attached || self.generation != generation) {
            [self.lock unlock];
            CFRelease((__bridge CFTypeRef)self);
            return;
        }
        if (_timer) {
            CFRunLoopTimerInvalidate(_timer);
            CFRelease(_timer);
            _timer = NULL;
        }
        JSBayLoopTicket *ticket = [JSBayLoopTicket new];
        ticket.binding = self;
        ticket.generation = generation;
        ticket.task = task;
        ticket.taskData = data;
        CFRunLoopTimerRef timer = CFRunLoopTimerCreateWithHandler(
            kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + ((CFTimeInterval)delay / 1000.0), 0,
            0, 0, ^(CFRunLoopTimerRef unused) {
                (void)unused;
                JSBayLoopBinding *binding = ticket.binding;
                [binding.lock lock];
                BOOL run = binding.attached && binding.generation == ticket.generation;
                if (run) {
                    CFRelease(binding->_timer);
                    binding->_timer = NULL;
                }
                [binding.lock unlock];
                if (run && jsbay_engine_with_access(binding.identifier, JSBayInvokeLoopTask,
                                                    (__bridge void *)ticket) == JSBAY_OK) {
                    (void)jsbay_engine_loop_status(binding.identifier);
                }
            });
        _timer = timer;
        CFRunLoopAddTimer(self.runLoop, timer, kCFRunLoopCommonModes);
        [self.lock unlock];
        CFRelease((__bridge CFTypeRef)self);
    });
    CFRunLoopWakeUp(_runLoop);
    return YES;
}
- (void)cancel {
    /* Soft cancel: drop pending timer only; keep attached so suspend/resume can schedule again. */
    [_lock lock];
    ++_generation;
    if (_timer) {
        CFRunLoopTimerInvalidate(_timer);
        CFRelease(_timer);
        _timer = NULL;
    }
    [_lock unlock];
}
- (void)shutdown {
    /* Hard teardown after detach/destroy. */
    [_lock lock];
    _attached = NO;
    ++_generation;
    if (_timer) {
        CFRunLoopTimerInvalidate(_timer);
        CFRelease(_timer);
        _timer = NULL;
    }
    [_lock unlock];
}
@end

static bool JSBayLoopSchedule(void *userData, uint64_t delay, jsbay_loop_task_t task,
                              void *taskData) {
    return [(__bridge JSBayLoopBinding *)userData scheduleAfter:delay task:task data:taskData];
}
static void JSBayLoopCancel(void *userData) {
    [(__bridge JSBayLoopBinding *)userData cancel];
}

@interface JSBaySyncCompletion ()
@property(nonatomic) uint64_t requestID;
@property(nonatomic) BOOL terminal;
@property(nonatomic, strong) NSLock *lock;
- (instancetype)initWithRequestID:(uint64_t)requestID;
@end
@implementation JSBaySyncCompletion
- (instancetype)initWithRequestID:(uint64_t)requestID {
    if ((self = [super init])) {
        _requestID = requestID;
        _lock = [NSLock new];
    }
    return self;
}
- (JSBayErrorCode)complete:(jsbay_status_t)outcome
                      kind:(jsbay_sync_payload_kind_t)kind
                      data:(NSData *)data {
    [_lock lock];
    @try {
        if (_terminal)
            return JSBayErrorStaleValue;
        if (!data)
            return JSBayErrorInvalidArgument;
        jsbay_status_t status = jsbay_sync_complete(
            _requestID, outcome, kind, (jsbay_utf8_t){.data = data.bytes, .len = data.length});
        if (status == JSBAY_OK || status == JSBAY_STALE_VALUE)
            _terminal = YES;
        return (JSBayErrorCode)status;
    } @finally {
        [_lock unlock];
    }
}
- (JSBayErrorCode)tryResolveString:(NSString *)value {
    NSData *data = [value dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
    if (!data)
        return JSBayErrorInvalidArgument;
    return [self complete:JSBAY_OK kind:JSBAY_SYNC_PAYLOAD_UTF8_STRING data:data];
}
- (JSBayErrorCode)tryResolveBytes:(NSData *)bytes {
    return [self complete:JSBAY_OK kind:JSBAY_SYNC_PAYLOAD_BYTES data:bytes ?: [NSData data]];
}
- (JSBayErrorCode)tryReject:(NSString *)message {
    NSData *data = [message dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
    if (!data)
        return JSBayErrorInvalidArgument;
    return [self complete:JSBAY_EXCEPTION kind:JSBAY_SYNC_PAYLOAD_UTF8_STRING data:data];
}
- (BOOL)resolveString:(NSString *)value error:(NSError **)error {
    JSBayErrorCode code = [self tryResolveString:value];
    if (code != JSBayErrorOK) {
        if (error)
            *error = JSBayStatusError((jsbay_status_t)code);
        return NO;
    }
    return YES;
}
- (BOOL)resolveBytes:(NSData *)bytes error:(NSError **)error {
    JSBayErrorCode code = [self tryResolveBytes:bytes];
    if (code != JSBayErrorOK) {
        if (error)
            *error = JSBayStatusError((jsbay_status_t)code);
        return NO;
    }
    return YES;
}
- (BOOL)reject:(NSString *)message error:(NSError **)error {
    JSBayErrorCode code = [self tryReject:message];
    if (code != JSBayErrorOK) {
        if (error)
            *error = JSBayStatusError((jsbay_status_t)code);
        return NO;
    }
    return YES;
}
@end

static NSError *JSBayStatusError(jsbay_status_t status) {
    return [NSError errorWithDomain:JSBayErrorDomain
                               code:status
                           userInfo:@{
                               NSLocalizedDescriptionKey :
                                   [NSString stringWithFormat:@"JsBay status %d", status]
                           }];
}
NSString *JSBayDescribeAndCloseException(NSError *exception, NSError **error) {
    if (error)
        *error = nil;
    JSBayValue *original = exception.userInfo[JSBayExceptionValueKey];
    if (!original) {
        if (error)
            *error = exception;
        return nil;
    }
    NSError *local = nil;
    if (![original requireOwnedForConsume:&local]) {
        if (error)
            *error = local;
        return nil;
    }
    NSString *description = [original stringValue:&local];
    if (description) {
        if (![original close:&local]) {
            if (error)
                *error = local;
            return nil;
        }
        return description;
    }
    JSBayValue *secondary = local.userInfo[JSBayExceptionValueKey];
    if (!secondary) {
        if (error)
            *error = local;
        return nil;
    }
    NSError *closeError = nil;
    BOOL secondaryClosed = [secondary close:&closeError];
    BOOL originalClosed = [original close:&closeError];
    if (!secondaryClosed || !originalClosed) {
        if (error)
            *error = closeError;
        return nil;
    }
    return @"JavaScript exception";
}
static BOOL JSBayUTF8Buffered(NSString *string, uint8_t *stackBuf, size_t stackCap,
                              NSData **storage, jsbay_utf8_t *output, NSError **error) {
    if (!string) {
        if (error)
            *error = JSBayStatusError(JSBAY_INVALID_ARGUMENT);
        return NO;
    }
    NSUInteger charLen = string.length;
    if (charLen == 0) {
        *storage = nil;
        *output = (jsbay_utf8_t){.data = NULL, .len = 0};
        return YES;
    }
    const char *cstr = CFStringGetCStringPtr((__bridge CFStringRef)string, kCFStringEncodingUTF8);
    if (cstr && (NSUInteger)strlen(cstr) == charLen) {
        *storage = nil;
        *output = (jsbay_utf8_t){.data = (const uint8_t *)cstr, .len = (size_t)charLen};
        return YES;
    }
    if (stackBuf && charLen <= stackCap) {
        NSUInteger used = 0;
        NSRange rem = NSMakeRange(0, 0);
        if ([string getBytes:stackBuf
                     maxLength:stackCap
                    usedLength:&used
                      encoding:NSUTF8StringEncoding
                       options:0
                         range:NSMakeRange(0, charLen)
                remainingRange:&rem] &&
            rem.length == 0) {
            *storage = nil;
            *output = (jsbay_utf8_t){.data = stackBuf, .len = (size_t)used};
            return YES;
        }
    }
    NSData *data = [string dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
    if (!data) {
        if (error)
            *error = [NSError
                errorWithDomain:JSBayErrorDomain
                           code:JSBAY_INVALID_ARGUMENT
                       userInfo:@{NSLocalizedDescriptionKey : @"text must be well-formed Unicode"}];
        return NO;
    }
    *storage = data;
    *output = (jsbay_utf8_t){.data = data.bytes, .len = data.length};
    return YES;
}
static BOOL JSBayUTF8(NSString *string, NSData **storage, jsbay_utf8_t *output, NSError **error) {
    uint8_t stack[512];
    if (!JSBayUTF8Buffered(string, stack, sizeof(stack), storage, output, error))
        return NO;
    if (!*storage && output->data == stack) {
        NSData *copied = [NSData dataWithBytes:stack length:output->len];
        *storage = copied;
        *output = (jsbay_utf8_t){.data = copied.bytes, .len = copied.length};
    }
    return YES;
}
static NSLock *JSBayEngineStateLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lock = [NSLock new];
    });
    return lock;
}

@implementation JSBayCacheOptions
@synthesize directory = _directory, version = _version, didHit = _didHit;
- (instancetype)initWithDirectory:(NSString *)directory version:(NSString *)version {
    if ((self = [super init])) {
        _directory = [directory copy];
        _version = [version copy];
    }
    return self;
}
@end

@implementation JSBayCallbackScope
- (instancetype)init {
    if ((self = [super init])) {
        _owned = [NSMutableArray array];
        _borrowed = [NSMutableArray array];
        _borrowedHandles = [NSMutableArray array];
    }
    return self;
}
- (void)trackOwned:(JSBayValue *)value {
    [_owned addObject:value];
}
- (void)trackBorrowed:(JSBayValue *)value {
    [_borrowed addObject:value];
}
- (void)trackBorrowedHandle:(uint64_t)handle {
    [_borrowedHandles addObject:@(handle)];
}
- (void)close {
    for (JSBayValue *value in _borrowed)
        [value invalidateBorrowed];
    for (NSNumber *boxed in _borrowedHandles)
        (void)jsbay_value_release(boxed.unsignedLongLongValue);
    for (JSBayValue *value in _owned)
        [value closeFromCallbackScope];
    [_borrowedHandles removeAllObjects];
    [_borrowed removeAllObjects];
    [_owned removeAllObjects];
}
@end

typedef BOOL (^JSBayRawTurnBlock)(jsbay_scope_t scope, NSError **error);
typedef struct {
    __unsafe_unretained JSBayRawTurnBlock block;
    CFTypeRef capturedError;
    BOOL ok;
} JSBayRawTurnContext;

static jsbay_status_t JSBayRawTurnTrampoline(jsbay_scope_t scope, void *userData) {
    JSBayRawTurnContext *ctx = (JSBayRawTurnContext *)userData;
    @autoreleasepool {
        NSError *inner = nil;
        ctx->ok = ctx->block(scope, &inner);
        if (!ctx->ok && inner && !ctx->capturedError)
            ctx->capturedError = CFBridgingRetain(inner);
    }
    return JSBAY_OK;
}

static BOOL JSBayRunTurn(JSBayEngine *engine, NSError **error, JSBayRawTurnBlock block) {
    if (![engine requireOpen:error])
        return NO;
    JSBayRawTurnContext ctx = {.block = block, .capturedError = NULL, .ok = NO};
    jsbay_status_t status = jsbay_engine_with_turn(engine.identifier, JSBayRawTurnTrampoline, &ctx);
    NSError *captured = ctx.capturedError ? CFBridgingRelease(ctx.capturedError) : nil;
    if (status != JSBAY_OK) {
        if (error)
            *error = JSBayStatusError(status);
        return NO;
    }
    if (!ctx.ok) {
        if (error)
            *error = captured ?: JSBayStatusError(JSBAY_INVALID_ARGUMENT);
        return NO;
    }
    return YES;
}

static BOOL JSBayTurnCheck(JSBayEngine *engine, jsbay_scope_t scope, jsbay_status_t status,
                           jsbay_local_t exception, NSError **error) {
    if (status == JSBAY_OK && !exception)
        return YES;
    if (status == JSBAY_EXCEPTION && exception) {
        jsbay_value_t retained = 0;
        jsbay_status_t rs = jsbay_local_retain(scope, exception, &retained);
        if (rs == JSBAY_OK && retained) {
            if (error)
                *error = [NSError
                    errorWithDomain:JSBayErrorDomain
                               code:JSBAY_EXCEPTION
                           userInfo:@{JSBayExceptionValueKey : [engine ownedValue:retained]}];
        } else if (error) {
            *error = JSBayStatusError(rs);
        }
        return NO;
    }
    if (error)
        *error = JSBayStatusError(status);
    return NO;
}

static JSBayValue *JSBayTurnRetainValue(JSBayEngine *engine, jsbay_scope_t scope,
                                        jsbay_status_t status, jsbay_local_t value,
                                        jsbay_local_t exception, NSError **error) {
    if (!JSBayTurnCheck(engine, scope, status, exception, error))
        return nil;
    jsbay_value_t retained = 0;
    jsbay_status_t rs = jsbay_local_retain(scope, value, &retained);
    if (rs != JSBAY_OK || !retained) {
        if (error)
            *error = JSBayStatusError(rs);
        return nil;
    }
    return [engine ownedValue:retained];
}

typedef jsbay_status_t (*JSBayLocalIntoFn)(jsbay_scope_t scope, jsbay_local_t value, uint8_t *dst,
                                           size_t cap, size_t *outLen, jsbay_local_t *outException);

static NSData *JSBayTurnExtractBytes(JSBayEngine *engine, jsbay_scope_t scope, jsbay_local_t value,
                                     JSBayLocalIntoFn fn, NSError **error) {
    uint8_t stack[4096];
    size_t needed = 0;
    jsbay_local_t exception = 0;
    jsbay_status_t s = fn(scope, value, stack, sizeof(stack), &needed, &exception);
    if (s == JSBAY_OK && !exception)
        return [NSData dataWithBytes:stack length:needed];
    if (s == JSBAY_INVALID_ARGUMENT && !exception && needed > sizeof(stack)) {
        NSMutableData *buf = [NSMutableData dataWithLength:needed];
        if (!buf) {
            if (error)
                *error = JSBayStatusError(JSBAY_OUT_OF_MEMORY);
            return nil;
        }
        size_t exact = 0;
        s = fn(scope, value, buf.mutableBytes, needed, &exact, &exception);
        if (!JSBayTurnCheck(engine, scope, s, exception, error))
            return nil;
        if (exact != needed)
            buf.length = exact;
        return buf;
    }
    (void)JSBayTurnCheck(engine, scope, s, exception, error);
    return nil;
}

static NSString *JSBayTurnExtractUTF8String(JSBayEngine *engine, jsbay_scope_t scope,
                                            jsbay_local_t value, JSBayLocalIntoFn fn,
                                            NSError **error) {
    uint8_t stack[4096];
    size_t needed = 0;
    jsbay_local_t exception = 0;
    jsbay_status_t s = fn(scope, value, stack, sizeof(stack), &needed, &exception);
    if (s == JSBAY_OK && !exception) {
        NSString *result = [[NSString alloc] initWithBytes:stack
                                                    length:needed
                                                  encoding:NSUTF8StringEncoding];
        if (!result && error)
            *error = [NSError
                errorWithDomain:JSBayErrorDomain
                           code:JSBAY_INVALID_ARGUMENT
                       userInfo:@{NSLocalizedDescriptionKey : @"js-bay returned invalid UTF-8"}];
        return result;
    }
    if (s == JSBAY_INVALID_ARGUMENT && !exception && needed > sizeof(stack)) {
        uint8_t *heap = malloc(needed);
        if (!heap) {
            if (error)
                *error = JSBayStatusError(JSBAY_OUT_OF_MEMORY);
            return nil;
        }
        size_t exact = 0;
        s = fn(scope, value, heap, needed, &exact, &exception);
        NSString *result = nil;
        if (JSBayTurnCheck(engine, scope, s, exception, error)) {
            result = [[NSString alloc] initWithBytes:heap
                                              length:exact
                                            encoding:NSUTF8StringEncoding];
            if (!result && error)
                *error =
                    [NSError errorWithDomain:JSBayErrorDomain
                                        code:JSBAY_INVALID_ARGUMENT
                                    userInfo:@{
                                        NSLocalizedDescriptionKey : @"js-bay returned invalid UTF-8"
                                    }];
        }
        free(heap);
        return result;
    }
    (void)JSBayTurnCheck(engine, scope, s, exception, error);
    return nil;
}

static NSString *JSBayDataToUTF8String(NSData *data, NSError **error) {
    if (!data)
        return nil;
    NSString *result = [[NSString alloc] initWithBytes:data.bytes
                                                length:data.length
                                              encoding:NSUTF8StringEncoding];
    if (!result && error)
        *error = [NSError
            errorWithDomain:JSBayErrorDomain
                       code:JSBAY_INVALID_ARGUMENT
                   userInfo:@{NSLocalizedDescriptionKey : @"js-bay returned invalid UTF-8"}];
    return result;
}

@implementation JSBayValue
- (instancetype)initWithEngine:(JSBayEngine *)engine
                        handle:(uint64_t)handle
                      borrowed:(BOOL)borrowed {
    if ((self = [super init])) {
        _engine = engine;
        _handle = handle;
        _borrowed = borrowed;
    }
    return self;
}
- (BOOL)usable:(NSError **)error {
    if (_closed || !_handle || !_engine || !_engine.open) {
        if (error)
            *error = JSBayStatusError(JSBAY_STALE_VALUE);
        return NO;
    }
    return [_engine requireOpen:error];
}
- (BOOL)requireOwnedForConsume:(NSError **)error {
    if (_borrowed) {
        if (error)
            *error = JSBayStatusError(_closed ? JSBAY_STALE_VALUE : JSBAY_INVALID_ARGUMENT);
        return NO;
    }
    return [self usable:error];
}
- (BOOL)close:(NSError **)error {
    if (_closed) {
        if (_borrowed) {
            if (error)
                *error = JSBayStatusError(JSBAY_STALE_VALUE);
            return NO;
        }
        return YES;
    }
    if (_borrowed) {
        if (error)
            *error = JSBayStatusError(JSBAY_INVALID_ARGUMENT);
        return NO;
    }
    if (!_engine || !_engine.open) {
        _closed = YES;
        _handle = 0;
        return YES;
    }
    if (![_engine requireOpen:error])
        return NO;
    jsbay_status_t status = jsbay_value_release(_handle);
    if (status != JSBAY_OK) {
        if (error)
            *error = JSBayStatusError(status);
        return NO;
    }
    _closed = YES;
    _handle = 0;
    return YES;
}
- (void)closeFromCallbackScope {
    if (_closed)
        return;
    if (!_borrowed && _engine.open)
        (void)jsbay_value_release(_handle);
    _closed = YES;
    _handle = 0;
}
- (void)invalidateBorrowed {
    if (_borrowed) {
        _closed = YES;
        _handle = 0;
    }
}
- (uint64_t)callbackHandleForEngine:(JSBayEngine *)engine error:(NSError **)error {
    if (![engine requireSame:self error:error])
        return 0;
    uint64_t copy = 0;
    jsbay_status_t status = jsbay_value_retain(_handle, &copy);
    if (status != JSBAY_OK) {
        if (error)
            *error = JSBayStatusError(status);
        return 0;
    }
    return copy;
}
- (nullable JSBayValue *)retainValue:(NSError **)error {
    if (![self usable:error])
        return nil;
    uint64_t copy = 0;
    jsbay_status_t status = jsbay_value_retain(_handle, &copy);
    if (status != JSBAY_OK) {
        if (error)
            *error = JSBayStatusError(status);
        return nil;
    }
    // Intentionally bypasses callback scope: retain is the explicit escape hatch.
    return [[JSBayValue alloc] initWithEngine:_engine handle:copy borrowed:NO];
}
- (BOOL)valueKind:(JSBayValueKind *)output error:(NSError **)error {
    if (!output || ![self usable:error])
        return NO;
    __block JSBayValueKind result = JSBayValueKindUndefined;
    if (!JSBayRunTurn(_engine, error, ^BOOL(jsbay_scope_t scope, NSError **outError) {
            jsbay_local_t local = 0;
            jsbay_status_t status = jsbay_local_import(scope, _handle, &local);
            if (!JSBayTurnCheck(_engine, scope, status, 0, outError))
                return NO;
            jsbay_value_kind_t kind = JSBAY_VALUE_UNDEFINED;
            status = jsbay_local_type(scope, local, &kind);
            if (!JSBayTurnCheck(_engine, scope, status, 0, outError))
                return NO;
            result = (JSBayValueKind)kind;
            return YES;
        }))
        return NO;
    *output = result;
    return YES;
}
- (BOOL)boolValue:(BOOL *)output error:(NSError **)error {
    if (!output || ![self usable:error])
        return NO;
    __block BOOL result = NO;
    if (!JSBayRunTurn(_engine, error, ^BOOL(jsbay_scope_t scope, NSError **outError) {
            jsbay_local_t local = 0;
            jsbay_status_t s = jsbay_local_import(scope, _handle, &local);
            if (!JSBayTurnCheck(_engine, scope, s, 0, outError))
                return NO;
            bool value = false;
            s = jsbay_local_to_bool(scope, local, &value);
            if (!JSBayTurnCheck(_engine, scope, s, 0, outError))
                return NO;
            result = value ? YES : NO;
            return YES;
        }))
        return NO;
    *output = result;
    return YES;
}
- (BOOL)numberValue:(double *)output error:(NSError **)error {
    if (!output || ![self usable:error])
        return NO;
    __block double result = 0;
    if (!JSBayRunTurn(_engine, error, ^BOOL(jsbay_scope_t scope, NSError **outError) {
            jsbay_local_t local = 0;
            jsbay_status_t s = jsbay_local_import(scope, _handle, &local);
            if (!JSBayTurnCheck(_engine, scope, s, 0, outError))
                return NO;
            double value = 0;
            s = jsbay_local_to_number(scope, local, &value);
            if (!JSBayTurnCheck(_engine, scope, s, 0, outError))
                return NO;
            result = value;
            return YES;
        }))
        return NO;
    *output = result;
    return YES;
}
- (nullable NSString *)text:(BOOL)json error:(NSError **)error {
    if (![self usable:error])
        return nil;
    __block NSString *result = nil;
    if (!JSBayRunTurn(_engine, error, ^BOOL(jsbay_scope_t scope, NSError **outError) {
            jsbay_local_t local = 0;
            jsbay_status_t s = jsbay_local_import(scope, _handle, &local);
            if (!JSBayTurnCheck(_engine, scope, s, 0, outError))
                return NO;
            NSData *data = JSBayTurnExtractBytes(
                _engine, scope, local, json ? jsbay_local_to_json_into : jsbay_local_to_utf8_into,
                outError);
            result = JSBayDataToUTF8String(data, outError);
            return result != nil;
        }))
        return nil;
    return result;
}
- (NSString *)stringValue:(NSError **)error {
    return [self text:NO error:error];
}
- (NSString *)jsonValue:(NSError **)error {
    return [self text:YES error:error];
}
- (NSData *)dataValue:(NSError **)error {
    if (![self usable:error])
        return nil;
    __block NSData *result = nil;
    if (!JSBayRunTurn(_engine, error, ^BOOL(jsbay_scope_t scope, NSError **outError) {
            jsbay_local_t local = 0;
            jsbay_status_t s = jsbay_local_import(scope, _handle, &local);
            if (!JSBayTurnCheck(_engine, scope, s, 0, outError))
                return NO;
            result = JSBayTurnExtractBytes(_engine, scope, local, jsbay_local_copy_buffer_into,
                                           outError);
            return result != nil;
        }))
        return nil;
    return result;
}
- (nullable JSBayValue *)valueForKey:(NSString *)key error:(NSError **)error {
    if (![self usable:error])
        return nil;
    NSData *data;
    jsbay_utf8_t utf8;
    if (!JSBayUTF8(key, &data, &utf8, error))
        return nil;
    __block JSBayValue *result = nil;
    if (!JSBayRunTurn(_engine, error, ^BOOL(jsbay_scope_t scope, NSError **outError) {
            jsbay_local_t target = 0;
            jsbay_status_t s = jsbay_local_import(scope, _handle, &target);
            if (!JSBayTurnCheck(_engine, scope, s, 0, outError))
                return NO;
            jsbay_local_t val = 0, ex = 0;
            s = jsbay_local_get(scope, target, utf8, &val, &ex);
            result = JSBayTurnRetainValue(_engine, scope, s, val, ex, outError);
            return result != nil;
        }))
        return nil;
    return result;
}
- (BOOL)setValue:(JSBayValue *)value forKey:(NSString *)key error:(NSError **)error {
    if (![self usable:error] || ![_engine requireSame:value error:error])
        return NO;
    NSData *data;
    jsbay_utf8_t utf8;
    if (!JSBayUTF8(key, &data, &utf8, error))
        return NO;
    return JSBayRunTurn(_engine, error, ^BOOL(jsbay_scope_t scope, NSError **outError) {
        jsbay_local_t target = 0, localVal = 0;
        jsbay_status_t s = jsbay_local_import(scope, _handle, &target);
        if (!JSBayTurnCheck(_engine, scope, s, 0, outError))
            return NO;
        s = jsbay_local_import(scope, value.handle, &localVal);
        if (!JSBayTurnCheck(_engine, scope, s, 0, outError))
            return NO;
        jsbay_local_t ex = 0;
        s = jsbay_local_set(scope, target, utf8, localVal, &ex);
        return JSBayTurnCheck(_engine, scope, s, ex, outError);
    });
}
- (nullable JSBayValue *)callWithThis:(JSBayValue *)thisValue
                            arguments:(NSArray<JSBayValue *> *)arguments
                                error:(NSError **)error {
    if (![self usable:error])
        return nil;
    if (thisValue && ![_engine requireSame:thisValue error:error])
        return nil;
    for (JSBayValue *arg in arguments)
        if (![_engine requireSame:arg error:error])
            return nil;
    NSUInteger count = arguments.count;
    jsbay_local_t stackHandles[8];
    jsbay_local_t *handles =
        count == 0 ? NULL : (count <= 8 ? stackHandles : calloc(count, sizeof(jsbay_local_t)));
    if (count > 8 && !handles) {
        if (error)
            *error = JSBayStatusError(JSBAY_OUT_OF_MEMORY);
        return nil;
    }
    __block JSBayValue *result = nil;
    JSBayRunTurn(_engine, error, ^BOOL(jsbay_scope_t scope, NSError **outError) {
        jsbay_local_t fn = 0;
        jsbay_status_t s = jsbay_local_import(scope, _handle, &fn);
        if (!JSBayTurnCheck(_engine, scope, s, 0, outError))
            return NO;
        jsbay_local_t recv = JSBAY_LOCAL_UNDEFINED;
        if (thisValue) {
            s = jsbay_local_import(scope, thisValue.handle, &recv);
            if (!JSBayTurnCheck(_engine, scope, s, 0, outError))
                return NO;
        }
        for (NSUInteger i = 0; i < count; i++) {
            s = jsbay_local_import(scope, arguments[i].handle, &handles[i]);
            if (!JSBayTurnCheck(_engine, scope, s, 0, outError))
                return NO;
        }
        jsbay_local_t val = 0, ex = 0;
        s = jsbay_local_call(scope, fn, recv, handles, count, &val, &ex);
        result = JSBayTurnRetainValue(_engine, scope, s, val, ex, outError);
        return result != nil;
    });
    if (count > 8)
        free(handles);
    return result;
}
- (nullable JSBayValue *)constructWithArguments:(NSArray<JSBayValue *> *)arguments
                                          error:(NSError **)error {
    if (![self usable:error])
        return nil;
    for (JSBayValue *arg in arguments)
        if (![_engine requireSame:arg error:error])
            return nil;
    NSUInteger count = arguments.count;
    jsbay_local_t stackHandles[8];
    jsbay_local_t *handles =
        count == 0 ? NULL : (count <= 8 ? stackHandles : calloc(count, sizeof(jsbay_local_t)));
    if (count > 8 && !handles) {
        if (error)
            *error = JSBayStatusError(JSBAY_OUT_OF_MEMORY);
        return nil;
    }
    __block JSBayValue *result = nil;
    JSBayRunTurn(_engine, error, ^BOOL(jsbay_scope_t scope, NSError **outError) {
        jsbay_local_t fn = 0;
        jsbay_status_t s = jsbay_local_import(scope, _handle, &fn);
        if (!JSBayTurnCheck(_engine, scope, s, 0, outError))
            return NO;
        for (NSUInteger i = 0; i < count; i++) {
            s = jsbay_local_import(scope, arguments[i].handle, &handles[i]);
            if (!JSBayTurnCheck(_engine, scope, s, 0, outError))
                return NO;
        }
        jsbay_local_t val = 0, ex = 0;
        s = jsbay_local_construct(scope, fn, handles, count, &val, &ex);
        result = JSBayTurnRetainValue(_engine, scope, s, val, ex, outError);
        return result != nil;
    });
    if (count > 8)
        free(handles);
    return result;
}
- (BOOL)hasKey:(NSString *)key result:(BOOL *)result error:(NSError **)error {
    if (!result || ![self usable:error])
        return NO;
    NSData *data;
    jsbay_utf8_t utf8;
    if (!JSBayUTF8(key, &data, &utf8, error))
        return NO;
    __block BOOL found = NO;
    if (!JSBayRunTurn(_engine, error, ^BOOL(jsbay_scope_t scope, NSError **outError) {
            jsbay_local_t obj = 0;
            jsbay_status_t s = jsbay_local_import(scope, _handle, &obj);
            if (!JSBayTurnCheck(_engine, scope, s, 0, outError))
                return NO;
            bool out = false;
            jsbay_local_t ex = 0;
            s = jsbay_local_has(scope, obj, utf8, &out, &ex);
            if (!JSBayTurnCheck(_engine, scope, s, ex, outError))
                return NO;
            found = out ? YES : NO;
            return YES;
        }))
        return NO;
    *result = found;
    return YES;
}
- (BOOL)deleteKey:(NSString *)key result:(BOOL *)result error:(NSError **)error {
    if (!result || ![self usable:error])
        return NO;
    NSData *data;
    jsbay_utf8_t utf8;
    if (!JSBayUTF8(key, &data, &utf8, error))
        return NO;
    __block BOOL deleted = NO;
    if (!JSBayRunTurn(_engine, error, ^BOOL(jsbay_scope_t scope, NSError **outError) {
            jsbay_local_t obj = 0;
            jsbay_status_t s = jsbay_local_import(scope, _handle, &obj);
            if (!JSBayTurnCheck(_engine, scope, s, 0, outError))
                return NO;
            bool out = false;
            jsbay_local_t ex = 0;
            s = jsbay_local_delete(scope, obj, utf8, &out, &ex);
            if (!JSBayTurnCheck(_engine, scope, s, ex, outError))
                return NO;
            deleted = out ? YES : NO;
            return YES;
        }))
        return NO;
    *result = deleted;
    return YES;
}
- (nullable JSBayValue *)keysWithError:(NSError **)error {
    if (![self usable:error])
        return nil;
    __block JSBayValue *result = nil;
    if (!JSBayRunTurn(_engine, error, ^BOOL(jsbay_scope_t scope, NSError **outError) {
            jsbay_local_t obj = 0;
            jsbay_status_t s = jsbay_local_import(scope, _handle, &obj);
            if (!JSBayTurnCheck(_engine, scope, s, 0, outError))
                return NO;
            jsbay_local_t arr = 0, ex = 0;
            s = jsbay_local_keys(scope, obj, &arr, &ex);
            result = JSBayTurnRetainValue(_engine, scope, s, arr, ex, outError);
            return result != nil;
        }))
        return nil;
    return result;
}
- (BOOL)instanceOfConstructor:(JSBayValue *)constructor
                       result:(BOOL *)result
                        error:(NSError **)error {
    if (!result || ![self usable:error] || ![_engine requireSame:constructor error:error])
        return NO;
    __block BOOL matched = NO;
    if (!JSBayRunTurn(_engine, error, ^BOOL(jsbay_scope_t scope, NSError **outError) {
            jsbay_local_t target = 0, ctor = 0;
            jsbay_status_t s = jsbay_local_import(scope, _handle, &target);
            if (!JSBayTurnCheck(_engine, scope, s, 0, outError))
                return NO;
            s = jsbay_local_import(scope, constructor.handle, &ctor);
            if (!JSBayTurnCheck(_engine, scope, s, 0, outError))
                return NO;
            bool out = false;
            jsbay_local_t ex = 0;
            s = jsbay_local_instance_of(scope, target, ctor, &out, &ex);
            if (!JSBayTurnCheck(_engine, scope, s, ex, outError))
                return NO;
            matched = out ? YES : NO;
            return YES;
        }))
        return NO;
    *result = matched;
    return YES;
}
@end

@interface JSBayPropertyKey () {
  @package
    jsbay_engine_t _engineID;
    jsbay_key_t _rawKey;
}
@property(nonatomic, weak) JSBayEngine *engine;
- (instancetype)initWithEngine:(JSBayEngine *)engine rawKey:(jsbay_key_t)rawKey;
@end

@implementation JSBayPropertyKey
- (uint64_t)rawHandle {
    return _rawKey;
}
- (instancetype)initWithEngine:(JSBayEngine *)engine rawKey:(jsbay_key_t)rawKey {
    if ((self = [super init])) {
        _engine = engine;
        _engineID = engine.identifier;
        _rawKey = rawKey;
    }
    return self;
}
- (BOOL)close:(NSError **)error {
    if (!_rawKey)
        return YES;
    if (!_engine || !_engine.open) {
        _rawKey = 0;
        return YES;
    }
    if (![_engine requireOpen:error])
        return NO;
    jsbay_status_t s = jsbay_key_release(_rawKey);
    if (s != JSBAY_OK) {
        if (error)
            *error = JSBayStatusError(s);
        return NO;
    }
    _rawKey = 0;
    return YES;
}
@end

@interface JSBayTurnScope () {
  @package
    __unsafe_unretained JSBayEngine *_engine;
    jsbay_engine_t _engineID;
    pthread_t _owner;
}
@property(nonatomic) jsbay_scope_t rawScope;
- (instancetype)initWithEngine:(JSBayEngine *)engine rawScope:(jsbay_scope_t)rawScope;
- (void)invalidate;
@end

@implementation JSBayTurnScope
- (instancetype)initWithEngine:(JSBayEngine *)engine rawScope:(jsbay_scope_t)rawScope {
    if ((self = [super init])) {
        _engine = engine;
        _engineID = engine.identifier;
        _owner = pthread_self();
        _rawScope = rawScope;
    }
    return self;
}
- (void)invalidate {
    _rawScope = 0;
    _engine = nil;
    _engineID = 0;
}
- (BOOL)requireActive:(NSError **)error {
    if (!pthread_equal(_owner, pthread_self())) {
        if (error)
            *error = JSBayStatusError(JSBAY_WRONG_THREAD);
        return NO;
    }
    if (!_rawScope) {
        if (error)
            *error = JSBayStatusError(JSBAY_STALE_VALUE);
        return NO;
    }
    return [_engine requireTurnOpen:error];
}
+ (uint64_t)undefined {
    return JSBAY_LOCAL_UNDEFINED;
}
+ (uint64_t)null {
    return JSBAY_LOCAL_NULL;
}
+ (uint64_t)boolLocal:(BOOL)value {
    return JSBAY_LOCAL_BOOL(value);
}
+ (uint64_t)int32Local:(int32_t)value {
    return JSBAY_LOCAL_I32(value);
}
+ (uint64_t)numberLocal:(double)value {
    return JSBAY_LOCAL_F64(value);
}
+ (BOOL)isNumberLocal:(uint64_t)value output:(double *)output {
    if (JSBAY_LOCAL_IS_NUMBER(value)) {
        if (output)
            *output = JSBAY_LOCAL_AS_F64(value);
        return YES;
    }
    return NO;
}
- (BOOL)mark:(uint64_t *)output error:(NSError **)error {
    if (!output || ![self requireActive:error])
        return NO;
    return JSBayTurnCheck(_engine, _rawScope, jsbay_scope_mark(_rawScope, output), 0, error);
}
- (BOOL)rewindToMark:(uint64_t)mark error:(NSError **)error {
    if (![self requireActive:error])
        return NO;
    return JSBayTurnCheck(_engine, _rawScope, jsbay_scope_rewind(_rawScope, mark), 0, error);
}
- (uint64_t)escapeValue:(uint64_t)value error:(NSError **)error {
    if (![self requireActive:error])
        return 0;
    jsbay_local_t out = 0;
    jsbay_status_t s = jsbay_scope_escape(_rawScope, value, &out);
    return JSBayTurnCheck(_engine, _rawScope, s, 0, error) ? out : 0;
}
- (uint64_t)importValue:(JSBayValue *)value error:(NSError **)error {
    if (![self requireActive:error] || ![_engine requireSame:value error:error])
        return 0;
    jsbay_local_t out = 0;
    jsbay_status_t s = jsbay_local_import(_rawScope, value.handle, &out);
    return JSBayTurnCheck(_engine, _rawScope, s, 0, error) ? out : 0;
}
- (nullable JSBayValue *)retainLocal:(uint64_t)value error:(NSError **)error {
    if (![self requireActive:error])
        return nil;
    return JSBayTurnRetainValue(_engine, _rawScope, JSBAY_OK, value, 0, error);
}
- (uint64_t)globalLocalWithError:(NSError **)error {
    if (![self requireActive:error])
        return 0;
    jsbay_local_t out = 0;
    jsbay_status_t s = jsbay_local_global(_rawScope, &out);
    return JSBayTurnCheck(_engine, _rawScope, s, 0, error) ? out : 0;
}
- (uint64_t)evaluate:(NSString *)source filename:(NSString *)filename error:(NSError **)error {
    if (![self requireActive:error])
        return 0;
    uint8_t srcStack[1024], fileStack[256];
    NSData *sd = nil, *fd = nil;
    jsbay_utf8_t su, fu;
    if (!JSBayUTF8Buffered(source, srcStack, sizeof(srcStack), &sd, &su, error) ||
        !JSBayUTF8Buffered(filename, fileStack, sizeof(fileStack), &fd, &fu, error))
        return 0;
    jsbay_local_t out = 0, ex = 0;
    jsbay_status_t s = jsbay_local_evaluate(_rawScope, su, fu, NULL, &out, &ex);
    return JSBayTurnCheck(_engine, _rawScope, s, ex, error) ? out : 0;
}
- (uint64_t)newObjectWithError:(NSError **)error {
    if (![self requireActive:error])
        return 0;
    jsbay_local_t out = 0;
    jsbay_status_t s = jsbay_local_new_object(_rawScope, &out);
    return JSBayTurnCheck(_engine, _rawScope, s, 0, error) ? out : 0;
}
- (uint64_t)newArrayWithError:(NSError **)error {
    if (![self requireActive:error])
        return 0;
    jsbay_local_t out = 0;
    jsbay_status_t s = jsbay_local_new_array(_rawScope, &out);
    return JSBayTurnCheck(_engine, _rawScope, s, 0, error) ? out : 0;
}
- (uint64_t)newString:(NSString *)value error:(NSError **)error {
    if (![self requireActive:error])
        return 0;
    uint8_t stack[512];
    NSData *d = nil;
    jsbay_utf8_t u;
    if (!JSBayUTF8Buffered(value, stack, sizeof(stack), &d, &u, error))
        return 0;
    jsbay_local_t out = 0;
    jsbay_status_t s = jsbay_local_new_string(_rawScope, u, &out);
    return JSBayTurnCheck(_engine, _rawScope, s, 0, error) ? out : 0;
}
- (uint64_t)newError:(NSString *)message error:(NSError **)error {
    if (![self requireActive:error])
        return 0;
    uint8_t stack[512];
    NSData *d = nil;
    jsbay_utf8_t u;
    if (!JSBayUTF8Buffered(message, stack, sizeof(stack), &d, &u, error))
        return 0;
    jsbay_local_t out = 0;
    jsbay_status_t s = jsbay_local_new_error(_rawScope, u, &out);
    return JSBayTurnCheck(_engine, _rawScope, s, 0, error) ? out : 0;
}
- (uint64_t)newJson:(NSString *)text error:(NSError **)error {
    if (![self requireActive:error])
        return 0;
    uint8_t stack[1024];
    NSData *d = nil;
    jsbay_utf8_t u;
    if (!JSBayUTF8Buffered(text, stack, sizeof(stack), &d, &u, error))
        return 0;
    jsbay_local_t out = 0, ex = 0;
    jsbay_status_t s = jsbay_local_new_json(_rawScope, u, &out, &ex);
    return JSBayTurnCheck(_engine, _rawScope, s, ex, error) ? out : 0;
}
- (uint64_t)newArrayBuffer:(NSData *)value error:(NSError **)error {
    if (![self requireActive:error])
        return 0;
    jsbay_local_t out = 0;
    jsbay_status_t s = jsbay_local_new_array_buffer(_rawScope, value.bytes, value.length, &out);
    return JSBayTurnCheck(_engine, _rawScope, s, 0, error) ? out : 0;
}
- (BOOL)valueKindOfLocal:(uint64_t)value output:(JSBayValueKind *)output error:(NSError **)error {
    if (!output || ![self requireActive:error])
        return NO;
    jsbay_value_kind_t k = JSBAY_VALUE_UNDEFINED;
    if (!JSBayTurnCheck(_engine, _rawScope, jsbay_local_type(_rawScope, value, &k), 0, error))
        return NO;
    *output = (JSBayValueKind)k;
    return YES;
}
- (BOOL)boolValueOfLocal:(uint64_t)value output:(BOOL *)output error:(NSError **)error {
    if (!output || ![self requireActive:error])
        return NO;
    bool b = false;
    if (!JSBayTurnCheck(_engine, _rawScope, jsbay_local_to_bool(_rawScope, value, &b), 0, error))
        return NO;
    *output = b ? YES : NO;
    return YES;
}
- (BOOL)numberValueOfLocal:(uint64_t)value output:(double *)output error:(NSError **)error {
    if (!output || ![self requireActive:error])
        return NO;
    return JSBayTurnCheck(_engine, _rawScope, jsbay_local_to_number(_rawScope, value, output), 0,
                          error);
}
- (nullable NSString *)stringValueOfLocal:(uint64_t)value error:(NSError **)error {
    if (![self requireActive:error])
        return nil;
    return JSBayTurnExtractUTF8String(_engine, _rawScope, value, jsbay_local_to_utf8_into, error);
}
- (nullable NSString *)jsonValueOfLocal:(uint64_t)value error:(NSError **)error {
    if (![self requireActive:error])
        return nil;
    return JSBayTurnExtractUTF8String(_engine, _rawScope, value, jsbay_local_to_json_into, error);
}
- (nullable NSData *)dataValueOfLocal:(uint64_t)value error:(NSError **)error {
    if (![self requireActive:error])
        return nil;
    return JSBayTurnExtractBytes(_engine, _rawScope, value, jsbay_local_copy_buffer_into, error);
}
- (uint64_t)getProperty:(NSString *)key onObject:(uint64_t)object error:(NSError **)error {
    if (![self requireActive:error])
        return 0;
    uint8_t stack[256];
    NSData *d = nil;
    jsbay_utf8_t u;
    if (!JSBayUTF8Buffered(key, stack, sizeof(stack), &d, &u, error))
        return 0;
    jsbay_local_t out = 0, ex = 0;
    jsbay_status_t s = jsbay_local_get(_rawScope, object, u, &out, &ex);
    return JSBayTurnCheck(_engine, _rawScope, s, ex, error) ? out : 0;
}
- (uint64_t)getKey:(JSBayPropertyKey *)key onObject:(uint64_t)object error:(NSError **)error {
    if (![self requireActive:error])
        return 0;
    if (!key || !key->_rawKey || key->_engineID != _engineID) {
        if (error)
            *error = JSBayStatusError(JSBAY_STALE_VALUE);
        return 0;
    }
    jsbay_local_t out = 0, ex = 0;
    jsbay_status_t s = jsbay_local_get_key(_rawScope, object, key->_rawKey, &out, &ex);
    return JSBayTurnCheck(_engine, _rawScope, s, ex, error) ? out : 0;
}
- (uint64_t)getIndex:(uint32_t)index onObject:(uint64_t)object error:(NSError **)error {
    if (![self requireActive:error])
        return 0;
    jsbay_local_t out = 0, ex = 0;
    jsbay_status_t s = jsbay_local_get_index(_rawScope, object, index, &out, &ex);
    return JSBayTurnCheck(_engine, _rawScope, s, ex, error) ? out : 0;
}
- (BOOL)setValue:(uint64_t)value
     forProperty:(NSString *)key
        onObject:(uint64_t)object
           error:(NSError **)error {
    if (![self requireActive:error])
        return NO;
    uint8_t stack[256];
    NSData *d = nil;
    jsbay_utf8_t u;
    if (!JSBayUTF8Buffered(key, stack, sizeof(stack), &d, &u, error))
        return NO;
    jsbay_local_t ex = 0;
    jsbay_status_t s = jsbay_local_set(_rawScope, object, u, value, &ex);
    return JSBayTurnCheck(_engine, _rawScope, s, ex, error);
}
- (BOOL)setValue:(uint64_t)value
          forKey:(JSBayPropertyKey *)key
        onObject:(uint64_t)object
           error:(NSError **)error {
    if (![self requireActive:error])
        return NO;
    if (!key || !key->_rawKey || key->_engineID != _engineID) {
        if (error)
            *error = JSBayStatusError(JSBAY_STALE_VALUE);
        return NO;
    }
    jsbay_local_t ex = 0;
    jsbay_status_t s = jsbay_local_set_key(_rawScope, object, key->_rawKey, value, &ex);
    return JSBayTurnCheck(_engine, _rawScope, s, ex, error);
}
- (BOOL)setValue:(uint64_t)value
         atIndex:(uint32_t)index
        onObject:(uint64_t)object
           error:(NSError **)error {
    if (![self requireActive:error])
        return NO;
    jsbay_local_t ex = 0;
    jsbay_status_t s = jsbay_local_set_index(_rawScope, object, index, value, &ex);
    return JSBayTurnCheck(_engine, _rawScope, s, ex, error);
}
- (BOOL)hasProperty:(NSString *)key
           onObject:(uint64_t)object
             result:(BOOL *)result
              error:(NSError **)error {
    if (!result || ![self requireActive:error])
        return NO;
    uint8_t stack[256];
    NSData *d = nil;
    jsbay_utf8_t u;
    if (!JSBayUTF8Buffered(key, stack, sizeof(stack), &d, &u, error))
        return NO;
    bool out = false;
    jsbay_local_t ex = 0;
    jsbay_status_t s = jsbay_local_has(_rawScope, object, u, &out, &ex);
    if (!JSBayTurnCheck(_engine, _rawScope, s, ex, error))
        return NO;
    *result = out ? YES : NO;
    return YES;
}
- (BOOL)hasKey:(JSBayPropertyKey *)key
      onObject:(uint64_t)object
        result:(BOOL *)result
         error:(NSError **)error {
    if (!result || ![self requireActive:error])
        return NO;
    if (!key || !key->_rawKey || key->_engineID != _engineID) {
        if (error)
            *error = JSBayStatusError(JSBAY_STALE_VALUE);
        return NO;
    }
    bool out = false;
    jsbay_local_t ex = 0;
    jsbay_status_t s = jsbay_local_has_key(_rawScope, object, key->_rawKey, &out, &ex);
    if (!JSBayTurnCheck(_engine, _rawScope, s, ex, error))
        return NO;
    *result = out ? YES : NO;
    return YES;
}
- (BOOL)deleteProperty:(NSString *)key
              onObject:(uint64_t)object
                result:(BOOL *)result
                 error:(NSError **)error {
    if (!result || ![self requireActive:error])
        return NO;
    uint8_t stack[256];
    NSData *d = nil;
    jsbay_utf8_t u;
    if (!JSBayUTF8Buffered(key, stack, sizeof(stack), &d, &u, error))
        return NO;
    bool out = false;
    jsbay_local_t ex = 0;
    jsbay_status_t s = jsbay_local_delete(_rawScope, object, u, &out, &ex);
    if (!JSBayTurnCheck(_engine, _rawScope, s, ex, error))
        return NO;
    *result = out ? YES : NO;
    return YES;
}
- (BOOL)deleteKey:(JSBayPropertyKey *)key
         onObject:(uint64_t)object
           result:(BOOL *)result
            error:(NSError **)error {
    if (!result || ![self requireActive:error])
        return NO;
    if (!key || !key->_rawKey || key->_engineID != _engineID) {
        if (error)
            *error = JSBayStatusError(JSBAY_STALE_VALUE);
        return NO;
    }
    bool out = false;
    jsbay_local_t ex = 0;
    jsbay_status_t s = jsbay_local_delete_key(_rawScope, object, key->_rawKey, &out, &ex);
    if (!JSBayTurnCheck(_engine, _rawScope, s, ex, error))
        return NO;
    *result = out ? YES : NO;
    return YES;
}
- (uint64_t)keysOfObject:(uint64_t)object error:(NSError **)error {
    if (![self requireActive:error])
        return 0;
    jsbay_local_t out = 0, ex = 0;
    jsbay_status_t s = jsbay_local_keys(_rawScope, object, &out, &ex);
    return JSBayTurnCheck(_engine, _rawScope, s, ex, error) ? out : 0;
}
- (BOOL)isLocal:(uint64_t)value
    instanceOfConstructor:(uint64_t)constructor
                   result:(BOOL *)result
                    error:(NSError **)error {
    if (!result || ![self requireActive:error])
        return NO;
    bool out = false;
    jsbay_local_t ex = 0;
    jsbay_status_t s = jsbay_local_instance_of(_rawScope, value, constructor, &out, &ex);
    if (!JSBayTurnCheck(_engine, _rawScope, s, ex, error))
        return NO;
    *result = out ? YES : NO;
    return YES;
}
- (uint64_t)callFunction:(uint64_t)function
               thisValue:(uint64_t)thisValue
               arguments:(const uint64_t *)arguments
                   count:(size_t)count
                   error:(NSError **)error {
    if (![self requireActive:error])
        return 0;
    jsbay_local_t out = 0, ex = 0;
    jsbay_status_t s;
    switch (count) {
    case 0:
        s = jsbay_local_call_0(_rawScope, function, thisValue, &out, &ex);
        break;
    case 1:
        s = jsbay_local_call_1(_rawScope, function, thisValue, arguments[0], &out, &ex);
        break;
    case 2:
        s = jsbay_local_call_2(_rawScope, function, thisValue, arguments[0], arguments[1], &out,
                               &ex);
        break;
    case 3:
        s = jsbay_local_call_3(_rawScope, function, thisValue, arguments[0], arguments[1],
                               arguments[2], &out, &ex);
        break;
    case 4:
        s = jsbay_local_call_4(_rawScope, function, thisValue, arguments[0], arguments[1],
                               arguments[2], arguments[3], &out, &ex);
        break;
    default:
        s = jsbay_local_call(_rawScope, function, thisValue, arguments, count, &out, &ex);
        break;
    }
    return JSBayTurnCheck(_engine, _rawScope, s, ex, error) ? out : 0;
}
- (uint64_t)callFunctionWithDefaultThis:(uint64_t)function
                              arguments:(const uint64_t *)arguments
                                  count:(size_t)count
                                  error:(NSError **)error {
    if (![self requireActive:error])
        return 0;
    jsbay_local_t out = 0, ex = 0;
    jsbay_status_t s =
        jsbay_local_call_with_flags(_rawScope, function, [JSBayTurnScope undefined], arguments,
                                    count, JSBAY_CALL_FLAG_SLOPPY_THIS, &out, &ex);
    return JSBayTurnCheck(_engine, _rawScope, s, ex, error) ? out : 0;
}
- (BOOL)recordCallFunction:(uint64_t)function
                 thisValue:(uint64_t)thisValue
                      keys:(NSArray<JSBayPropertyKey *> *)keys
                    values:(const double *)values
                sloppyThis:(BOOL)sloppyThis
                 outResult:(double *)outResult
                     error:(NSError **)error {
    if (![self requireActive:error])
        return NO;
    size_t count = keys ? keys.count : 0;
    if (count > 16 || (count > 0 && !values)) {
        if (error)
            *error = JSBayStatusError(JSBAY_INVALID_ARGUMENT);
        return NO;
    }
    uint64_t keyHandles[16];
    for (size_t i = 0; i < count; ++i) {
        JSBayPropertyKey *k = keys[i];
        if (!k || !k->_rawKey || k->_engineID != _engineID) {
            if (error)
                *error = JSBayStatusError(JSBAY_STALE_VALUE);
            return NO;
        }
        keyHandles[i] = k->_rawKey;
    }
    jsbay_local_t ex = 0;
    uint32_t flags = sloppyThis ? JSBAY_CALL_FLAG_SLOPPY_THIS : 0u;
    jsbay_status_t s =
        jsbay_local_record_call_f64(_rawScope, function, thisValue, count ? keyHandles : NULL,
                                    values, count, flags, outResult, &ex);
    return JSBayTurnCheck(_engine, _rawScope, s, ex, error);
}
- (BOOL)callManyFunction:(uint64_t)function
               thisValue:(uint64_t)thisValue
               arguments:(const double *)arguments
               callCount:(size_t)callCount
             argcPerCall:(size_t)argcPerCall
              sloppyThis:(BOOL)sloppyThis
               outResult:(double *)outResult
                   error:(NSError **)error {
    if (![self requireActive:error])
        return NO;
    jsbay_local_t ex = 0;
    uint32_t flags = sloppyThis ? JSBAY_CALL_FLAG_SLOPPY_THIS : 0u;
    jsbay_status_t s =
        jsbay_local_call_many_f64(_rawScope, function, thisValue, arguments, callCount, argcPerCall,
                                  flags, outResult, NULL, &ex);
    return JSBayTurnCheck(_engine, _rawScope, s, ex, error);
}
- (BOOL)recordCallManyFunction:(uint64_t)function
                     thisValue:(uint64_t)thisValue
                          keys:(NSArray<JSBayPropertyKey *> *)keys
                        values:(const double *)values
                      runCount:(size_t)runCount
                     f64Stride:(size_t)f64Stride
                    sloppyThis:(BOOL)sloppyThis
                     outResult:(double *)outResult
                         error:(NSError **)error {
    if (![self requireActive:error])
        return NO;
    size_t count = keys ? keys.count : 0;
    if (count > 16 || f64Stride < count || (runCount > 0 && count > 0 && !values)) {
        if (error)
            *error = JSBayStatusError(JSBAY_INVALID_ARGUMENT);
        return NO;
    }
    uint64_t keyHandles[16];
    for (size_t i = 0; i < count; ++i) {
        JSBayPropertyKey *k = keys[i];
        if (!k || !k->_rawKey || k->_engineID != _engineID) {
            if (error)
                *error = JSBayStatusError(JSBAY_STALE_VALUE);
            return NO;
        }
        keyHandles[i] = k->_rawKey;
    }
    double localOut = 0.0;
    jsbay_local_t ex = 0;
    uint32_t flags = sloppyThis ? JSBAY_CALL_FLAG_SLOPPY_THIS : 0u;
    jsbay_status_t s = jsbay_local_record_call_many_f64(
        _rawScope, function, thisValue, count ? keyHandles : NULL, count, values, runCount,
        f64Stride, flags, outResult ? outResult : &localOut, NULL, &ex);
    return JSBayTurnCheck(_engine, _rawScope, s, ex, error);
}
@end

static jsbay_status_t JSBayThrownCallbackException(jsbay_scope_t scope, NSException *exception,
                                                   jsbay_local_t *outException) {
    static const uint8_t fallback[] = "Objective-C callback threw";
    *outException = 0;
    @try {
        NSString *message = exception.reason ?: exception.name ?: @"Objective-C callback threw";
        NSData *data = [message dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES];
        if (data) {
            jsbay_status_t status = jsbay_local_new_error(
                scope, (jsbay_utf8_t){.data = data.bytes, .len = data.length}, outException);
            if (status == JSBAY_OK && *outException)
                return JSBAY_EXCEPTION;
        }
    } @catch (__unused NSException *diagnosticFailure) {
        // Formatting an Objective-C exception must not cross the C callback ABI either.
    }
    jsbay_status_t status = jsbay_local_new_error(
        scope, (jsbay_utf8_t){.data = fallback, .len = sizeof(fallback) - 1}, outException);
    return status == JSBAY_OK && *outException ? JSBAY_EXCEPTION : JSBAY_OUT_OF_MEMORY;
}

static jsbay_status_t JSBayHostCallback(jsbay_scope_t scope, void *userData,
                                        jsbay_local_t thisLocal, size_t argc,
                                        const jsbay_local_t *args, jsbay_local_t *outValue,
                                        jsbay_local_t *outException) {
    JSBayBinding *binding = (__bridge JSBayBinding *)userData;
    CFRetain((__bridge CFTypeRef)binding);
    *outValue = 0;
    *outException = 0;
    @try {
        JSBayEngine *engine = binding.engine;
        if (!engine || !engine.open)
            return JSBAY_INSTANCE_NOT_FOUND;
        JSBayCallbackScope *cbScope = [engine beginCallbackScope];
        @try {
            jsbay_value_t thisHandle = 0;
            jsbay_status_t rs = jsbay_local_retain(scope, thisLocal, &thisHandle);
            if (rs != JSBAY_OK)
                return rs;
            [cbScope trackBorrowedHandle:thisHandle];
            JSBayValue *thisValue = [[JSBayValue alloc] initWithEngine:engine
                                                                handle:thisHandle
                                                              borrowed:YES];
            [cbScope trackBorrowed:thisValue];
            NSMutableArray *values = [NSMutableArray array];
            for (size_t i = 0; i < argc; i++) {
                jsbay_value_t argHandle = 0;
                rs = jsbay_local_retain(scope, args[i], &argHandle);
                if (rs != JSBAY_OK)
                    return rs;
                [cbScope trackBorrowedHandle:argHandle];
                JSBayValue *v = [[JSBayValue alloc] initWithEngine:engine
                                                            handle:argHandle
                                                          borrowed:YES];
                [cbScope trackBorrowed:v];
                [values addObject:v];
            }
            NSError *error = nil;
            JSBayValue *result = binding.callback(thisValue, values, &error);
            if (result) {
                if (![engine requireSame:result error:nil])
                    return JSBAY_STALE_VALUE;
                return jsbay_local_import(scope, result.handle, outValue);
            }
            JSBayValue *exception = error.userInfo[JSBayExceptionValueKey];
            if (exception) {
                if (![engine requireSame:exception error:nil])
                    return JSBAY_STALE_VALUE;
                jsbay_status_t is = jsbay_local_import(scope, exception.handle, outException);
                return is == JSBAY_OK ? JSBAY_EXCEPTION : is;
            }
            NSString *msg = error.localizedDescription ?: @"Native callback failed";
            NSData *msgData = [msg dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES];
            jsbay_utf8_t u = {.data = msgData.bytes, .len = msgData.length};
            jsbay_status_t es = jsbay_local_new_error(scope, u, outException);
            return es == JSBAY_OK && *outException ? JSBAY_EXCEPTION : JSBAY_OUT_OF_MEMORY;
        } @finally {
            [engine endCallbackScope:cbScope];
        }
    } @catch (NSException *exception) {
        return JSBayThrownCallbackException(scope, exception, outException);
    } @finally {
        CFRelease((__bridge CFTypeRef)binding);
    }
}

static jsbay_status_t JSBayHostLocalCallback(jsbay_scope_t scope, void *userData,
                                             jsbay_local_t thisLocal, size_t argc,
                                             const jsbay_local_t *args, jsbay_local_t *outValue,
                                             jsbay_local_t *outException) {
    JSBayLocalBinding *binding = (__bridge JSBayLocalBinding *)userData;
    CFRetain((__bridge CFTypeRef)binding);
    *outValue = 0;
    *outException = 0;
    @try {
        JSBayEngine *engine = binding.engine;
        if (!engine || !engine.open)
            return JSBAY_INSTANCE_NOT_FOUND;
        JSBayTurnScope *turnScope = [engine borrowTurnScope:scope];
        @try {
            NSError *error = nil;
            uint64_t ret = binding.callback(turnScope, thisLocal, args, argc, &error);
            if (ret) {
                *outValue = ret;
                return JSBAY_OK;
            }
            JSBayValue *exception = error.userInfo[JSBayExceptionValueKey];
            if (exception) {
                if (![engine requireSame:exception error:nil])
                    return JSBAY_STALE_VALUE;
                jsbay_status_t is = jsbay_local_import(scope, exception.handle, outException);
                return is == JSBAY_OK ? JSBAY_EXCEPTION : is;
            }
            NSString *msg = error.localizedDescription ?: @"Native callback failed";
            NSData *msgData = [msg dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES];
            jsbay_utf8_t u = {.data = msgData.bytes, .len = msgData.length};
            jsbay_status_t es = jsbay_local_new_error(scope, u, outException);
            return es == JSBAY_OK && *outException ? JSBAY_EXCEPTION : JSBAY_OUT_OF_MEMORY;
        } @finally {
            [engine returnTurnScope:turnScope];
        }
    } @catch (NSException *exception) {
        return JSBayThrownCallbackException(scope, exception, outException);
    } @finally {
        CFRelease((__bridge CFTypeRef)binding);
    }
}

static jsbay_status_t JSBayHostNumberCallback(void *userData, size_t argc, const double *args,
                                              double *outValue) {
    JSBayNumberBinding *binding = (__bridge JSBayNumberBinding *)userData;
    return binding.callback(args, argc, outValue) ? JSBAY_OK : JSBAY_INVALID_ARGUMENT;
}

static void JSBayHostFinalize(void *userData) {
    CFBridgingRelease(userData);
}

static void JSBaySyncStart(jsbay_engine_t engineHandle, void *userData, uint64_t requestID,
                           uint64_t thisHandle, size_t argc, const uint64_t *args) {
    JSBaySyncBinding *binding = (__bridge JSBaySyncBinding *)userData;
    CFRetain((__bridge CFTypeRef)binding);
    JSBaySyncCompletion *completion = [[JSBaySyncCompletion alloc] initWithRequestID:requestID];
    @try {
        JSBayEngine *engine = binding.engine;
        if (!engine.open || engine.identifier != engineHandle)
            return;
        JSBayCallbackScope *scope = [engine beginCallbackScope];
        @try {
            JSBayValue *thisValue = [[JSBayValue alloc] initWithEngine:engine
                                                                handle:thisHandle
                                                              borrowed:YES];
            [scope trackBorrowed:thisValue];
            NSMutableArray *values = [NSMutableArray array];
            for (size_t i = 0; i < argc; i++) {
                JSBayValue *v = [[JSBayValue alloc] initWithEngine:engine
                                                            handle:args[i]
                                                          borrowed:YES];
                [scope trackBorrowed:v];
                [values addObject:v];
            }
            binding.starter(thisValue, values, completion);
        } @finally {
            [engine endCallbackScope:scope];
        }
    } @catch (__unused NSException *exception) {
        [completion tryReject:@"Objective-C sync callback threw"];
    } @finally {
        CFRelease((__bridge CFTypeRef)binding);
    }
}

@interface JSBayResourceLimits (Private)
- (jsbay_resource_limits_t)cLimits;
@end
@implementation JSBayResourceLimits
- (instancetype)init {
    if (!(self = [super init]))
        return nil;
    _maxTimers = 4096;
    _maxTsfnHandles = 256;
    _maxPendingCalls = 4096;
    _maxPendingBytes = 8u * 1024u * 1024u;
    _maxPendingTasks = 4096;
    return self;
}
- (jsbay_resource_limits_t)cLimits {
    return (jsbay_resource_limits_t){
        .struct_size = sizeof(jsbay_resource_limits_t),
        .max_timers = self.maxTimers,
        .max_tsfn_handles = self.maxTsfnHandles,
        .max_pending_calls = self.maxPendingCalls,
        .max_pending_bytes = self.maxPendingBytes,
        .max_pending_tasks = self.maxPendingTasks,
    };
}
@end

@interface JSBayResourceUsage ()
@property(nonatomic, readwrite) NSUInteger timers;
@property(nonatomic, readwrite) NSUInteger tsfnHandles;
@property(nonatomic, readwrite) NSUInteger pendingCalls;
@property(nonatomic, readwrite) NSUInteger nativeTasks;
@property(nonatomic, readwrite) NSUInteger scriptTasks;
@property(nonatomic, readwrite) NSUInteger pendingBytes;
@property(nonatomic, copy, readwrite) JSBayResourceLimits *limits;
@end
@implementation JSBayResourceUsage
@end

@interface JSBayResourceGlobalUsage ()
@property(nonatomic, readwrite) NSUInteger timers;
@property(nonatomic, readwrite) NSUInteger tsfnHandles;
@property(nonatomic, readwrite) NSUInteger pendingCalls;
@property(nonatomic, readwrite) NSUInteger nativeTasks;
@property(nonatomic, readwrite) NSUInteger scriptTasks;
@property(nonatomic, readwrite) NSUInteger pendingBytes;
@property(nonatomic, readwrite) NSUInteger maxTimers;
@property(nonatomic, readwrite) NSUInteger maxTsfnHandles;
@property(nonatomic, readwrite) NSUInteger maxPendingCalls;
@property(nonatomic, readwrite) NSUInteger maxNativeTasks;
@property(nonatomic, readwrite) NSUInteger maxScriptTasks;
@property(nonatomic, readwrite) NSUInteger maxPendingBytes;
@property(nonatomic, readwrite) NSUInteger fgHeadroomTimers;
@property(nonatomic, readwrite) NSUInteger fgHeadroomTsfnHandles;
@property(nonatomic, readwrite) NSUInteger fgHeadroomPendingCalls;
@property(nonatomic, readwrite) NSUInteger fgHeadroomNativeTasks;
@property(nonatomic, readwrite) NSUInteger fgHeadroomScriptTasks;
@property(nonatomic, readwrite) NSUInteger fgHeadroomPendingBytes;
@property(nonatomic, readwrite) NSUInteger bgEffectiveMaxTimers;
@property(nonatomic, readwrite) NSUInteger bgEffectiveMaxTsfnHandles;
@property(nonatomic, readwrite) NSUInteger bgEffectiveMaxPendingCalls;
@property(nonatomic, readwrite) NSUInteger bgEffectiveMaxNativeTasks;
@property(nonatomic, readwrite) NSUInteger bgEffectiveMaxScriptTasks;
@property(nonatomic, readwrite) NSUInteger bgEffectiveMaxPendingBytes;
@end
@implementation JSBayResourceGlobalUsage
@end

@interface JSBayInstanceSnapshot ()
@property(nonatomic, readwrite) uint64_t engine;
@property(nonatomic, readwrite) uint64_t ownerThreadId;
@property(nonatomic, readwrite) uint8_t loopMode;
@property(nonatomic, readwrite) uint8_t flags;
@property(nonatomic, readwrite) JSBayAdmissionClass admissionClass;
@property(nonatomic, readwrite) NSUInteger timersReserved;
@property(nonatomic, readwrite) NSUInteger timersRegistered;
@property(nonatomic, readwrite) NSUInteger scriptTasksQueued;
@property(nonatomic, readwrite) NSUInteger nativeTasksQueued;
@property(nonatomic, readwrite) NSUInteger pendingBytes;
@property(nonatomic, readwrite) NSUInteger maxTimers;
@property(nonatomic, readwrite) NSUInteger maxPendingTasks;
@property(nonatomic, readwrite) NSUInteger maxPendingBytes;
@end
@implementation JSBayInstanceSnapshot
@end

@implementation JSBayShutdownStatus
@synthesize phase = _phase, remainingMilliseconds = _remainingMilliseconds;
@end
@implementation JSBayEngine
@synthesize identifier = _identifier, owner = _owner, open = _open, scopes = _scopes,
            allowMainRunLoopAttach = _allowMainRunLoopAttach, loopUserData = _loopUserData,
            loopRestoreFailure = _loopRestoreFailure;
- (jsbay_status_t)restoreAutomaticLoop {
    NSLock *lock = JSBayEngineStateLock();
    [lock lock];
    if (!self.open) {
        [lock unlock];
        return JSBAY_INSTANCE_NOT_FOUND;
    }
    JSBayLoopBinding *binding = [[JSBayLoopBinding alloc] initWithRunLoop:CFRunLoopGetCurrent()
                                                               identifier:_identifier];
    void *user = (void *)CFBridgingRetain(binding);
    jsbay_status_t status =
        jsbay_engine_attach_loop(_identifier, JSBayLoopSchedule, JSBayLoopCancel, user);
    if (status != JSBAY_OK) {
        CFBridgingRelease(user);
        [lock unlock];
        return status;
    }
    if (_loopUserData) {
        [(__bridge JSBayLoopBinding *)_loopUserData shutdown];
        CFBridgingRelease(_loopUserData);
    }
    _loopUserData = user;
    _loopRestoreFailure = JSBAY_OK;
    [lock unlock];
    return JSBAY_OK;
}
- (instancetype)initWithError:(NSError **)error {
    return [self initWithLimits:nil allowMainRunLoopAttach:NO synchronous:NO error:error];
}
- (instancetype)initWithLimits:(JSBayResourceLimits *)limits error:(NSError **)error {
    return [self initWithLimits:limits allowMainRunLoopAttach:NO synchronous:NO error:error];
}
- (instancetype)initWithAllowMainRunLoopAttach:(BOOL)allowMainRunLoopAttach
                                         error:(NSError **)error {
    return [self initWithLimits:nil
         allowMainRunLoopAttach:allowMainRunLoopAttach
                    synchronous:NO
                          error:error];
}
- (instancetype)initWithLimits:(JSBayResourceLimits *)limits
        allowMainRunLoopAttach:(BOOL)allowMainRunLoopAttach
                         error:(NSError **)error {
    return [self initWithLimits:limits
         allowMainRunLoopAttach:allowMainRunLoopAttach
                    synchronous:NO
                          error:error];
}
- (instancetype)initSynchronousWithError:(NSError **)error {
    return [self initSynchronousWithLimits:nil error:error];
}
- (instancetype)initSynchronousWithLimits:(JSBayResourceLimits *)limits error:(NSError **)error {
    return [self initWithLimits:limits allowMainRunLoopAttach:NO synchronous:YES error:error];
}
- (instancetype)initWithLimits:(JSBayResourceLimits *)limits
        allowMainRunLoopAttach:(BOOL)allowMainRunLoopAttach
                   synchronous:(BOOL)synchronous
                         error:(NSError **)error {
    if (!(self = [super init]))
        return nil;
    _identifier = JSBAY_ENGINE_INVALID;
    _owner = pthread_self();
    _allowMainRunLoopAttach = allowMainRunLoopAttach;
    _synchronous = synchronous;
    _scopes = [NSMutableArray array];
    if (!synchronous && CFEqual(CFRunLoopGetCurrent(), CFRunLoopGetMain()) &&
        !allowMainRunLoopAttach) {
        if (error)
            *error = JSBayStatusError(JSBAY_INVALID_ARGUMENT);
        return nil;
    }
    jsbay_engine_t createdHandle = JSBAY_ENGINE_INVALID;
    jsbay_status_t createdStatus;
    if (limits) {
        jsbay_resource_limits_t c_limits = [limits cLimits];
        jsbay_engine_options_t opts = {.struct_size = sizeof(opts), .limits = &c_limits};
        createdStatus = jsbay_engine_create(&opts, &createdHandle);
    } else {
        createdStatus = jsbay_engine_create(NULL, &createdHandle);
    }
    if (createdStatus != JSBAY_OK) {
        if (error)
            *error = JSBayStatusError(createdStatus);
        return nil;
    }
    _identifier = createdHandle;
    if (!synchronous) {
        JSBayLoopBinding *binding = [[JSBayLoopBinding alloc] initWithRunLoop:CFRunLoopGetCurrent()
                                                                   identifier:_identifier];
        void *user = (void *)CFBridgingRetain(binding);
        jsbay_status_t attached =
            jsbay_engine_attach_loop(_identifier, JSBayLoopSchedule, JSBayLoopCancel, user);
        if (attached != JSBAY_OK) {
            CFBridgingRelease(user);
            (void)jsbay_engine_destroy(_identifier);
            if (error)
                *error = JSBayStatusError(attached);
            return nil;
        }
        _loopUserData = user;
    }
    _open = YES;
    return self;
}
- (BOOL)requireOpenCrossThread:(NSError **)error {
    NSLock *lock = JSBayEngineStateLock();
    [lock lock];
    BOOL isOpen = self.open;
    [lock unlock];
    if (!isOpen) {
        if (error)
            *error = JSBayStatusError(JSBAY_INSTANCE_NOT_FOUND);
        return NO;
    }
    return YES;
}
- (BOOL)requireTurnOpen:(NSError **)error {
    if (!_open) {
        if (error)
            *error = JSBayStatusError(JSBAY_INSTANCE_NOT_FOUND);
        return NO;
    }
    if (!pthread_equal(_owner, pthread_self())) {
        if (error)
            *error = JSBayStatusError(JSBAY_WRONG_THREAD);
        return NO;
    }
    if (_loopRestoreFailure != JSBAY_OK) {
        if (error)
            *error = JSBayStatusError(_loopRestoreFailure);
        return NO;
    }
    return YES;
}
- (BOOL)requireOpen:(NSError **)error {
    if (!_open) {
        if (error)
            *error = JSBayStatusError(JSBAY_INSTANCE_NOT_FOUND);
        return NO;
    }
    if (!pthread_equal(_owner, pthread_self())) {
        if (error)
            *error = JSBayStatusError(JSBAY_WRONG_THREAD);
        return NO;
    }
    jsbay_status_t status = jsbay_engine_loop_status(_identifier);
    if (_loopRestoreFailure != JSBAY_OK)
        status = _loopRestoreFailure;
    if (status != JSBAY_OK) {
        if (error)
            *error = JSBayStatusError(status);
        return NO;
    }
    return YES;
}
- (BOOL)requireSame:(JSBayValue *)value error:(NSError **)error {
    if (value.engine != self || ![value usable:error]) {
        if (error && !*error)
            *error = JSBayStatusError(JSBAY_STALE_VALUE);
        return NO;
    }
    return YES;
}
- (BOOL)close:(NSError **)error {
    if (!self.open) {
        if (!pthread_equal(_owner, pthread_self())) {
            if (error)
                *error = JSBayStatusError(JSBAY_WRONG_THREAD);
            return NO;
        }
        if (self.teardownPending) {
            void *pending = _loopUserData;
            _loopUserData = NULL;
            return [self finishClose:pending
                        detachStatus:JSBAY_OK
                            detached:pending == NULL
                         retryDetach:pending != NULL
                               error:error];
        }
        void *pending = _loopUserData;
        if (pending) {
            bool destroyed = false;
            (void)jsbay_engine_is_destroyed(_identifier, &destroyed);
            if (destroyed) {
                _loopUserData = NULL;
                [(__bridge JSBayLoopBinding *)pending shutdown];
                CFBridgingRelease(pending);
            }
        }
        return YES;
    }
    if (!pthread_equal(_owner, pthread_self())) {
        if (error)
            *error = JSBayStatusError(JSBAY_WRONG_THREAD);
        return NO;
    }
    NSLock *lock = JSBayEngineStateLock();
    [lock lock];
    if (!self.open) {
        [lock unlock];
        return YES;
    }
    self.open = NO;
    void *loopUser = _loopUserData;
    _loopUserData = NULL;
    [lock unlock];

    jsbay_status_t status = loopUser ? jsbay_engine_detach_loop(_identifier) : JSBAY_OK;
    BOOL detached = loopUser == NULL || status == JSBAY_OK;
    return [self finishClose:loopUser
                detachStatus:status
                    detached:detached
                 retryDetach:NO
                       error:error];
}

- (BOOL)finishClose:(void *)loopUser
       detachStatus:(jsbay_status_t)status
           detached:(BOOL)detached
        retryDetach:(BOOL)retryDetach
              error:(NSError **)error {
    if (retryDetach && loopUser) {
        status = jsbay_engine_detach_loop(_identifier);
        detached = status == JSBAY_OK;
    }
    jsbay_status_t destroyStatus = jsbay_engine_destroy(_identifier);
    bool destroyed = false;
    (void)jsbay_engine_is_destroyed(_identifier, &destroyed);
    BOOL destroyAccepted = destroyStatus == JSBAY_OK || destroyed;
    // Release once detach succeeded or teardown has removed the engine. Otherwise keep the retain for a later close.
    if (loopUser && (detached || destroyed)) {
        [(__bridge JSBayLoopBinding *)loopUser shutdown];
        CFBridgingRelease(loopUser);
        _loopUserData = NULL;
    } else if (loopUser) {
        _loopUserData = loopUser;
    }
    self.teardownPending = !destroyAccepted;
    if (!destroyAccepted) {
        if (error)
            *error = JSBayStatusError(destroyStatus);
        return NO;
    }
    if (!detached) {
        if (error)
            *error = JSBayStatusError(status);
        return NO;
    }
    return YES;
}
- (JSBayValue *)ownedValue:(uint64_t)handle {
    JSBayValue *value = [[JSBayValue alloc] initWithEngine:self handle:handle borrowed:NO];
    [_scopes.lastObject trackOwned:value];
    return value;
}
- (JSBayValue *)valueResult:(jsbay_status_t)status
                      value:(uint64_t)value
                  exception:(uint64_t)exception
                      error:(NSError **)error {
    if (status == JSBAY_OK && value && !exception)
        return [self ownedValue:value];
    if (status == JSBAY_EXCEPTION && exception && !value) {
        if (error)
            *error =
                [NSError errorWithDomain:JSBayErrorDomain
                                    code:status
                                userInfo:@{JSBayExceptionValueKey : [self ownedValue:exception]}];
        return nil;
    }
    if (error)
        *error = JSBayStatusError(status);
    return nil;
}
- (BOOL)voidResult:(jsbay_status_t)status exception:(uint64_t)exception error:(NSError **)error {
    if (status == JSBAY_OK && !exception)
        return YES;
    if (status == JSBAY_EXCEPTION && exception) {
        if (error)
            *error =
                [NSError errorWithDomain:JSBayErrorDomain
                                    code:status
                                userInfo:@{JSBayExceptionValueKey : [self ownedValue:exception]}];
        return NO;
    }
    if (error)
        *error = JSBayStatusError(status);
    return NO;
}
- (JSBayValue *)localZeroArg:(jsbay_status_t (*)(jsbay_scope_t, jsbay_local_t *))fn
                       error:(NSError **)error {
    __block JSBayValue *result = nil;
    if (!JSBayRunTurn(self, error, ^BOOL(jsbay_scope_t scope, NSError **outError) {
            jsbay_local_t local = 0;
            jsbay_status_t s = fn(scope, &local);
            result = JSBayTurnRetainValue(self, scope, s, local, 0, outError);
            return result != nil;
        }))
        return nil;
    return result;
}
- (JSBayValue *)retainImmediate:(jsbay_local_t)local error:(NSError **)error {
    __block JSBayValue *result = nil;
    if (!JSBayRunTurn(self, error, ^BOOL(jsbay_scope_t scope, NSError **outError) {
            result = JSBayTurnRetainValue(self, scope, JSBAY_OK, local, 0, outError);
            return result != nil;
        }))
        return nil;
    return result;
}
- (JSBayValue *)evaluateUTF8Bytes:(jsbay_utf8_t)sourceUTF8
                         filename:(NSString *)filename
                            cache:(JSBayCacheOptions *)cache
                            error:(NSError **)error {
    NSData *filenameData, *directoryData, *versionData;
    jsbay_utf8_t filenameUTF8, directoryUTF8, versionUTF8;
    if (!JSBayUTF8(filename, &filenameData, &filenameUTF8, error))
        return nil;
    uint64_t value = 0, exception = 0;
    BOOL hit = NO;
    jsbay_engine_evaluate_options_t options, *optionPtr = NULL;
    if (cache) {
        cache.didHit = NO;
        if (!JSBayUTF8(cache.directory, &directoryData, &directoryUTF8, error) ||
            !JSBayUTF8(cache.version, &versionData, &versionUTF8, error))
            return nil;
        options =
            (jsbay_engine_evaluate_options_t){sizeof(options), directoryUTF8, versionUTF8, &hit};
        optionPtr = &options;
    }
    jsbay_status_t status =
        jsbay_engine_evaluate(_identifier, sourceUTF8, filenameUTF8, optionPtr, &value, &exception);
    if (cache)
        cache.didHit = hit;
    return [self valueResult:status value:value exception:exception error:error];
}
- (JSBayValue *)evaluate:(NSString *)source
                filename:(NSString *)filename
                   cache:(JSBayCacheOptions *)cache
                   error:(NSError **)error {
    if (![self requireOpen:error])
        return nil;
    uint8_t srcStack[1024];
    NSData *sourceData = nil;
    jsbay_utf8_t sourceText;
    if (!JSBayUTF8Buffered(source, srcStack, sizeof(srcStack), &sourceData, &sourceText, error))
        return nil;
    return [self evaluateUTF8Bytes:sourceText filename:filename cache:cache error:error];
}
- (JSBayValue *)evaluateUTF8Data:(NSData *)source
                        filename:(NSString *)filename
                           cache:(JSBayCacheOptions *)cache
                           error:(NSError **)error {
    if (![self requireOpen:error])
        return nil;
    if (!source) {
        if (error)
            *error = JSBayStatusError(JSBAY_INVALID_ARGUMENT);
        return nil;
    }
    __attribute__((objc_precise_lifetime)) NSData *sourceData = source;
    jsbay_utf8_t sourceUTF8 = {sourceData.bytes, sourceData.length};
    return [self evaluateUTF8Bytes:sourceUTF8 filename:filename cache:cache error:error];
}
- (JSBayValue *)globalValue:(NSError **)error {
    return [self localZeroArg:jsbay_local_global error:error];
}
- (JSBayValue *)undefinedValue:(NSError **)error {
    return [self retainImmediate:JSBAY_LOCAL_UNDEFINED error:error];
}
- (JSBayValue *)nullValue:(NSError **)error {
    return [self retainImmediate:JSBAY_LOCAL_NULL error:error];
}
- (JSBayValue *)objectValue:(NSError **)error {
    return [self localZeroArg:jsbay_local_new_object error:error];
}
- (JSBayValue *)arrayValue:(NSError **)error {
    return [self localZeroArg:jsbay_local_new_array error:error];
}
- (JSBayValue *)boolValue:(BOOL)x error:(NSError **)e {
    return [self retainImmediate:JSBAY_LOCAL_BOOL(x) error:e];
}
- (JSBayValue *)numberValue:(double)x error:(NSError **)e {
    return [self retainImmediate:JSBAY_LOCAL_F64(x) error:e];
}
- (JSBayValue *)stringValue:(NSString *)x error:(NSError **)e {
    return [self stringLike:x function:jsbay_local_new_string error:e];
}
- (JSBayValue *)errorValue:(NSString *)x error:(NSError **)e {
    return [self stringLike:x function:jsbay_local_new_error error:e];
}
- (JSBayValue *)stringLike:(NSString *)x
                  function:(jsbay_status_t (*)(jsbay_scope_t, jsbay_utf8_t, jsbay_local_t *))fn
                     error:(NSError **)e {
    NSData *d;
    jsbay_utf8_t text;
    if (!JSBayUTF8(x, &d, &text, e))
        return nil;
    __block JSBayValue *result = nil;
    if (!JSBayRunTurn(self, e, ^BOOL(jsbay_scope_t scope, NSError **outError) {
            jsbay_local_t v = 0;
            jsbay_status_t s = fn(scope, text, &v);
            result = JSBayTurnRetainValue(self, scope, s, v, 0, outError);
            return result != nil;
        }))
        return nil;
    return result;
}
- (JSBayValue *)arrayBufferValue:(NSData *)input error:(NSError **)error {
    __block JSBayValue *result = nil;
    if (!JSBayRunTurn(self, error, ^BOOL(jsbay_scope_t scope, NSError **outError) {
            jsbay_local_t v = 0;
            jsbay_status_t s = jsbay_local_new_array_buffer(scope, input.bytes, input.length, &v);
            result = JSBayTurnRetainValue(self, scope, s, v, 0, outError);
            return result != nil;
        }))
        return nil;
    return result;
}
static void JSBayCFReleaseDeallocator(void *userData, void *bytes, size_t len) {
    (void)bytes;
    (void)len;
    if (userData)
        CFRelease(userData);
}
- (JSBayValue *)arrayBufferValueNoCopy:(NSData *)input error:(NSError **)error {
    if (![self requireOpen:error])
        return nil;
    if (!input) {
        if (error)
            *error = JSBayStatusError(JSBAY_INVALID_ARGUMENT);
        return nil;
    }
    if (input.length == 0)
        return [self arrayBufferValue:input error:error];
    NSMutableData *mutableCopy = [input mutableCopy];
    if (!mutableCopy || mutableCopy.length != input.length || !mutableCopy.mutableBytes) {
        if (error)
            *error = JSBayStatusError(JSBAY_OUT_OF_MEMORY);
        return nil;
    }
    void *bytes = mutableCopy.mutableBytes;
    const NSUInteger len = mutableCopy.length;
    __block JSBayValue *result = nil;
    if (!JSBayRunTurn(self, error, ^BOOL(jsbay_scope_t scope, NSError **outError) {
            void *retained = (void *)CFBridgingRetain(mutableCopy);
            jsbay_local_t v = 0;
            jsbay_status_t s = jsbay_local_new_array_buffer_no_copy(
                scope, bytes, len, JSBayCFReleaseDeallocator, retained, &v);
            result = JSBayTurnRetainValue(self, scope, s, v, 0, outError);
            return result != nil;
        }))
        return nil;
    return result;
}
static void JSBayBlockDeallocatorTrampoline(void *userData, void *bytes, size_t len) {
    if (userData) {
        JSBayBytesDeallocator block = (__bridge_transfer JSBayBytesDeallocator)userData;
        block(bytes, len);
    }
}
- (JSBayValue *)arrayBufferValueWithBytesNoCopy:(nullable void *)bytes
                                         length:(NSUInteger)length
                                    deallocator:(nullable JSBayBytesDeallocator)deallocator
                                          error:(NSError **)error {
    if (![self requireOpen:error]) {
        if (deallocator)
            deallocator(bytes, length);
        return nil;
    }
    if (length == 0) {
        if (deallocator)
            deallocator(bytes, 0);
        return [self arrayBufferValue:[NSData data] error:error];
    }
    if (!bytes) {
        if (deallocator)
            deallocator(bytes, length);
        if (error)
            *error = JSBayStatusError(JSBAY_INVALID_ARGUMENT);
        return nil;
    }
    __block BOOL handedToNative = NO;
    __block JSBayValue *result = nil;
    if (!JSBayRunTurn(self, error, ^BOOL(jsbay_scope_t scope, NSError **outError) {
            void *user = deallocator ? (void *)CFBridgingRetain([deallocator copy]) : NULL;
            handedToNative = YES;
            jsbay_local_t v = 0;
            jsbay_status_t s = jsbay_local_new_array_buffer_no_copy(
                scope, bytes, length, deallocator ? JSBayBlockDeallocatorTrampoline : NULL, user,
                &v);
            result = JSBayTurnRetainValue(self, scope, s, v, 0, outError);
            return result != nil;
        })) {
        if (!handedToNative && deallocator)
            deallocator(bytes, length);
        return nil;
    }
    return result;
}
- (JSBayValue *)jsonValue:(NSString *)x error:(NSError **)e {
    NSData *d;
    jsbay_utf8_t text;
    if (!JSBayUTF8(x, &d, &text, e))
        return nil;
    __block JSBayValue *result = nil;
    if (!JSBayRunTurn(self, e, ^BOOL(jsbay_scope_t scope, NSError **outError) {
            jsbay_local_t v = 0, ex = 0;
            jsbay_status_t s = jsbay_local_new_json(scope, text, &v, &ex);
            result = JSBayTurnRetainValue(self, scope, s, v, ex, outError);
            return result != nil;
        }))
        return nil;
    return result;
}
- (JSBayValue *)bind:(NSString *)name
            callback:(JSBayNativeCallback)callback
               error:(NSError **)error {
    if (![self requireOpen:error])
        return nil;
    NSData *d;
    jsbay_utf8_t text;
    if (!JSBayUTF8(name, &d, &text, error))
        return nil;
    JSBayBinding *b = [JSBayBinding new];
    b.engine = self;
    b.callback = callback;
    void *user = (void *)CFBridgingRetain(b);
    uint64_t f = 0, ex = 0;
    jsbay_status_t s = jsbay_engine_bind_local(_identifier, text, JSBayHostCallback, user,
                                               JSBayHostFinalize, &f, &ex);
    if (s != JSBAY_OK) {
        CFBridgingRelease(user);
        return [self valueResult:s value:f exception:ex error:error];
    }
    return [self ownedValue:f];
}
- (JSBayTurnScope *)borrowTurnScope:(jsbay_scope_t)scope {
    return [[JSBayTurnScope alloc] initWithEngine:self rawScope:scope];
}
- (void)returnTurnScope:(JSBayTurnScope *)turnScope {
    [turnScope invalidate];
}
- (BOOL)withTurn:(JSBayTurnBlock)block error:(NSError **)error {
    if (!block) {
        if (error)
            *error = JSBayStatusError(JSBAY_INVALID_ARGUMENT);
        return NO;
    }
    return JSBayRunTurn(self, error, ^BOOL(jsbay_scope_t scope, NSError **outError) {
        JSBayTurnScope *turnScope = [self borrowTurnScope:scope];
        BOOL ok = NO;
        @try {
            ok = block(turnScope, outError);
        } @finally {
            [self returnTurnScope:turnScope];
        }
        return ok;
    });
}
- (nullable JSBayPropertyKey *)createKey:(NSString *)name error:(NSError **)error {
    if (![self requireOpen:error])
        return nil;
    NSData *d;
    jsbay_utf8_t text;
    if (!JSBayUTF8(name, &d, &text, error))
        return nil;
    jsbay_key_t raw = 0;
    jsbay_status_t s = jsbay_key_create(_identifier, text, &raw);
    if (s != JSBAY_OK || !raw) {
        if (error)
            *error = JSBayStatusError(s);
        return nil;
    }
    return [[JSBayPropertyKey alloc] initWithEngine:self rawKey:raw];
}
- (nullable JSBayValue *)bindLocal:(NSString *)name
                          callback:(JSBayLocalCallback)callback
                             error:(NSError **)error {
    if (![self requireOpen:error])
        return nil;
    NSData *d;
    jsbay_utf8_t text;
    if (!JSBayUTF8(name, &d, &text, error))
        return nil;
    JSBayLocalBinding *b = [JSBayLocalBinding new];
    b.engine = self;
    b.callback = callback;
    void *user = (void *)CFBridgingRetain(b);
    uint64_t f = 0, ex = 0;
    jsbay_status_t s = jsbay_engine_bind_local(_identifier, text, JSBayHostLocalCallback, user,
                                               JSBayHostFinalize, &f, &ex);
    if (s != JSBAY_OK) {
        CFBridgingRelease(user);
        return [self valueResult:s value:f exception:ex error:error];
    }
    return [self ownedValue:f];
}
- (nullable JSBayValue *)bindNumber:(NSString *)name
                           callback:(JSBayNumberCallback)callback
                              error:(NSError **)error {
    if (![self requireOpen:error])
        return nil;
    NSData *d;
    jsbay_utf8_t text;
    if (!JSBayUTF8(name, &d, &text, error))
        return nil;
    JSBayNumberBinding *b = [JSBayNumberBinding new];
    b.callback = callback;
    void *user = (void *)CFBridgingRetain(b);
    uint64_t f = 0, ex = 0;
    jsbay_status_t s = jsbay_engine_bind_local_f64(_identifier, text, JSBayHostNumberCallback, user,
                                                   JSBayHostFinalize, &f, &ex);
    if (s != JSBAY_OK) {
        CFBridgingRelease(user);
        return [self valueResult:s value:f exception:ex error:error];
    }
    return [self ownedValue:f];
}
- (JSBayValue *)bindSync:(NSString *)name
     timeoutMilliseconds:(uint64_t)timeoutMilliseconds
                 starter:(JSBaySyncStarter)starter
                   error:(NSError **)error {
    if (![self requireOpen:error])
        return nil;
    if (!timeoutMilliseconds) {
        if (error)
            *error = JSBayStatusError(JSBAY_INVALID_ARGUMENT);
        return nil;
    }
    NSData *d;
    jsbay_utf8_t text;
    if (!JSBayUTF8(name, &d, &text, error))
        return nil;
    JSBaySyncBinding *b = [JSBaySyncBinding new];
    b.engine = self;
    b.starter = starter;
    void *user = (void *)CFBridgingRetain(b);
    uint64_t f = 0, ex = 0;
    jsbay_status_t s = jsbay_engine_bind_sync(_identifier, text, JSBaySyncStart, user,
                                              JSBayHostFinalize, timeoutMilliseconds, &f, &ex);
    if (s != JSBAY_OK) {
        CFBridgingRelease(user);
        return [self valueResult:s value:f exception:ex error:error];
    }
    return [self ownedValue:f];
}
- (BOOL)runLoop:(NSError **)error {
    if (![self requireOpen:error])
        return NO;
    if (pthread_main_np() && !_allowMainRunLoopAttach) {
        if (error)
            *error = JSBayStatusError(JSBAY_INVALID_ARGUMENT);
        return NO;
    }
    jsbay_status_t detached = jsbay_engine_detach_loop(_identifier);
    if (detached != JSBAY_OK) {
        if (error)
            *error = JSBayStatusError(detached);
        return NO;
    }
    jsbay_status_t status = jsbay_engine_run_loop(_identifier);
    if (status != JSBAY_OK) {
        /* A synchronous engine has no platform loop driver, so it stays detached after runLoop returns or fails. */
        if (!_synchronous) {
            jsbay_status_t restored = [self restoreAutomaticLoop];
            if (restored != JSBAY_OK && self.open)
                _loopRestoreFailure = restored;
        }
        if (error)
            *error = JSBayStatusError(status);
        return NO;
    }
    if (!self.open || _synchronous)
        return YES;
    status = [self restoreAutomaticLoop];
    if (status != JSBAY_OK) {
        _loopRestoreFailure = status;
        if (error)
            *error = JSBayStatusError(status);
        return NO;
    }
    return YES;
}
- (BOOL)stopLoop {
    NSLock *lock = JSBayEngineStateLock();
    [lock lock];
    if (!self.open) {
        [lock unlock];
        return NO;
    }
    BOOL result = jsbay_engine_stop_loop(_identifier) == JSBAY_OK;
    [lock unlock];
    return result;
}
- (BOOL)suspendLoop {
    NSLock *lock = JSBayEngineStateLock();
    [lock lock];
    if (!self.open) {
        [lock unlock];
        return NO;
    }
    BOOL result = jsbay_engine_suspend(_identifier) == JSBAY_OK;
    [lock unlock];
    return result;
}
- (BOOL)resumeLoop {
    NSLock *lock = JSBayEngineStateLock();
    [lock lock];
    if (!self.open) {
        [lock unlock];
        return NO;
    }
    BOOL result = jsbay_engine_resume(_identifier) == JSBAY_OK;
    [lock unlock];
    return result;
}
- (BOOL)isSuspended {
    NSLock *lock = JSBayEngineStateLock();
    [lock lock];
    if (!self.open) {
        [lock unlock];
        return NO;
    }
    bool susp = false;
    BOOL result = jsbay_engine_is_suspended(_identifier, &susp) == JSBAY_OK && susp;
    [lock unlock];
    return result;
}
- (BOOL)setAdmissionClass:(JSBayAdmissionClass)admissionClass {
    NSLock *lock = JSBayEngineStateLock();
    [lock lock];
    if (!self.open) {
        [lock unlock];
        return NO;
    }
    BOOL result = jsbay_engine_set_admission_class(
                      _identifier, (jsbay_admission_class_t)admissionClass) == JSBAY_OK;
    [lock unlock];
    return result;
}
- (JSBayAdmissionClass)admissionClass {
    NSLock *lock = JSBayEngineStateLock();
    [lock lock];
    if (!self.open) {
        [lock unlock];
        return JSBayAdmissionClassForeground;
    }
    jsbay_admission_class_t cls = JSBAY_ADMISSION_FOREGROUND;
    (void)jsbay_engine_get_admission_class(_identifier, &cls);
    [lock unlock];
    return (JSBayAdmissionClass)cls;
}

+ (NSArray<NSNumber *> *)listEngines {
    size_t need = 0;
    if (jsbay_engine_list(NULL, 0, &need) != JSBAY_OK || need == 0)
        return @[];
    for (int attempt = 0; attempt < 2; attempt++) {
        size_t cap = need;
        jsbay_engine_t *buf = (jsbay_engine_t *)malloc(cap * sizeof(jsbay_engine_t));
        if (!buf)
            return @[];
        size_t n = 0;
        if (jsbay_engine_list(buf, cap, &n) != JSBAY_OK) {
            free(buf);
            return @[];
        }
        if (n > cap && attempt == 0) {
            free(buf);
            need = n;
            continue;
        }
        if (n > cap)
            n = cap;
        NSMutableArray<NSNumber *> *out = [NSMutableArray arrayWithCapacity:n];
        for (size_t i = 0; i < n; i++)
            [out addObject:@(buf[i])];
        free(buf);
        return out;
    }
    return @[];
}
+ (JSBayInstanceSnapshot *)snapshotForIdentifier:(uint64_t)identifier {
    jsbay_instance_snapshot_t snap = {.struct_size = sizeof(snap)};
    if (jsbay_engine_snapshot(identifier, &snap) != JSBAY_OK)
        return nil;
    JSBayInstanceSnapshot *out = [JSBayInstanceSnapshot new];
    out.engine = snap.engine;
    out.ownerThreadId = snap.owner_thread_id;
    out.loopMode = snap.loop_mode;
    out.flags = snap.flags;
    out.admissionClass = (JSBayAdmissionClass)snap.admission_class;
    out.timersReserved = snap.timers_reserved;
    out.timersRegistered = snap.timers_registered;
    out.scriptTasksQueued = snap.script_tasks_queued;
    out.nativeTasksQueued = snap.native_tasks_queued;
    out.pendingBytes = snap.pending_bytes;
    out.maxTimers = snap.max_timers;
    out.maxPendingTasks = snap.max_pending_tasks;
    out.maxPendingBytes = snap.max_pending_bytes;
    return out;
}
- (JSBayInstanceSnapshot *)snapshot {
    NSLock *lock = JSBayEngineStateLock();
    [lock lock];
    if (!self.open) {
        [lock unlock];
        return nil;
    }
    uint64_t handle = _identifier;
    [lock unlock];
    return [JSBayEngine snapshotForIdentifier:handle];
}
- (BOOL)requestInterrupt {
    NSLock *lock = JSBayEngineStateLock();
    [lock lock];
    if (!self.open) {
        [lock unlock];
        return NO;
    }
    BOOL result = jsbay_engine_request_interrupt(_identifier) == JSBAY_OK;
    [lock unlock];
    return result;
}
- (BOOL)clearInterrupt:(NSError **)e {
    if (![self requireOpen:e])
        return NO;
    return jsbay_engine_clear_interrupt(_identifier) == JSBAY_OK;
}
- (BOOL)setExecutionTimeLimitMilliseconds:(uint64_t)x error:(NSError **)e {
    if (![self requireOpen:e])
        return NO;
    return jsbay_engine_set_execution_time_limit(_identifier, x) == JSBAY_OK;
}
- (BOOL)setExecutionBudgetMilliseconds:(uint64_t)x error:(NSError **)e {
    if (![self requireOpen:e])
        return NO;
    return jsbay_engine_set_execution_budget(_identifier, x) == JSBAY_OK;
}
- (BOOL)setMemoryLimitBytes:(uint64_t)x error:(NSError **)e {
    if (![self requireOpen:e])
        return NO;
    return jsbay_engine_set_memory_limit(_identifier, x) == JSBAY_OK;
}
- (BOOL)postScriptUTF8Bytes:(jsbay_utf8_t)sourceText
                   filename:(NSString *)filename
                 completion:(JSBaySubmissionCompletion)completion
                      error:(NSError **)error {
    NSData *filenameData;
    jsbay_utf8_t filenameText;
    if (!JSBayUTF8(filename, &filenameData, &filenameText, error))
        return NO;
    void *user =
        completion ? (void *)CFBridgingRetain([[JSBaySubmissionBinding alloc] init]) : NULL;
    if (completion)
        ((__bridge JSBaySubmissionBinding *)user).completion = completion;
    BOOL accepted =
        jsbay_engine_post_script(_identifier, sourceText, filenameText,
                                 completion ? JSBaySubmissionComplete : NULL, user) == JSBAY_OK;
    if (!accepted && user)
        CFBridgingRelease(user);
    return accepted;
}
- (BOOL)postScript:(NSString *)source
          filename:(NSString *)filename
        completion:(JSBaySubmissionCompletion)completion
             error:(NSError **)error {
    if (![self requireOpenCrossThread:error])
        return NO;
    uint8_t srcStack[1024];
    NSData *sourceData = nil;
    jsbay_utf8_t sourceText;
    if (!JSBayUTF8Buffered(source, srcStack, sizeof(srcStack), &sourceData, &sourceText, error))
        return NO;
    return [self postScriptUTF8Bytes:sourceText
                            filename:filename
                          completion:completion
                               error:error];
}
- (BOOL)postScriptUTF8Data:(NSData *)source
                  filename:(NSString *)filename
                completion:(JSBaySubmissionCompletion)completion
                     error:(NSError **)error {
    if (![self requireOpenCrossThread:error])
        return NO;
    if (!source) {
        if (error)
            *error = JSBayStatusError(JSBAY_INVALID_ARGUMENT);
        return NO;
    }
    __attribute__((objc_precise_lifetime)) NSData *sourceData = source;
    jsbay_utf8_t sourceText = {sourceData.bytes, sourceData.length};
    return [self postScriptUTF8Bytes:sourceText
                            filename:filename
                          completion:completion
                               error:error];
}
- (BOOL)postFenceSealingShutdown:(BOOL)sealShutdown
                      completion:(JSBaySubmissionCompletion)completion
                           error:(NSError **)error {
    if (![self requireOpenCrossThread:error])
        return NO;
    void *user =
        completion ? (void *)CFBridgingRetain([[JSBaySubmissionBinding alloc] init]) : NULL;
    if (completion)
        ((__bridge JSBaySubmissionBinding *)user).completion = completion;
    BOOL accepted =
        jsbay_engine_post_fence(_identifier, sealShutdown,
                                completion ? JSBaySubmissionComplete : NULL, user) == JSBAY_OK;
    if (!accepted && user)
        CFBridgingRelease(user);
    return accepted;
}
- (BOOL)postGc:(NSError **)error {
    if (![self requireOpenCrossThread:error])
        return NO;
    return jsbay_engine_post_gc(_identifier) == JSBAY_OK;
}
- (BOOL)beginShutdownWithGraceMilliseconds:(uint64_t)milliseconds error:(NSError **)error {
    if (!milliseconds) {
        if (error)
            *error = JSBayStatusError(JSBAY_INVALID_ARGUMENT);
        return NO;
    }
    NSLock *lock = JSBayEngineStateLock();
    [lock lock];
    if (!self.open) {
        [lock unlock];
        if (error)
            *error = JSBayStatusError(JSBAY_INSTANCE_NOT_FOUND);
        return NO;
    }
    jsbay_status_t st = jsbay_engine_begin_shutdown(_identifier, milliseconds);
    [lock unlock];
    if (st != JSBAY_OK) {
        if (error)
            *error = JSBayStatusError(st);
        return NO;
    }
    return YES;
}
- (JSBayShutdownStatus *)shutdownStatus {
    NSLock *lock = JSBayEngineStateLock();
    [lock lock];
    if (!self.open) {
        [lock unlock];
        return nil;
    }
    jsbay_shutdown_status_t status;
    BOOL found = jsbay_engine_shutdown_status(_identifier, &status) == JSBAY_OK;
    [lock unlock];
    if (!found)
        return nil;
    JSBayShutdownStatus *out = [JSBayShutdownStatus new];
    out.phase = (JSBayShutdownPhase)status.phase;
    out.remainingMilliseconds = status.remaining_ms;
    return out;
}
- (BOOL)cancel {
    NSLock *lock = JSBayEngineStateLock();
    [lock lock];
    BOOL result = self.open && jsbay_engine_cancel(_identifier) == JSBAY_OK;
    [lock unlock];
    return result;
}
- (BOOL)setResourceLimits:(JSBayResourceLimits *)limits error:(NSError **)e {
    if (![self requireOpen:e])
        return NO;
    if (!limits) {
        if (e)
            *e = JSBayStatusError(JSBAY_INVALID_ARGUMENT);
        return NO;
    }
    jsbay_resource_limits_t c_limits = [limits cLimits];
    return jsbay_engine_set_resource_limits(_identifier, &c_limits) == JSBAY_OK;
}
- (JSBayResourceUsage *)resourceUsage:(NSError **)e {
    if (![self requireOpen:e])
        return nil;
    jsbay_resource_usage_t usage = {.struct_size = sizeof(usage)};
    if (jsbay_engine_get_resource_usage(_identifier, &usage) != JSBAY_OK) {
        if (e)
            *e = JSBayStatusError(JSBAY_INVALID_ARGUMENT);
        return nil;
    }
    JSBayResourceLimits *limits = [JSBayResourceLimits new];
    limits.maxTimers = usage.max_timers;
    limits.maxTsfnHandles = usage.max_tsfn_handles;
    limits.maxPendingCalls = usage.max_pending_calls;
    limits.maxPendingBytes = usage.max_pending_bytes;
    limits.maxPendingTasks = usage.max_pending_tasks;
    JSBayResourceUsage *out = [JSBayResourceUsage new];
    out.timers = usage.timers;
    out.tsfnHandles = usage.tsfn_handles;
    out.pendingCalls = usage.pending_calls;
    out.nativeTasks = usage.native_tasks;
    out.scriptTasks = usage.script_tasks;
    out.pendingBytes = usage.pending_bytes;
    out.limits = limits;
    return out;
}
+ (JSBayResourceGlobalUsage *)globalResourceUsage:(NSError **)e {
    jsbay_resource_global_usage_t usage = {.struct_size = sizeof(usage)};
    if (jsbay_resource_global_usage(&usage) != JSBAY_OK) {
        if (e)
            *e = JSBayStatusError(JSBAY_INVALID_ARGUMENT);
        return nil;
    }
    JSBayResourceGlobalUsage *out = [JSBayResourceGlobalUsage new];
    out.timers = usage.timers;
    out.tsfnHandles = usage.tsfn_handles;
    out.pendingCalls = usage.pending_calls;
    out.nativeTasks = usage.native_tasks;
    out.scriptTasks = usage.script_tasks;
    out.pendingBytes = usage.pending_bytes;
    out.maxTimers = usage.max_timers;
    out.maxTsfnHandles = usage.max_tsfn_handles;
    out.maxPendingCalls = usage.max_pending_calls;
    out.maxNativeTasks = usage.max_native_tasks;
    out.maxScriptTasks = usage.max_script_tasks;
    out.maxPendingBytes = usage.max_pending_bytes;
    out.fgHeadroomTimers = usage.fg_headroom_timers;
    out.fgHeadroomTsfnHandles = usage.fg_headroom_tsfn_handles;
    out.fgHeadroomPendingCalls = usage.fg_headroom_pending_calls;
    out.fgHeadroomNativeTasks = usage.fg_headroom_native_tasks;
    out.fgHeadroomScriptTasks = usage.fg_headroom_script_tasks;
    out.fgHeadroomPendingBytes = usage.fg_headroom_pending_bytes;
    out.bgEffectiveMaxTimers = usage.bg_effective_max_timers;
    out.bgEffectiveMaxTsfnHandles = usage.bg_effective_max_tsfn_handles;
    out.bgEffectiveMaxPendingCalls = usage.bg_effective_max_pending_calls;
    out.bgEffectiveMaxNativeTasks = usage.bg_effective_max_native_tasks;
    out.bgEffectiveMaxScriptTasks = usage.bg_effective_max_script_tasks;
    out.bgEffectiveMaxPendingBytes = usage.bg_effective_max_pending_bytes;
    return out;
}

- (NSDictionary<NSString *, NSNumber *> *)memoryUsage:(NSError **)e {
    if (![self requireOpen:e])
        return nil;
    jsbay_memory_usage_t u;
    memset(&u, 0, sizeof(u));
    u.struct_size = (uint32_t)sizeof(u);
    jsbay_status_t st = jsbay_engine_get_memory_usage(_identifier, &u);
    if (st != JSBAY_OK) {
        if (e)
            *e = JSBayStatusError(st);
        return nil;
    }
    return @{
        @"mallocCount" : @(u.malloc_count),
        @"mallocSize" : @(u.malloc_size),
        @"mallocLimit" : @(u.malloc_limit),
        @"memoryUsedCount" : @(u.memory_used_count),
        @"memoryUsedSize" : @(u.memory_used_size),
        @"atomCount" : @(u.atom_count),
        @"atomSize" : @(u.atom_size),
        @"objCount" : @(u.obj_count),
        @"objSize" : @(u.obj_size),
        @"shapeCount" : @(u.shape_count),
    };
}
- (BOOL)runGc:(NSError **)e {
    if (![self requireOpen:e])
        return NO;
    return jsbay_engine_run_gc(_identifier) == JSBAY_OK;
}
- (NSNumber *)startInspectorOnPort:(uint16_t)port error:(NSError **)error {
    if (![self requireOpen:error])
        return nil;
    uint16_t actual = 0;
    return jsbay_engine_inspector_start(_identifier, port, &actual) == JSBAY_OK ? @(actual) : nil;
}
- (BOOL)stopInspector:(NSError **)error {
    if (![self requireOpen:error])
        return NO;
    (void)jsbay_engine_inspector_stop(_identifier);
    return YES;
}
- (JSBayCallbackScope *)beginCallbackScope {
    JSBayCallbackScope *s = [JSBayCallbackScope new];
    [_scopes addObject:s];
    return s;
}
- (void)endCallbackScope:(JSBayCallbackScope *)scope {
    NSCAssert(_scopes.lastObject == scope, @"scope order");
    [_scopes removeLastObject];
    [scope close];
}
@end
