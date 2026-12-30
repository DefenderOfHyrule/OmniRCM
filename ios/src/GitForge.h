#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString *const GitForgeAuto;

@interface GitForgeAsset : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *fileName;
@property (nonatomic, copy) NSString *url;
@end

@interface GitForgeRelease : NSObject
@property (nonatomic, copy) NSString *tag;
@property (nonatomic, copy) NSArray<GitForgeAsset *> *assets;
@end

@interface GitForge : NSObject

+ (nullable NSString *)normalizeForgeName:(nullable NSString *)forge;
+ (nullable NSString *)validateRepo:(NSString *)repo forge:(nullable NSString *)forge;
+ (nullable GitForgeRelease *)latestReleaseForRepo:(NSString *)repo
                                             forge:(nullable NSString *)forge
                                             error:(NSError **)outError;

@end

NS_ASSUME_NONNULL_END
