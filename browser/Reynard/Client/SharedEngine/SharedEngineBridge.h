//
//  SharedEngineBridge.h
//  Reynard
//
//  Objective-C bridge for the headless shared engine host: Unix domain socket peer credentials,
//  offscreen window + remote Core Animation context restricted to the client PID, AppShell
//  foreground transitions, and zero-Gecko-rebuild input/text/pointer/keyboard synthesis.
//  Added in the MacStatusBarAndDock-WebApps fork.
//

#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef NS_SWIFT_UI_ACTOR
#define SE_MAIN_ACTOR NS_SWIFT_UI_ACTOR
#else
#define SE_MAIN_ACTOR
#endif

/// Kernel-verified credentials of an accepted Unix domain stream socket peer.
@interface SEUnixPeerInfo : NSObject
@property(nonatomic, readonly) int fileDescriptor;
@property(nonatomic, readonly) int32_t processId;
@property(nonatomic, readonly) uint32_t userId;
@property(nonatomic, readonly, copy) NSString *executablePath;
@end

/// Non-blocking AF_UNIX listener with 0600 permissions, FD_CLOEXEC, SO_NOSIGPIPE, and
/// same-UID kernel credential verification.
SE_MAIN_ACTOR
@interface SEUnixSocketListener : NSObject
@property(nonatomic, readonly, copy) NSString *socketPath;
- (nullable instancetype)initWithSocketPath:(NSString *)socketPath
                                      queue:(dispatch_queue_t)queue
                              acceptHandler:(void (^)(SEUnixPeerInfo *peer))acceptHandler
    NS_SWIFT_NAME(init(socketPath:queue:acceptHandler:));
- (void)stop NS_SWIFT_NAME(stop());
@end

/// Non-blocking buffered AF_UNIX stream connection.
SE_MAIN_ACTOR
@interface SEUnixSocketConnection : NSObject
@property(nonatomic, readonly) int fileDescriptor;
- (instancetype)initWithFileDescriptor:(int)fd
                                 queue:(dispatch_queue_t)queue
                           dataHandler:(void (^)(NSData *chunk))dataHandler
                          closeHandler:(void (^)(void))closeHandler
    NS_SWIFT_NAME(init(fileDescriptor:queue:dataHandler:closeHandler:));
- (BOOL)sendData:(NSData *)data NS_SWIFT_NAME(sendData(_:));
- (void)closeConnection NS_SWIFT_NAME(closeConnection());
@end

/// Snapshot of the focused editable state of a Gecko ChildView.
@interface SEEditableStateSnapshot : NSObject
@property(nonatomic, assign) BOOL isEditable;
@property(nonatomic, assign) NSInteger keyboardType;
@property(nonatomic, assign) NSInteger returnKeyType;
@property(nonatomic, assign) NSInteger autocapitalizationType;
@property(nonatomic, assign) NSInteger autocorrectionType;
@property(nonatomic, assign) BOOL isSecureTextEntry;
@property(nonatomic, copy) NSString *text;
@property(nonatomic, assign) NSInteger selectedLocation;
@property(nonatomic, assign) NSInteger selectedLength;
@property(nonatomic, assign) NSInteger markedLocation;
@property(nonatomic, assign) NSInteger markedLength;
@property(nonatomic, assign) CGRect caretRect;
@end

/// Offscreen UIWindow + remote CAContext + ChildView input synthesis for one hosted session.
SE_MAIN_ACTOR
@interface SEHostedSessionSurface : NSObject
@property(nonatomic, readonly) uint32_t contextId;
@property(nonatomic, readonly) UIWindow *window;
@property(nonatomic, readonly, weak, nullable) UIView *engineView;
@property(nonatomic, copy, nullable) void (^editableStateChangedHandler)(SEEditableStateSnapshot *snapshot);

- (instancetype)initWithEngineView:(UIView *)engineView
                       initialSize:(CGSize)size
                             scale:(CGFloat)scale
                          darkMode:(BOOL)darkMode
                           peerPid:(int32_t)peerPid
    NS_SWIFT_NAME(init(engineView:initialSize:scale:darkMode:peerPid:));

- (void)updatePeerProcessId:(int32_t)peerPid NS_SWIFT_NAME(updatePeerProcessId(_:));
- (void)updateSize:(CGSize)size scale:(CGFloat)scale darkMode:(BOOL)darkMode
    NS_SWIFT_NAME(updateSize(_:scale:darkMode:));
- (void)setFocusedSession:(BOOL)focused NS_SWIFT_NAME(setFocusedSession(_:));
- (void)invalidateSurface NS_SWIFT_NAME(invalidateSurface());

// Input & Gesture Synthesis (reaches ChildView, GeckoPointerSupport, GeckoKeyboardSupport,
// and UITextInput directly on the pinned engine without rebuilding Gecko)
- (void)dispatchTouches:(NSArray<NSDictionary<NSString *, id> *> *)touches
                  phase:(NSString *)phase
              timestamp:(NSTimeInterval)timestamp
          modifierFlags:(NSInteger)modifierFlags
             buttonMask:(NSInteger)buttonMask
    NS_SWIFT_NAME(dispatchTouches(_:phase:timestamp:modifierFlags:buttonMask:));

- (void)dispatchPointerHoverAtPoint:(CGPoint)point
                              state:(NSString *)state
                      modifierFlags:(NSInteger)modifierFlags
    NS_SWIFT_NAME(dispatchPointerHover(at:state:modifierFlags:));

- (void)dispatchScrollAtPoint:(CGPoint)point
                        delta:(CGPoint)delta
                        state:(NSString *)state
                    timestamp:(NSTimeInterval)timestamp
                modifierFlags:(NSInteger)modifierFlags
                   continuous:(BOOL)continuous
    NS_SWIFT_NAME(dispatchScroll(at:delta:state:timestamp:modifierFlags:continuous:));

- (void)dispatchPinchAtPoint:(CGPoint)point
                       scale:(CGFloat)scale
                       state:(NSString *)state
               modifierFlags:(NSInteger)modifierFlags
    NS_SWIFT_NAME(dispatchPinch(at:scale:state:modifierFlags:));

- (void)dispatchSecondaryClickAtPoint:(CGPoint)point
                        modifierFlags:(NSInteger)modifierFlags
    NS_SWIFT_NAME(dispatchSecondaryClick(at:modifierFlags:));

- (void)dispatchHardwareKeyWithPhase:(NSString *)phase
                  windowsVirtualKey:(uint16_t)virtualKeyCode
                         characters:(NSString *)characters
        charactersIgnoringModifiers:(NSString *)charactersIgnoringModifiers
                       webModifiers:(uint32_t)webModifiers
                          repeating:(BOOL)repeating
                          timestamp:(NSTimeInterval)timestamp
    NS_SWIFT_NAME(dispatchHardwareKey(withPhase:windowsVirtualKey:characters:charactersIgnoringModifiers:webModifiers:repeating:timestamp:));

- (void)dispatchModifierFlagsChangeFrom:(NSInteger)oldFlags
                                     to:(NSInteger)newFlags
    NS_SWIFT_NAME(dispatchModifierFlagsChange(from:to:));

// UITextInput & IME (marked text / dictation)
- (void)insertText:(NSString *)text NS_SWIFT_NAME(insertText(_:));
- (void)deleteBackward;
- (void)replaceStartOffset:(NSInteger)startOffset
                 endOffset:(NSInteger)endOffset
                  withText:(NSString *)text
    NS_SWIFT_NAME(replaceStartOffset(_:endOffset:withText:));
- (void)setMarkedText:(NSString *)markedText
     selectedLocation:(NSInteger)selectedLocation
       selectedLength:(NSInteger)selectedLength
    NS_SWIFT_NAME(setMarkedText(_:selectedLocation:selectedLength:));
- (void)unmarkText;
- (void)insertDictationText:(NSString *)text NS_SWIFT_NAME(insertDictationText(_:));
- (SEEditableStateSnapshot *)captureEditableState;

@end

/// Drives Gecko's AppShellDelegate foreground and active transitions when the host itself runs
/// headless without an on-screen UIWindowScene.
FOUNDATION_EXPORT void SESetGeckoAppShellForeground(BOOL isForeground, BOOL isActive);

NS_ASSUME_NONNULL_END
