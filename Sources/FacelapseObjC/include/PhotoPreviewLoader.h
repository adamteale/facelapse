#import <Foundation/Foundation.h>
#import <Photos/Photos.h>
#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Exposes the NSImage variant of PHImageManager's image request — the Swift
/// compiler hides `requestImageForAsset:` on macOS. Rendition requests
/// download only the size they need (vs. full originals via data requests).
@interface PhotoPreviewLoader : NSObject

/// Optional sink for iCloud download progress (uuid, 0–1). Fires on the
/// main thread from within PHImageManager's progressHandler.
+ (void)setProgressHandler:(void (^)(NSString *uuid, double progress))handler;

/// Fetch a decoded, upright CGImage at ~maxSize (aspect-fit). For cloud-only
/// assets this downloads the smallest rendition that satisfies maxSize.
/// `completion` is called exactly once, synchronously from the calling thread
/// when `synchronous` is YES.
+ (void)requestPreviewForAssetUUID:(NSString *)uuid
                           maxSize:(CGSize)maxSize
                        networkAllowed:(BOOL)networkAllowed
                          synchronous:(BOOL)synchronous
                           completion:(void (^)(CGImageRef _Nullable image,
                                                BOOL degraded,
                                                BOOL inCloud,
                                                NSError * _Nullable error))completion;

@end

NS_ASSUME_NONNULL_END