#import "PhotoPreviewLoader.h"

/// Global progress sink (0–1 per active rendition download).
static void (^FacelapseProgressHandler)(NSString *uuid, double progress);

@implementation PhotoPreviewLoader

+ (void)setProgressHandler:(void (^)(NSString *, double))handler {
    FacelapseProgressHandler = handler;
}

+ (void)requestPreviewForAssetUUID:(NSString *)uuid
                           maxSize:(CGSize)maxSize
                        networkAllowed:(BOOL)networkAllowed
                          synchronous:(BOOL)synchronous
                           completion:(void (^)(CGImageRef, BOOL, BOOL, NSError *))completion {
    PHFetchResult<PHAsset *> *fetch =
        [PHAsset fetchAssetsWithLocalIdentifiers:@[uuid] options:nil];
    PHAsset *asset = fetch.firstObject;
    if (!asset) {
        completion(nil, NO, NO,
                   [NSError errorWithDomain:@"Facelapse" code:404
                       userInfo:@{NSLocalizedDescriptionKey:
                                  [NSString stringWithFormat:@"PHAsset not found: %@", uuid]}]);
        return;
    }

    PHImageRequestOptions *options = [PHImageRequestOptions new];
    options.deliveryMode = PHImageRequestOptionsDeliveryModeHighQualityFormat;
    options.synchronous = synchronous;
    options.networkAccessAllowed = networkAllowed;
    options.resizeMode = PHImageRequestOptionsResizeModeFast;
    options.version = PHImageRequestOptionsVersionCurrent;

    options.progressHandler = ^(double progress, NSError *error, BOOL *stop, NSDictionary *info) {
        void (^h)(NSString *, double) = FacelapseProgressHandler;
        if (h) { h(uuid, progress); }
    };

    [[PHImageManager defaultManager]
        requestImageForAsset:asset
                  targetSize:maxSize
                 contentMode:PHImageContentModeAspectFit
                     options:options
               resultHandler:^(NSImage * _Nullable result,
                               NSDictionary * _Nullable info) {
        if (!result) {
            BOOL inCloud = [[info objectForKey:PHImageResultIsInCloudKey] boolValue];
            NSError *error = info[PHImageErrorKey];
            if (!error && inCloud) {
                error = [NSError errorWithDomain:@"Facelapse" code:1
                    userInfo:@{NSLocalizedDescriptionKey:
                               [NSString stringWithFormat:@"%@: in iCloud, network not allowed", uuid]}];
            }
            completion(nil, NO, inCloud, error);
            return;
        }
        // The NSImage-backed CGImage is autoreleased — fine for the
        // synchronous completion this shim always uses.
        CGImageRef cg = [result CGImageForProposedRect:NULL context:nil hints:nil];
        BOOL degraded = [[info objectForKey:PHImageResultIsDegradedKey] boolValue];
        BOOL inCloud = [[info objectForKey:PHImageResultIsInCloudKey] boolValue];
        completion(cg, degraded, inCloud, nil);
    }];
}

@end