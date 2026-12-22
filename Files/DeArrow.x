#import "Headers.h"

// DeArrow thumbnail replacement (https://dearrow.ajay.app)
// API docs: https://wiki.sponsor.ajay.app/w/API_Docs/DeArrow
//
// Speed optimisations:
//  - Branding and the thumbnail are requested concurrently. The speculative
//    getThumbnail call omits the time parameter; its X-Timestamp response header is
//    checked against the branding timestamp and the image is reused if they match.
//  - Resolved frames are cached on disk (in addition to the in-memory NSCache), so
//    subsequent launches/scrolls replace YouTube's thumbnail immediately.
//  - Concurrent requests for the same video/frame are coalesced into one request.
//
// The ELMImageNode hooks let %orig load YouTube's thumbnail first, then we look
// up DeArrow for a replacement frame and call -[ELMImageNode setImage:] again.
// Replacement choice: trusted community thumbnail (locked = true or votes >= 0),
// else a random-time screenshot (randomTime * videoDuration) when the duration
// is known, else YouTube's thumbnail stays as-is.

@interface YMDeArrowJob : NSObject
@property (nonatomic, copy) NSString *videoID;
@property (nonatomic, strong) NSMutableArray<ELMImageNode *> *nodes;
@property (nonatomic, assign) BOOL brandingDone;
@property (nonatomic, strong) NSNumber *brandingTime;
@property (nonatomic, assign) BOOL specDone;
@property (nonatomic, strong) UIImage *specImage;
@property (nonatomic, strong) NSData *specData;
@property (nonatomic, strong) NSNumber *specTimestamp;
@end

@implementation YMDeArrowJob
@end

@interface YMDeArrow ()
+ (NSString *)cachePath;
+ (NSString *)imagesDirectory;
+ (NSString *)diskPathForVideoID:(NSString *)videoID time:(double)time;
+ (NSString *)imageKeyForVideoID:(NSString *)videoID time:(double)time;
+ (void)loadCacheIfNeeded;
+ (void)scheduleCacheSave;
+ (NSDictionary *)cachedEntryForVideoID:(NSString *)videoID;
+ (NSNumber *)pickTimeFromBranding:(NSDictionary *)json;
+ (void)fetchBrandingForVideoID:(NSString *)videoID completion:(void (^)(NSNumber *time))completion;
+ (void)startJobForVideoID:(NSString *)videoID node:(ELMImageNode *)node;
+ (void)fetchSpeculativeThumbnailForJob:(YMDeArrowJob *)job;
+ (void)loadImageForVideoID:(NSString *)videoID time:(double)time node:(ELMImageNode *)node;
+ (void)applyImage:(UIImage *)image toNode:(ELMImageNode *)node videoID:(NSString *)videoID time:(double)time;
+ (void)storeImage:(UIImage *)image data:(NSData *)data forVideoID:(NSString *)videoID time:(double)time;
+ (void)deliverImage:(UIImage *)image data:(NSData *)data forKey:(NSString *)key videoID:(NSString *)videoID time:(double)time;
@end

// videoID -> @{ @"time": NSNumber } for a DeArrow frame, or @{} (no @"time") = keep YouTube's.
static NSMutableDictionary<NSString *, NSDictionary *> *ymDeArrowCache = nil;
static NSCache<NSString *, UIImage *> *ymDeArrowImages = nil;
static NSMutableDictionary<NSString *, YMDeArrowJob *> *ymDeArrowJobs = nil;
static NSMutableDictionary<NSString *, NSMutableArray<ELMImageNode *> *> *ymDeArrowWaiters = nil;
static NSMutableSet<NSString *> *ymDeArrowFetching = nil;
static BOOL ymDeArrowCacheLoaded = NO;

// Marks which video a node is currently displaying so late results are dropped
// after cell reuse.
static const void *kYMDeArrowNodeVideoID = &kYMDeArrowNodeVideoID;
// Expected image key (videoID + time) for the current load; late results for an
// older DeArrow timestamp are dropped as well.
static const void *kYMDeArrowNodeImageKey = &kYMDeArrowNodeImageKey;

static void YMDeArrowOnMain(dispatch_block_t block) {
    if ([NSThread isMainThread]) block();
    else dispatch_async(dispatch_get_main_queue(), block);
}

static dispatch_queue_t YMDeArrowIOQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        queue = dispatch_queue_create("com.youmod.dearrow.io", attr);
    });
    return queue;
}

@implementation YMDeArrow

#pragma mark - Entry point

+ (void)applyToNode:(ELMImageNode *)node forURL:(NSURL *)url {
    if (!node || !url) return;
    NSString *videoID = [YMHelpers extractYouTubeVideoID:url.absoluteString];
    if (videoID.length != 11 || ![url.host isEqualToString:@"i.ytimg.com"]) return;

    // Tag the node; if it gets reused for another video, late callbacks bail out.
    objc_setAssociatedObject(node, kYMDeArrowNodeVideoID, videoID, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(node, kYMDeArrowNodeImageKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    NSDictionary *entry = [self cachedEntryForVideoID:videoID];
    if (entry) {
        NSNumber *time = entry[@"time"];
        if (time) [self loadImageForVideoID:videoID time:time.doubleValue node:node];
        return;
    }

    [self startJobForVideoID:videoID node:node];
}

#pragma mark - Cache

+ (NSString *)cachePath {
    // Not NSCachesDirectory: Cache.x wipes it at launch when AutoClearCache is on.
    NSString *appSupport = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = [appSupport stringByAppendingPathComponent:@"YouMod"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:@"DeArrowCache.plist"];
}

+ (NSString *)imagesDirectory {
    NSString *appSupport = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    return [[appSupport stringByAppendingPathComponent:@"YouMod"] stringByAppendingPathComponent:@"DeArrowImages"];
}

+ (NSString *)imageKeyForVideoID:(NSString *)videoID time:(double)time {
    return [NSString stringWithFormat:@"%@|%.3f", videoID, time];
}

+ (NSString *)diskPathForVideoID:(NSString *)videoID time:(double)time {
    NSString *name = [NSString stringWithFormat:@"%@_%.3f.img", videoID, time];
    return [[self imagesDirectory] stringByAppendingPathComponent:name];
}

+ (void)loadCacheIfNeeded {
    @synchronized (ymDeArrowCache) {
        if (ymDeArrowCacheLoaded) return;
        ymDeArrowCacheLoaded = YES;
        NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:[self cachePath]];
        NSTimeInterval now = NSDate.date.timeIntervalSince1970;
        for (NSString *key in disk) {
            NSDictionary *entry = disk[key];
            if ([entry isKindOfClass:[NSDictionary class]] && [entry[@"expires"] doubleValue] > now) {
                ymDeArrowCache[key] = entry;
            }
        }
    }
}

+ (void)scheduleCacheSave {
    static BOOL pending = NO;
    @synchronized (ymDeArrowCache) {
        if (pending) return;
        pending = YES;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSDictionary *snapshot;
        @synchronized (ymDeArrowCache) {
            snapshot = [ymDeArrowCache copy];
            pending = NO;
        }
        [snapshot writeToFile:[self cachePath] atomically:YES];
    });
}

+ (NSDictionary *)cachedEntryForVideoID:(NSString *)videoID {
    [self loadCacheIfNeeded];
    @synchronized (ymDeArrowCache) {
        NSDictionary *entry = ymDeArrowCache[videoID];
        if (entry && [entry[@"expires"] doubleValue] > NSDate.date.timeIntervalSince1970) return entry;
        if (entry) [ymDeArrowCache removeObjectForKey:videoID];
    }
    return nil;
}

#pragma mark - Branding lookup

// Returns the frame time (seconds) for the video, or nil to keep YouTube's thumbnail.
+ (NSNumber *)pickTimeFromBranding:(NSDictionary *)json {
    // API returns thumbnails in quality order; a submission is only trusted when
    // locked = true or votes >= 0. Entries marked original = true are "the original
    // is fine" votes, not replacements, so they are skipped.
    NSArray *thumbnails = [json[@"thumbnails"] isKindOfClass:[NSArray class]] ? json[@"thumbnails"] : nil;
    for (NSDictionary *thumb in thumbnails) {
        if (![thumb isKindOfClass:[NSDictionary class]]) continue;
        if (![thumb[@"locked"] boolValue] && [thumb[@"votes"] integerValue] < 0) continue;
        if ([thumb[@"original"] boolValue]) continue;
        NSNumber *timestamp = thumb[@"timestamp"];
        if ([timestamp isKindOfClass:[NSNumber class]]) return timestamp;
    }
    // No usable submission: fall back to a server-picked random-time screenshot.
    // randomTime (0..1) must be multiplied by the duration; unusable when unknown.
    NSNumber *duration = json[@"videoDuration"];
    NSNumber *randomTime = json[@"randomTime"];
    if ([duration isKindOfClass:[NSNumber class]] && [randomTime isKindOfClass:[NSNumber class]] && duration.doubleValue > 0) {
        return @(randomTime.doubleValue * duration.doubleValue);
    }
    return nil;
}

+ (void)fetchBrandingForVideoID:(NSString *)videoID completion:(void (^)(NSNumber *time))completion {
    NSString *urlStr = [NSString stringWithFormat:@"https://sponsor.ajay.app/api/branding?videoID=%@", videoID];
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithURL:[NSURL URLWithString:urlStr] completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSDictionary *entry = nil;
        NSTimeInterval expires = NSDate.date.timeIntervalSince1970;
        if (!error) {
            NSInteger statusCode = ((NSHTTPURLResponse *)response).statusCode;
            if (statusCode == 200) {
                NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                if ([json isKindOfClass:[NSDictionary class]]) {
                    NSNumber *time = [self pickTimeFromBranding:json];
                    if (time) entry = @{ @"time": time, @"expires": @(expires + 7 * 24 * 3600) };
                    // Negative result: shorter TTL so new submissions get picked up.
                    else entry = @{ @"expires": @(expires + 24 * 3600) };
                }
            } else if (statusCode == 404) {
                // No branding exists for this video at all.
                entry = @{ @"expires": @(expires + 24 * 3600) };
            }
            // Other failures are not cached so the lookup retries later.
        }
        NSNumber *resultTime = [entry[@"time"] isKindOfClass:[NSNumber class]] ? entry[@"time"] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (entry) {
                @synchronized (ymDeArrowCache) {
                    ymDeArrowCache[videoID] = entry;
                }
                [self scheduleCacheSave];
            }
            if (completion) completion(resultTime);
        });
    }];
    [task resume];
}

#pragma mark - Concurrent lookup job

+ (void)startJobForVideoID:(NSString *)videoID node:(ELMImageNode *)node {
    if (!ymDeArrowJobs) ymDeArrowJobs = [NSMutableDictionary dictionary];
    if (!ymDeArrowWaiters) ymDeArrowWaiters = [NSMutableDictionary dictionary];
    if (!ymDeArrowFetching) ymDeArrowFetching = [NSMutableSet set];

    YMDeArrowJob *existing = ymDeArrowJobs[videoID];
    if (existing) {
        [existing.nodes addObject:node];
        return;
    }

    YMDeArrowJob *job = [YMDeArrowJob new];
    job.videoID = videoID;
    job.nodes = [NSMutableArray arrayWithObject:node];
    ymDeArrowJobs[videoID] = job;

    // Fire both requests at once: branding + speculative frameless thumbnail.
    [self fetchSpeculativeThumbnailForJob:job];

    [self fetchBrandingForVideoID:videoID completion:^(NSNumber *time) {
        @synchronized (ymDeArrowJobs) {
            if (ymDeArrowJobs[videoID] == job) [ymDeArrowJobs removeObjectForKey:videoID];
        }
        if (!time) {
            return;
        }

        double frameTime = time.doubleValue;
        BOOL specUsable = NO;
        if (job.specDone && job.specImage && job.specData.length > 0 && job.specTimestamp) {
            // The speculative response is only usable if it is for the frame the
            // branding response selected (same timestamp, within 10 ms).
            specUsable = fabs(job.specTimestamp.doubleValue - frameTime) <= 0.01;
        }

        if (specUsable) {
            [self storeImage:job.specImage data:job.specData forVideoID:videoID time:frameTime];
            for (ELMImageNode *target in job.nodes) {
                [self applyImage:job.specImage toNode:target videoID:videoID time:frameTime];
            }
        } else {
            for (ELMImageNode *target in job.nodes) {
                [self loadImageForVideoID:videoID time:frameTime node:target];
            }
        }
    }];
}

+ (NSNumber *)timestampFromResponse:(NSURLResponse *)response {
    if (![response isKindOfClass:[NSHTTPURLResponse class]]) return nil;
    NSDictionary *headers = ((NSHTTPURLResponse *)response).allHeaderFields;
    for (id key in headers) {
        if (![key isKindOfClass:[NSString class]]) continue;
        if ([key caseInsensitiveCompare:@"X-Timestamp"] != NSOrderedSame) continue;
        id value = headers[key];
        if ([value respondsToSelector:@selector(doubleValue)]) {
            double timestamp = [value doubleValue];
            if (timestamp >= 0) return @(timestamp);
        }
    }
    return nil;
}

+ (void)fetchSpeculativeThumbnailForJob:(YMDeArrowJob *)job {
    NSString *urlStr = [NSString stringWithFormat:@"https://dearrow-thumb.ajay.app/api/v1/getThumbnail?videoID=%@", job.videoID];
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithURL:[NSURL URLWithString:urlStr] completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSNumber *timestamp = nil;
        UIImage *image = nil;
        if (!error && data.length > 0 && ((NSHTTPURLResponse *)response).statusCode == 200) {
            timestamp = [self timestampFromResponse:response];
            if (timestamp) image = [UIImage imageWithData:data];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            @synchronized (ymDeArrowJobs) {
                // Ignore if the job already finished and switched to a timed fetch.
                if (ymDeArrowJobs[job.videoID] != job) return;
            }
            job.specDone = YES;
            job.specTimestamp = timestamp;
            job.specImage = image;
            job.specData = image ? data : nil;
        });
    }];
    [task resume];
}

#pragma mark - Frame image

+ (void)loadImageForVideoID:(NSString *)videoID time:(double)time node:(ELMImageNode *)node {
    NSString *key = [self imageKeyForVideoID:videoID time:time];
    objc_setAssociatedObject(node, kYMDeArrowNodeImageKey, key, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    UIImage *cached = [ymDeArrowImages objectForKey:key];
    if (cached) {
        [self applyImage:cached toNode:node videoID:videoID time:time];
        return;
    }

    @synchronized (ymDeArrowWaiters) {
        NSMutableArray<ELMImageNode *> *waiters = ymDeArrowWaiters[key];
        if (waiters) {
            [waiters addObject:node];
            return;
        }
        ymDeArrowWaiters[key] = [NSMutableArray arrayWithObject:node];
    }

    dispatch_async(YMDeArrowIOQueue(), ^{
        NSData *diskData = [NSData dataWithContentsOfFile:[self diskPathForVideoID:videoID time:time]];
        UIImage *diskImage = diskData.length > 0 ? [UIImage imageWithData:diskData] : nil;
        if (diskImage) {
            [ymDeArrowImages setObject:diskImage forKey:key];
            YMDeArrowOnMain(^{
                [self deliverImage:diskImage data:nil forKey:key videoID:videoID time:time];
            });
            return;
        }
        // Nothing on disk: start (or join) one network request for this frame.
        YMDeArrowOnMain(^{
            @synchronized (ymDeArrowFetching) {
                if ([ymDeArrowFetching containsObject:key]) return;
                [ymDeArrowFetching addObject:key];
            }
            [self fetchThumbnailForKey:key videoID:videoID time:time];
        });
    });
}

+ (void)fetchThumbnailForKey:(NSString *)key videoID:(NSString *)videoID time:(double)time {
    NSString *timeString = [NSString stringWithFormat:@"%.3f", time];
    NSURLComponents *url = [NSURLComponents componentsWithString:@"https://dearrow-thumb.ajay.app/api/v1/getThumbnail"];
    url.queryItems = @[
        [NSURLQueryItem queryItemWithName:@"videoID" value:videoID],
        [NSURLQueryItem queryItemWithName:@"time" value:timeString],
    ];
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithURL:url.URL completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        UIImage *image = nil;
        if (!error && data.length > 0 && ((NSHTTPURLResponse *)response).statusCode == 200) {
            image = [UIImage imageWithData:data];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            @synchronized (ymDeArrowFetching) {
                [ymDeArrowFetching removeObject:key];
            }
            if (image) {
                [self storeImage:image data:data forVideoID:videoID time:time];
                [self deliverImage:image data:data forKey:key videoID:videoID time:time];
            } else {
                // Failed: drop waiters so a later attempt can retry.
                @synchronized (ymDeArrowWaiters) {
                    [ymDeArrowWaiters removeObjectForKey:key];
                }
            }
        });
    }];
    [task resume];
}

+ (void)storeImage:(UIImage *)image data:(NSData *)data forVideoID:(NSString *)videoID time:(double)time {
    if (!image) return;
    NSString *key = [self imageKeyForVideoID:videoID time:time];
    [ymDeArrowImages setObject:image forKey:key];
    if (data.length == 0) return;
    dispatch_async(YMDeArrowIOQueue(), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *dir = [self imagesDirectory];
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *path = [self diskPathForVideoID:videoID time:time];
        // Remove older cached frames for this video (superseded timestamp/version).
        NSString *prefix = [videoID stringByAppendingString:@"_"];
        for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]) {
            if ([name hasPrefix:prefix] && ![name isEqualToString:path.lastPathComponent]) {
                [fm removeItemAtPath:[dir stringByAppendingPathComponent:name] error:nil];
            }
        }
        [data writeToFile:path atomically:YES];
    });
}

+ (void)deliverImage:(UIImage *)image data:(NSData *)data forKey:(NSString *)key videoID:(NSString *)videoID time:(double)time {
    NSArray<ELMImageNode *> *nodes = nil;
    @synchronized (ymDeArrowWaiters) {
        nodes = [ymDeArrowWaiters[key] copy];
        [ymDeArrowWaiters removeObjectForKey:key];
    }
    for (ELMImageNode *target in nodes) {
        [self applyImage:image toNode:target videoID:videoID time:time];
    }
}

+ (void)applyImage:(UIImage *)image toNode:(ELMImageNode *)node videoID:(NSString *)videoID time:(double)time {
    if (!image || !node) return;
    NSString *key = [self imageKeyForVideoID:videoID time:time];
    dispatch_block_t apply = ^{
        NSString *expectedVideo = objc_getAssociatedObject(node, kYMDeArrowNodeVideoID);
        if (![expectedVideo isEqualToString:videoID]) return;
        NSString *expectedKey = objc_getAssociatedObject(node, kYMDeArrowNodeImageKey);
        if (expectedKey && ![expectedKey isEqualToString:key]) return;
        [node setImage:image];
        // %orig's own download may land after us and overwrite the frame; assert once more.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            NSString *currentVideo = objc_getAssociatedObject(node, kYMDeArrowNodeVideoID);
            NSString *currentKey = objc_getAssociatedObject(node, kYMDeArrowNodeImageKey);
            if ([currentVideo isEqualToString:videoID] && (!currentKey || [currentKey isEqualToString:key])) [node setImage:image];
        });
    };
    YMDeArrowOnMain(apply);
}

@end

#pragma mark - ELMImageNode Hooks

%hook ELMImageNode

- (id)downloadImageWithURL:(NSURL *)URL shouldRetry:(BOOL)retry callbackQueue:(id)queue downloadProgress:(id)progress completion:(id)completion {
    if (IS_ENABLED(DeArrowEnabled)) [YMDeArrow applyToNode:self forURL:URL];
    return %orig;
}

- (void)cachedImageWithURL:(NSURL *)URL callbackQueue:(id)queue completion:(id)completion {
    if (IS_ENABLED(DeArrowEnabled)) [YMDeArrow applyToNode:self forURL:URL];
    %orig;
}

%end

%ctor {
    ymDeArrowCache = [NSMutableDictionary dictionary];
    ymDeArrowJobs = [NSMutableDictionary dictionary];
    ymDeArrowWaiters = [NSMutableDictionary dictionary];
    ymDeArrowFetching = [NSMutableSet set];
    // No countLimit: NSCache still evicts automatically under memory pressure.
    ymDeArrowImages = [NSCache new];
}
