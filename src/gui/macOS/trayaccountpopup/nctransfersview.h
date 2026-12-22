/*
 * SPDX-FileCopyrightText: 2026 Volodymyr Fesko
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#import <Cocoa/Cocoa.h>

#import "trayaccountpopupmetrics.h"

/**
 * The "Synchronization" block of the account popup: what the file provider extension transfers right now
 * (a status line with the speeds and the time left, the first files with their progress, what failed) and the pause.
 *
 * It follows the reports of the extension by itself and changes its rows in place, so the popup around it is not
 * built again every second. `onResize` is called when its height changed.
 */
@interface NCTransfersView : NSView

- (instancetype)initWithWidth:(CGFloat)width
             domainIdentifier:(NSString *)domainIdentifier
                  hoverAction:(NCActionHoverBlock)hoverAction
                     onResize:(dispatch_block_t)onResize;

@end
