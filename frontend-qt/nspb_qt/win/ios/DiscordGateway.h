// Objective-C Discord bridge for the Windows cross-compiled iOS builds.
// The macOS build compiles dm/ios/Sources/DiscordGateway.swift instead; the Windows toolchain has
// no Swift compiler, so the same gateway and the C entry points hle_discord.c calls live here.
#ifndef NSPB_DISCORD_GATEWAY_H
#define NSPB_DISCORD_GATEWAY_H

#import <UIKit/UIKit.h>

// Shows the Discord web login sheet and stores the extracted token and username in NSUserDefaults
// (`discord_token` / `discord_username`), the keys the game framework reads.
void nspb_discord_present_login(UIViewController *presenter, void (^onFinished)(void));

// Looks up the display name of a user token on a background queue and calls `completion` on the
// main queue with the name, or nil when Discord is unreachable.
void nspb_discord_fetch_username(NSString *token, void (^completion)(NSString *username));

#endif
