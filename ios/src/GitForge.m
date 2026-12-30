#import "GitForge.h"

NSString *const GitForgeAuto = @"auto";

typedef NS_ENUM(NSInteger, GitForgeKind) {
    GitForgeKindUnknown = 0,
    GitForgeKindGitHub,
    GitForgeKindGitLab,
    GitForgeKindGitea,
};

@implementation GitForgeAsset
@end

@implementation GitForgeRelease
@end

@interface GitForgeTarget : NSObject
@property (nonatomic, copy) NSString *scheme;
@property (nonatomic, copy) NSString *host;
@property (nonatomic, copy) NSArray<NSString *> *segments;
@property (nonatomic, assign) GitForgeKind kind;
@end

@implementation GitForgeTarget

- (NSString *)baseURL {
    return [NSString stringWithFormat:@"%@://%@", self.scheme, self.host];
}

- (NSString *)projectPathForKind:(GitForgeKind)kind {
    NSArray<NSString *> *parts = kind == GitForgeKindGitLab
        ? self.segments
        : [self.segments subarrayWithRange:NSMakeRange(0, 2)];
    return [parts componentsJoinedByString:@"/"];
}

@end

@implementation GitForge

+ (nullable NSString *)normalizeForgeName:(nullable NSString *)forge {
    NSString *f = [[(forge ?: @"") stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];

    if (f.length == 0 || [f isEqualToString:GitForgeAuto]) return GitForgeAuto;
    if ([f isEqualToString:@"github"]) return @"github";
    if ([f isEqualToString:@"gitlab"]) return @"gitlab";
    if ([@[@"gitea", @"forgejo", @"codeberg"] containsObject:f]) return @"gitea";
    return nil;
}

+ (GitForgeKind)kindForName:(nullable NSString *)forge {
    NSString *name = [self normalizeForgeName:forge];
    if ([name isEqualToString:@"github"]) return GitForgeKindGitHub;
    if ([name isEqualToString:@"gitlab"]) return GitForgeKindGitLab;
    if ([name isEqualToString:@"gitea"])  return GitForgeKindGitea;
    return GitForgeKindUnknown;
}

+ (GitForgeKind)kindFromHost:(NSString *)host {
    NSString *h = [[[host componentsSeparatedByString:@":"] firstObject] lowercaseString];

    if ([h isEqualToString:@"github.com"] || [h isEqualToString:@"www.github.com"]) return GitForgeKindGitHub;
    if ([h isEqualToString:@"gitlab.com"] || [h hasPrefix:@"gitlab."]) return GitForgeKindGitLab;
    if ([h isEqualToString:@"codeberg.org"] || [h hasPrefix:@"gitea."] ||
        [h hasPrefix:@"forgejo."] || [h hasPrefix:@"codeberg."]) return GitForgeKindGitea;
    return GitForgeKindUnknown;
}

+ (nullable NSString *)validateRepo:(NSString *)repo forge:(nullable NSString *)forge {
    NSString *message = nil;
    return [self parse:repo forge:forge message:&message] ? nil : message;
}

+ (nullable GitForgeTarget *)parse:(NSString *)input forge:(nullable NSString *)forge message:(NSString **)message {
    NSString *text = [input stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (text.length == 0) {
        *message = @"Repository is required.";
        return nil;
    }

    NSString *forgeName = [self normalizeForgeName:forge];
    if (!forgeName) {
        *message = @"Forge must be auto, github, gitlab or gitea.";
        return nil;
    }

    GitForgeKind explicitKind = [self kindForName:forgeName];
    NSString *scheme = @"https";
    NSString *host = nil;
    NSString *path = text;

    if ([text containsString:@"://"]) {
        NSURLComponents *components = [NSURLComponents componentsWithString:text];
        NSString *componentScheme = components.scheme.lowercaseString;
        BOOL schemeOK = [componentScheme isEqualToString:@"https"] || [componentScheme isEqualToString:@"http"];
        if (components.host.length == 0 || !schemeOK) {
            *message = @"That is not a valid repository URL.";
            return nil;
        }
        scheme = componentScheme;
        host = components.port ? [NSString stringWithFormat:@"%@:%@", components.host, components.port] : components.host;
        path = components.percentEncodedPath ?: @"";
    }

    NSMutableArray<NSString *> *segments = [NSMutableArray new];
    for (NSString *part in [path componentsSeparatedByString:@"/"]) {
        if (part.length == 0) continue;
        NSString *decoded = part.stringByRemovingPercentEncoding ?: part;
        if (decoded.length > 4 && [decoded.lowercaseString hasSuffix:@".git"])
            decoded = [decoded substringToIndex:decoded.length - 4];
        [segments addObject:decoded];
    }

    if (!host && segments.count >= 3 && [segments[0] containsString:@"."]) {
        host = segments[0];
        [segments removeObjectAtIndex:0];
    }

    NSUInteger dash = [segments indexOfObject:@"-"];
    if (dash != NSNotFound) [segments removeObjectsInRange:NSMakeRange(dash, segments.count - dash)];

    if (segments.count < 2) {
        *message = @"Repository must be in the form owner/repo, or a full repository URL.";
        return nil;
    }

    GitForgeKind kind = explicitKind;
    if (!host) {
        if (explicitKind == GitForgeKindUnknown && segments.count != 2) {
            *message = @"Use owner/repo for GitHub, or paste the full repository URL.";
            return nil;
        }
        if (explicitKind == GitForgeKindGitLab) host = @"gitlab.com";
        else if (explicitKind == GitForgeKindGitea) host = @"codeberg.org";
        else host = @"github.com";
        if (kind == GitForgeKindUnknown) kind = GitForgeKindGitHub;
    } else if (kind == GitForgeKindUnknown) {
        kind = [self kindFromHost:host];
    }

    GitForgeTarget *target = [GitForgeTarget new];
    target.scheme = scheme;
    target.host = host;
    target.segments = segments;
    target.kind = kind;
    return target;
}

+ (nullable GitForgeRelease *)latestReleaseForRepo:(NSString *)repo
                                             forge:(nullable NSString *)forge
                                             error:(NSError **)outError {
    NSString *message = nil;
    GitForgeTarget *target = [self parse:repo forge:forge message:&message];
    if (!target) {
        [self setError:outError message:message];
        return nil;
    }

    GitForgeKind kind = target.kind;
    if (kind == GitForgeKindUnknown) {
        kind = [self detectKindForTarget:target error:outError];
        if (kind == GitForgeKindUnknown) return nil;
    }

    if (kind == GitForgeKindGitLab) return [self fetchGitLab:target error:outError];

    NSString *escaped = [self escapedPathForTarget:target kind:kind];
    NSString *url = kind == GitForgeKindGitea
        ? [NSString stringWithFormat:@"%@/api/v1/repos/%@/releases/latest", target.baseURL, escaped]
        : [NSString stringWithFormat:@"%@/repos/%@/releases/latest", [self gitHubAPIBase:target], escaped];
    return [self fetchGitHubStyle:url error:outError];
}

+ (NSString *)gitHubAPIBase:(GitForgeTarget *)target {
    if ([self kindFromHost:target.host] == GitForgeKindGitHub) return @"https://api.github.com";
    return [NSString stringWithFormat:@"%@/api/v3", target.baseURL];
}

+ (NSString *)escapeSegment:(NSString *)segment {
    NSMutableCharacterSet *allowed = [[NSCharacterSet URLPathAllowedCharacterSet] mutableCopy];
    [allowed removeCharactersInString:@"/"];
    return [segment stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: segment;
}

+ (NSString *)escapedPathForTarget:(GitForgeTarget *)target kind:(GitForgeKind)kind {
    NSMutableArray<NSString *> *parts = [NSMutableArray new];
    for (NSString *segment in [[target projectPathForKind:kind] componentsSeparatedByString:@"/"])
        [parts addObject:[self escapeSegment:segment]];
    return [parts componentsJoinedByString:kind == GitForgeKindGitLab ? @"%2F" : @"/"];
}

+ (nullable GitForgeRelease *)fetchGitHubStyle:(NSString *)url error:(NSError **)outError {
    id json = [self getJSON:url error:outError];
    if (![json isKindOfClass:[NSDictionary class]]) {
        if (outError && !*outError) [self setError:outError message:@"Unexpected response from server."];
        return nil;
    }

    NSMutableArray<GitForgeAsset *> *assets = [NSMutableArray new];
    id rawAssets = json[@"assets"];
    if ([rawAssets isKindOfClass:[NSArray class]]) {
        for (id entry in rawAssets) {
            if (![entry isKindOfClass:[NSDictionary class]]) continue;
            NSString *name = [self stringIn:entry key:@"name"];
            NSString *link = [self stringIn:entry key:@"browser_download_url"];
            if (!name || !link) continue;
            [assets addObject:[self assetWithName:name fileName:name url:link]];
        }
    }

    GitForgeRelease *release = [GitForgeRelease new];
    release.tag = [self stringIn:json key:@"tag_name"] ?: @"";
    release.assets = assets;
    return release;
}

+ (nullable GitForgeRelease *)fetchGitLab:(GitForgeTarget *)target error:(NSError **)outError {
    NSString *project = [self escapedPathForTarget:target kind:GitForgeKindGitLab];
    NSString *url = [NSString stringWithFormat:@"%@/api/v4/projects/%@/releases?per_page=1", target.baseURL, project];

    id json = [self getJSON:url error:outError];
    if (![json isKindOfClass:[NSArray class]]) {
        if (outError && !*outError) [self setError:outError message:@"Unexpected response from server."];
        return nil;
    }
    if ([(NSArray *)json count] == 0) {
        [self setError:outError message:@"No releases found for this project."];
        return nil;
    }

    NSDictionary *release = [(NSArray *)json firstObject];
    if (![release isKindOfClass:[NSDictionary class]]) {
        [self setError:outError message:@"Unexpected response from server."];
        return nil;
    }

    NSMutableArray<GitForgeAsset *> *assets = [NSMutableArray new];
    id rawAssets = release[@"assets"];
    id rawLinks = [rawAssets isKindOfClass:[NSDictionary class]] ? rawAssets[@"links"] : nil;
    if ([rawLinks isKindOfClass:[NSArray class]]) {
        for (id entry in rawLinks) {
            if (![entry isKindOfClass:[NSDictionary class]]) continue;
            NSString *label = [self stringIn:entry key:@"name"];
            NSString *href = [self stringIn:entry key:@"direct_asset_url"] ?: [self stringIn:entry key:@"url"];
            if (!href) continue;
            NSString *file = [self fileNameFromURL:href] ?: [self safeFileName:label ?: @""];
            if (!file) continue;
            [assets addObject:[self assetWithName:label ?: file fileName:file url:href]];
        }
    }

    GitForgeRelease *result = [GitForgeRelease new];
    result.tag = [self stringIn:release key:@"tag_name"] ?: @"";
    result.assets = assets;
    return result;
}

+ (GitForgeKind)detectKindForTarget:(GitForgeTarget *)target error:(NSError **)outError {
    static NSMutableDictionary<NSString *, NSNumber *> *detected;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ detected = [NSMutableDictionary new]; });

    NSString *cacheKey = target.host.lowercaseString;
    @synchronized (detected) {
        NSNumber *known = detected[cacheKey];
        if (known) return (GitForgeKind)known.integerValue;
    }

    GitForgeKind found = GitForgeKindUnknown;

    NSInteger status = 0;
    NSDictionary *gitea = [self probe:[NSString stringWithFormat:@"%@/api/v1/version", target.baseURL] status:&status];
    if (status == 200 && gitea[@"version"]) {
        found = GitForgeKindGitea;
    } else {
        NSDictionary *gitlab = [self probe:[NSString stringWithFormat:@"%@/api/v4/version", target.baseURL] status:&status];
        if ((status == 200 || status == 401) && (gitlab[@"version"] || gitlab[@"message"]))
            found = GitForgeKindGitLab;
    }

    if (found == GitForgeKindUnknown) {
        [self setError:outError message:[NSString stringWithFormat:
            @"Could not detect which git forge runs at %@. Remove this source and add it again with the forge type selected.",
            target.host]];
        return GitForgeKindUnknown;
    }

    @synchronized (detected) { detected[cacheKey] = @(found); }
    return found;
}

+ (nullable NSDictionary *)probe:(NSString *)url status:(NSInteger *)status {
    NSData *data = [self get:url status:status error:nil];
    if (!data) return nil;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [json isKindOfClass:[NSDictionary class]] ? json : nil;
}

+ (nullable NSData *)get:(NSString *)urlString status:(NSInteger *)status error:(NSError **)outError {
    *status = 0;

    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) {
        [self setError:outError message:@"Invalid repository URL."];
        return nil;
    }

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url
                                                           cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                       timeoutInterval:30];
    [request setValue:@"OmniRCM/payload-fetcher" forHTTPHeaderField:@"User-Agent"];

    NSURLResponse *response = nil;
    NSData *data = [NSURLConnection sendSynchronousRequest:request returningResponse:&response error:outError];
    if ([response isKindOfClass:[NSHTTPURLResponse class]])
        *status = ((NSHTTPURLResponse *)response).statusCode;
    return data;
}

+ (nullable id)getJSON:(NSString *)url error:(NSError **)outError {
    NSInteger status = 0;
    NSData *data = [self get:url status:&status error:outError];
    if (!data) return nil;

    if (status < 200 || status >= 300) {
        [self setError:outError message:[NSString stringWithFormat:@"HTTP %ld", (long)status]];
        return nil;
    }
    return [NSJSONSerialization JSONObjectWithData:data options:0 error:outError];
}

+ (nullable NSString *)stringIn:(NSDictionary *)dictionary key:(NSString *)key {
    id value = dictionary[key];
    return [value isKindOfClass:[NSString class]] && [value length] > 0 ? value : nil;
}

+ (GitForgeAsset *)assetWithName:(NSString *)name fileName:(NSString *)fileName url:(NSString *)url {
    GitForgeAsset *asset = [GitForgeAsset new];
    asset.name = name;
    asset.fileName = fileName;
    asset.url = url;
    return asset;
}

+ (nullable NSString *)fileNameFromURL:(NSString *)urlString {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) return nil;
    return [self safeFileName:url.path.lastPathComponent];
}

+ (nullable NSString *)safeFileName:(NSString *)name {
    NSCharacterSet *invalid = [NSCharacterSet characterSetWithCharactersInString:@"/\\:*?\"<>|"];
    NSString *cleaned = [[name componentsSeparatedByCharactersInSet:invalid] componentsJoinedByString:@"_"];
    cleaned = [cleaned stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return cleaned.length > 0 ? cleaned : nil;
}

+ (void)setError:(NSError **)outError message:(NSString *)message {
    if (outError)
        *outError = [NSError errorWithDomain:@"OmniRCM" code:3
                                    userInfo:@{NSLocalizedDescriptionKey: message}];
}

@end
