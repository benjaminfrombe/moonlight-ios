//
//  SceneDelegate.m
//  Moonlight
//
//  Created by Andy Grundman on 1/17/25.
//  Copyright © 2025 Moonlight Game Streaming Project. All rights reserved.
//

#import "SceneDelegate.h"
#import "AppDelegate.h"

@implementation SceneDelegate

- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)connectionOptions
{
    NSUserActivity *userActivity = connectionOptions.userActivities.anyObject ?: session.stateRestorationActivity;
    if (userActivity) {
        NSLog(@"TODO: restore from userActivity %@", userActivity);
    }

    // Compare by value: on macOS the role string may not be the same object as the constant
    if ([session.role isEqualToString:UIWindowSceneSessionRoleApplication]) {
        // If the scene configuration specifies UISceneStoryboardFile (tvOS), UIKit has already
        // created the window and root view controller. Otherwise load the storyboard ourselves,
        // since the iPhone and iPad UIs live in separate storyboards. The root view controller
        // must come from the storyboard: MainFrameViewController is a UICollectionViewController
        // whose layout (and the surrounding SWRevealViewController hierarchy) is defined there.
        if (self.window == nil) {
            NSString *storyboardName = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad ? @"iPad" : @"iPhone";
            UIStoryboard *storyboard = [UIStoryboard storyboardWithName:storyboardName bundle:nil];
            self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
            self.window.rootViewController = [storyboard instantiateInitialViewController];
        }
        [self.window makeKeyAndVisible];

#if !TARGET_OS_TV
        // With scenes, a launch shortcut is delivered here instead of in the app's launchOptions
        if (connectionOptions.shortcutItem != nil) {
            [self handleShortcutItem:connectionOptions.shortcutItem completionHandler:nil];
        }
#endif
    }
    else {
        Log(LOG_E, @"scene willConnectToSession for invalid role %@", session.role.description);
    }
}

- (void)sceneDidDisconnect:(UIScene *)scene
{
    // Perform cleanup tasks specific to the disconnected scene
    Log(LOG_I, @"sceneDidDisconnect: %@", scene.title);
}


- (void)sceneDidBecomeActive:(UIScene *)scene
{
    // Handle scene activation
    Log(LOG_I, @"sceneDidBecomeActive: %@", scene.title);
}

- (void)sceneWillResignActive:(UIScene *)scene
{
    // Handle scene deactivation
    Log(LOG_I, @"sceneWillResignActive: %@", scene.title);
}

- (NSUserActivity *)stateRestorationActivityForScene:(UIScene *)scene
{
    return scene.userActivity;
}

#if !TARGET_OS_TV
- (void)windowScene:(UIWindowScene *)windowScene performActionForShortcutItem:(UIApplicationShortcutItem *)shortcutItem completionHandler:(void (^)(BOOL))completionHandler
{
    [self handleShortcutItem:shortcutItem completionHandler:completionHandler];
}

// Stash the shortcut on the AppDelegate, where MainFrameViewController's handlePendingShortcutAction picks it up
- (void)handleShortcutItem:(UIApplicationShortcutItem *)shortcutItem completionHandler:(void (^)(BOOL))completionHandler
{
    AppDelegate *appDelegate = (AppDelegate *)UIApplication.sharedApplication.delegate;
    appDelegate.pcUuidToLoad = (NSString *)[shortcutItem.userInfo objectForKey:@"UUID"];
    appDelegate.shortcutCompletionHandler = completionHandler;
}
#endif

@end
