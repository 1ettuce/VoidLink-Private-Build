//
//  KeyboardInputField.m
//  Moonlight
//
//  Created by Cameron Gutman on 12/2/22.
//  Copyright © 2022 Moonlight Game Streaming Project. All rights reserved.
//

#import "KeyboardInputField.h"
#if !TARGET_OS_TV
#import "VoidLink-Swift.h"
#endif

@implementation KeyboardInputField

#if !TARGET_OS_TV
- (BOOL)canPerformAction:(SEL)action withSender:(id)sender {
    if (action == @selector(paste:) && [FoundationClipboardUI canPasteAttachment]) return YES;
    return [super canPerformAction:action withSender:sender];
}

- (void)paste:(id)sender {
    // Plain-text editing and IME composition keep their normal UITextField path.
    if (![FoundationClipboardUI pasteAttachmentIfPresent]) [super paste:sender];
}
#endif

- (UIEditingInteractionConfiguration) editingInteractionConfiguration {
    // Suppress the Undo menu that appears with a 3 finger tap
    return UIEditingInteractionConfigurationNone;
}

- (void)deleteBackward {
    self.deleteTapCount++;
    if (self.backspaceHandler) {
        self.backspaceHandler();
        return;
    }

    [super deleteBackward];
}

@end
