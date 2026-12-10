//
//  LeakedViewControllerDetector.swift
//
//  Created by Jan de Vries on 16/04/2022.
//

#if canImport(UIKit)
import Foundation
import UIKit

/**
 Automatically detects and warns you whenever a ViewController in your app closes and it or any of its (sub)views don't deinit.

 Use LeakedViewControllerDetector.onDetect() to start detecting leaks.
 */

@MainActor
public class LeakedViewControllerDetector: NSObject {
    fileprivate static var callback: (@MainActor (UIViewController?, UIView?, String) -> Action)?
    fileprivate static var delay: Double = 1.0
    fileprivate static var warningWindow: UIWindow?
    fileprivate static var lastBackgroundedDate = Date(timeIntervalSince1970: 0)
    fileprivate static var recheckAfterActive = false
    private static var didRegisterApplicationObservers = false
    /// The last text field or text view that successfully became first responder. UIKit can keep it alive after it resigns.
    fileprivate static weak var lastTextInputView: UIView?
    fileprivate static let deferredTextInputLeaks = NSHashTable<UIView>.weakObjects()
    fileprivate static var textInputRecheckScheduled = false

    /**
     Triggers the callback whenever a leaked ViewController or View is detected.

      - Parameter detectionDelay: The time in seconds allowed for each ViewController or View to deinit itself after it has been closed/removed (i.e. grace period). If it or any of its subviews are still in memory (alive) after the delay the callback will be triggered. Increasing the delay may prevent certain false positives. The default 1.0s is recommended, though a tighter delay may be considered for debug builds.
      - Parameter callback: This will be triggered every time a ViewController closes or View is removed but it or one of its subviews don't deinit. It will trigger again once it does deinit (if ever). It either provides the ViewController or the View that has leaked and a warning message string that you can use to log. The provided ViewController and View will both be nil in case of a deinit warning.
      */
    @objc public static func onDetect(
        detectionDelay: TimeInterval = 1.0,
        callback: @escaping @MainActor (UIViewController?, UIView?, String) -> Action
    ) {
        UIViewController.lvcdSwizzleLifecycleMethods()
        delay = detectionDelay
        self.callback = callback

        guard !didRegisterApplicationObservers else { return }
        didRegisterApplicationObservers = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(toBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(toForeground),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
    }
    
    @objc public enum Action: Int {
        /// Return this to ignore the detected leak. Nothing happens or changes. Recommended in case of a false positive.
        case falsePositive = 0
        /// Return this if the detected leak is valid. It will show an alert with a screenshot. You will no longer receive leak warnings from this object until it deinits (i.e. the leak resolves itself). Recommended for debug builds.
        case showAlert = 1
        /// The regular .showAlert shows a screenshot, but in some obscure cases this may cause issues. If you think this is the case try this option instead.
        case showAlertWithoutScreenshot = 2
        /// Return this if the detected leak is valid but do not want to show an alert. You may use the message string to print to console or log it somewhere. You will no longer receive leak warnings from this object until it deinits (i.e. the leak resolves itself). Recommended for release builds.
        case dontShowAlert = 3
    }

    /**
     ViewControllers that belongs to any of these Windows will not be checked for leaks. It contains 2 names by default.
     */
    @objc public static var ignoredWindowClassNames: [String] = [
        "UIRemoteKeyboardWindow",
        "UITextEffectsWindow",
    ]

    /**
     ViewControllers which class is any of these names will not be checked for leaks. It contains a few names by default.
     */
    @objc public static var ignoredViewControllerClassNames: [String] = [
        "UICompatibilityInputViewController",
        "_SFAppPasswordSavingViewController",
        "UIKeyboardHiddenViewController_Save",
        "_UIAlertControllerTextFieldViewController",
        "UISystemInputAssistantViewController",
        "UIPredictionViewController",
    ]

    /**
     Views which class is any of these names will not be checked for leaks. It contains a few names by default.
     */
    @objc public static var ignoredViewClassNames: [String] = [
        "PLTileContainerView",
        "CAMPreviewView",
        "_UIPointerInteractionAssistantEffectContainerView",
    ]

    @objc private static func toBackground() {
        lastBackgroundedDate = Date()
    }

    @objc private static func toForeground() {
        guard recheckAfterActive else { return }
        recheckAfterActive = false
        UIViewController.lvcdScheduleLeakScan()
    }

    /// Records text input focus and, once it moves on, rechecks a view whose leak warning was held back.
    fileprivate static func noteFirstResponder(_ responder: UIResponder) {
        let previous = lastTextInputView
        if let view = responder as? UIView, view is UITextField || view is UITextView {
            lastTextInputView = view
        }
        guard !deferredTextInputLeaks.allObjects.isEmpty, let previous else { return }
        if previous === responder {
            if (responder as? UIView)?.window != nil {
                deferredTextInputLeaks.remove(previous)
            }
            return
        }
        if let view = responder as? UIView, view.isDescendant(of: previous) {
            return
        }
        scheduleDeferredTextInputRecheck()
    }

    fileprivate static func scheduleDeferredTextInputRecheck() {
        guard !textInputRecheckScheduled else { return }
        textInputRecheckScheduled = true
        DispatchQueue.main.async {
            textInputRecheckScheduled = false
            for view in deferredTextInputLeaks.allObjects {
                if view.lvcdFinishDeferredTextInputLeak() {
                    deferredTextInputLeaks.remove(view)
                }
            }
        }
    }
}

public extension UIView {
    /**
     Same as removeFromSuperview() but it also checks if it or any of its subviews don't deinit after the view is removed from the view tree. In that case the LeakedViewControllerDetector warning callback will be triggered.

     Make sure you have set LeakedViewControllerDetector.onDetect(){}, preferably in AppDelegate's application(_:didFinishLaunchingWithOptions:), else it will act the same as regular removeFromSuperview() .

     Only use this method if the view is supposed to deinit shortly after it is removed from the view tree, or else it may trigger false warnings. In that case use regular removeFromSuperview() instead.

      */
    @objc func removeFromSuperviewDetectLeaks() {
        let superViewWasNil = superview == nil && window == nil // check if view was removed already
        removeFromSuperview()

        // only check when app is active for now
        // callback may be nil on purpose, e.g. for release builds, so just ignore then
        if
            LeakedViewControllerDetector.callback != nil, !superViewWasNil,
            UIApplication.shared.applicationState == .active
        {
            checkForLeakedSubViews()
        }
    }
}

private extension UIView {
    @objc func checkForLeakedSubViews() {
        let delay = LeakedViewControllerDetector.delay

        iterateTopSubviews { topSubview in
            let startTime = Date()
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak topSubview, weak self] in
                if
                    self == nil || self?.superview == nil,
                    self?.firstViewController == nil, // in case it switched VC
                    let leakedView = topSubview?.rootView,
                    leakedView == topSubview || !(leakedView is UIWindow), // prevents rare crash
                    leakedView.firstViewController == nil, // prevents false positives
                    objc_getAssociatedObject(leakedView, &LVCDDeallocator.key) == nil,
                    UIApplication.shared.applicationState == .active,
                    // theoretically not needed when also checking lastBackgroundedDate, but just in case
                    LeakedViewControllerDetector.lastBackgroundedDate < startTime,
                    !LeakedViewControllerDetector.ignoredViewClassNames.lvcdContainsClassName(type(of: leakedView).description())
                {
                    if leakedView.lvcdDeferTextInputLeakIfNeeded() {
                        return
                    }
                    leakedView.lvcdReportViewStillInMemory()
                }
            }
        }
    }

    /// UIKit retains the last text input until another responder takes over. Hold the warning instead of reporting that retain as a leak.
    func lvcdDeferTextInputLeakIfNeeded() -> Bool {
        guard let last = LeakedViewControllerDetector.lastTextInputView else { return false }
        guard self === last || last.isDescendant(of: self) || isDescendant(of: last) else { return false }
        LeakedViewControllerDetector.deferredTextInputLeaks.add(self)
        return true
    }

    /// Reports the view if it is still detached. Returns false when the app is inactive so the caller can try again later.
    func lvcdFinishDeferredTextInputLeak() -> Bool {
        if superview != nil || window != nil || firstViewController != nil {
            return true
        }
        guard UIApplication.shared.applicationState == .active else { return false }
        guard !LeakedViewControllerDetector.ignoredViewClassNames.lvcdContainsClassName(type(of: self).description()) else {
            return true
        }
        guard objc_getAssociatedObject(self, &LVCDDeallocator.key) == nil else { return true }
        lvcdReportViewStillInMemory()
        return true
    }

    func lvcdReportViewStillInMemory() {
        let errorTitle = "VIEW STILL IN MEMORY"
        var errorMessage = debugDescription.lvcdRemoveBundleAndModuleName()
        if let bundleName = Bundle.main.infoDictionary?["CFBundleName"] {
            errorMessage = errorMessage.replacingOccurrences(of: "\(bundleName).", with: "")
        }
        let action = LeakedViewControllerDetector.callback?(nil, self, "\(errorTitle) \(errorMessage)")
        var screenshot: UIImage?
        if action == .showAlert || action == .showAlertWithoutScreenshot {
            screenshot = action == .showAlert ? makeScreenshot() : nil
            UIViewController.lvcdShowWarningAlert(
                errorTitle: errorTitle,
                errorMessage: errorMessage,
                objectIdentifier: Int(bitPattern: ObjectIdentifier(self)),
                screenshot: screenshot
            )
        }

        if action != .falsePositive {
            let deallocator = LVCDDeallocator()
            deallocator.memoryLeakDetectionDate = Date().timeIntervalSince1970 - LeakedViewControllerDetector.delay
            deallocator.errorMessage = errorMessage
            deallocator.objectIdentifier = Int(bitPattern: ObjectIdentifier(self))
            deallocator.objectType = "VIEW"
            deallocator.subviews = subviews
            deallocator.weakView = self
            deallocator.screenshot = screenshot
            objc_setAssociatedObject(self, &LVCDDeallocator.key, deallocator, .OBJC_ASSOCIATION_RETAIN)
        }
    }

    func makeScreenshot() -> UIImage? {
        let fvc = firstViewController
        if let fvc, fvc.view == self {
            // UIImagePickerController is not available in tvOS so do OS check
            #if os(iOS)
            if fvc is UIImagePickerController {
                return nil // screenshotting UIIPC is not possible and can even lead to a permanent memory leak,
                // PHPicker works fine though
            }
            #endif
        }

        // create centered checkerboard background pattern image
        let squareSize: CGFloat = 20
        let offset = CGPoint(
            x: frame.width.truncatingRemainder(dividingBy: squareSize) * 0.5,
            y: frame.height.truncatingRemainder(dividingBy: squareSize) * 0.5
        )
        let checkerBoard = UIView(frame: .init(x: 0, y: 0, width: squareSize * 2, height: squareSize * 2))
        checkerBoard.backgroundColor = .init(white: 1 - 0.4 * 0.5, alpha: 1)
        for point in [
            CGPoint(x: 0 as CGFloat, y: 0 as CGFloat),
            CGPoint(x: -squareSize, y: squareSize),
            CGPoint(x: squareSize, y: squareSize),
            CGPoint(x: 0 as CGFloat, y: squareSize * 2),
        ] {
            let shapeLayer = CAShapeLayer()
            shapeLayer.path = UIBezierPath(rect: .init(
                x: point.x + offset.x,
                y: point.y - offset.y,
                width: squareSize,
                height: squareSize
            )).cgPath
            shapeLayer.fillColor = UIColor(white: 1 - 0.6 * 0.5, alpha: 1).cgColor
            checkerBoard.layer.addSublayer(shapeLayer)
        }

        let checkerBoardImage = UIGraphicsImageRenderer(size: checkerBoard.bounds.size).image { _ in
            checkerBoard.drawHierarchy(in: checkerBoard.bounds, afterScreenUpdates: true)
        }

        let wasAlpha = alpha
        let wasHidden = isHidden
        alpha = alpha < 0.1 ? 1.0 : alpha // useful for alerts
        isHidden = false
        var wasTARMICS = [ObjectIdentifier: Bool]()
        var cornerRadius: CGFloat = 0

        // stick to two levels for now, seems to work best without constraint warnings
        // level 3 is necessary for getting UIAlert radius
        iterateSubviews(maxLevel: 3) { subview, level in
            
            var isToolbar = false
            #if os(iOS)
            isToolbar = subview is UIToolbar
            #endif
            
            if !(subview is UINavigationBar ||
                 subview is UICollectionViewCell ||
                 subview is UITabBar ||
                 isToolbar ||
                 level > 2) {
                wasTARMICS[ObjectIdentifier(subview)] = subview.translatesAutoresizingMaskIntoConstraints
                subview.translatesAutoresizingMaskIntoConstraints = true
            }
            if cornerRadius == 0, subview.bounds == bounds, subview.layer.cornerRadius != 0 {
                cornerRadius = subview.layer.cornerRadius
            }
            return true
        }

        defer {
            // restore values just in case
            alpha = wasAlpha
            isHidden = wasHidden
            iterateSubviews { subview, level in
                
                var isToolbar = false
                #if os(iOS)
                isToolbar = subview is UIToolbar
                #endif
                
                if !(
                    subview is UINavigationBar ||
                    subview is UICollectionViewCell ||
                    subview is UITabBar ||
                    isToolbar ||
                    level > 2) {
                    subview.translatesAutoresizingMaskIntoConstraints = wasTARMICS[ObjectIdentifier(subview)] ?? subview
                        .translatesAutoresizingMaskIntoConstraints
                }
                return true
            }
        }

        let container = UIView(frame: .init(origin: .zero, size: frame.size))
        container.addSubview(self)
        objc_setAssociatedObject(
            container,
            &LVCDDeallocator.key,
            LVCDDeallocator(),
            .OBJC_ASSOCIATION_RETAIN
        ) // prevents triggering warnings itself

        let shapeLayer = CAShapeLayer()
        shapeLayer.path = UIBezierPath(rect: frame).cgPath
        shapeLayer.fillColor = UIColor(patternImage: checkerBoardImage).withAlphaComponent(0.5).cgColor
        container.layer.insertSublayer(shapeLayer, at: 0)

        // check for subviews sticking out its bounds, forget about the same for sublayers for now
        var unclippedFrame = frame
        iterateSubviews { subview, _ in
            if subview.isHidden || subview.alpha < 0.1 {
                return false
            }

            var alpha: CGFloat = 0
            subview.backgroundColor?.getRed(nil, green: nil, blue: nil, alpha: &alpha)

            if subview.frame.size.height * subview.frame.size.width != 0, alpha >= 0.1 {
                unclippedFrame = unclippedFrame.union(subview.convert(subview.bounds, to: container))
            }
            return !subview.clipsToBounds && !subview.layer.masksToBounds && !(subview is UIScrollView)
        }

        guard unclippedFrame.size.width > 0, unclippedFrame.size.height > 0 else { return nil }

        let container2 = UIView(frame: .init(origin: .zero, size: unclippedFrame.size))
        container2.backgroundColor = UIColor.white.withAlphaComponent(0.1)
        #if os(iOS)
        container2.backgroundColor = UIColor.systemBackground.withAlphaComponent(0.1)
        #endif
        container2.addSubview(container)
        container.frame = .init(
            x: 0 - unclippedFrame.minX,
            y: 0 - unclippedFrame.minY,
            width: unclippedFrame.width,
            height: unclippedFrame.height
        )
        container2.layer.cornerRadius = cornerRadius
        container2.layer.masksToBounds = container2.layer.cornerRadius > 0
        objc_setAssociatedObject(
            container2,
            &LVCDDeallocator.key,
            LVCDDeallocator(),
            .OBJC_ASSOCIATION_RETAIN
        ) // prevents triggering warnings itself

        var iosOnMac = false
        if #available(iOS 13, tvOS 13, *) {
            iosOnMac = ProcessInfo.processInfo.isMacCatalystApp
        }
        let maxWidth: CGFloat = 240 - (iosOnMac ? 12 : 0) // hard coded width for now
        let imageSize = container2.frame.width <= maxWidth
            ? container2.frame.size
            : CGSize(
                width: maxWidth,
                height: maxWidth * (container2.frame.height / container2.frame.width)
            )

        return UIGraphicsImageRenderer(size: imageSize).image { _ in
            container2.drawHierarchy(
                in: CGRect(x: 0, y: 0, width: imageSize.width, height: imageSize.height),
                afterScreenUpdates: true
            )
        }
    }

    func iterateTopSubviews(onViewFound: (UIView) -> Void) {
        var hasSubview = false

        if !(self is UINavigationBar && firstViewController is UINavigationController) {
            for subview in subviews {
                subview.iterateTopSubviews(onViewFound: onViewFound)
                hasSubview = true
            }
        }
        if !hasSubview {
            onViewFound(self)
        }
    }

    func iterateSubviews(maxLevel: UInt = UInt.max, level: UInt = 0, onSubview: (UIView, UInt) -> (Bool)) {
        if onSubview(self, level) {
            let level = level + 1
            if level <= maxLevel {
                for subview in subviews {
                    subview.iterateSubviews(maxLevel: maxLevel, level: level, onSubview: onSubview)
                }
            }
        }
    }

    var rootView: UIView {
        superview?.rootView ?? self
    }

    var firstViewController: UIViewController? {
        sequence(first: self, next: { $0.next }).first(where: { $0 is UIViewController }) as? UIViewController
    }
}

private extension UIViewController {
    static let lvcdTrackedViewControllers = NSHashTable<UIViewController>.weakObjects()
    static var lvcdLeakScanScheduled = false
    static let lvcdCheckForSplitViewVCMemoryLeakNotification = Notification.Name("lvcdCheckForSplitViewVCMemoryLeak")

    /// One pass per turn over tracked controllers that are already off-window. Controllers still in a window are not the missed-leak case.
    static func lvcdScheduleLeakScan() {
        guard !lvcdLeakScanScheduled else { return }
        lvcdLeakScanScheduled = true
        DispatchQueue.main.async {
            lvcdLeakScanScheduled = false
            for controller in lvcdTrackedViewControllers.allObjects where controller.view?.window == nil {
                controller.lvcdCheckForMemoryLeak()
            }
        }
    }

    static func lvcdSwizzleLifecycleMethods() {
        lvcdActuallySwizzleLifecycleMethods // this makes sure it can only swizzle once
    }

    /// True when `cls` implements `selector` itself. Inherited methods are ignored.
    private static func lvcdImplements(_ cls: AnyClass, _ selector: Selector) -> Bool {
        var count: UInt32 = 0
        guard let methods = class_copyMethodList(cls, &count) else { return false }
        defer { free(methods) }
        for index in 0..<Int(count) {
            if method_getName(methods[index]) == selector {
                return true
            }
        }
        return false
    }

    private static let lvcdActuallySwizzleLifecycleMethods: Void = {
        let originalVdlMethod = class_getInstanceMethod(UIViewController.self, #selector(viewDidLoad))
        let swizzledVdlMethod = class_getInstanceMethod(UIViewController.self, #selector(lvcdViewDidLoad))
        method_exchangeImplementations(originalVdlMethod!, swizzledVdlMethod!)

//        let originalVwaMethod = class_getInstanceMethod(UIViewController.self, #selector(viewWillAppear(_:)))
//        let swizzledVwaMethod = class_getInstanceMethod(UIViewController.self, #selector(lvcdViewWillAppear(_:)))
//        method_exchangeImplementations(originalVwaMethod!, swizzledVwaMethod!)
//
//        let originalViaMethod = class_getInstanceMethod(UIViewController.self, #selector(viewIsAppearing(_:)))
//        let swizzledViaMethod = class_getInstanceMethod(UIViewController.self, #selector(lvcdViewIsAppearing(_:)))
//        method_exchangeImplementations(originalViaMethod!, swizzledViaMethod!)
//
//        let originalVdaMethod = class_getInstanceMethod(UIViewController.self, #selector(viewDidAppear(_:)))
//        let swizzledVdaMethod = class_getInstanceMethod(UIViewController.self, #selector(lvcdViewDidAppear(_:)))
//        method_exchangeImplementations(originalVdaMethod!, swizzledVdaMethod!)
        
        let originalVwdMethod = class_getInstanceMethod(UIViewController.self, #selector(viewWillDisappear(_:)))
        let swizzledVwdMethod = class_getInstanceMethod(UIViewController.self, #selector(lvcdViewWillDisappear(_:)))
        method_exchangeImplementations(originalVwdMethod!, swizzledVwdMethod!)
        
        let originalVddMethod = class_getInstanceMethod(UIViewController.self, #selector(viewDidDisappear(_:)))
        let swizzledVddMethod = class_getInstanceMethod(UIViewController.self, #selector(lvcdViewDidDisappear(_:)))
        method_exchangeImplementations(originalVddMethod!, swizzledVddMethod!)

        let originalRfpMethod = class_getInstanceMethod(UIViewController.self, #selector(removeFromParent))
        let swizzledRfpMethod = class_getInstanceMethod(UIViewController.self, #selector(lvcdRemoveFromParent))
        method_exchangeImplementations(originalRfpMethod!, swizzledRfpMethod!)

        let showDetail = #selector(UIViewController.showDetailViewController(_:sender:))
        let swizzledShowDetail = #selector(UIViewController.lvcdShowDetailViewController(_:sender:))
        if let source = class_getInstanceMethod(UIViewController.self, swizzledShowDetail) {
            let target: AnyClass = lvcdImplements(UISplitViewController.self, showDetail)
                ? UISplitViewController.self
                : UIViewController.self
            if let original = class_getInstanceMethod(target, showDetail) {
                if target == UISplitViewController.self {
                    // Keep both methods on UISplitViewController. Exchanging with the UIViewController method would swap the two classes' implementations.
                    if class_addMethod(
                        target,
                        swizzledShowDetail,
                        method_getImplementation(source),
                        method_getTypeEncoding(source)
                    ),
                       let added = class_getInstanceMethod(target, swizzledShowDetail) {
                        method_exchangeImplementations(original, added)
                    }
                } else {
                    method_exchangeImplementations(original, source)
                }
            }
        }

        let originalSvMethod = class_getInstanceMethod(UIViewController.self, #selector(setter: view))
        let swizzledSvMethod = class_getInstanceMethod(UIViewController.self, #selector(lvcdSetView(_:)))
        method_exchangeImplementations(originalSvMethod!, swizzledSvMethod!)

        lvcdSwizzleViewDealloc()
        lvcdSwizzleBecomeFirstResponder()
    }()

    /// Invalidates the layer observer before UIView releases its layer. The view reference stays inside `lvcdPrepareViewForDealloc` so ARC releases it before the original dealloc runs.
    private static func lvcdPrepareViewForDealloc(_ rawView: UnsafeRawPointer) {
        let view = Unmanaged<UIView>.fromOpaque(rawView).takeUnretainedValue()
        (objc_getAssociatedObject(view, &LVCDDeallocator.key) as? LVCDDeallocator)?.invalidateSubviewObserver()
    }

    private static func lvcdSwizzleViewDealloc() {
        let selector = NSSelectorFromString("dealloc")
        guard let method = class_getInstanceMethod(UIView.self, selector) else { return }
        typealias DeallocIMP = @convention(c) (UnsafeRawPointer, Selector) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: DeallocIMP.self)
        let block: @convention(block) (UnsafeRawPointer) -> Void = { rawView in
            lvcdPrepareViewForDealloc(rawView)
            original(rawView, selector)
        }
        method_setImplementation(method, imp_implementationWithBlock(block as AnyObject))
    }

    private static func lvcdSwizzleBecomeFirstResponder() {
        let selector = #selector(UIResponder.becomeFirstResponder)
        var classes: [AnyClass] = [UIResponder.self, UIView.self, UITextField.self, UITextView.self]
        #if os(iOS)
        classes.append(UISearchTextField.self)
        #endif
        for cls in classes {
            lvcdInstallBecomeFirstResponderHook(on: cls, selector: selector)
        }
    }

    private static func lvcdInstallBecomeFirstResponderHook(on cls: AnyClass, selector: Selector) {
        guard cls == UIResponder.self || lvcdImplements(cls, selector),
              let method = class_getInstanceMethod(cls, selector) else { return }
        typealias BecomeIMP = @convention(c) (UIResponder, Selector) -> Bool
        let original = unsafeBitCast(method_getImplementation(method), to: BecomeIMP.self)
        let block: @convention(block) (UIResponder) -> Bool = { responder in
            let became = original(responder, selector)
            if became {
                MainActor.assumeIsolated {
                    LeakedViewControllerDetector.noteFirstResponder(responder)
                }
            }
            return became
        }
        method_setImplementation(method, imp_implementationWithBlock(block as AnyObject))
    }

    func lvcdShouldIgnore() -> Bool {
        self is LVCDViewController
        ||
        self is LVCDAlertController
        ||
        LeakedViewControllerDetector.ignoredViewControllerClassNames.lvcdContainsClassName(type(of: self).description())
        ||
        (isViewLoaded && view?.window != nil && LeakedViewControllerDetector.ignoredWindowClassNames
            .lvcdContainsClassName(type(of: view.window!).description())
        )
        || objc_getAssociatedObject(self, &LVCDSplitViewAssociatedObject.key) != nil
    }

    @objc private func lvcdSetView(_ newView: UIView?) {
        if isViewLoaded, let deallocator = objc_getAssociatedObject(self, &LVCDDeallocator.key) as? LVCDDeallocator {
            deallocator.strongView?.checkForLeakedSubViews()
            deallocator.strongView = newView
        }
        lvcdSetView(newView)
    }
    
    func setAssociatedObject(warn: Bool = true) {
        if !lvcdShouldIgnore() {
            if objc_getAssociatedObject(self, &LVCDDeallocator.key) == nil {
                objc_setAssociatedObject(
                    self,
                    &LVCDDeallocator.key,
                    LVCDDeallocator(view),
                    .OBJC_ASSOCIATION_RETAIN
                )
                addCheckForMemoryLeakObserver(skipIgnoreCheck: true)
//                if warn {
//                    print("super.viewDidLoad() not called? \(self)")
//                }
            }
        }
    }

    func addCheckForMemoryLeakObserver(skipIgnoreCheck: Bool = false) {
        if skipIgnoreCheck || !lvcdShouldIgnore() {
            Self.lvcdTrackedViewControllers.add(self)
        } else {
            Self.lvcdTrackedViewControllers.remove(self)
        }
    }

    @objc private func lvcdViewDidLoad() {
        lvcdViewDidLoad() // run original implementation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.setAssociatedObject(warn: false)
        }
    }
    
//    @objc private func lvcdViewWillAppear(_ animated: Bool) {
//        lvcdViewWillAppear(animated) // run original implementation
//        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
//            self?.setAssociatedObject()
//        }
//    }
//
//    @objc private func lvcdViewIsAppearing(_ animated: Bool) {
//        lvcdViewIsAppearing(animated) // run original implementation
//        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
//            self?.setAssociatedObject()
//        }
//    }
//
//    @objc private func lvcdViewDidAppear(_ animated: Bool) {
//        lvcdViewDidAppear(animated) // run original implementation
//        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
//            self?.setAssociatedObject()
//        }
//    }
    
    @objc private func lvcdViewWillDisappear(_ animated: Bool) {
        lvcdViewWillDisappear(animated) // run original implementation
//        DispatchQueue.main.async() { [weak self] in
            self.setAssociatedObject()
//        }
    }
    
    @objc private func lvcdViewDidDisappear(_ animated: Bool) {
        lvcdViewDidDisappear(animated) // run original implementation
//        DispatchQueue.main.async() { [weak self] in
            self.setAssociatedObject()
//        }
        // ignore parent VCs because one of their children will trigger viewDidDisappear() too
        if
            (self as? UINavigationController)?.viewControllers.isEmpty ?? true,
            (self as? UITabBarController)?.viewControllers?.isEmpty ?? true,
            (self as? UIPageViewController)?.viewControllers?.isEmpty ?? true,
            !lvcdShouldIgnore()
        {
            Self.lvcdScheduleLeakScan()
        }
    }

    @objc private func lvcdRemoveFromParent() {
        lvcdRemoveFromParent() // run original implementation
        if !lvcdShouldIgnore(), view?.window != nil {
            Self.lvcdScheduleLeakScan()
        }
    }

    @objc private func lvcdShowDetailViewController(_ vc: UIViewController, sender: Any?) {
        NotificationCenter.lvcd.post(name: Self.lvcdCheckForSplitViewVCMemoryLeakNotification, object: self)
        Self.lvcdScheduleLeakScan()

        if objc_getAssociatedObject(vc, &LVCDSplitViewAssociatedObject.key) == nil {
            let mldAssociatedObject = LVCDSplitViewAssociatedObject()
            mldAssociatedObject.splitViewController = self as? UISplitViewController
            mldAssociatedObject.viewController = vc
            objc_setAssociatedObject(
                vc,
                &LVCDSplitViewAssociatedObject.key,
                mldAssociatedObject,
                .OBJC_ASSOCIATION_RETAIN
            )
        }
        lvcdShowDetailViewController(vc, sender: sender) // run original implementation
    }

    var lvcdRootParentViewController: UIViewController {
        parent?.lvcdRootParentViewController ?? self
    }

    private func lvcdCheckForMemoryLeak(restarted: Bool = false) {
        
        let rootParentVC = lvcdRootParentViewController
        
        guard UIApplication.shared.applicationState == .active,
              view == nil || view?.window == nil,
              !lvcdShouldIgnore(),
              rootParentVC.presentedViewController == nil,
              !isViewLoaded || rootParentVC.view.window == nil,
              let deallocator = objc_getAssociatedObject(self, &LVCDDeallocator.key) as? LVCDDeallocator,
              deallocator.objectIdentifier == 0,
              !deallocator.pending else { return }
    
        deallocator.pending = true
    
        if let svc = self as? UISplitViewController {
            NotificationCenter.lvcd.post(name: Self.lvcdCheckForSplitViewVCMemoryLeakNotification, object: svc)
        }

        let startTime = Date()
        let delay = LeakedViewControllerDetector.delay
    
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak deallocator] in
            // if self is nil it deinitted, so no memory leak
            guard let self, let deallocator else { return }
            
            deallocator.pending = false

            // if backgrounded now or during the delay ignore for now
            if UIApplication.shared.applicationState != .active || LeakedViewControllerDetector.lastBackgroundedDate > startTime {
                if UIApplication.shared.applicationState == .active {
                    // Already active again, so the foreground notification may have passed while this check was still pending.
                    lvcdCheckForMemoryLeak()
                } else {
                    LeakedViewControllerDetector.recheckAfterActive = true
                }
                return
            }

            // if somehow this asyncAfter code is executed way too late restart just in case
            if !restarted, abs(startTime.timeIntervalSinceNow) > (delay + 0.5) {
                lvcdCheckForMemoryLeak(restarted: true)
                return
            }
            
            // these conditions constitute a 'limbo' ViewController, i.e. a memory leak:
            if
                !isViewLoaded || view?.window == nil,
                parent == nil,
                presentedViewController == nil,
                view == nil || view.superview == nil || (type(of: view.rootView).description() == "UILayoutContainerView" && view.rootView.viewController == nil)
            {
                var errorTitle = "VIEWCONTROLLER STILL IN MEMORY"
                var errorMessage = debugDescription.lvcdRemoveBundleAndModuleName()
                
                // add children's names to the message in case of NavVC or TabVC for easier identification
                if let nvc = self as? UINavigationController {
                    errorTitle = "NAVIGATIONCONTROLLER STILL IN MEMORY"
                    var count = 1
                    nvc.viewControllers.forEach({
                        errorMessage = "\(errorMessage)\n📄 \($0.debugDescription.lvcdRemoveBundleAndModuleName())"
                        count += 1
                    })
                }
                if let tbvc = self as? UITabBarController, let vcs = tbvc.viewControllers {
                    errorTitle = "TABBARCONTROLLER STILL IN MEMORY"
                    var count = 1
                    vcs.forEach({
                        errorMessage = "\(errorMessage)\n📄 \($0.debugDescription.lvcdRemoveBundleAndModuleName())"
                        count += 1
                    })
                }
                // add alert title/message to the message for easier identification
                if let alertVC = self as? UIAlertController {
                    errorTitle = "ALERTCONTROLLER STILL IN MEMORY"
                    
                    var actions = alertVC.actions.isEmpty ? "-" : ""
                    for action in alertVC.actions {
                        actions = "\(actions) \"\(action.title ?? "-")\","
                    }
                    
                    let title = (alertVC.title ?? "").isEmpty ? "" : alertVC.title!
                    let message = (alertVC.message ?? "").isEmpty ? "" : alertVC.message!
                    errorMessage = "\(errorMessage)\ntitle: \"\(title)\"\nmessage: \"\(message)\"\nactions: \(actions);"
                    
                    if !(alertVC.textFields ?? []).isEmpty {
                        var tfs = ""
                        for tf in alertVC.textFields ?? [] {
                            tfs = "\(tfs) \"\(tf.placeholder ?? "_")\","
                        }
                        errorMessage += "\ntextfields: \(tfs);"
                    }
                    
                    errorMessage = errorMessage.replacingOccurrences(of: ",;", with: "")
                }
                let action = LeakedViewControllerDetector.callback?(self, nil, "\(errorTitle) \(errorMessage)")
                var screenshot: UIImage?
                if action == .showAlert || action == .showAlertWithoutScreenshot {
                    screenshot = action == .showAlert ? view?.rootView.makeScreenshot() : nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        Self.lvcdShowWarningAlert(
                            errorTitle: errorTitle,
                            errorMessage: errorMessage,
                            objectIdentifier: Int(bitPattern: ObjectIdentifier(self)),
                            screenshot: screenshot
                        )
                    }
                }
                if action != .falsePositive {
                    // once warned don't warn again
                    Self.lvcdTrackedViewControllers.remove(self)
                    
                    deallocator.memoryLeakDetectionDate = Date().timeIntervalSince1970 - delay
                    deallocator.errorMessage = errorMessage
                    deallocator.objectIdentifier = Int(bitPattern: ObjectIdentifier(self))
                    deallocator.objectType = "VIEWCONTROLLER"
                    if self is UINavigationController {
                        deallocator.objectType = "NAVIGATIONCONTROLLER"
                    }
                    if self is UITabBarController {
                        deallocator.objectType =  "TABBARCONTROLLER"
                    }
                    if self is UIAlertController {
                        deallocator.objectType = "ALERTCONTROLLER"
                    }
                    deallocator.screenshot = screenshot
                }
            }
        }

    }

    // Call this if VC deinits, if memory leak was detected earlier it apparently resolved itself, so notify this:
    @MainActor
    class func lvcdMemoryLeakResolved(
        memoryLeakDetectionDate: TimeInterval,
        errorMessage: String,
        objectIdentifier: Int,
        objectType: String,
        screenshot: UIImage?
    ) {
        let interval = Date().timeIntervalSince1970 - memoryLeakDetectionDate

        let errorTitle = "LEAKED \(objectType) DEINITED"
        let errorMessage = String(format: "\(errorMessage)\n\nDeinited after %.3fs.", interval)
        let action = LeakedViewControllerDetector.callback?(nil, nil, "\(errorTitle) \(errorMessage)")
               
        if action == .showAlert || action == .showAlertWithoutScreenshot {
            Self.lvcdShowWarningAlert(
                errorTitle: errorTitle,
                errorMessage: errorMessage,
                resolved: true,
                objectIdentifier: objectIdentifier,
                screenshot: action == .showAlert ? screenshot : nil
            )
        }
        
//        if objectType.contains("CONTROLLER") {
//            // Check again to make sure there are no leaked children.
//            Self.lvcdScheduleLeakScan()
//        }
    }

    @MainActor
    static var lvcdAlertQueue = [LVCDAlertController]()

    @MainActor
    class func lvcdShowWarningAlert(
        errorTitle: String?,
        errorMessage: String?,
        resolved: Bool = false,
        objectIdentifier: Int,
        screenshot: UIImage? = nil
    ) {
        let alert = LVCDAlertController(
            title: errorTitle,
            message: errorMessage,
            preferredStyle: UIAlertController.Style.alert
        )
        alert.preferredWindowColor = resolved
            ? UIColor.systemTeal.withAlphaComponent(0.30)
            : UIColor.systemPink.withAlphaComponent(0.25)
        alert.view.tag = objectIdentifier
        alert.addAction(UIAlertAction(title: "OK", style: UIAlertAction.Style.cancel) { [weak alert] _ in
            alert?.lvcdFinishDismissal()
        })
        alert.preferredAction = alert.actions.first!

        if let screenshot {
//            var iosOnMac = false
//            if #available(iOS 13, tvOS 13, *) {
//                iosOnMac = ProcessInfo.processInfo.isMacCatalystApp
//            }
//            let maxWidth: CGFloat = 240-(iosOnMac ? 12 : 0) //alert content width hard coded for now
            
            let imgAction = UIAlertAction(title: "", style: .default, handler: nil)
            imgAction.isEnabled = false
            let setImage = NSSelectorFromString("setImage:")
            if imgAction.responds(to: setImage) {
                imgAction.setValue(screenshot.withRenderingMode(.alwaysOriginal), forKey: "image")
                alert.addAction(imgAction)
            }
        }
        lvcdShowWarningAlert(alert)
    }

    @MainActor
    class func lvcdShowWarningAlert(_ alert: LVCDAlertController?) {
        guard let alert else { return }
        if let warningWindow = LeakedViewControllerDetector.warningWindow {
            if
                let tagAlertController = UIApplication.lvcdFindViewControllerWithTag(
                    controller: warningWindow.rootViewController,
                    tag: alert.view.tag
                ) as? LVCDAlertController, !tagAlertController.isBeingDismissed
            {
                tagAlertController.title = alert.title
                tagAlertController.message = alert.message
                tagAlertController.view.transform = .init(scaleX: 0.9, y: 1.125)
                tagAlertController.preferredWindowColor = alert.preferredWindowColor
//                tagAlertController.view.alpha = 0.0
                UIView.animate(withDuration: 0.15, delay: 0, options: .curveEaseOut) {
                    tagAlertController.view.transform = .init(scaleX: 1.0, y: 1.0)
//                    tagAlertController.view.alpha = 1.0
                }
                tagAlertController.scrollToBottom()
            } else if
                let topViewController = UIApplication
                    .lvcdTopViewController(controller: warningWindow.rootViewController)
            {
                if topViewController.isBeingPresented || topViewController.isBeingDismissed {
                    lvcdAlertQueue.insert(alert, at: 0)
                } else {
                    topViewController.present(alert, animated: lvcdAlertQueue.count < 2) {
                        lvcdShowWarningAlert(lvcdAlertQueue.popLast())
                    }
                }
            } else {
                assertionFailure("No ViewController found to present warning alert dialog on.")
            }
        } else {
            if #available(iOS 13, tvOS 13, *) {
                if
                    let windowScene = UIApplication.lvcdTopViewController()?.view?.window?.windowScene ?? UIApplication
                        .shared.lvcdFirstActiveWindowScene
                {
                    LeakedViewControllerDetector.warningWindow = UIWindow(windowScene: windowScene)
                } else {
                    assertionFailure("No WindowScene found to present warning alert dialog on.")
                }
            } else {
                LeakedViewControllerDetector.warningWindow = UIWindow(frame: UIScreen.main.bounds)
            }

            if let warningWindow = LeakedViewControllerDetector.warningWindow {
                warningWindow.rootViewController = LVCDViewController()
                #if os(tvOS)
                // The alert window must be key or the remote cannot focus the OK button.
                warningWindow.windowLevel = .alert
                warningWindow.makeKeyAndVisible()
                #else
                let otherWindows = warningWindow.windowScene?.windows.filter { $0 !== warningWindow } ?? []
                // A visible keyboard shrinks the alert and shifts it up. Resign first responder instead of taking key.
                otherWindows.forEach { $0.endEditing(true) }
                let previousKeyWindow = otherWindows.first { $0.isKeyWindow }
                let topLevel = otherWindows.map(\.windowLevel).max()?.rawValue ?? UIWindow.Level.alert.rawValue
                warningWindow.windowLevel = UIWindow.Level(rawValue: max(topLevel, UIWindow.Level.alert.rawValue) + 1)
                warningWindow.isHidden = false
                if warningWindow.isKeyWindow {
                    previousKeyWindow?.makeKey()
                }
                #endif
                warningWindow.backgroundColor = .clear
                UIView.animate(withDuration: 0.25) {
                    warningWindow.backgroundColor = UIColor.systemPink.withAlphaComponent(0.25)
                }
                warningWindow.rootViewController?.present(alert, animated: true) {
                    lvcdShowWarningAlert(lvcdAlertQueue.popLast())
                }
            }
        }
    }

    class LVCDViewController: UIViewController {
        // gets listed in lvcdShouldIgnore() to prevent trigering warnings itself
    }

    class LVCDAlertController: UIAlertController {
        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            if LeakedViewControllerDetector.warningWindow?.rootViewController == presentingViewController {
                UIView.animate(withDuration: 0.25, delay: 0) {
                    LeakedViewControllerDetector.warningWindow?.alpha = 0.0
                }
            } else {
                updateWindowColor(disappearing: true)
            }
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            // failsafe in case somehow window doesn't go away you can at least see it
            DispatchQueue.main.async {
                LeakedViewControllerDetector.warningWindow?.alpha = 1.0
                // A dismiss has no present-completion to drain the queue. By this turn isBeingDismissed is false.
                Self.lvcdShowWarningAlert(Self.lvcdAlertQueue.popLast())
            }
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            updateWindowColor()
            view.superview?.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(alertBackgroundTapped)))
            
            if actions.count > 1 { // screenshot present
                var backgroundFound = false
                self.view.iterateSubviews() { view, level  in
                    // Try to get rid of ugly circle background, no big deal if this fails
                    if !backgroundFound && type(of: view).description() == "_UIAlertControllerFilledBackgroundView" {
                        view.alpha = 0
                        backgroundFound = true
                    }
                    if let imageView = view as? UIImageView, let superview = view.superview {
                        imageView.layer.shadowColor = UIColor.black.cgColor
                        imageView.layer.shadowOpacity = 0.15
                        imageView.layer.shadowOffset = .init(width: 0, height: 0.5)
                        imageView.layer.shadowRadius = 2
                        view.frame = .init(x: (superview.frame.width - view.frame.width) * 0.5, y: 6, width: view.frame.width, height: view.frame.height)
                    }
                    return true
                }
                scrollToBottom()
            }
        }
        
        // when a long screenshot is shown scroll down the make sure OK button stays visible
        func scrollToBottom() {
            self.view.iterateSubviews() { view, level  in
                if let scrollView = view as? UIScrollView {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.0) {
                        scrollView.setContentOffset(.zero, animated: false)
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        let bottomOffset = CGPoint(x: 0, y: scrollView.contentSize.height - scrollView.bounds.height + scrollView.contentInset.bottom + 00)
                        scrollView.setContentOffset(bottomOffset, animated: true)
                        scrollView.flashScrollIndicators()
                    }
                }
                return true
            }
        }
        
        func lvcdFinishDismissal() {
            if LeakedViewControllerDetector.warningWindow?.rootViewController?.presentedViewController == nil {
                LeakedViewControllerDetector.warningWindow = nil
            }
            if title?.contains("CONTROLLER DEINITED") ?? false {
                // Check again to make sure there are no leaked children.
                UIViewController.lvcdScheduleLeakScan()
            }
        }

        @objc func alertBackgroundTapped() {
            guard !isBeingDismissed, actions.first?.isEnabled == true else { return }
            presentingViewController?.dismiss(animated: true) {
                self.lvcdFinishDismissal()
            }
        }

        var preferredWindowColor: UIColor = .clear { didSet {
            updateWindowColor()
        }}

        func updateWindowColor(disappearing: Bool = false) {
            if
                let ww = LeakedViewControllerDetector.warningWindow,
                let topAlertController = UIApplication
                    .lvcdTopViewController(controller: ww.rootViewController) as? LVCDAlertController
            {
                var alertController = topAlertController
                if
                    disappearing,
                    let presentingVC = topAlertController.presentingViewController as? LVCDAlertController
                {
                    alertController = presentingVC
                }
                if ww.backgroundColor != alertController.preferredWindowColor {
                    UIView.animate(withDuration: 0.15) {
                        ww.backgroundColor = alertController.preferredWindowColor
                    }
                }
            }
        }
    }

    @MainActor
    class LVCDSplitViewAssociatedObject {
        nonisolated(unsafe) static var key = malloc(1)!

        weak var splitViewController: UISplitViewController?
        weak var viewController: UIViewController? { didSet {
            NotificationCenter.lvcd.addObserver(
                self,
                selector: #selector(checkIfBelongsToSplitViewController(_:)),
                name: UIViewController.lvcdCheckForSplitViewVCMemoryLeakNotification,
                object: nil
            )
        }}

        @objc func checkIfBelongsToSplitViewController(_ notification: Notification) {
            if
                notification.object as? UISplitViewController == splitViewController,
                let viewController
            {
                objc_setAssociatedObject(
                    viewController,
                    &LVCDSplitViewAssociatedObject.key,
                    nil,
                    .OBJC_ASSOCIATION_RETAIN
                )
                if objc_getAssociatedObject(viewController, &LVCDDeallocator.key) == nil {
                    objc_setAssociatedObject(
                        viewController,
                        &LVCDDeallocator.key,
                        LVCDDeallocator(viewController.view),
                        .OBJC_ASSOCIATION_RETAIN
                    )
                }
                viewController.addCheckForMemoryLeakObserver()
                DispatchQueue.main.asyncAfter(deadline: .now() + LeakedViewControllerDetector.delay) { [
                    weak splitViewController,
                    weak viewController
                ] in
                    if splitViewController == nil {
                        viewController?.lvcdCheckForMemoryLeak()
                    }
                }
            }
        }
    }
}

private extension NotificationCenter {
    static let lvcd = NotificationCenter()
}

@MainActor
private class LVCDDeallocator {
    nonisolated(unsafe) static var key = malloc(1)!

    var memoryLeakDetectionDate: TimeInterval = 0.0
    var errorMessage = ""
    var objectIdentifier = 0
    var objectType = ""
    var screenshot: UIImage?
    var pending = false // lvcdScheduleLeakScan can reach the same controller more than once; this prevents a second delay from starting

    // used by ViewController
    var strongView: UIView?

    // used by View
    var subviews: [UIView]?
    nonisolated(unsafe) var subviewObserver: NSKeyValueObservation?
    weak var weakView: UIView? { didSet {
        subviewObserver?.invalidate()
        subviewObserver = weakView?.layer.observe(\.sublayers, options: [.old, .new]) { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in
                if let view = self?.weakView {
                    self?.subviews = view.subviews
                }
            }
        }
        // using observer allows to keep track of subviews during leak without themselves leaking
        // if leaked view clears it can then check its current subviews for leaks
    }}

    nonisolated func invalidateSubviewObserver() {
        subviewObserver?.invalidate()
        subviewObserver = nil
    }

    init(_ view: UIView? = nil) {
        strongView = view
    }

    deinit {
        let strongView = self.strongView
        let subviews = self.subviews
        let objectIdentifier = self.objectIdentifier
        let memoryLeakDetectionDate = self.memoryLeakDetectionDate
        let errorMessage = self.errorMessage
        let objectType = self.objectType
        let screenshot = self.screenshot

        if strongView != nil || !(subviews ?? []).isEmpty || objectIdentifier != 0 {
            DispatchQueue.main.async {
                // ViewController
                strongView?.checkForLeakedSubViews()

                // View
                for subview in subviews ?? [] {
                    subview.checkForLeakedSubViews()
                }

                if objectIdentifier != 0 {
                    UIViewController.lvcdMemoryLeakResolved(
                        memoryLeakDetectionDate: memoryLeakDetectionDate,
                        errorMessage: errorMessage,
                        objectIdentifier: objectIdentifier,
                        objectType: objectType,
                        screenshot: screenshot
                    )
                }
            }
        }

        invalidateSubviewObserver()
    }
}

private extension UIResponder {
    var viewController: UIViewController? {
        next as? UIViewController ?? next?.viewController
    }
}

private extension UIApplication {
    /// get a window, preferably once that is in foreground (active) in case you have multiple windows on iPad
    var lvcdActiveMainKeyWindow: UIWindow? {
        if #available(iOS 13, tvOS 13, *) {
            let activeScenes = connectedScenes.filter { $0.activationState == UIScene.ActivationState.foregroundActive }
            return (!activeScenes.isEmpty ? activeScenes : connectedScenes)
                .flatMap { ($0 as? UIWindowScene)?.windows ?? [] }
                .first { $0.isKeyWindow }
        } else {
            return keyWindow
        }
    }

    class func lvcdTopViewController(controller: UIViewController? = UIApplication.shared.lvcdActiveMainKeyWindow?
        .rootViewController
    )
        -> UIViewController?
    {
        controller?.presentedViewController != nil
            ? lvcdTopViewController(controller: controller!.presentedViewController!)
            : controller
    }

    class func lvcdFindViewControllerWithTag(
        controller: UIViewController? = UIApplication.shared.lvcdActiveMainKeyWindow?.rootViewController,
        tag: Int
    )
        -> UIViewController?
    {
        controller == nil
            ? nil
            : (controller!.view.tag == tag
                ? controller!
                : lvcdFindViewControllerWithTag(
                    controller: controller!.presentedViewController,
                    tag: tag
                )
            )
    }

    @available(iOS 13.0, tvOS 13, *)
    var lvcdFirstActiveWindowScene: UIWindowScene? {
        let activeScenes = UIApplication.shared.connectedScenes
            .filter { $0.activationState == UIScene.ActivationState.foregroundActive && $0 is UIWindowScene }
        return (!activeScenes.isEmpty ? activeScenes : UIApplication.shared.connectedScenes)
            .first(where: { $0 is UIWindowScene }) as? UIWindowScene
    }
}

private extension Array where Element == String {
    /// Matches an ObjC class name exactly, or a Swift class name after its module prefix.
    func lvcdContainsClassName(_ className: String) -> Bool {
        contains { $0 == className || className.hasSuffix(".\($0)") }
    }
}

private extension String {
    private mutating func lvcdRegReplace(pattern: String, replaceWith: String = "") {
        do {
            let regex = try NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .anchorsMatchLines])
            let range = NSRange(startIndex..., in: self)
            self = regex.stringByReplacingMatches(in: self, options: [], range: range, withTemplate: replaceWith)
        } catch { return }
    }

    private nonisolated(unsafe) static var lvcdBundleName: String?
    private nonisolated(unsafe) static var lvcdModuleName: String?

    func lvcdRemoveBundleAndModuleName() -> String {
        Self.lvcdBundleName = Self.lvcdBundleName ?? Bundle.main.infoDictionary?["CFBundleName"] as? String
        if Self.lvcdBundleName != nil, Self.lvcdModuleName == nil {
            Self.lvcdModuleName = Self.lvcdBundleName
            Self.lvcdModuleName?.lvcdRegReplace(pattern: "[^A-Za-z0-9]", replaceWith: "_")
        }
        if Self.lvcdBundleName != nil, Self.lvcdModuleName != nil {
            return replacingOccurrences(of: "\(Self.lvcdBundleName!).", with: "")
                .replacingOccurrences(of: "\(Self.lvcdModuleName!).", with: "")
        }
        return self
    }
}

#endif
