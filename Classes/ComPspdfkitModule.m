//
//  ComPspdfkitModule.h
//  PSPDFKit-Titanium
//
//  Copyright (c) 2011-2015 PSPDFKit GmbH. All rights reserved.
//
//  THIS SOURCE CODE AND ANY ACCOMPANYING DOCUMENTATION ARE PROTECTED BY AUSTRIAN COPYRIGHT LAW
//  AND MAY NOT BE RESOLD OR REDISTRIBUTED. USAGE IS BOUND TO THE PSPDFKIT LICENSE AGREEMENT.
//  UNAUTHORIZED REPRODUCTION OR DISTRIBUTION IS SUBJECT TO CIVIL AND CRIMINAL PENALTIES.
//  This notice may not be removed from this file.
//
//  Appcelerator Titanium is Copyright (c) 2009-2014 by Appcelerator, Inc.
//  and licensed under the Apache Public License (version 2)
//

#import "ComPspdfkitModule.h"
#import "ComPspdfkitView.h"
#import "TiBase.h"
#import "TiApp.h"
#import "TiHost.h"
#import "TiUtils.h"
#import "PSPDFUtils.h"
#import "TIPSPDFViewController.h"
#import "TIPSPDFViewControllerProxy.h"
#import "TIPSPDFAnnotationProxy.h"
#import <objc/runtime.h>
#import <objc/message.h>

static BOOL PSTReplaceMethodWithBlock(Class c, SEL origSEL, SEL newSEL, id block) {
    NSCParameterAssert(c);
    NSCParameterAssert(origSEL);
    NSCParameterAssert(newSEL);
    NSCParameterAssert(block);

    if ([c instancesRespondToSelector:newSEL]) return YES; // Selector already implemented, skip silently.

    Method origMethod = class_getInstanceMethod(c, origSEL);

    // Add the new method.
    IMP impl = imp_implementationWithBlock(block);
    if (!class_addMethod(c, newSEL, impl, method_getTypeEncoding(origMethod))) {
        NSLog(@"Failed to add method: %@ on %@", NSStringFromSelector(newSEL), c);
        return NO;
    } else {
        Method newMethod = class_getInstanceMethod(c, newSEL);

        // If original doesn't implement the method we want to swizzle, create it.
        if (class_addMethod(c, origSEL, method_getImplementation(newMethod), method_getTypeEncoding(origMethod))) {
            class_replaceMethod(c, newSEL, method_getImplementation(origMethod), method_getTypeEncoding(newMethod));
        } else {
            method_exchangeImplementations(origMethod, newMethod);
        }
    }
    return YES;
}

// CORE-9712: guard against a stack overflow inside PSPDFKit 13.3.x on GoTo actions whose named destination does not
// exist in the document (e.g. an InDesign export with a dangling button target).
//
// -[PSPDFGoToAction pageIndex] returns the stored `_pageIndex` when it is set. Otherwise it asks
// -[PSPDFAction cppAction] for the backing C++ action and resolves the destination there. When the Obj-C action has
// no C++ action (`_cppAction` is null), cppAction rebuilds one from the Obj-C properties, which calls -pageIndex again,
// and the two methods call each other until the stack overflows. Copies of an action have no C++ action. A copy of a
// destination that resolves gets the resolved page index, but a copy of a dangling one keeps NSNotFound. PSPDFKit
// copies the form element when it records an undo step on tap (UndoDiffCalculator -> -[PSPDFModel isEqual:] ->
// valueForKey:@"pageIndex"), so tapping such a button crashed the app.
//
// The guard answers only in that state, which always recursed, and returns NSNotFound: the value PSPDFKit returns for
// an unresolved destination on the original action. All other calls go to the original implementation. If a later
// PSPDFKit renames or retypes these ivars, the guard is not installed.
static NSUInteger (*PSTOriginalGoToActionPageIndex)(id, SEL);
static ptrdiff_t PSTGoToActionPageIndexOffset;
static ptrdiff_t PSTActionCppActionOffset;

static NSUInteger PSTGuardedGoToActionPageIndex(PSPDFGoToAction *self, SEL _cmd) {
    if (self.type == PSPDFActionTypeGoTo) {
        uint8_t *base = (uint8_t *)(__bridge void *)self;
        NSUInteger storedPageIndex = *(NSUInteger *)(base + PSTGoToActionPageIndexOffset);
        void *cppAction = *(void **)(base + PSTActionCppActionOffset); // first word of std::shared_ptr is the pointer
        if (storedPageIndex == NSNotFound && cppAction == NULL) {
            return NSNotFound;
        }
    }
    return PSTOriginalGoToActionPageIndex(self, _cmd);
}

static void PSTInstallGoToActionPageIndexGuard(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Ivar pageIndexIvar = class_getInstanceVariable(PSPDFGoToAction.class, "_pageIndex");
        Ivar cppActionIvar = class_getInstanceVariable(PSPDFAction.class, "_cppAction");
        Method pageIndexMethod = class_getInstanceMethod(PSPDFGoToAction.class, @selector(pageIndex));
        if (!pageIndexIvar || !cppActionIvar || !pageIndexMethod ||
            strcmp(ivar_getTypeEncoding(pageIndexIvar) ?: "", @encode(NSUInteger)) != 0 ||
            strncmp(ivar_getTypeEncoding(cppActionIvar) ?: "", "{shared_ptr", 11) != 0) {
            NSLog(@"[PSPDFKit] GoTo pageIndex guard not installed: PSPDFKit internals changed");
            return;
        }
        PSTGoToActionPageIndexOffset = ivar_getOffset(pageIndexIvar);
        PSTActionCppActionOffset = ivar_getOffset(cppActionIvar);
        PSTOriginalGoToActionPageIndex = (NSUInteger (*)(id, SEL))method_setImplementation(pageIndexMethod, (IMP)PSTGuardedGoToActionPageIndex);
    });
}

@interface TiRootViewController (PSPDFInternal)
- (void)refreshOrientationWithDuration:(NSTimeInterval)duration;
- (void)pspdf_refreshOrientationWithDuration:(NSTimeInterval)duration; // will be added dynamically
@end

@implementation ComPspdfkitModule

///////////////////////////////////////////////////////////////////////////////////////////////////
#pragma mark - Appcelerator Lifecycle

// this method is called when the module is first loaded
- (void)startup {
	[super startup];
    [self printVersionStringOnce];

    // Appcelerator doesn't cope well with high memory usage.
    PSPDFKitGlobal.sharedInstance[@"com.pspdfkit.low-memory-mode"] = @YES;

    // CORE-9712: tapping a button whose GoTo destination does not exist crashed inside PSPDFKit.
    PSTInstallGoToActionPageIndexGuard();
}

// this method is called when the module is being unloaded
// typically this is during shutdown. make sure you don't do too
// much processing here or the app will be quit forcibly
- (void)shutdown:(id)sender {
	[super shutdown:sender];
}

- (id)moduleGUID {
	return @"3056f4e3-4ee6-4cf3-8417-1d8b8f95853c";
}

- (NSString *)moduleId {
	return @"com.pspdfkit";
}

///////////////////////////////////////////////////////////////////////////////////////////////////
#pragma mark - Private

// Extract a dictionary from the input
- (NSDictionary *)dictionaryFromInput:(NSArray *)input position:(NSUInteger)position {
    NSDictionary *dict = input.count > position && [input[position] isKindOfClass:NSDictionary.class] ? input[position] : nil;
    return dict;
}

// Show version string once in the console.
- (void)printVersionStringOnce {
    static BOOL printVersionOnce = YES;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSLog(@"Initialized PSPDFKit %@", [self PSPDFKitVersion]);
        printVersionOnce = NO;
    });
}

// internal helper for pushing the PSPDFViewController on the view
- (TIPSPDFViewControllerProxy *)pspdf_displayPdfInternal:(NSArray *)pdfNames animation:(NSUInteger)animation options:(NSDictionary *)options documentOptions:(NSDictionary *)documentOptions {
    __block TIPSPDFViewControllerProxy *proxy = nil;
    ps_dispatch_main_sync(^{
        PSPDFDocument *document = nil;

        // Support encryption
        NSString *passphrase = documentOptions[@"passphrase"];
        NSString *salt = documentOptions[@"salt"];
        if (passphrase.length && salt.length) {
            // TODO: VERIFY WHY THIS WAS COMMENTED OUT ...
            /*
            NSURL *pdfURL = [NSURL fileURLWithPath:[pdfNames firstObject]];
            PSPDFAESCryptoDataProvider *cryptoWrapper = [[PSPDFAESCryptoDataProvider alloc] initWithURL:pdfURL passphraseProvider:^NSString *{
                return passphrase;
            } salt:salt rounds:PSPDFDefaultPBKDFNumberOfRounds];
            document = [[PSPDFDocument alloc] initWithDataProviders:@[cryptoWrapper]];
             */
        }

        if (!document) {
            NSMutableArray<PSPDFCoordinatedFileDataProvider *> *dataProviders = [NSMutableArray array];
            for (NSString *pdfPath in pdfNames) {
                NSURL *pdfURL = [NSURL fileURLWithPath:pdfPath isDirectory:NO];
                if ([pdfURL.pathExtension.lowercaseString isEqualToString:@"pdf"]) {
                    PSPDFCoordinatedFileDataProvider *coordinatedFileDataProvider = [[PSPDFCoordinatedFileDataProvider alloc] initWithFileURL:pdfURL];
                    if (coordinatedFileDataProvider) {
                        [dataProviders addObject:coordinatedFileDataProvider];
                    }
                }
            }
            document = [[PSPDFDocument alloc] initWithDataProviders:dataProviders];
        }
        [PSPDFUtils installFileBookmarkProviderOnDocument:document documentOptions:documentOptions];
        
        TIPSPDFViewController *pdfController = [[TIPSPDFViewController alloc] initWithDocument:document];

        [PSPDFUtils applyOptions:options onObject:pdfController];
        [PSPDFUtils applyOptions:documentOptions onObject:document];

        UINavigationController *navController = [[UINavigationController alloc] initWithRootViewController:pdfController];
        UIViewController *rootViewController = (UIViewController *)[([UIApplication sharedApplication].windows)[0] rootViewController];

        // allow custom animation styles
        PSTiLog(@"animation: %d", animation);
        if (animation >= 2) {
            navController.modalTransitionStyle = animation - 2;
        }

        // encapsulate controller into proxy
        //PSTiLog(@"_pspdf_displayPdfInternal");
        proxy = [[TIPSPDFViewControllerProxy alloc] initWithPDFController:pdfController context:self.pageContext parentProxy:self];

        [rootViewController presentViewController:navController animated:animation > 0 completion:NULL];
    });
    return proxy;
}

///////////////////////////////////////////////////////////////////////////////////////////////////
#pragma mark - Public

- (id)PSPDFKitVersion {
    return PSPDFKitGlobal.versionString;
}

- (void)setLicenseKey:(id)license {
    NSString *licenseString = [license isKindOfClass:NSArray.class] ? [license firstObject] : license;
    if ([licenseString isKindOfClass:NSString.class] && licenseString.length > 0) {
        if (![NSThread isMainThread]) {
            dispatch_sync(dispatch_get_main_queue(), ^{
                [PSPDFKitGlobal setLicenseKey:licenseString];
            });
        } else {
            [PSPDFKitGlobal setLicenseKey:licenseString];
        }
    }
}

/// show modal pdf animated
- (id)showPDFAnimated:(NSArray *)pathArray {
    [self printVersionStringOnce];

    if (pathArray.count < 1 || pathArray.count > 4 || ![pathArray[0] isKindOfClass:NSString.class] || [pathArray[0] length] == 0) {
        PSCLog(@"PSPDFKit Error. At least one argument is needed: pdf filename (either absolute or relative (application bundle and documents directory are searched for it)\n \
                      Argument 2 sets animated to true or false. (optional, defaults to true)\n \
                      Argument 3 can be an array with options for PSPDFViewController. See http://pspdfkit.com/documentation.html for details. You need to write the numeric equivalent for enumeration values (e.g. PSPDFPageModeDouble has the numeric value of 1)\
                      Argument 4 can be an array with options for PSPDFDocument.\
                      \n(arguments: %@)", pathArray);
        return nil;
    }

    NSUInteger animation = 1; // default modal
    if (pathArray.count >= 2 && [pathArray[1] isKindOfClass:NSNumber.class]) {
        animation = [pathArray[1] intValue];
    }

    // be somewhat intelligent about path search
    id filePath = pathArray[0];
    NSArray *pdfPaths = [PSPDFUtils resolvePaths:filePath];

    // extract options from input
    NSDictionary *options = [self dictionaryFromInput:pathArray position:2];
    NSDictionary *documentOptions = [self dictionaryFromInput:pathArray position:3];

    if (options) PSCLog(@"options: %@", options);
    if (documentOptions) PSCLog(@"documentOptions: %@", documentOptions);

    PSCLog(@"Opening PSPDFViewController for %@.", pdfPaths);
    return [self pspdf_displayPdfInternal:pdfPaths animation:animation options:options documentOptions:documentOptions];
}

- (void)clearCache:(id)args {
    PSCLog(@"requesting clear cache... (spins of async)");

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [[PSPDFKitGlobal sharedInstance].cache clearCache];
    });
}

- (void)cacheDocument:(id)args {
    PSCLog(@"Request to cache document at path %@", args);

    // be somewhat intelligent about path search
    NSArray *documents = [PSPDFUtils documentsFromArgs:args];
    for (PSPDFDocument *document in documents) {
        [[PSPDFKitGlobal sharedInstance].cache cacheDocument:document
                                         withPageSizes:@[[NSValue valueWithCGSize:CGSizeMake(170.f, 220.f)], [NSValue valueWithCGSize:UIScreen.mainScreen.bounds.size]]];
    }
}

- (void)removeCacheForDocument:(id)args {
    PSCLog(@"Request to REMOVE cache for document at path %@", args);

    // be somewhat intelligent about path search
    NSArray *documents = [PSPDFUtils documentsFromArgs:args];
    for (PSPDFDocument *document in documents) {
        [[PSPDFKitGlobal sharedInstance].cache removeCacheForDocument:document];
    }
}

- (void)stopCachingDocument:(id)args {
    PSCLog(@"Request to STOP cache document at path %@", args);

    // be somewhat intelligent about path search
    NSArray *documents = [PSPDFUtils documentsFromArgs:args];
    for (PSPDFDocument *document in documents) {
        [[PSPDFKitGlobal sharedInstance].cache stopCachingDocument:document];
    }
}

- (id)imageForDocument:(id)args {
    PSCLog(@"Request image: %@", args);
    if ([args count] < 2) {
        PSCLog(@"Invalid number of arguments: %@", args);
        return nil;
    }
    UIImage *image = nil;

    PSPDFDocument *document = [PSPDFUtils documentsFromArgs:args].firstObject;
    NSUInteger page = [args[1] unsignedIntegerValue];
    BOOL full = [args count] < 3 || [args[2] unsignedIntegerValue] == 0;
    CGSize imageSize = [document pageInfoForPageAtIndex:page].size;
    CGSize thumbnailSize = CGSizeMake(floorf(imageSize.width / 2), floorf(imageSize.height) / 2);

    // be somewhat intelligent about path search
    if (document && page < [document pageCount]) {
        PSPDFMutableRenderRequest *renderRequest = [[PSPDFMutableRenderRequest alloc] initWithDocument:document];
        renderRequest.pageIndex = page;
        renderRequest.imageSize = full ? UIScreen.mainScreen.bounds.size : thumbnailSize;
        image = [[PSPDFKitGlobal sharedInstance].cache imageForRequest:renderRequest imageSizeMatching:PSPDFCacheImageSizeMatchingDefault error:NULL];

        if (!image) {
            CGSize size = full ? [[UIScreen mainScreen] bounds].size : thumbnailSize;
            image = [document imageForPageAtIndex:page size:size clippedToRect:CGRectZero annotations:nil options:nil error:NULL];
        }
    }

    // if we use this directly, we get linker errors???
    id proxy = nil;
    if (NSClassFromString(@"TiUIImageViewProxy")) {
        proxy = [NSClassFromString(@"TiUIImageViewProxy") new];
        [proxy performSelector:@selector(setImage:) withObject:image];
    }
    return proxy;
}

- (id)imageForDocumentAsBlob:(id)args {
    PSCLog(@"Request image: %@", args);
    if ([args count] < 2) {
        PSCLog(@"Invalid number of arguments: %@", args);
        return nil;
    }
    UIImage *image = nil;

    PSPDFDocument *document = [PSPDFUtils documentsFromArgs:args].firstObject;
    NSUInteger page = [args[1] unsignedIntegerValue];
    BOOL full = [args count] < 3 || [args[2] unsignedIntegerValue] == 0;
    CGSize imageSize = [document pageInfoForPageAtIndex:page].size;
    CGSize thumbnailSize = CGSizeMake(floorf(imageSize.width / 2), floorf(imageSize.height) / 2);

    // be somewhat intelligent about path search
    if (document && page < [document pageCount]) {
        PSPDFMutableRenderRequest *renderRequest = [[PSPDFMutableRenderRequest alloc] initWithDocument:document];
        renderRequest.pageIndex = page;
        renderRequest.imageSize = full ? UIScreen.mainScreen.bounds.size : thumbnailSize;
        image = [[PSPDFKitGlobal sharedInstance].cache imageForRequest:renderRequest imageSizeMatching:PSPDFCacheImageSizeMatchingDefault error:NULL];

        if (!image) {
            CGSize size = full ? [[UIScreen mainScreen] bounds].size : thumbnailSize;
            image = [document imageForPageAtIndex:page size:size clippedToRect:CGRectZero annotations:nil options:nil error:NULL];
        }
    }

    id proxy = [[TiBlob alloc] initWithImage:image];
    return proxy;
}

- (void)setLanguageDictionary:(id)dictionary {
    ENSURE_UI_THREAD(setLanguageDictionary, dictionary);

    if (![dictionary isKindOfClass:NSDictionary.class]) {
        PSCLog(@"PSPDFKit Error. Argument error, need dictionary with languages.");
    }

    PSPDFSetLocalizationDictionary(dictionary);
}

- (void)setLogLevel:(id)logLevel {
    ENSURE_UI_THREAD(setLogLevel, logLevel);

    [[PSPDFKitGlobal sharedInstance] setLogLevel:[PSPDFUtils intValue:logLevel]];
    PSCLog(@"New Log level set to %d", PSPDFLogLevel);
}

- (void)deleteDocument:(id)args {
    PSPDFDocument *document = [PSPDFUtils documentsFromArgs:args].firstObject;
    if (document == nil) { return; }
  
    NSString *filePathToDelete = document.fileURL.absoluteString;
    NSError *error;
    [document deleteFiles:&error];
    if (error) {
        NSLog(@"Error while deleting files for PDF with URL: %@ ; Error: %@", filePathToDelete, error.localizedDescription);
    }
}

@end

@implementation ComPspdfkitSourceModule @end
