#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <MediaPlayer/MediaPlayer.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <notify.h>

static NSString *XFLogPath(void) {
    return [NSTemporaryDirectory() stringByAppendingPathComponent:@"xfch.log"];
}

static void XFLog(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [NSDate date], msg];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:XFLogPath()];
    if (!fh) {
        [line writeToFile:XFLogPath() atomically:NO encoding:NSUTF8StringEncoding error:nil];
    } else {
        @try {
            [fh seekToEndOfFile];
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        } @catch (NSException *e) {}
    }
    NSLog(@"[XFCH] %@", msg);
}

static id XFCall0(id obj, NSString *sel) {
    SEL s = NSSelectorFromString(sel);
    if (!obj || ![obj respondsToSelector:s]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, s);
}

static NSInteger XFCallInt(id obj, NSString *sel) {
    SEL s = NSSelectorFromString(sel);
    if (!obj || ![obj respondsToSelector:s]) return 0;
    return ((NSInteger (*)(id, SEL))objc_msgSend)(obj, s);
}

static BOOL XFCallBool(id obj, NSString *sel) {
    SEL s = NSSelectorFromString(sel);
    if (!obj || ![obj respondsToSelector:s]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(obj, s);
}

static void XFAfter(double seconds, dispatch_block_t block) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), block);
}

static NSString *XFCurrentChannelString(void) {
    NSDictionary *info = [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo;
    return [NSString stringWithFormat:@"artist=%@ title=%@", info[MPMediaItemPropertyArtist], info[MPMediaItemPropertyTitle]];
}

static NSInteger XFCurrentChannelNumber(void) {
    NSString *artist = [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo[MPMediaItemPropertyArtist];
    NSInteger n = 0;
    NSScanner *sc = [NSScanner scannerWithString:artist ?: @""];
    [sc scanInteger:&n];
    return n;
}

static NSInteger XFStoredLastChannel(void) {
    return [[NSUserDefaults standardUserDefaults] integerForKey:@"XfchLastChannel"];
}

static void XFStoreLastChannel(NSInteger channel) {
    if (channel > 0) {
        [[NSUserDefaults standardUserDefaults] setInteger:channel forKey:@"XfchLastChannel"];
    }
}

static NSString *XFCurrentCallSign(void) {
    NSString *artist = [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo[MPMediaItemPropertyArtist];
    if (!artist.length) return nil;
    NSScanner *sc = [NSScanner scannerWithString:artist];
    NSInteger n = 0;
    [sc scanInteger:&n];
    NSString *rest = [[artist substringFromIndex:sc.scanLocation] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return rest.length ? rest : nil;
}

static id XFAssociatedChannel(id ch, NSDictionary<NSString *, id> *bySelfURL, id grid) {
    if (!ch) return nil;
    SEL relSel = NSSelectorFromString(@"relationForName:");
    if (![ch respondsToSelector:relSel]) return nil;
    id rel = ((id (*)(id, SEL, id))objc_msgSend)(ch, relSel, @"associated");
    if (!rel) return nil;

    id res = XFCall0(rel, @"resource");
    if (!res) {
        id link = XFCall0(rel, @"link");
        NSURL *url = XFCall0(link, @"URL") ?: XFCall0(link, @"absoluteURL");
        NSString *abs = url.absoluteString ?: XFCall0(link, @"href");
        if (abs.length && bySelfURL[abs]) {
            res = bySelfURL[abs];
        } else if (url && grid) {
            SEL chUrlSel = NSSelectorFromString(@"channelWithUrl:");
            if ([grid respondsToSelector:chUrlSel]) {
                res = ((id (*)(id, SEL, id))objc_msgSend)(grid, chUrlSel, url);
            }
        }
    }
    if (!res || XFCallInt(res, @"channelNumber") <= 0) return nil;
    return res;
}

static BOOL XFChannelIsHidden(id ch) {
    if (!ch) return NO;
    SEL hiddenSel = NSSelectorFromString(@"isHidden");
    if ([ch respondsToSelector:hiddenSel] && XFCallBool(ch, @"isHidden")) return YES;
    id attrs = XFCall0(ch, @"attributes");
    if ([attrs isKindOfClass:[NSDictionary class]]) {
        id val = attrs[@"isHidden"];
        if ([val respondsToSelector:@selector(boolValue)] && [val boolValue]) return YES;
    }
    return NO;
}

static BOOL XFUseBestOptionEnabled(id ctx) {
    id user = XFCall0(ctx, @"user");
    id prefs = XFCall0(user, @"preferences");
    SEL bestSel = NSSelectorFromString(@"useBestOptionEnabled");
    if (prefs && [prefs respondsToSelector:bestSel]) {
        return XFCallBool(prefs, @"useBestOptionEnabled");
    }
    return YES;
}

static __weak id XFCurrentPlayer;
static NSDictionary<NSString *, id> *XFCachedBySelfURL;
static __weak id XFCachedGrid;
static NSInteger XFLastTunedChannel = 0;
static NSInteger XFLastTunedAssociatedChannel = 0;
static CFAbsoluteTime XFLastTunedTime = 0;

static NSInteger XFEffectiveCurrentChannel(NSDictionary<NSNumber *, NSNumber *> *primaryForAssociated, BOOL useBestOption) {
    NSInteger rawNow = XFCurrentChannelNumber();
    NSInteger mappedNow = rawNow;
    if (useBestOption && rawNow > 0 && primaryForAssociated[@(rawNow)]) {
        mappedNow = [primaryForAssociated[@(rawNow)] integerValue];
    }

    CFAbsoluteTime elapsed = CFAbsoluteTimeGetCurrent() - XFLastTunedTime;
    if (XFLastTunedChannel > 0) {
        if (elapsed <= 3.0) {
            return XFLastTunedChannel;
        }
        if (rawNow > 0 && (rawNow == XFLastTunedChannel || rawNow == XFLastTunedAssociatedChannel)) {
            return XFLastTunedChannel;
        }
    }
    // After the app was closed, there is no now-playing yet. Step from the last
    // channel it played instead of jumping to the top of the guide.
    NSInteger stored = XFStoredLastChannel();
    if (stored > 0 && useBestOption && primaryForAssociated[@(stored)]) {
        stored = [primaryForAssociated[@(stored)] integerValue];
    }
    return mappedNow > 0 ? mappedNow : (XFLastTunedChannel > 0 ? XFLastTunedChannel : stored);
}

static void XFRecordPrimaryMapping(NSMutableDictionary<NSNumber *, NSNumber *> *map, NSInteger primaryNum, NSInteger secondaryNum) {
    if (primaryNum <= 0 || secondaryNum <= 0 || primaryNum == secondaryNum) return;
    NSNumber *key = @(secondaryNum);
    NSNumber *existing = map[key];
    if (!existing || primaryNum < existing.integerValue) {
        map[key] = @(primaryNum);
    }
}

static NSDictionary *XFEmptyCatalog(void) {
    return @{ @"byNum": @{}, @"bySelfURL": @{}, @"stepChannels": @[], @"primaryForAssociated": @{} };
}

static NSDictionary *XFBuildChannelCatalog(NSArray *raw, id grid, BOOL useBestOption) {
    XFLog(@"raw channelResources count=%lu useBestOption=%d", (unsigned long)raw.count, useBestOption);
    if (raw.count == 0) {
        return XFEmptyCatalog();
    }

    NSMutableArray *positive = [NSMutableArray arrayWithCapacity:raw.count];
    NSMutableArray *playable = [NSMutableArray arrayWithCapacity:raw.count];
    NSMutableDictionary<NSString *, id> *bySelfURL = [NSMutableDictionary dictionaryWithCapacity:raw.count];
    SEL playableSel = NSSelectorFromString(@"isPlayable");
    SEL restrictedSel = NSSelectorFromString(@"currentlyRestricted");
    SEL betaSel = NSSelectorFromString(@"channelIsBeta");

    for (id ch in raw) {
        NSURL *su = XFCall0(ch, @"selfURL");
        if ([su isKindOfClass:[NSURL class]] && su.absoluteString.length) {
            bySelfURL[su.absoluteString] = ch;
        }
        NSString *sh = XFCall0(ch, @"selfHREF");
        if ([sh isKindOfClass:[NSString class]] && sh.length && !bySelfURL[sh]) {
            bySelfURL[sh] = ch;
        }
        if (XFCallBool(ch, @"isTve")) continue;
        id candidate = ch;
        if ([candidate respondsToSelector:restrictedSel] && XFCallBool(candidate, @"currentlyRestricted")) {
            id tve = XFCall0(candidate, @"tveVariant");
            if (!tve) continue;
            candidate = tve;
        }
        if ([candidate respondsToSelector:betaSel] && XFCallBool(candidate, @"channelIsBeta")) continue;
        if (XFChannelIsHidden(candidate)) continue;

        NSInteger num = XFCallInt(candidate, @"channelNumber");
        if (num <= 0) continue;
        [positive addObject:candidate];
        if (![candidate respondsToSelector:playableSel] || XFCallBool(candidate, @"isPlayable")) {
            [playable addObject:candidate];
        }
    }

    NSArray *source = playable;
    if (playable.count == 0 && positive.count > 0) {
        XFLog(@"note: isPlayable filtered out all %lu channels; keeping positive-number channels", (unsigned long)positive.count);
        source = positive;
    }

    NSMutableDictionary<NSNumber *, id> *byNum = [NSMutableDictionary dictionaryWithCapacity:source.count];
    for (id ch in source) {
        NSNumber *key = @(XFCallInt(ch, @"channelNumber"));
        id existing = byNum[key];
        if (!existing) {
            byNum[key] = ch;
        } else {
            BOOL existingHD = XFCallBool(existing, @"isHD");
            BOOL candidateHD = XFCallBool(ch, @"isHD");
            if (!existingHD && candidateHD) {
                byNum[key] = ch;
            }
        }
    }

    // Map HD/associated simulcast numbers (e.g. 1022 WABCD) back to their primary guide number (e.g. 5 WABC).
    NSMutableDictionary<NSNumber *, NSNumber *> *primaryForAssociated = [NSMutableDictionary dictionary];
    NSInteger relResolved = 0;
    for (id ch in byNum.allValues) {
        NSInteger chNum = XFCallInt(ch, @"channelNumber");
        BOOL chHD = XFCallBool(ch, @"isHD");
        id assoc = XFAssociatedChannel(ch, bySelfURL, grid);
        if (!assoc) continue;

        NSInteger assocNum = XFCallInt(assoc, @"channelNumber");
        BOOL assocHD = XFCallBool(assoc, @"isHD");
        if (assocNum <= 0 || assocNum == chNum) continue;

        if (!chHD && assocHD) {
            if (byNum[@(chNum)]) { XFRecordPrimaryMapping(primaryForAssociated, chNum, assocNum); relResolved++; }
        } else if (chHD && !assocHD) {
            if (byNum[@(assocNum)]) { XFRecordPrimaryMapping(primaryForAssociated, assocNum, chNum); relResolved++; }
        } else if (chNum < 1000 && assocNum >= 1000) {
            if (byNum[@(chNum)]) { XFRecordPrimaryMapping(primaryForAssociated, chNum, assocNum); relResolved++; }
        } else if (assocNum < 1000 && chNum >= 1000) {
            if (byNum[@(assocNum)]) { XFRecordPrimaryMapping(primaryForAssociated, assocNum, chNum); relResolved++; }
        }
    }

    // Fallback across all 1000+ HD channels if relationForName:@"associated" didn't link them:
    // match unique <1000 non-HD callSign (e.g. WABCD -> WABC, KXYZD -> KXYZ, JTVHD -> JTV).
    NSMutableDictionary<NSString *, NSNumber *> *lowByCallSign = [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *ambiguousCallSigns = [NSMutableSet set];
    for (id ch in byNum.allValues) {
        NSInteger n = XFCallInt(ch, @"channelNumber");
        if (n <= 0 || n >= 1000 || XFCallBool(ch, @"isHD")) continue;
        NSString *cs = XFCall0(ch, @"callSign");
        if (!cs.length) continue;
        if (lowByCallSign[cs] && lowByCallSign[cs].integerValue != n) {
            [ambiguousCallSigns addObject:cs];
        } else {
            lowByCallSign[cs] = @(n);
        }
    }
    for (NSString *amb in ambiguousCallSigns) {
        [lowByCallSign removeObjectForKey:amb];
    }

    NSInteger callFallback = 0;
    for (id ch in byNum.allValues) {
        NSInteger n = XFCallInt(ch, @"channelNumber");
        if (n < 1000 || primaryForAssociated[@(n)] || !XFCallBool(ch, @"isHD")) continue;
        NSString *cs = XFCall0(ch, @"callSign");
        if (cs.length <= 1) continue;
        NSString *base = nil;
        if ([cs hasSuffix:@"HD"] && cs.length > 2) {
            base = [cs substringToIndex:cs.length - 2];
        } else if ([cs hasSuffix:@"D"] && cs.length > 1) {
            base = [cs substringToIndex:cs.length - 1];
        }
        if (base.length && lowByCallSign[base]) {
            XFRecordPrimaryMapping(primaryForAssociated, lowByCallSign[base].integerValue, n);
            callFallback++;
        }
    }

    // Also handle nowPlaying callSign if its 1000+ number wasn't in byNum.
    NSInteger rawNow = XFCurrentChannelNumber();
    NSString *nowCall = XFCurrentCallSign();
    if (useBestOption && rawNow >= 1000 && !primaryForAssociated[@(rawNow)] && nowCall.length > 1) {
        NSString *base = nil;
        if ([nowCall hasSuffix:@"HD"] && nowCall.length > 2) {
            base = [nowCall substringToIndex:nowCall.length - 2];
        } else if ([nowCall hasSuffix:@"D"] && nowCall.length > 1) {
            base = [nowCall substringToIndex:nowCall.length - 1];
        }
        if (base.length && lowByCallSign[base]) {
            XFRecordPrimaryMapping(primaryForAssociated, lowByCallSign[base].integerValue, rawNow);
            callFallback++;
        }
    }

    NSMutableArray *stepSource = [NSMutableArray arrayWithCapacity:byNum.count];
    for (id ch in byNum.allValues) {
        NSNumber *numKey = @(XFCallInt(ch, @"channelNumber"));
        if (useBestOption && primaryForAssociated[numKey]) {
            continue;
        }
        [stepSource addObject:ch];
    }

    NSArray *sorted = [stepSource sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
        NSInteger na = XFCallInt(a, @"channelNumber");
        NSInteger nb = XFCallInt(b, @"channelNumber");
        if (na < nb) return NSOrderedAscending;
        if (na > nb) return NSOrderedDescending;
        return NSOrderedSame;
    }];

    XFCachedBySelfURL = bySelfURL;
    XFCachedGrid = grid;

    XFLog(@"usable=%lu stepChannels=%lu associatedMappings=%lu (rel=%ld fallback=%ld)",
          (unsigned long)byNum.count,
          (unsigned long)sorted.count,
          (unsigned long)primaryForAssociated.count,
          (long)relResolved,
          (long)callFallback);
    return @{
        @"byNum": byNum,
        @"bySelfURL": bySelfURL,
        @"grid": grid ?: [NSNull null],
        @"stepChannels": sorted,
        @"primaryForAssociated": primaryForAssociated,
    };
}

static void XFFetchChannelCatalog(void (^completion)(NSDictionary *catalog, BOOL useBestOption, id ctx)) {
    Class mainBridge = objc_getClass("MainBridge");
    if (!mainBridge) {
        XFLog(@"MainBridge class missing");
        completion(XFEmptyCatalog(), YES, nil);
        return;
    }
    id ctx = XFCall0((id)mainBridge, @"appContext");
    if (!ctx) {
        XFLog(@"[MainBridge appContext] returned nil");
        completion(XFEmptyCatalog(), YES, nil);
        return;
    }
    BOOL useBestOption = XFUseBestOptionEnabled(ctx);
    id grid = XFCall0(ctx, @"gridProvider");
    if (!grid) {
        XFLog(@"[appContext gridProvider] returned nil");
        completion(XFEmptyCatalog(), useBestOption, ctx);
        return;
    }

    NSArray *raw = XFCall0(grid, @"channelResources");
    if (raw.count > 0) {
        completion(XFBuildChannelCatalog(raw, grid, useBestOption), useBestOption, ctx);
        return;
    }

    SEL loadSel = NSSelectorFromString(@"loadChannelsWithCallback:");
    if (![grid respondsToSelector:loadSel]) {
        XFLog(@"gridProvider does not respond to loadChannelsWithCallback:");
        completion(XFEmptyCatalog(), useBestOption, ctx);
        return;
    }

    XFLog(@"channelResources empty; invoking loadChannelsWithCallback:");
    void (^cb)(BOOL, id) = ^(BOOL ok, id err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSArray *loaded = XFCall0(grid, @"channelResources");
            XFLog(@"loadChannels callback ok=%d err=%@ count=%lu", ok, err, (unsigned long)loaded.count);
            completion(XFBuildChannelCatalog(loaded, grid, useBestOption), useBestOption, ctx);
        });
    };
    ((void (*)(id, SEL, id))objc_msgSend)(grid, loadSel, cb);
}

static void XFRecordFavoriteItem(id item,
                                 NSMutableSet<NSString *> *favURLs,
                                 NSMutableSet<NSNumber *> *favNums,
                                 NSMutableSet<NSString *> *favStations,
                                 NSDictionary<NSString *, id> *bySelfURL,
                                 NSDictionary<NSNumber *, NSNumber *> *primaryForAssociated,
                                 id grid) {
    if (!item) return;
    NSURL *url = XFCall0(item, @"selfURL") ?: XFCall0(item, @"URL") ?: XFCall0(item, @"absoluteURL");
    NSString *abs = url.absoluteString ?: XFCall0(item, @"selfHREF") ?: XFCall0(item, @"absoluteString") ?: XFCall0(item, @"href");
    if ([abs isKindOfClass:[NSString class]] && abs.length) {
        [favURLs addObject:abs];
    }

    id resolved = item;
    if (XFCallInt(resolved, @"channelNumber") <= 0 && abs.length && bySelfURL[abs]) {
        resolved = bySelfURL[abs];
    } else if (XFCallInt(resolved, @"channelNumber") <= 0 && url && grid) {
        SEL chUrlSel = NSSelectorFromString(@"channelWithUrl:");
        if ([grid respondsToSelector:chUrlSel]) {
            id gch = ((id (*)(id, SEL, id))objc_msgSend)(grid, chUrlSel, url);
            if (gch) resolved = gch;
        }
    }

    NSInteger num = XFCallInt(resolved, @"channelNumber");
    if (num > 0) {
        [favNums addObject:@(num)];
        NSNumber *primary = primaryForAssociated[@(num)];
        if (primary) [favNums addObject:primary];
    }

    NSString *station = XFCall0(resolved, @"stationID");
    if ([station isKindOfClass:[NSString class]] && station.length) {
        [favStations addObject:station];
    }
}

static void XFCollectFavoritesFromAllFavs(id allFavs,
                                          NSMutableSet<NSString *> *favURLs,
                                          NSMutableSet<NSNumber *> *favNums,
                                          NSMutableSet<NSString *> *favStations,
                                          NSDictionary<NSString *, id> *bySelfURL,
                                          NSDictionary<NSNumber *, NSNumber *> *primaryForAssociated,
                                          id grid) {
    if (!allFavs) return;
    SEL relSel = NSSelectorFromString(@"relationForName:");
    if (![allFavs respondsToSelector:relSel]) return;
    id rel = ((id (*)(id, SEL, id))objc_msgSend)(allFavs, relSel, @"channels");
    if (!rel) return;

    NSArray *resources = XFCall0(rel, @"resources");
    for (id res in resources ?: @[]) {
        XFRecordFavoriteItem(res, favURLs, favNums, favStations, bySelfURL, primaryForAssociated, grid);
    }
    NSArray *links = XFCall0(rel, @"links");
    for (id link in links ?: @[]) {
        XFRecordFavoriteItem(link, favURLs, favNums, favStations, bySelfURL, primaryForAssociated, grid);
    }
}

static void XFFetchFavoritesFromRoot(id favCtx,
                                     id apiCtx,
                                     id homepage,
                                     NSMutableSet<NSString *> *favURLs,
                                     NSMutableSet<NSNumber *> *favNums,
                                     NSMutableSet<NSString *> *favStations,
                                     NSDictionary<NSString *, id> *bySelfURL,
                                     NSDictionary<NSNumber *, NSNumber *> *primaryForAssociated,
                                     id grid,
                                     void (^completion)(NSSet<NSString *> *favURLs, NSSet<NSNumber *> *favNums, NSSet<NSString *> *favStations)) {
    SEL relSel = NSSelectorFromString(@"relationForName:");
    if (!homepage || ![homepage respondsToSelector:relSel]) {
        XFLog(@"favorites root resource missing or invalid: %@", homepage);
        completion(favURLs, favNums, favStations);
        return;
    }

    id rel = ((id (*)(id, SEL, id))objc_msgSend)(homepage, relSel, @"getAllFavorites");
    if (!rel) {
        XFLog(@"getAllFavorites relation missing on %@ (relations=%@)", homepage, XFCall0(homepage, @"relations"));
        completion(favURLs, favNums, favStations);
        return;
    }

    id link = XFCall0(rel, @"link");
    NSURL *allFavsURL = XFCall0(link, @"URL") ?: XFCall0(link, @"absoluteURL");
    id source = XFCall0(homepage, @"source");
    id sourceCtx = XFCall0(source, @"context");
    id targetCtx = sourceCtx ?: favCtx ?: apiCtx;
    SEL getAtURLSel = NSSelectorFromString(@"getResourceAtURL:callback:");

    if (allFavsURL && targetCtx && [targetCtx respondsToSelector:getAtURLSel]) {
        void (^cb)(id, id) = ^(id allFavs, id err) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!allFavs && favCtx && favCtx != targetCtx && [favCtx respondsToSelector:getAtURLSel]) {
                    void (^cb2)(id, id) = ^(id allFavs2, id err2) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            id resolved2 = allFavs2 ?: XFCall0(rel, @"resource");
                            XFCollectFavoritesFromAllFavs(resolved2, favURLs, favNums, favStations, bySelfURL, primaryForAssociated, grid);
                            XFLog(@"favorites loaded (favCtx): urls=%lu nums=%lu stations=%lu err=%@",
                                  (unsigned long)favURLs.count, (unsigned long)favNums.count, (unsigned long)favStations.count, err2);
                            completion(favURLs, favNums, favStations);
                        });
                    };
                    ((void (*)(id, SEL, id, id))objc_msgSend)(favCtx, getAtURLSel, allFavsURL, cb2);
                    return;
                }
                id resolvedFavs = allFavs ?: XFCall0(rel, @"resource");
                XFCollectFavoritesFromAllFavs(resolvedFavs, favURLs, favNums, favStations, bySelfURL, primaryForAssociated, grid);
                XFLog(@"favorites loaded: urls=%lu nums=%lu stations=%lu err=%@",
                      (unsigned long)favURLs.count, (unsigned long)favNums.count, (unsigned long)favStations.count, err);
                completion(favURLs, favNums, favStations);
            });
        };
        ((void (*)(id, SEL, id, id))objc_msgSend)(targetCtx, getAtURLSel, allFavsURL, cb);
        return;
    }

    id embedded = XFCall0(rel, @"resource");
    XFCollectFavoritesFromAllFavs(embedded, favURLs, favNums, favStations, bySelfURL, primaryForAssociated, grid);
    XFLog(@"favorites from embedded relation: urls=%lu nums=%lu stations=%lu",
          (unsigned long)favURLs.count, (unsigned long)favNums.count, (unsigned long)favStations.count);
    completion(favURLs, favNums, favStations);
}

static void XFFetchFavorites(id ctx,
                             NSDictionary *catalog,
                             void (^completion)(NSSet<NSString *> *favURLs, NSSet<NSNumber *> *favNums, NSSet<NSString *> *favStations)) {
    NSMutableSet<NSString *> *favURLs = [NSMutableSet set];
    NSMutableSet<NSNumber *> *favNums = [NSMutableSet set];
    NSMutableSet<NSString *> *favStations = [NSMutableSet set];
    NSDictionary *bySelfURL = catalog[@"bySelfURL"];
    NSDictionary *primaryForAssociated = catalog[@"primaryForAssociated"];
    id grid = catalog[@"grid"];
    if (grid == [NSNull null]) grid = nil;

    id apiCtx = XFCall0(ctx, @"api");
    id favCtx = XFCall0(ctx, @"favoriteContext");
    id homeCtx = apiCtx ?: favCtx;
    if (!homeCtx) {
        XFLog(@"[appContext api] and [appContext favoriteContext] both nil");
        completion(favURLs, favNums, favStations);
        return;
    }

    id root = XFCall0(homeCtx, @"rootResource");
    SEL relSel = NSSelectorFromString(@"relationForName:");
    if (root && [root respondsToSelector:relSel] && ((id (*)(id, SEL, id))objc_msgSend)(root, relSel, @"getAllFavorites")) {
        XFFetchFavoritesFromRoot(favCtx, apiCtx, root, favURLs, favNums, favStations, bySelfURL, primaryForAssociated, grid, completion);
        return;
    }

    id wrapper = XFCall0(homeCtx, @"rootResourceWrapper");
    SEL getSel = NSSelectorFromString(@"get:");
    if (wrapper && [wrapper respondsToSelector:getSel]) {
        void (^cb)(id, id) = ^(id homepage, id err) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (err) {
                    XFLog(@"rootResourceWrapper get: err=%@", err);
                }
                id resolvedRoot = homepage ?: XFCall0(homeCtx, @"rootResource");
                XFFetchFavoritesFromRoot(favCtx, apiCtx, resolvedRoot, favURLs, favNums, favStations, bySelfURL, primaryForAssociated, grid, completion);
            });
        };
        ((void (*)(id, SEL, id))objc_msgSend)(wrapper, getSel, cb);
        return;
    }

    XFLog(@"api rootResource missing getAllFavorites (root=%@, wrapper=%@)", root, wrapper);
    completion(favURLs, favNums, favStations);
}

static BOOL XFChannelMatchesFavorites(id ch,
                                      NSSet<NSString *> *favURLs,
                                      NSSet<NSNumber *> *favNums,
                                      NSDictionary<NSString *, id> *bySelfURL,
                                      id grid) {
    if (!ch) return NO;
    NSArray *toCheck = @[ch];
    id assoc = XFAssociatedChannel(ch, bySelfURL, grid);
    if (assoc) toCheck = @[ch, assoc];

    for (id item in toCheck) {
        NSInteger num = XFCallInt(item, @"channelNumber");
        if (num > 0 && [favNums containsObject:@(num)]) return YES;

        NSURL *su = XFCall0(item, @"selfURL");
        if ([su isKindOfClass:[NSURL class]] && su.absoluteString.length && [favURLs containsObject:su.absoluteString]) {
            return YES;
        }
        NSString *sh = XFCall0(item, @"selfHREF");
        if ([sh isKindOfClass:[NSString class]] && sh.length && [favURLs containsObject:sh]) {
            return YES;
        }
    }
    return NO;
}

@protocol XFPlaybackProxyProto <NSObject>
- (instancetype)initWithResource:(id)resource;
- (void)send;
- (void)sendWithResponder:(id)responder;
@end

static void XFRecordTunedChannel(id resource) {
    if (!resource) return;
    if (![resource respondsToSelector:NSSelectorFromString(@"channelNumber")]) {
        XFLastTunedChannel = 0;
        XFLastTunedAssociatedChannel = 0;
        XFLastTunedTime = 0;
        return;
    }
    NSInteger num = XFCallInt(resource, @"channelNumber");
    if (num <= 0) {
        XFLastTunedChannel = 0;
        XFLastTunedAssociatedChannel = 0;
        XFLastTunedTime = 0;
        return;
    }
    id assoc = XFAssociatedChannel(resource, XFCachedBySelfURL, XFCachedGrid);
    XFLastTunedChannel = num;
    XFLastTunedAssociatedChannel = assoc ? XFCallInt(assoc, @"channelNumber") : 0;
    XFLastTunedTime = CFAbsoluteTimeGetCurrent();
    XFStoreLastChannel(num);
}

static void XFTuneToChannelObject(id channel) {
    if (!channel) return;
    NSInteger num = XFCallInt(channel, @"channelNumber");
    NSString *callSign = XFCall0(channel, @"callSign");
    BOOL isHD = XFCallBool(channel, @"isHD");
    BOOL isTve = XFCallBool(channel, @"isTve");
    BOOL isPlayable = XFCallBool(channel, @"isPlayable");
    id assoc = XFAssociatedChannel(channel, XFCachedBySelfURL, XFCachedGrid);
    NSInteger assocNum = assoc ? XFCallInt(assoc, @"channelNumber") : 0;
    id player = XFCurrentPlayer;

    XFLog(@"tuning -> ch=%ld callSign=%@ hd=%d tve=%d playable=%d assoc=%ld playerActive=%d | nowPlaying: %@",
          (long)num, callSign, isHD, isTve, isPlayable, (long)assocNum, player != nil, XFCurrentChannelString());

    Class proxyCls = objc_getClass("_TtC14Xfinity_Stream21PlaybackActivityProxy");
    if (!proxyCls) {
        XFLog(@"PlaybackActivityProxy class missing");
        return;
    }
    id<XFPlaybackProxyProto> proxy = [(id<XFPlaybackProxyProto>)[proxyCls alloc] initWithResource:channel];
    if (!proxy) {
        XFLog(@"PlaybackActivityProxy initWithResource: returned nil");
        return;
    }
    [proxy send];

    XFRecordTunedChannel(channel);
    XFLog(@"PlaybackActivityProxy send dispatched for %ld", (long)num);
}

static void XFStepThroughChannels(NSArray *channels,
                                  NSInteger direction,
                                  NSDictionary *primaryForAssociated,
                                  BOOL useBestOption,
                                  BOOL favoritesOnly) {
    if (channels.count == 0) {
        XFLog(@"no %@channels available; abort step", favoritesOnly ? @"favorite " : @"");
        return;
    }

    NSInteger rawNow = XFCurrentChannelNumber();
    NSInteger mappedNow = (useBestOption && rawNow > 0 && primaryForAssociated[@(rawNow)])
        ? [primaryForAssociated[@(rawNow)] integerValue]
        : rawNow;
    NSInteger current = XFEffectiveCurrentChannel(primaryForAssociated, useBestOption);

    XFLog(@"step %@ fav=%d count=%lu current=%ld (rawNow=%ld mappedNow=%ld lastTuned=%ld lastAssoc=%ld stored=%ld bestOpt=%d) | %@",
          direction > 0 ? @"+" : @"-",
          favoritesOnly,
          (unsigned long)channels.count,
          (long)current,
          (long)rawNow,
          (long)mappedNow,
          (long)XFLastTunedChannel,
          (long)XFLastTunedAssociatedChannel,
          (long)XFStoredLastChannel(),
          useBestOption,
          XFCurrentChannelString());

    id target = nil;
    if (current <= 0) {
        target = direction > 0 ? channels.firstObject : channels.lastObject;
    } else if (direction > 0) {
        for (id ch in channels) {
            if (XFCallInt(ch, @"channelNumber") > current) {
                target = ch;
                break;
            }
        }
        if (!target) target = channels.firstObject;
    } else {
        for (id ch in [channels reverseObjectEnumerator]) {
            if (XFCallInt(ch, @"channelNumber") < current) {
                target = ch;
                break;
            }
        }
        if (!target) target = channels.lastObject;
    }

    XFTuneToChannelObject(target);
}

static void XFStepChannelAttempt(NSInteger direction, BOOL favoritesOnly, NSInteger attemptsLeft) {
    dispatch_block_t work = ^{
        XFFetchChannelCatalog(^(NSDictionary *catalog, BOOL useBestOption, id ctx) {
            NSArray *channels = catalog[@"stepChannels"];
            NSDictionary *primaryForAssociated = catalog[@"primaryForAssociated"];
            BOOL ready = channels.count > 0 && (!favoritesOnly || ctx != nil);
            if (!ready) {
                if (attemptsLeft > 1) {
                    XFLog(@"app not ready for %@ step (channels=%lu ctx=%@); retries left=%ld",
                          direction > 0 ? @"up" : @"down",
                          (unsigned long)channels.count,
                          ctx,
                          (long)(attemptsLeft - 1));
                    XFAfter(2.0, ^{
                        XFStepChannelAttempt(direction, favoritesOnly, attemptsLeft - 1);
                    });
                } else {
                    XFLog(@"giving up on %@ step: app not ready", direction > 0 ? @"up" : @"down");
                }
                return;
            }
            if (!favoritesOnly) {
                XFStepThroughChannels(channels, direction, primaryForAssociated, useBestOption, NO);
                return;
            }

            XFFetchFavorites(ctx, catalog, ^(NSSet<NSString *> *favURLs, NSSet<NSNumber *> *favNums, NSSet<NSString *> *favStations) {
                NSDictionary *bySelfURL = catalog[@"bySelfURL"];
                id grid = catalog[@"grid"];
                if (grid == [NSNull null]) grid = nil;

                NSMutableArray *favChannels = [NSMutableArray array];
                for (id ch in channels) {
                    if (XFChannelMatchesFavorites(ch, favURLs, favNums, bySelfURL, grid)) {
                        [favChannels addObject:ch];
                    }
                }
                XFStepThroughChannels(favChannels, direction, primaryForAssociated, useBestOption, YES);
            });
        });
    };

    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

static void XFStepChannel(NSInteger direction, BOOL favoritesOnly) {
    XFStepChannelAttempt(direction, favoritesOnly, 20);
}

static void XFTuneChannelNumberAttempt(NSInteger targetNumber, NSInteger attemptsLeft) {
    if (targetNumber <= 0) return;
    if (targetNumber == 999999) {
        dispatch_async(dispatch_get_main_queue(), ^{
            XFFetchChannelCatalog(^(NSDictionary *catalog, BOOL useBestOption, id ctx) {
                NSArray *channels = catalog[@"stepChannels"];
                id grid = XFCall0(ctx, @"gridProvider");
                NSArray *raw = XFCall0(grid, @"channelResources");
                XFFetchFavorites(ctx, catalog, ^(NSSet<NSString *> *favURLs, NSSet<NSNumber *> *favNums, NSSet<NSString *> *favStations) {
                    NSString *outPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"xfch_dump.txt"];
                    NSMutableString *s = [NSMutableString string];
                    [s appendFormat:@"nowPlaying=%@\n", [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo];
                    [s appendFormat:@"player=%@\n", XFCurrentPlayer];
                    [s appendFormat:@"useBestOption=%d raw count=%lu sorted count=%lu mapped=%lu\n",
                     useBestOption, (unsigned long)raw.count, (unsigned long)channels.count,
                     (unsigned long)[catalog[@"primaryForAssociated"] count]];
                    [s appendFormat:@"favorites: urls=%@ nums=%@ stations=%@\n", favURLs, favNums, favStations];
                    for (id ch in raw) {
                        NSInteger num = XFCallInt(ch, @"channelNumber");
                        NSString *cs = XFCall0(ch, @"callSign");
                        NSString *st = XFCall0(ch, @"stationID");
                        NSString *br = XFCall0(ch, @"branchOfCallSign");
                        NSString *brc = XFCall0(ch, @"branchOfCompanyCallSign");
                        NSString *disp = XFCall0(ch, @"displayableChannelIdentifier");
                        BOOL hd = XFCallBool(ch, @"isHD");
                        BOOL tve = XFCallBool(ch, @"isTve");
                        BOOL beta = XFCallBool(ch, @"channelIsBeta");
                        BOOL play = XFCallBool(ch, @"isPlayable");
                        BOOL rest = XFCallBool(ch, @"currentlyRestricted");
                        id tveVar = XFCall0(ch, @"tveVariant");
                        [s appendFormat:@"ch=%ld cs=%@ st=%@ br=%@ brc=%@ disp=%@ hd=%d tve=%d beta=%d play=%d rest=%d tveVar=%ld\n",
                         (long)num, cs, st, br, brc, disp, hd, tve, beta, play, rest,
                         tveVar ? (long)XFCallInt(tveVar, @"channelNumber") : -1];
                        if (num == 2 || num == 5 || num == 6 || num == 7 || num == 8 || num == 1022 || num == 1024 || num == 1032 || num == 1057 || num == 1127) {
                            [s appendFormat:@"  attrs=%@\n  rels=%@\n", XFCall0(ch, @"attributes"), XFCall0(ch, @"relations")];
                        }
                    }
                    [s writeToFile:outPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
                    XFLog(@"dumped %lu channels to %@", (unsigned long)raw.count, outPath);
                });
            });
        });
        return;
    }
    dispatch_block_t work = ^{
        XFLog(@"direct tune request target=%ld (retries left=%ld)", (long)targetNumber, (long)attemptsLeft);
        XFFetchChannelCatalog(^(NSDictionary *catalog, BOOL useBestOption, id ctx) {
            NSDictionary *byNum = catalog[@"byNum"];
            id match = byNum[@(targetNumber)];
            if (!match) {
                if ((!ctx || byNum.count == 0) && attemptsLeft > 1) {
                    XFLog(@"channel %ld not resolvable yet (channels=%lu ctx=%@); retrying",
                          (long)targetNumber, (unsigned long)byNum.count, ctx);
                    XFAfter(2.0, ^{
                        XFTuneChannelNumberAttempt(targetNumber, attemptsLeft - 1);
                    });
                } else {
                    XFLog(@"channel %ld not found among %lu channels", (long)targetNumber, (unsigned long)byNum.count);
                }
                return;
            }
            XFTuneToChannelObject(match);
        });
    };

    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

static void XFTuneChannelNumber(NSInteger targetNumber) {
    XFTuneChannelNumberAttempt(targetNumber, 20);
}

#pragma mark - Station / Channel Name Tuning

static NSString *XFNormalizeQuery(NSString *raw) {
    if (![raw isKindOfClass:[NSString class]] || !raw.length) return @"";
    NSString *lower = [raw lowercaseString];
    NSMutableString *out = [NSMutableString stringWithCapacity:lower.length];
    BOOL lastSpace = YES;
    NSCharacterSet *alnum = [NSCharacterSet alphanumericCharacterSet];
    for (NSUInteger i = 0; i < lower.length; i++) {
        unichar c = [lower characterAtIndex:i];
        if ([alnum characterIsMember:c]) {
            [out appendFormat:@"%C", c];
            lastSpace = NO;
        } else if (!lastSpace) {
            [out appendString:@" "];
            lastSpace = YES;
        }
    }
    return [out stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSString *XFStripStationPrefix(NSString *norm) {
    NSArray<NSString *> *prefixes = @[
        @"music choice ", @"musical choice ", @"mc ",
        @"channel ", @"station ", @"ch ", @"the "
    ];
    NSString *cur = norm ?: @"";
    BOOL changed = YES;
    while (changed) {
        changed = NO;
        for (NSString *p in prefixes) {
            if ([cur hasPrefix:p] && cur.length > p.length) {
                cur = [[cur substringFromIndex:p.length] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                changed = YES;
                break;
            }
        }
    }
    return cur;
}

static NSInteger XFScoreCandidate(NSString *queryNorm, NSString *queryStripped, NSString *candidateRaw) {
    NSString *candNorm = XFNormalizeQuery(candidateRaw);
    if (!candNorm.length || !queryStripped.length) return 0;
    NSString *candStripped = XFStripStationPrefix(candNorm);

    if ([candStripped isEqualToString:queryStripped] || [candNorm isEqualToString:queryNorm]) {
        return 100;
    }
    if ([candNorm isEqualToString:queryStripped] || [candStripped isEqualToString:queryNorm]) {
        return 98;
    }

    NSString *paddedCand = [NSString stringWithFormat:@" %@ ", candStripped];
    NSString *paddedQuery = [NSString stringWithFormat:@" %@ ", queryStripped];
    if ([paddedCand containsString:paddedQuery]) {
        // Favor tighter matches ("Jazz" over "Smooth Jazz" when asked for "jazz")
        NSInteger penalty = (NSInteger)(candStripped.length > queryStripped.length ? MIN(12, (candStripped.length - queryStripped.length) / 2) : 0);
        return 88 - penalty;
    }
    if ([candStripped hasPrefix:queryStripped]) {
        return 80;
    }
    if ([candStripped containsString:queryStripped] || [candNorm containsString:queryNorm]) {
        return 70;
    }

    NSArray<NSString *> *qTokens = [queryStripped componentsSeparatedByString:@" "];
    NSSet<NSString *> *cTokens = [NSSet setWithArray:[candStripped componentsSeparatedByString:@" "]];
    NSUInteger hits = 0;
    for (NSString *t in qTokens) {
        if (t.length && [cTokens containsObject:t]) hits++;
    }
    if (qTokens.count > 0 && hits == qTokens.count) {
        return 60;
    }
    if (qTokens.count >= 2 && hits >= qTokens.count - 1 && hits > 0) {
        return 35;
    }
    return 0;
}

static NSString *XFListingTitle(id listing) {
    if (!listing) return nil;
    id attrs = XFCall0(listing, @"attributes");
    if ([attrs isKindOfClass:[NSDictionary class]]) {
        for (NSString *k in @[@"title", @"derivedTitle", @"name"]) {
            id v = attrs[k];
            if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) return v;
        }
    }
    for (NSString *sel in @[@"title", @"derivedTitle", @"name"]) {
        id v = XFCall0(listing, sel);
        if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) return v;
    }
    SEL relSel = NSSelectorFromString(@"relationForName:");
    if ([listing respondsToSelector:relSel]) {
        id cwRel = ((id (*)(id, SEL, id))objc_msgSend)(listing, relSel, @"encodesCreativeWork");
        id cw = XFCall0(cwRel, @"resource");
        id cwAttrs = XFCall0(cw, @"attributes");
        if ([cwAttrs isKindOfClass:[NSDictionary class]]) {
            id v = cwAttrs[@"name"];
            if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) return v;
        }
    }
    return nil;
}

static NSArray<NSString *> *XFChannelMetadataNames(id ch) {
    if (!ch) return @[];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSString *sel in @[@"callSign", @"branchOfCompanyCallSign", @"branchOfCallSign"]) {
        id v = XFCall0(ch, sel);
        if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) [names addObject:v];
    }
    id attrs = XFCall0(ch, @"attributes");
    if ([attrs isKindOfClass:[NSDictionary class]]) {
        for (NSString *k in @[@"callSignVoiceOverHint", @"branchOf/company/callSign", @"callSign"]) {
            id v = attrs[k];
            if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) [names addObject:v];
        }
    }
    return names;
}

static id XFBestMetadataMatch(NSArray *channels, NSString *queryNorm, NSString *queryStripped, NSInteger *outScore, NSString **outLabel) {
    id best = nil;
    NSInteger bestScore = 0;
    NSInteger bestNum = NSIntegerMax;
    NSString *bestLabel = nil;
    for (id ch in channels) {
        NSInteger num = XFCallInt(ch, @"channelNumber");
        for (NSString *name in XFChannelMetadataNames(ch)) {
            NSInteger sc = XFScoreCandidate(queryNorm, queryStripped, name);
            if (sc > bestScore || (sc > 0 && sc == bestScore && num < bestNum)) {
                bestScore = sc;
                bestNum = num;
                best = ch;
                bestLabel = name;
            }
        }
    }
    if (outScore) *outScore = bestScore;
    if (outLabel) *outLabel = bestLabel;
    return best;
}

static NSDictionary<NSNumber *, NSArray<NSString *> *> *XFCachedListingTitles = nil;
static CFAbsoluteTime XFCachedListingTitlesAt = 0;

static void XFExtractChunkTitles(id chunkRes, NSMutableDictionary<NSNumber *, NSArray<NSString *> *> *outMap) {
    if (!chunkRes) return;
    SEL relSel = NSSelectorFromString(@"relationForName:");
    if (![chunkRes respondsToSelector:relSel]) return;
    id chRel = ((id (*)(id, SEL, id))objc_msgSend)(chunkRes, relSel, @"channels");
    NSArray *chResources = XFCall0(chRel, @"resources");
    for (id ch in chResources ?: @[]) {
        id attrs = XFCall0(ch, @"attributes");
        NSInteger num = 0;
        if ([attrs isKindOfClass:[NSDictionary class]] && attrs[@"number"]) {
            num = [attrs[@"number"] integerValue];
        }
        if (num <= 0) num = XFCallInt(ch, @"channelNumber");
        if (num <= 0) continue;

        id lRel = [ch respondsToSelector:relSel] ? ((id (*)(id, SEL, id))objc_msgSend)(ch, relSel, @"listings") : nil;
        NSArray *listings = XFCall0(lRel, @"resources");
        NSMutableArray<NSString *> *titles = [NSMutableArray array];
        for (id l in listings ?: @[]) {
            NSString *t = XFListingTitle(l);
            if (t.length && ![titles containsObject:t]) {
                [titles addObject:t];
            }
            if (titles.count >= 2) break;
        }
        if (titles.count > 0) {
            outMap[@(num)] = titles;
        }
    }
}

static void XFFetchChunkListingTitles(id ctx,
                                      NSArray *channels,
                                      void (^completion)(NSDictionary<NSNumber *, NSArray<NSString *> *> *titlesByNum)) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (XFCachedListingTitles.count > 0 && (now - XFCachedListingTitlesAt) < 300.0) {
        completion(XFCachedListingTitles);
        return;
    }

    id apiCtx = XFCall0(ctx, @"api");
    id root = XFCall0(apiCtx, @"rootResource");
    if (!apiCtx || !root) {
        id wrapper = XFCall0(apiCtx, @"rootResourceWrapper");
        SEL getSel = NSSelectorFromString(@"get:");
        if (wrapper && [wrapper respondsToSelector:getSel]) {
            void (^rcb)(id, id) = ^(id homepage, id err) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (homepage || XFCall0(apiCtx, @"rootResource")) {
                        XFFetchChunkListingTitles(ctx, channels, completion);
                    } else {
                        completion(@{});
                    }
                });
            };
            ((void (*)(id, SEL, id))objc_msgSend)(wrapper, getSel, rcb);
            return;
        }
        completion(@{});
        return;
    }

    SEL relSel = NSSelectorFromString(@"relationForName:");
    SEL getAtURLSel = NSSelectorFromString(@"getResourceAtURL:callback:");
    SEL urlWithVars = NSSelectorFromString(@"URLWithVariables:");
    id chunkRel = [root respondsToSelector:relSel] ? ((id (*)(id, SEL, id))objc_msgSend)(root, relSel, @"getTvGridChunk") : nil;
    id chunkLink = XFCall0(chunkRel, @"link");
    if (!chunkLink || ![apiCtx respondsToSelector:getAtURLSel] || ![chunkLink respondsToSelector:urlWithVars]) {
        XFLog(@"getTvGridChunk relation unavailable");
        completion(@{});
        return;
    }

    // Put Music Choice channels first, then the rest of the lineup, batched 50 per request.
    NSMutableArray<NSString *> *mcIds = [NSMutableArray array];
    NSMutableArray<NSString *> *otherIds = [NSMutableArray array];
    for (id ch in channels) {
        id attrs = XFCall0(ch, @"attributes");
        id cid = [attrs isKindOfClass:[NSDictionary class]] ? attrs[@"channelId"] : nil;
        if (!cid) continue;
        NSString *brc = XFCall0(ch, @"branchOfCompanyCallSign");
        NSString *cs = XFCall0(ch, @"callSign");
        if (([brc isKindOfClass:[NSString class]] && [brc isEqualToString:@"Music Choice"]) ||
            ([cs isKindOfClass:[NSString class]] && [cs isEqualToString:@"MC"])) {
            [mcIds addObject:[cid description]];
        } else {
            [otherIds addObject:[cid description]];
        }
    }

    NSMutableArray<NSString *> *allIds = [NSMutableArray arrayWithArray:mcIds];
    [allIds addObjectsFromArray:otherIds];
    if (allIds.count == 0) {
        completion(@{});
        return;
    }

    NSString *startMs = [NSString stringWithFormat:@"%llu", (unsigned long long)([[NSDate date] timeIntervalSince1970] * 1000.0)];
    NSMutableDictionary<NSNumber *, NSArray<NSString *> *> *collected = [NSMutableDictionary dictionary];
    dispatch_group_t group = dispatch_group_create();
    const NSUInteger batchSize = 50;

    for (NSUInteger offset = 0; offset < allIds.count; offset += batchSize) {
        NSUInteger len = MIN(batchSize, allIds.count - offset);
        NSArray<NSString *> *batch = [allIds subarrayWithRange:NSMakeRange(offset, len)];
        NSDictionary *vars = @{
            @"startTime": startMs,
            @"hours": @"1",
            @"channelIds": [batch componentsJoinedByString:@","]
        };
        NSURL *url = ((id (*)(id, SEL, id))objc_msgSend)(chunkLink, urlWithVars, vars);
        if (!url) continue;
        dispatch_group_enter(group);
        void (^cb)(id, id) = ^(id res, id err) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (res && !err) {
                    XFExtractChunkTitles(res, collected);
                } else {
                    XFLog(@"chunk fetch err=%@", err);
                }
                dispatch_group_leave(group);
            });
        };
        ((void (*)(id, SEL, id, id))objc_msgSend)(apiCtx, getAtURLSel, url, cb);
    }

    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        XFLog(@"loaded listing titles for %lu channels", (unsigned long)collected.count);
        if (collected.count > 0) {
            XFCachedListingTitles = [collected copy];
            XFCachedListingTitlesAt = CFAbsoluteTimeGetCurrent();
        }
        completion(collected);
    });
}

static void XFTuneChannelNameAttempt(NSString *rawQuery, NSInteger attemptsLeft) {
    NSString *queryNorm = XFNormalizeQuery(rawQuery);
    NSString *queryStripped = XFStripStationPrefix(queryNorm);
    if (!queryStripped.length) return;

    dispatch_block_t work = ^{
        XFLog(@"station tune request query='%@' (norm='%@' stripped='%@' retries=%ld)", rawQuery, queryNorm, queryStripped, (long)attemptsLeft);
        XFFetchChannelCatalog(^(NSDictionary *catalog, BOOL useBestOption, id ctx) {
            NSArray *channels = catalog[@"stepChannels"];
            if ((!ctx || channels.count == 0) && attemptsLeft > 1) {
                XFLog(@"station '%@' not resolvable yet (channels=%lu ctx=%@); retrying", rawQuery, (unsigned long)channels.count, ctx);
                XFAfter(2.0, ^{
                    XFTuneChannelNameAttempt(rawQuery, attemptsLeft - 1);
                });
                return;
            }
            if (!ctx || channels.count == 0) {
                XFLog(@"giving up on station '%@': app not ready", rawQuery);
                return;
            }

            // Fast path: exact metadata match (e.g. "NBC", "CBS", "FOX", "HBO") with zero extra network call.
            NSInteger metaScore = 0;
            NSString *metaLabel = nil;
            id metaBest = XFBestMetadataMatch(channels, queryNorm, queryStripped, &metaScore, &metaLabel);
            if (metaBest && metaScore >= 98) {
                XFLog(@"matched station '%@' via metadata '%@' (score=%ld ch=%ld)", rawQuery, metaLabel, (long)metaScore, (long)XFCallInt(metaBest, @"channelNumber"));
                XFTuneToChannelObject(metaBest);
                return;
            }

            // Fetch current listing titles (e.g. "Music Choice Relaxing Vibes", "Music Choice Calming Classical").
            XFFetchChunkListingTitles(ctx, channels, ^(NSDictionary<NSNumber *, NSArray<NSString *> *> *titlesByNum) {
                id best = metaBest;
                NSInteger bestScore = metaScore;
                NSInteger bestNum = metaBest ? XFCallInt(metaBest, @"channelNumber") : NSIntegerMax;
                NSString *bestLabel = metaLabel;

                for (id ch in channels) {
                    NSInteger num = XFCallInt(ch, @"channelNumber");
                    NSArray<NSString *> *titles = titlesByNum[@(num)];
                    for (NSString *t in titles ?: @[]) {
                        NSInteger sc = XFScoreCandidate(queryNorm, queryStripped, t);
                        if (sc > bestScore || (sc > 0 && sc == bestScore && num < bestNum)) {
                            bestScore = sc;
                            bestNum = num;
                            best = ch;
                            bestLabel = t;
                        }
                    }
                }

                if (best && bestScore >= 60) {
                    XFLog(@"matched station '%@' -> ch=%ld '%@' (score=%ld)", rawQuery, (long)XFCallInt(best, @"channelNumber"), bestLabel, (long)bestScore);
                    XFTuneToChannelObject(best);
                } else {
                    XFLog(@"no station match for '%@' (best='%@' score=%ld titles=%lu)", rawQuery, bestLabel, (long)bestScore, (unsigned long)titlesByNum.count);
                }
            });
        });
    };

    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

static void XFTuneChannelName(NSString *rawQuery) {
    XFTuneChannelNameAttempt(rawQuery, 20);
}

static int XFQlenTok = 0;
static int XFQueryToks[16] = {0};

static NSString *XFReadTuneNamePayload(void) {
    uint64_t len = 0;
    if (notify_get_state(XFQlenTok, &len) != NOTIFY_STATUS_OK) {
        XFLog(@"tunename: notify_get_state(qlen) failed");
        return nil;
    }
    notify_set_state(XFQlenTok, 0);
    if (len == 0 || len > 128) {
        XFLog(@"tunename: invalid qlen=%llu", len);
        return nil;
    }

    uint8_t buf[129];
    memset(buf, 0, sizeof(buf));
    uint64_t chunks = (len + 7) / 8;
    for (uint64_t i = 0; i < chunks; i++) {
        uint64_t word = 0;
        if (notify_get_state(XFQueryToks[i], &word) != NOTIFY_STATUS_OK) {
            XFLog(@"tunename: notify_get_state(q.%llu) failed", i);
            return nil;
        }
        for (int b = 0; b < 8 && (i * 8 + b) < len; b++) {
            buf[i * 8 + b] = (uint8_t)((word >> (b * 8)) & 0xFF);
        }
    }
    return [[NSString alloc] initWithBytes:buf length:(NSUInteger)len encoding:NSUTF8StringEncoding];
}

%hook _TtC14Xfinity_Stream21PlaybackActivityProxy

- (instancetype)initWithResource:(id)resource {
    id ret = %orig;
    XFRecordTunedChannel(resource);
    return ret;
}

- (instancetype)initWithResource:(id)resource ignoreResumePoint:(BOOL)ignore {
    id ret = %orig;
    XFRecordTunedChannel(resource);
    return ret;
}

%end

%hook _TtC14Xfinity_Stream23XTVPlayerViewController

- (void)viewDidLoad {
    %orig;
    XFCurrentPlayer = self;
    XFLog(@"player viewDidLoad");
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    XFCurrentPlayer = self;
    XFLog(@"player viewDidAppear");
}

%end

static uint8_t XFReadIvarU8(id obj, const char *name) {
    if (!obj) return 0;
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    if (!iv) return 0;
    return *(uint8_t *)((uint8_t *)(__bridge void *)obj + ivar_getOffset(iv));
}

static uint64_t XFReadIvarU64(id obj, const char *name) {
    if (!obj) return 0;
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    if (!iv) return 0;
    uint64_t v = 0;
    memcpy(&v, (uint8_t *)(__bridge void *)obj + ivar_getOffset(iv), sizeof(v));
    return v;
}

// With an AirPlay speaker active, the app's player reports bit 10 (0x400) in its
// capabilities. The normal hide path sees that bit and returns without hiding,
// which leaves the player controls stuck on screen. forceHideControls: skips
// only that check. We wait the normal delay after the controls last appeared or
// were touched, then ask the player to hide them.
static CFAbsoluteTime XFAirPlayLastTouch = 0;
static CFAbsoluteTime XFAirPlayShownAt = 0;
static CFAbsoluteTime XFAirPlayLastForce = 0;
static BOOL XFAirPlayWasVisible = NO;
static __weak id XFAirPlayUI;
static dispatch_source_t XFAirPlayTimer = nil;

static BOOL XFAirPlayAudioRouteActive(id ui) {
    if (XFReadIvarU8(ui, "isAirPlayingToVideoDevice")) return NO;
    AVAudioSessionRouteDescription *route = [[AVAudioSession sharedInstance] currentRoute];
    for (AVAudioSessionPortDescription *out in route.outputs) {
        if ([out.portType isEqualToString:AVAudioSessionPortAirPlay]) return YES;
    }
    return NO;
}

static BOOL XFAirPlayHidesControlsByDefault(id ui) {
    return (XFReadIvarU64(ui, "capabilities") & (1ULL << 10)) != 0;
}

static void XFAirPlayHideTick(void) {
    id ui = XFAirPlayUI;
    if (!ui) return;
    UIViewController *vc = (UIViewController *)ui;
    if (vc.presentedViewController) {
        XFAirPlayLastTouch = CFAbsoluteTimeGetCurrent();
        return;
    }
    if (!XFAirPlayAudioRouteActive(ui) || !XFAirPlayHidesControlsByDefault(ui)) {
        XFAirPlayWasVisible = NO;
        return;
    }
    BOOL visible = XFReadIvarU8(ui, "controlsVisible") != 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!visible) {
        XFAirPlayWasVisible = NO;
        return;
    }
    if (!XFAirPlayWasVisible) {
        XFAirPlayWasVisible = YES;
        XFAirPlayShownAt = now;
        XFAirPlayLastTouch = now;
        return;
    }
    double delay = 4.0;
    Ivar delayIvar = class_getInstanceVariable(object_getClass(ui), "hideControlsDelay");
    if (delayIvar) {
        memcpy(&delay, (uint8_t *)(__bridge void *)ui + ivar_getOffset(delayIvar), sizeof(double));
    }
    if (delay <= 0) delay = 4.0;
    CFAbsoluteTime base = XFAirPlayShownAt > XFAirPlayLastTouch ? XFAirPlayShownAt : XFAirPlayLastTouch;
    if (now - base < delay + 0.25) return;
    if (now - XFAirPlayLastForce < 1.5) return;
    XFAirPlayLastForce = now;
    XFLog(@"airplay audio: forcing controls hidden");
    ((void (*)(id, SEL, BOOL))objc_msgSend)(ui, NSSelectorFromString(@"forceHideControls:"), YES);
}

%hook UIWindow

- (void)sendEvent:(UIEvent *)event {
    if (event.type == UIEventTypeTouches) {
        XFAirPlayLastTouch = CFAbsoluteTimeGetCurrent();
    }
    %orig;
}

%end

%hook _TtC14Xfinity_Stream19PlayerUserInterface

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    XFAirPlayUI = self;
    XFAirPlayWasVisible = NO;
    XFAirPlayShownAt = 0;
    XFAirPlayLastForce = 0;
    XFAirPlayLastTouch = CFAbsoluteTimeGetCurrent();
    XFLog(@"PUI viewDidAppear");
}

- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    if (XFAirPlayUI == self) {
        XFAirPlayUI = nil;
        XFAirPlayWasVisible = NO;
    }
    XFLog(@"PUI viewWillDisappear");
}

%end

%ctor {
    XFLog(@"tweak loaded v0.3.9 (station name tune)");
    XFAirPlayTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    if (XFAirPlayTimer) {
        dispatch_source_set_timer(XFAirPlayTimer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                                  (uint64_t)(0.5 * NSEC_PER_SEC),
                                  (uint64_t)(0.1 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(XFAirPlayTimer, ^{
            XFAirPlayHideTick();
        });
        dispatch_resume(XFAirPlayTimer);
    }
    int upTok = 0, downTok = 0, tuneTok = 0, tuneNameTok = 0, pingTok = 0;
    notify_register_dispatch("com.saihgupr.xfch.ping", &pingTok, dispatch_get_main_queue(), ^(int t) {
        uint64_t token = 0;
        notify_get_state(t, &token);
        int pongTok = 0;
        if (notify_register_check("com.saihgupr.xfch.pong", &pongTok) == NOTIFY_STATUS_OK) {
            notify_set_state(pongTok, token);
            notify_cancel(pongTok);
        }
        notify_post("com.saihgupr.xfch.pong");
    });
    notify_register_dispatch("com.saihgupr.xfch.chup", &upTok, dispatch_get_main_queue(), ^(int t) {
        uint64_t state = 0;
        notify_get_state(t, &state);
        BOOL favoritesOnly = (state == 1);
        XFLog(@"notify com.saihgupr.xfch.chup favoritesOnly=%d", favoritesOnly);
        XFStepChannel(1, favoritesOnly);
    });
    notify_register_dispatch("com.saihgupr.xfch.chdown", &downTok, dispatch_get_main_queue(), ^(int t) {
        uint64_t state = 0;
        notify_get_state(t, &state);
        BOOL favoritesOnly = (state == 1);
        XFLog(@"notify com.saihgupr.xfch.chdown favoritesOnly=%d", favoritesOnly);
        XFStepChannel(-1, favoritesOnly);
    });
    notify_register_dispatch("com.saihgupr.xfch.tune", &tuneTok, dispatch_get_main_queue(), ^(int t) {
        uint64_t state = 0;
        notify_get_state(t, &state);
        XFLog(@"notify com.saihgupr.xfch.tune state=%llu", state);
        if (state > 0) {
            XFTuneChannelNumber((NSInteger)state);
        }
    });
    notify_register_check("com.saihgupr.xfch.qlen", &XFQlenTok);
    for (int i = 0; i < 16; i++) {
        char key[48];
        snprintf(key, sizeof(key), "com.saihgupr.xfch.q.%d", i);
        notify_register_check(key, &XFQueryToks[i]);
    }
    notify_register_dispatch("com.saihgupr.xfch.tunename", &tuneNameTok, dispatch_get_main_queue(), ^(int t) {
        NSString *query = XFReadTuneNamePayload();
        XFLog(@"notify com.saihgupr.xfch.tunename query='%@'", query);
        if (query.length > 0) {
            XFTuneChannelName(query);
        }
    });
}
