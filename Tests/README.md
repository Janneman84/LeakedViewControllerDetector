# LeakedViewControllerDetector Test Suite

XCTest suite for the LeakedViewControllerDetector library. The package is iOS-only, so run the tests from Xcode with an iOS simulator selected (`Cmd+U`), or with `xcodebuild test` against a simulator destination.

Some tests assert leak detection: a removed view that is still retained, an ignored Swift class name, and a repeated `onDetect` call. The other tests exercise UIKit setup used by the detector and do not assert that a leak was reported.

## Test Structure

### Test Files

| File | Purpose | Test Count |
|------|---------|------------|
| `LeakedViewControllerDetectorTests.swift` | Core functionality and configuration | ~15 tests |
| `ViewLeakTests.swift` | View-specific leak detection scenarios | ~12 tests |
| `ViewControllerLeakTests.swift` | View controller leak detection scenarios | ~15 tests |
| `EdgeCaseTests.swift` | Edge cases, performance, and stress tests | ~15 tests |

### Test Categories

#### 🔧 Configuration Tests
- Callback setup and invocation
- Detection delay configuration
- Ignored class verification
- Return value handling

#### 📱 View Controller Tests
- Modal presentation/dismissal
- Navigation controller operations
- Tab bar controller switching
- Page view controller transitions
- Split view controller scenarios
- Container view controllers
- Memory warnings
- Notification observers
- Timer management

#### 🎨 View Tests
- Nested view hierarchies
- Auto Layout constraints
- UIScrollView content
- UIStackView arranged subviews
- Collection/Table view cells
- Animation handling
- Gesture recognizers
- Custom layers

#### ⚡ Performance & Edge Cases
- Rapid creation/destruction
- Memory pressure conditions
- Concurrent operations
- Large hierarchies
- Timing edge cases
- Application state transitions
- Screenshot generation
- Resource cleanup

## Running Tests

### Prerequisites
- Xcode 15.0+
- iOS 13.0+ Simulator
- Swift 6.0+

### Command Line

`swift test` cannot run this package: it is an iOS library. From Xcode, select an iOS simulator and press `Cmd+U`.

### Xcode

1. Open the package in Xcode
2. Select an iOS simulator (iPhone 15 recommended)
3. Press `Cmd+U` to run all tests
4. Use the Test Navigator to run specific test suites

## Test Helper Classes

### Core Helpers
- **`TestViewController`**: Basic view controller for testing
- **`TestView`**: Basic view for testing
- **`CustomViewWithSubviews`**: Complex view with multiple subviews and constraints

### Specialized Helpers
- **`MemoryWarningTestViewController`**: Simulates memory pressure scenarios
- **`DelayedViewLoadingViewController`**: Tests async view loading
- **`NotificationObserverViewController`**: Tests notification-related leaks
- **`TimerViewController`**: Tests timer-related leaks
- **`TestCollectionViewCell`** / **`TestTableViewCell`**: Cell testing

### Mock Classes
- **`MockIgnoredViewController`**: Tests ignored class functionality
- **`MockIgnoredView`**: Tests ignored view functionality

## Test Patterns

### Async Testing
```swift
func testAsyncScenario() async {
    let expectation = XCTestExpectation(description: "Leak detected")
    LeakedViewControllerDetector.onDetect(detectionDelay: 0.1) { _, _, _ in
        expectation.fulfill()
        return .dontShowAlert
    }

    // ... create and retain a leaked view or view controller

    await fulfillment(of: [expectation], timeout: 0.5)
}
```

### Memory Leak Simulation
```swift
// Create a leaked view controller
let testVC = TestViewController()
let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
window.rootViewController = testVC
window.makeKeyAndVisible()
window.rootViewController = nil
// testVC is still referenced, creating a leak
```

### Proper Cleanup Testing
```swift
do {
    let testVC = TestViewController()
    // ... use testVC
    // testVC goes out of scope and should be deallocated
}
```

## Performance Considerations

### Test Timing
- Detection delays are kept short (0.1s) for fast test execution
- Longer delays (1.0s+) are only used for specific timing tests
- Total test suite runs in under 30 seconds

### Memory Management
- Tests use weak references where appropriate
- Helper classes implement `deinit` for verification
- Memory pressure tests clean up after themselves

### Concurrency
- All tests are marked `@MainActor` for UI safety
- Concurrent tests use proper synchronization
- Swift 6 concurrency features are thoroughly tested

## Debugging Tests

### Common Issues
1. **Tests timing out**: Increase sleep duration or check detection delay
2. **False positives**: Verify proper cleanup in test setup
3. **Simulator issues**: Reset simulator or try different device

### Debug Techniques
```swift
// Add debug output
LeakedViewControllerDetector.onDetect(detectionDelay: 0.1) { vc, view, message in
    print("🔍 Detected: \(message)")
    return .dontShowAlert
}

// Verify object deallocation
class TestViewController: UIViewController {
    deinit {
        print("✅ TestViewController deallocated")
    }
}
```

## Contributing

When adding new tests:

1. **Follow naming conventions**: Use descriptive test names
2. **Add documentation**: Include test purpose and expected behavior
3. **Use appropriate helpers**: Reuse existing helper classes when possible
4. **Test edge cases**: Consider unusual scenarios and error conditions
5. **Verify cleanup**: Ensure tests don't leak memory themselves
6. **Update documentation**: Add new test categories to this README

### Test Template
```swift
func testSpecificScenario() async {
    let expectation = XCTestExpectation(description: "What is being verified")
    LeakedViewControllerDetector.onDetect(detectionDelay: 0.1) { _, _, _ in
        expectation.fulfill()
        return .dontShowAlert
    }

    // ... perform the action under test

    await fulfillment(of: [expectation], timeout: 0.5)
}
```

## Continuous Integration

Tests are designed to run reliably in CI environments:
- No external dependencies
- Deterministic timing
- Proper cleanup
- Clear failure messages

For CI, run the `LeakedViewControllerDetector` scheme tests with `xcodebuild test` and an iOS simulator destination. 
