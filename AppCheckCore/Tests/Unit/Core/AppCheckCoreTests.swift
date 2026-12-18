// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

@testable import AppCheckCore
import XCTest

private let kPlaceholderTokenValue = "eyJlcnJvciI6IlVOS05PV05fRVJST1IifQ=="
private let kResourceName = "projects/test_project_id/apps/test_app_id"
private let kAppName = "AppCheckCoreTests"
private let kAppGroupID = "app_group_id"

/// Lock-protected one-shot flag for gating only the first invocation of a fake handler.
private final class OnceFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var fired = false

  func tryFire() -> Bool {
    lock.execute {
      if fired {
        return false
      }
      fired = true
      return true
    }
  }
}

/// Lock-protected mutable box for sharing values across `@Sendable` closures in tests.
private final class LockedBox<T: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var value: T

  init(_ value: T) {
    self.value = value
  }

  func get() -> T {
    lock.execute { value }
  }

  func set(_ newValue: T) {
    lock.execute { value = newValue }
  }

  @discardableResult
  func withLock<R>(_ body: (inout T) -> R) -> R {
    lock.execute { body(&value) }
  }
}

class AppCheckCoreTests: XCTestCase {
  /// A deterministic, lock-protected async gate for synchronizing concurrent tests without sleeps.
  private final class AsyncGate<T: Sendable>: @unchecked Sendable {
    private enum GateState {
      case closed
      case opened(T)
    }

    private let lock = NSLock()
    private let enteredExpectation = XCTestExpectation(description: "async gate entered")
    private var hasEntered = false
    private var state: GateState = .closed
    private var waiters: [CheckedContinuation<T, Never>] = []

    func wait() async -> T {
      await withCheckedContinuation { continuation in
        let (immediateValue, shouldFulfillEntered): (T?, Bool) = lock.execute {
          let firstEntry = !hasEntered
          hasEntered = true
          switch state {
          case let .opened(value):
            return (value, firstEntry)
          case .closed:
            waiters.append(continuation)
            return (nil, firstEntry)
          }
        }
        if shouldFulfillEntered {
          enteredExpectation.fulfill()
        }
        if let value = immediateValue {
          continuation.resume(returning: value)
        }
      }
    }

    func waitUntilEntered(in testCase: XCTestCase, timeout: TimeInterval = 5.0) async {
      await testCase.fulfillment(of: [enteredExpectation], timeout: timeout)
    }

    func open(_ value: T) {
      let waitersToResume: [CheckedContinuation<T, Never>] = lock.execute {
        if case .opened = state {
          return []
        }
        state = .opened(value)
        let toResume = waiters
        waiters.removeAll()
        return toResume
      }
      for waiter in waitersToResume {
        waiter.resume(returning: value)
      }
    }
  }

  var fakeStorage: AppCheckCoreStorageFake!
  var fakeAppCheckProvider: AppCheckCoreProviderFake!
  var fakeTokenRefresher: AppCheckCoreTokenRefresherFake!
  var fakeSettings: AppCheckCoreSettingsFake!
  var fakeTokenDelegate: AppCheckCoreTokenDelegateFake!
  var appCheck: AppCheckCore!

  override func setUp() {
    super.setUp()

    fakeStorage = AppCheckCoreStorageFake()
    fakeAppCheckProvider = AppCheckCoreProviderFake()
    fakeTokenRefresher = AppCheckCoreTokenRefresherFake()
    fakeSettings = AppCheckCoreSettingsFake()
    fakeTokenDelegate = AppCheckCoreTokenDelegateFake()

    appCheck = AppCheckCore(serviceName: kAppName,
                            appCheckProvider: fakeAppCheckProvider,
                            storage: fakeStorage,
                            tokenRefresher: fakeTokenRefresher,
                            settings: fakeSettings,
                            tokenDelegate: fakeTokenDelegate)
  }

  override func tearDown() {
    appCheck = nil
    fakeAppCheckProvider = nil
    fakeStorage = nil
    fakeTokenRefresher = nil
    fakeSettings = nil
    fakeTokenDelegate = nil
    super.tearDown()
  }

  // MARK: - Public Get Token

  func testGetToken_WhenNoCache_Success() async {
    let expectedToken = validToken()
    configuredExpectations_GetTokenWhenNoCache(expectedToken: expectedToken)

    do {
      let result = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(result, expectedToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
    XCTAssertEqual(fakeStorage.lastSetToken, expectedToken)
    XCTAssertEqual(fakeTokenRefresher.updateWithRefreshResultCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.lastToken, expectedToken)
  }

  func testGetToken_WhenCachedTokenIsValid_Success() async {
    await assertGetToken_WhenCachedTokenIsValid_Success()
  }

  func testGetTokenForcingRefresh_WhenCachedTokenIsValid_Success() async {
    let expectedToken = validToken()
    configuredExpectations_GetTokenForcingRefreshWhenCacheIsValid(expectedToken: expectedToken)

    do {
      let result = try await appCheck.token(forcingRefresh: true)
      XCTAssertEqual(result, expectedToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
    XCTAssertEqual(fakeStorage.lastSetToken, expectedToken)
    XCTAssertEqual(fakeTokenRefresher.updateWithRefreshResultCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.lastToken, expectedToken)
  }

  func testGetToken_WhenCachedTokenExpired_Success() async {
    let expectedToken = validToken()
    configuredExpectations_GetTokenWhenCachedTokenExpired(expectedToken: expectedToken)

    do {
      let result = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(result, expectedToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
    XCTAssertEqual(fakeStorage.lastSetToken, expectedToken)
    XCTAssertEqual(fakeTokenRefresher.updateWithRefreshResultCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.lastToken, expectedToken)
  }

  func testGetToken_WhenCachedTokenReceivedInFuture_RefreshesToken() async {
    // Simulates a token fetched while the device clock was 2h ahead: the stored
    // dates inherit the offset, so `expirationDate` still looks valid after the
    // clock is corrected even though the JWT itself has already expired.
    let skew: TimeInterval = 2 * 60 * 60
    let cachedToken = AppCheckCoreToken(token: "skewed",
                                        expirationDate: Date(timeIntervalSinceNow: skew + 60 * 60),
                                        receivedAt: Date(timeIntervalSinceNow: skew))
    fakeStorage.getTokenHandler = { cachedToken }
    let expectedToken = validToken()
    fakeAppCheckProvider.tokenToReturn = expectedToken

    do {
      let result = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(result, expectedToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
    XCTAssertEqual(fakeStorage.lastSetToken, expectedToken)
    XCTAssertEqual(fakeTokenRefresher.updateWithRefreshResultCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.lastToken, expectedToken)
  }

  func testGetToken_AppCheckProviderError() async {
    let cachedToken = soonExpiringToken()
    let providerError = NSError(domain: "AppCheckCoreTests", code: -1, userInfo: nil)

    configuredExpectations_GetTokenWhenError(error: providerError, token: cachedToken)

    do {
      _ = try await appCheck.token(forcingRefresh: false)
      XCTFail("Expected error")
    } catch {
      XCTAssertEqual(error as NSError, providerError)
      XCTAssertNotEqual((error as NSError).domain, AppCheckCoreErrorDomain)
    }

    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.tokenDidUpdateCallCount, 0)
    XCTAssertNil(fakeStorage.lastSetToken)
    XCTAssertEqual(fakeTokenRefresher.updateWithRefreshResultCallCount, 0)
  }

  // MARK: - Token refresher

  func testTokenRefreshTriggeredAndRefreshSuccess() async {
    fakeStorage.getTokenHandler = { nil }

    let expirationDate = Date(timeIntervalSinceNow: 10000)
    let tokenToReturn = AppCheckCoreToken(token: "valid", expirationDate: expirationDate)
    fakeAppCheckProvider.tokenToReturn = tokenToReturn

    fakeStorage.setTokenHandler = { token in tokenToReturn }

    guard let handler = fakeTokenRefresher.tokenRefreshHandler else {
      XCTFail("`tokenRefreshHandler` must be not `nil`.")
      return
    }

    let completionExpectation = expectation(description: "completion")
    handler { refreshResult in
      XCTAssertEqual(refreshResult.tokenExpirationDate, expirationDate)
      XCTAssertEqual(refreshResult.status, .success)
      completionExpectation.fulfill()
    }

    await fulfillment(of: [completionExpectation], timeout: 0.5)

    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
    XCTAssertEqual(fakeStorage.lastSetToken, tokenToReturn)
    XCTAssertEqual(fakeTokenRefresher.updateWithRefreshResultCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.tokenDidUpdateCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.lastToken, tokenToReturn)
  }

  func testTokenRefreshTriggeredAndRefreshError() async {
    fakeStorage.getTokenHandler = { nil }

    let providerError = internalError()
    fakeAppCheckProvider.errorToReturn = providerError

    guard let handler = fakeTokenRefresher.tokenRefreshHandler else {
      XCTFail("`tokenRefreshHandler` must be not `nil`.")
      return
    }

    let completionExpectation = expectation(description: "completion")
    handler { refreshResult in
      XCTAssertEqual(refreshResult.status, .failure)
      XCTAssertNil(refreshResult.tokenExpirationDate)
      XCTAssertNil(refreshResult.tokenReceivedAtDate)
      completionExpectation.fulfill()
    }

    await fulfillment(of: [completionExpectation], timeout: 0.5)

    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.tokenDidUpdateCallCount, 0)
    XCTAssertNil(fakeStorage.lastSetToken)
    XCTAssertEqual(fakeTokenRefresher.updateWithRefreshResultCallCount, 0)
  }

  func testTokenRefreshTriggered_WhenStorageWriteFails_ReportsSuccess() async {
    fakeStorage.getTokenHandler = { nil }

    let expirationDate = Date(timeIntervalSinceNow: 10000)
    let tokenToReturn = AppCheckCoreToken(token: "valid", expirationDate: expirationDate)
    fakeAppCheckProvider.tokenToReturn = tokenToReturn

    let storageError = keychainError()
    fakeStorage.setTokenHandler = { _ in throw storageError }

    guard let handler = fakeTokenRefresher.tokenRefreshHandler else {
      XCTFail("`tokenRefreshHandler` must be not `nil`.")
      return
    }

    let completionExpectation = expectation(description: "completion")
    handler { refreshResult in
      XCTAssertEqual(refreshResult.tokenExpirationDate, expirationDate)
      XCTAssertEqual(refreshResult.tokenReceivedAtDate, tokenToReturn.receivedAtDate)
      XCTAssertEqual(refreshResult.status, .success)
      completionExpectation.fulfill()
    }

    await fulfillment(of: [completionExpectation], timeout: 5.0)

    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
    XCTAssertEqual(fakeStorage.lastSetToken, tokenToReturn)
    XCTAssertEqual(fakeTokenRefresher.updateWithRefreshResultCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.tokenDidUpdateCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.lastToken, tokenToReturn)

    do {
      let cachedResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(cachedResult, tokenToReturn)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
  }

  func testTokenRefreshTriggered_WhenInMemoryTokenIsValid_UsesMemoryCache() async {
    fakeStorage.getTokenHandler = { nil }

    let expirationDate = Date(timeIntervalSinceNow: 10000)
    let tokenToReturn = AppCheckCoreToken(token: "valid", expirationDate: expirationDate)
    fakeAppCheckProvider.tokenToReturn = tokenToReturn
    fakeStorage.setTokenHandler = { _ in tokenToReturn }

    do {
      let initialToken = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(initialToken, tokenToReturn)
    } catch {
      XCTFail("Unexpected error: \(error)")
      return
    }

    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)

    guard let handler = fakeTokenRefresher.tokenRefreshHandler else {
      XCTFail("`tokenRefreshHandler` must be not `nil`.")
      return
    }

    let completionExpectation = expectation(description: "completion")
    handler { refreshResult in
      XCTAssertEqual(refreshResult.tokenExpirationDate, expirationDate)
      XCTAssertEqual(refreshResult.tokenReceivedAtDate, tokenToReturn.receivedAtDate)
      XCTAssertEqual(refreshResult.status, .success)
      completionExpectation.fulfill()
    }

    await fulfillment(of: [completionExpectation], timeout: 5.0)

    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
  }

  func testLimitedUseTokenWithSuccess() async {
    let expectedToken = validToken()
    fakeAppCheckProvider.limitedUseTokenToReturn = expectedToken

    do {
      let result = try await appCheck.limitedUseToken()
      XCTAssertEqual(result, expectedToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(fakeAppCheckProvider.getLimitedUseTokenCallCount, 1)
    XCTAssertEqual(fakeStorage.lastSetToken, nil)
    XCTAssertEqual(fakeTokenDelegate.tokenDidUpdateCallCount, 0)
  }

  func testLimitedUseToken_WhenTokenGenerationErrors() async {
    let providerError = AppCheckCoreErrorUtil.keychainError(with: internalError()) as NSError
    fakeAppCheckProvider.limitedUseErrorToReturn = providerError

    do {
      _ = try await appCheck.limitedUseToken()
      XCTFail("Expected error")
    } catch {
      XCTAssertEqual(error as NSError, providerError)
      XCTAssertEqual((error as NSError).domain, AppCheckCoreErrorDomain)
    }

    XCTAssertEqual(fakeAppCheckProvider.getLimitedUseTokenCallCount, 1)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 0)
    XCTAssertNil(fakeStorage.lastSetToken)
    XCTAssertEqual(fakeTokenDelegate.tokenDidUpdateCallCount, 0)
    XCTAssertEqual(fakeTokenRefresher.updateWithRefreshResultCallCount, 0)
  }

  // MARK: - Merging multiple get token requests

  func testGetToken_WhenCalledSeveralTimesSuccess_ThenThereIsOnlyOneOperation() async {
    fakeStorage.getTokenHandler = { nil }

    let expectedToken = validToken()
    fakeAppCheckProvider.tokenToReturn = expectedToken

    let setTokenGate = AsyncGate<AppCheckCoreToken?>()
    defer { setTokenGate.open(expectedToken) }
    let gateOnce = OnceFlag()
    fakeStorage.setTokenHandler = { token in
      if gateOnce.tryFire() {
        return await setTokenGate.wait()
      }
      return token
    }

    let getTokenCallsCount = 10
    let allTasksStartedExpectation = expectation(description: "all tasks started")
    allTasksStartedExpectation.expectedFulfillmentCount = getTokenCallsCount

    await withTaskGroup(of: Void.self) { group in
      // `allTasksStartedExpectation` is fulfilled just before calling
      // `appCheck.token(forcingRefresh:)`, leaving a small residual scheduling
      // window where a task may still be paused before entering `token`.
      group.addTask {
        defer { setTokenGate.open(expectedToken) }
        await setTokenGate.waitUntilEntered(in: self)
        await self.fulfillment(of: [allTasksStartedExpectation], timeout: 5.0)
      }

      for _ in 0 ..< getTokenCallsCount {
        group.addTask {
          allTasksStartedExpectation.fulfill()
          do {
            let result = try await self.appCheck.token(forcingRefresh: false)
            XCTAssertEqual(result, expectedToken)
          } catch {
            XCTFail("Unexpected error")
          }
        }
      }
    }

    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
    XCTAssertEqual(fakeTokenRefresher.updateWithRefreshResultCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.tokenDidUpdateCallCount, 1)

    do {
      let cachedResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(cachedResult, expectedToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
  }

  func testGetToken_WhenCalledSeveralTimesError_ThenThereIsOnlyOneOperation() async {
    let providerError = NSError(domain: name, code: 0, userInfo: nil)
    fakeAppCheckProvider.errorToReturn = providerError

    let storageGate = AsyncGate<AppCheckCoreToken?>()
    defer { storageGate.open(nil) }
    let gateOnce = OnceFlag()
    fakeStorage.getTokenHandler = {
      if gateOnce.tryFire() {
        return await storageGate.wait()
      }
      return nil
    }

    let getTokenCallsCount = 10
    let allTasksStartedExpectation = expectation(description: "all tasks started")
    allTasksStartedExpectation.expectedFulfillmentCount = getTokenCallsCount

    await withTaskGroup(of: Void.self) { group in
      // `allTasksStartedExpectation` is fulfilled just before calling
      // `appCheck.token(forcingRefresh:)`, leaving a small residual scheduling
      // window where a task may still be paused before entering `token`. Yield
      // and pause briefly to narrow that window before releasing `storageGate`.
      group.addTask {
        defer { storageGate.open(nil) }
        await storageGate.waitUntilEntered(in: self)
        await self.fulfillment(of: [allTasksStartedExpectation], timeout: 5.0)
        for _ in 0 ..< 10 {
          await Task.yield()
        }
        try? await Task.sleep(nanoseconds: 20_000_000)
      }

      for _ in 0 ..< getTokenCallsCount {
        group.addTask {
          allTasksStartedExpectation.fulfill()
          do {
            _ = try await self.appCheck.token(forcingRefresh: false)
            XCTFail("Expected error")
          } catch {
            XCTAssertEqual(error as NSError, providerError)
          }
        }
      }
    }

    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.tokenDidUpdateCallCount, 0)
    XCTAssertNil(fakeStorage.lastSetToken)
    XCTAssertEqual(fakeTokenRefresher.updateWithRefreshResultCallCount, 0)

    await assertGetToken_WhenCachedTokenIsValid_Success()
  }

  // MARK: - In-memory caching & non-fatal storage

  func testGetToken_WhenStorageWriteFails_ThenTokenReturnedAndCachedInMemory() async {
    let expectedToken = validToken()
    let storageError = keychainError()
    fakeStorage.getTokenHandler = { nil }
    fakeStorage.setTokenHandler = { _ in throw storageError }
    fakeAppCheckProvider.tokenToReturn = expectedToken

    do {
      let firstResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(firstResult, expectedToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
    XCTAssertEqual(fakeStorage.lastSetToken, expectedToken)
    XCTAssertEqual(fakeTokenRefresher.updateWithRefreshResultCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.tokenDidUpdateCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.lastToken, expectedToken)

    do {
      let secondResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(secondResult, expectedToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
  }

  func testGetToken_WhenStorageWriteFailsWithNonKeychainError_CachesToken() async {
    let expectedToken = validToken()
    let storageError = internalError()
    XCTAssertNotEqual(storageError.domain, AppCheckCoreErrorDomain)
    fakeStorage.getTokenHandler = { nil }
    fakeStorage.setTokenHandler = { _ in throw storageError }
    fakeAppCheckProvider.tokenToReturn = expectedToken

    do {
      let firstResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(firstResult, expectedToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
    XCTAssertEqual(fakeStorage.lastSetToken, expectedToken)
    XCTAssertEqual(fakeTokenRefresher.updateWithRefreshResultCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.tokenDidUpdateCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.lastToken, expectedToken)

    do {
      let secondResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(secondResult, expectedToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
  }

  func testGetToken_WhenStorageReadAndWriteFail_ThenTokenReturnedAndCachedInMemory() async {
    let expectedToken = validToken()
    let storageError = keychainError()
    fakeStorage.getTokenHandler = { throw storageError }
    fakeStorage.setTokenHandler = { _ in throw storageError }
    fakeAppCheckProvider.tokenToReturn = expectedToken

    do {
      let firstResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(firstResult, expectedToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
    XCTAssertEqual(fakeTokenRefresher.updateWithRefreshResultCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.tokenDidUpdateCallCount, 1)

    do {
      let secondResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(secondResult, expectedToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
  }

  func testGetToken_WhenCachedInStorage_ThenSubsequentCallServedFromMemory() async {
    let cachedToken = validToken()
    fakeStorage.getTokenHandler = { cachedToken }

    do {
      let firstResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(firstResult, cachedToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 0)

    do {
      let secondResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(secondResult, cachedToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 0)
  }

  func testGetToken_WhenForcingRefresh_ThenInMemoryCacheIsBypassed() async {
    let token1 = validToken()
    let token2 = validToken()
    fakeStorage.getTokenHandler = { nil }
    fakeStorage.setTokenHandler = { token in token }
    fakeAppCheckProvider.tokenToReturn = token1

    do {
      let firstResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(firstResult, token1)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    fakeAppCheckProvider.tokenToReturn = token2

    do {
      let forcedResult = try await appCheck.token(forcingRefresh: true)
      XCTAssertEqual(forcedResult, token2)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 2)

    do {
      let cachedResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(cachedResult, token2)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 2)
    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
  }

  func testGetToken_WhenForcingRefreshFails_ThenInMemoryTokenIsInvalidated() async {
    let token1 = validToken()
    let token2 = validToken()
    let providerError = NSError(domain: "AppCheckCoreTests", code: -2, userInfo: nil)
    fakeStorage.getTokenHandler = { nil }
    fakeStorage.setTokenHandler = { token in token }
    fakeAppCheckProvider.tokenToReturn = token1

    do {
      let firstResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(firstResult, token1)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    fakeAppCheckProvider.tokenToReturn = nil
    fakeAppCheckProvider.errorToReturn = providerError

    do {
      _ = try await appCheck.token(forcingRefresh: true)
      XCTFail("Expected forced refresh error")
    } catch {
      XCTAssertEqual(error as NSError, providerError)
    }
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 2)

    fakeAppCheckProvider.errorToReturn = nil
    fakeAppCheckProvider.tokenToReturn = token2

    do {
      let recoveredResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(recoveredResult, token2)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 3)
  }

  func testGetToken_WhenInMemoryTokenExpires_ThenRefreshesWithProvider() async {
    let expiringToken = soonExpiringToken()
    let newToken = validToken()
    fakeStorage.getTokenHandler = { nil }
    fakeStorage.setTokenHandler = { token in token }
    fakeAppCheckProvider.tokenToReturn = expiringToken

    do {
      let firstResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(firstResult, expiringToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    fakeAppCheckProvider.tokenToReturn = newToken

    do {
      let refreshedResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(refreshedResult, newToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 2)
  }

  func testGetToken_WhenInMemoryTokenExpires_ThenFallsBackToValidStorageToken() async {
    let expiringToken = soonExpiringToken()
    let storedValidToken = validToken()
    fakeStorage.getTokenHandler = { nil }
    fakeStorage.setTokenHandler = { token in token }
    fakeAppCheckProvider.tokenToReturn = expiringToken

    do {
      let firstResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(firstResult, expiringToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)

    fakeStorage.getTokenHandler = { storedValidToken }

    do {
      let fallbackResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(fallbackResult, storedValidToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
    XCTAssertEqual(fakeStorage.getTokenCallCount, 2)

    do {
      let cachedResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(cachedResult, storedValidToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
    XCTAssertEqual(fakeStorage.getTokenCallCount, 2)
  }

  func testGetToken_WhenInMemoryTokenReceivedInFuture_ThenRefreshesWithProvider() async {
    let skew: TimeInterval = 2 * 60 * 60
    let skewedToken = AppCheckCoreToken(token: "skewed",
                                        expirationDate: Date(timeIntervalSinceNow: skew + 60 * 60),
                                        receivedAt: Date(timeIntervalSinceNow: skew))
    let freshToken = validToken()
    fakeStorage.getTokenHandler = { nil }
    fakeStorage.setTokenHandler = { token in token }
    fakeAppCheckProvider.tokenToReturn = skewedToken

    do {
      let firstResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(firstResult, skewedToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    fakeAppCheckProvider.tokenToReturn = freshToken

    do {
      let secondResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(secondResult, freshToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 2)
  }

  func testGetToken_WhenSkewedInMemoryTokenFailsRefresh_DoesNotResurface() async {
    let baseDate = Date()
    let currentDate = LockedBox(baseDate)
    appCheck = AppCheckCore(serviceName: kAppName,
                            appCheckProvider: fakeAppCheckProvider,
                            storage: fakeStorage,
                            tokenRefresher: fakeTokenRefresher,
                            settings: fakeSettings,
                            tokenDelegate: fakeTokenDelegate,
                            dateProvider: { currentDate.get() })
    let skewedToken = AppCheckCoreToken(token: "skewed",
                                        expirationDate: baseDate.addingTimeInterval(3600),
                                        receivedAt: baseDate.addingTimeInterval(10))
    let freshToken = AppCheckCoreToken(token: "fresh",
                                       expirationDate: baseDate.addingTimeInterval(3600),
                                       receivedAt: baseDate)
    let providerError = internalError()
    fakeStorage.getTokenHandler = { nil }
    fakeStorage.setTokenHandler = { token in token }
    fakeAppCheckProvider.tokenToReturn = skewedToken

    do {
      let firstResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(firstResult, skewedToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    fakeAppCheckProvider.tokenToReturn = nil
    fakeAppCheckProvider.errorToReturn = providerError
    do {
      _ = try await appCheck.token(forcingRefresh: false)
      XCTFail("Expected error")
    } catch {
      XCTAssertEqual(error as NSError, providerError)
    }

    currentDate.set(baseDate.addingTimeInterval(20))
    XCTAssertLessThanOrEqual(skewedToken.receivedAtDate.timeIntervalSince(currentDate.get()), 0)

    fakeAppCheckProvider.errorToReturn = nil
    fakeAppCheckProvider.tokenToReturn = freshToken
    do {
      let thirdResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(thirdResult, freshToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 3)
  }

  func testGetToken_WhenSkewedTokenSeenOnStorageMiss_DoesNotResurface() async {
    let baseDate = Date()
    let currentDate = LockedBox(baseDate)
    appCheck = AppCheckCore(serviceName: kAppName,
                            appCheckProvider: fakeAppCheckProvider,
                            storage: fakeStorage,
                            tokenRefresher: fakeTokenRefresher,
                            settings: fakeSettings,
                            tokenDelegate: fakeTokenDelegate,
                            dateProvider: { currentDate.get() })
    let skewedToken = AppCheckCoreToken(token: "skewed",
                                        expirationDate: baseDate.addingTimeInterval(3600),
                                        receivedAt: baseDate.addingTimeInterval(10))
    let freshToken = AppCheckCoreToken(token: "fresh",
                                       expirationDate: baseDate.addingTimeInterval(3600),
                                       receivedAt: baseDate)
    let providerError = internalError()
    let storageGate = AsyncGate<AppCheckCoreToken?>()
    defer { storageGate.open(nil) }
    let gateOnce = OnceFlag()

    fakeStorage.getTokenHandler = {
      if gateOnce.tryFire() {
        return await storageGate.wait()
      }
      return nil
    }
    fakeStorage.setTokenHandler = { token in token }
    fakeAppCheckProvider.tokenToReturn = skewedToken

    let unforcedTask = Task {
      try await self.appCheck.token(forcingRefresh: false)
    }
    await storageGate.waitUntilEntered(in: self)

    do {
      let forcedResult = try await appCheck.token(forcingRefresh: true)
      XCTAssertEqual(forcedResult, skewedToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    fakeAppCheckProvider.tokenToReturn = nil
    fakeAppCheckProvider.errorToReturn = providerError
    storageGate.open(nil)
    do {
      _ = try await unforcedTask.value
      XCTFail("Expected error")
    } catch {
      XCTAssertEqual(error as NSError, providerError)
    }

    currentDate.set(baseDate.addingTimeInterval(20))
    XCTAssertLessThanOrEqual(skewedToken.receivedAtDate.timeIntervalSince(currentDate.get()), 0)

    fakeAppCheckProvider.errorToReturn = nil
    fakeAppCheckProvider.tokenToReturn = freshToken
    do {
      let result = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(result, freshToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 3)
  }

  func testGetToken_WhenStorageWriteRecovers_RetriesAndPersists() async {
    let token1 = validToken()
    let token2 = validToken()
    let storageError = keychainError()
    let persistedToken = LockedBox<AppCheckCoreToken?>(nil)
    fakeStorage.getTokenHandler = { nil }
    fakeStorage.setTokenHandler = { _ in throw storageError }
    fakeAppCheckProvider.tokenToReturn = token1

    do {
      let firstResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(firstResult, token1)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(fakeStorage.setTokenCallCount, 1)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)

    fakeStorage.setTokenHandler = { token in
      persistedToken.set(token)
      return token
    }
    fakeAppCheckProvider.tokenToReturn = token2

    do {
      let secondResult = try await appCheck.token(forcingRefresh: true)
      XCTAssertEqual(secondResult, token2)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(fakeStorage.setTokenCallCount, 2)
    XCTAssertEqual(fakeStorage.lastSetToken, token2)
    XCTAssertEqual(persistedToken.get(), token2)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 2)

    do {
      let cachedResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(cachedResult, token2)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 2)
  }

  func testGetToken_WhenForcedCompletesDuringStorageRead_StaleDoesNotOverwrite() async {
    let staleToken = validToken()
    let freshToken = validToken()
    let storageGate = AsyncGate<AppCheckCoreToken?>()
    defer { storageGate.open(staleToken) }
    let gateOnce = OnceFlag()

    fakeStorage.getTokenHandler = {
      if gateOnce.tryFire() {
        return await storageGate.wait()
      }
      return staleToken
    }
    fakeStorage.setTokenHandler = { token in token }
    fakeAppCheckProvider.tokenToReturn = freshToken

    let unforcedTask = Task {
      try await self.appCheck.token(forcingRefresh: false)
    }
    await storageGate.waitUntilEntered(in: self)

    do {
      let forcedResult = try await appCheck.token(forcingRefresh: true)
      XCTAssertEqual(forcedResult, freshToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    storageGate.open(staleToken)
    do {
      let unforcedResult = try await unforcedTask.value
      XCTAssertEqual(unforcedResult, staleToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    do {
      let followUpResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(followUpResult, freshToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
  }

  func testGetToken_WhenUnforcedStartsDuringForced_StaleDoesNotOverwrite() async {
    let staleToken = validToken()
    let freshToken = validToken()
    let providerGate = AsyncGate<AppCheckCoreToken>()
    defer { providerGate.open(freshToken) }
    let storageGate = AsyncGate<AppCheckCoreToken?>()
    defer { storageGate.open(staleToken) }
    let gateStorageOnce = OnceFlag()

    fakeAppCheckProvider.getTokenHandler = { completion in
      nonisolated(unsafe) let completion = completion
      Task {
        let token = await providerGate.wait()
        completion(token, nil)
      }
    }
    fakeStorage.getTokenHandler = {
      if gateStorageOnce.tryFire() {
        return await storageGate.wait()
      }
      return staleToken
    }
    fakeStorage.setTokenHandler = { token in token }

    let forcedTask = Task {
      try await self.appCheck.token(forcingRefresh: true)
    }
    await providerGate.waitUntilEntered(in: self)

    let unforcedTask = Task {
      try await self.appCheck.token(forcingRefresh: false)
    }
    await storageGate.waitUntilEntered(in: self)

    providerGate.open(freshToken)
    do {
      let forcedResult = try await forcedTask.value
      XCTAssertEqual(forcedResult, freshToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    storageGate.open(staleToken)
    do {
      let unforcedResult = try await unforcedTask.value
      XCTAssertEqual(unforcedResult, staleToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    do {
      let followUpResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(followUpResult, freshToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
  }

  func testGetToken_WhenOlderRefreshLandsAfterForced_KeepsCacheConsistent() async {
    let olderToken = validToken()
    let newerToken = validToken()
    let providerGate1 = AsyncGate<AppCheckCoreToken>()
    defer { providerGate1.open(olderToken) }
    let gateFirstProviderCall = OnceFlag()

    fakeStorage.getTokenHandler = { nil }
    fakeStorage.setTokenHandler = { token in token }
    fakeAppCheckProvider.getTokenHandler = { completion in
      if gateFirstProviderCall.tryFire() {
        nonisolated(unsafe) let completion = completion
        Task {
          let token = await providerGate1.wait()
          completion(token, nil)
        }
      } else {
        completion(newerToken, nil)
      }
    }

    let unforcedTask = Task {
      try await self.appCheck.token(forcingRefresh: false)
    }
    await providerGate1.waitUntilEntered(in: self)

    do {
      let forcedResult = try await appCheck.token(forcingRefresh: true)
      XCTAssertEqual(forcedResult, newerToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    providerGate1.open(olderToken)
    do {
      let unforcedResult = try await unforcedTask.value
      XCTAssertEqual(unforcedResult, olderToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    do {
      let followUpResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(followUpResult, newerToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 2)
    XCTAssertEqual(fakeStorage.lastSetToken, newerToken)
    XCTAssertEqual(fakeStorage.setTokenCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.lastToken, newerToken)
    XCTAssertEqual(fakeTokenDelegate.tokenDidUpdateCallCount, 1)
    XCTAssertEqual(fakeTokenRefresher.updateWithRefreshResultCallCount, 1)
  }

  func testGetToken_AfterForced_DoesNotBlockOnEarlierUnforced() async {
    let staleToken = validToken()
    let freshToken = validToken()
    let storageGate = AsyncGate<AppCheckCoreToken?>()
    defer { storageGate.open(staleToken) }
    let gateOnce = OnceFlag()

    fakeStorage.getTokenHandler = {
      if gateOnce.tryFire() {
        return await storageGate.wait()
      }
      return staleToken
    }
    fakeStorage.setTokenHandler = { token in token }
    fakeAppCheckProvider.tokenToReturn = freshToken

    let unforcedTask = Task {
      try await self.appCheck.token(forcingRefresh: false)
    }
    await storageGate.waitUntilEntered(in: self)

    do {
      let forcedResult = try await appCheck.token(forcingRefresh: true)
      XCTAssertEqual(forcedResult, freshToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    let followUpExpectation = expectation(description: "follow-up returned from memory")
    let followUpToken = LockedBox<AppCheckCoreToken?>(nil)
    let followUpTask = Task {
      defer { followUpExpectation.fulfill() }
      do {
        let result = try await self.appCheck.token(forcingRefresh: false)
        followUpToken.set(result)
      } catch {
        XCTFail("Unexpected error: \(error)")
      }
    }
    await fulfillment(of: [followUpExpectation], timeout: 5.0)

    XCTAssertEqual(followUpToken.get(), freshToken)
    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)

    storageGate.open(staleToken)
    await followUpTask.value
    do {
      let unforcedResult = try await unforcedTask.value
      XCTAssertEqual(unforcedResult, staleToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    do {
      let cachedResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(cachedResult, freshToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
  }

  func testGetToken_AfterForced_DoesNotBlockOnConcurrentUnforced() async {
    let staleToken = validToken()
    let freshToken = validToken()
    let providerGate = AsyncGate<AppCheckCoreToken>()
    defer { providerGate.open(freshToken) }
    let storageGate = AsyncGate<AppCheckCoreToken?>()
    defer { storageGate.open(staleToken) }
    let gateStorageOnce = OnceFlag()

    fakeAppCheckProvider.getTokenHandler = { completion in
      nonisolated(unsafe) let completion = completion
      Task {
        let token = await providerGate.wait()
        completion(token, nil)
      }
    }
    fakeStorage.getTokenHandler = {
      if gateStorageOnce.tryFire() {
        return await storageGate.wait()
      }
      return staleToken
    }
    fakeStorage.setTokenHandler = { token in token }

    let forcedTask = Task {
      try await self.appCheck.token(forcingRefresh: true)
    }
    await providerGate.waitUntilEntered(in: self)

    let unforcedTask = Task {
      try await self.appCheck.token(forcingRefresh: false)
    }
    await storageGate.waitUntilEntered(in: self)

    providerGate.open(freshToken)
    do {
      let forcedResult = try await forcedTask.value
      XCTAssertEqual(forcedResult, freshToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    let followUpExpectation = expectation(description: "follow-up returned from memory")
    let followUpToken = LockedBox<AppCheckCoreToken?>(nil)
    let followUpTask = Task {
      defer { followUpExpectation.fulfill() }
      do {
        let result = try await self.appCheck.token(forcingRefresh: false)
        followUpToken.set(result)
      } catch {
        XCTFail("Unexpected error: \(error)")
      }
    }
    await fulfillment(of: [followUpExpectation], timeout: 5.0)

    XCTAssertEqual(followUpToken.get(), freshToken)
    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)

    storageGate.open(staleToken)
    await followUpTask.value
    do {
      let unforcedResult = try await unforcedTask.value
      XCTAssertEqual(unforcedResult, staleToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    do {
      let cachedResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(cachedResult, freshToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
  }

  func testGetToken_WhenCommitOverlapsForcedRefresh_SerializesToNewer() async {
    let token1 = validToken()
    let token2 = validToken()
    let setTokenGate = AsyncGate<AppCheckCoreToken?>()
    defer { setTokenGate.open(token1) }
    let gateFirstSetToken = OnceFlag()
    let firstProviderCall = OnceFlag()
    let commitClaims = LockedBox(0)
    let firstCommitClaimed = expectation(description: "first commit claimed")
    let secondCommitClaimed = expectation(description: "second commit claimed")
    let appCheck = AppCheckCore(serviceName: kAppName,
                                appCheckProvider: fakeAppCheckProvider,
                                storage: fakeStorage,
                                tokenRefresher: fakeTokenRefresher,
                                settings: fakeSettings,
                                tokenDelegate: fakeTokenDelegate,
                                onCommitClaimed: {
                                  let call = commitClaims.withLock { count -> Int in
                                    count += 1
                                    return count
                                  }
                                  switch call {
                                  case 1:
                                    firstCommitClaimed.fulfill()
                                  case 2:
                                    secondCommitClaimed.fulfill()
                                  default:
                                    XCTFail("Unexpected commit claim: \(call)")
                                  }
                                })
    let writeState = LockedBox<(inFlight: Int, maxConcurrent: Int, tokens: [AppCheckCoreToken?])>(
      (0, 0, [])
    )

    fakeStorage.getTokenHandler = { nil }
    fakeStorage.setTokenHandler = { token in
      writeState.withLock { state in
        state.inFlight += 1
        state.maxConcurrent = max(state.maxConcurrent, state.inFlight)
        state.tokens.append(token)
      }
      defer {
        writeState.withLock { state in
          state.inFlight -= 1
        }
      }
      if gateFirstSetToken.tryFire() {
        return await setTokenGate.wait()
      }
      return token
    }
    fakeAppCheckProvider.getTokenHandler = { completion in
      if firstProviderCall.tryFire() {
        completion(token1, nil)
      } else {
        completion(token2, nil)
      }
    }

    let firstTask = Task {
      try await appCheck.token(forcingRefresh: false)
    }
    await setTokenGate.waitUntilEntered(in: self)
    await fulfillment(of: [firstCommitClaimed], timeout: 5.0)

    let forcedTask = Task {
      try await appCheck.token(forcingRefresh: true)
    }
    await fulfillment(of: [secondCommitClaimed], timeout: 5.0)
    XCTAssertEqual(fakeStorage.setTokenCallCount, 1)

    setTokenGate.open(token1)
    do {
      let firstResult = try await firstTask.value
      let forcedResult = try await forcedTask.value
      XCTAssertEqual(firstResult, token1)
      XCTAssertEqual(forcedResult, token2)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    let finalWriteState = writeState.get()
    XCTAssertEqual(fakeStorage.setTokenCallCount, 2)
    XCTAssertEqual(fakeStorage.lastSetToken, token2)
    XCTAssertEqual(finalWriteState.maxConcurrent, 1)
    XCTAssertEqual(finalWriteState.tokens, [token1, token2])
    XCTAssertEqual(fakeTokenDelegate.tokenDidUpdateCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.lastToken, token2)
    XCTAssertEqual(fakeTokenRefresher.updateWithRefreshResultCallCount, 1)

    do {
      let cachedResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(cachedResult, token2)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 2)
  }

  func testGetToken_WhenQueuedCommitSuperseded_SkipsPersistenceAndNotify() async {
    let token1 = validToken()
    let token2 = validToken()
    let token3 = validToken()
    let setTokenGate = AsyncGate<AppCheckCoreToken?>()
    defer { setTokenGate.open(token1) }
    let gateFirstSetToken = OnceFlag()
    let providerCalls = LockedBox(0)
    let commitClaims = LockedBox(0)
    let firstCommitClaimed = expectation(description: "first commit claimed")
    let secondCommitClaimed = expectation(description: "second commit claimed")
    let thirdCommitClaimed = expectation(description: "third commit claimed")
    let appCheck = AppCheckCore(serviceName: kAppName,
                                appCheckProvider: fakeAppCheckProvider,
                                storage: fakeStorage,
                                tokenRefresher: fakeTokenRefresher,
                                settings: fakeSettings,
                                tokenDelegate: fakeTokenDelegate,
                                onCommitClaimed: {
                                  let call = commitClaims.withLock { count -> Int in
                                    count += 1
                                    return count
                                  }
                                  switch call {
                                  case 1:
                                    firstCommitClaimed.fulfill()
                                  case 2:
                                    secondCommitClaimed.fulfill()
                                  case 3:
                                    thirdCommitClaimed.fulfill()
                                  default:
                                    XCTFail("Unexpected commit claim: \(call)")
                                  }
                                })
    let writeState = LockedBox<(inFlight: Int, maxConcurrent: Int, tokens: [AppCheckCoreToken?])>(
      (0, 0, [])
    )

    fakeStorage.getTokenHandler = { nil }
    fakeStorage.setTokenHandler = { token in
      writeState.withLock { state in
        state.inFlight += 1
        state.maxConcurrent = max(state.maxConcurrent, state.inFlight)
        state.tokens.append(token)
      }
      defer {
        writeState.withLock { state in
          state.inFlight -= 1
        }
      }
      if gateFirstSetToken.tryFire() {
        return await setTokenGate.wait()
      }
      return token
    }
    fakeAppCheckProvider.getTokenHandler = { completion in
      let call = providerCalls.withLock { count -> Int in
        count += 1
        return count
      }
      switch call {
      case 1:
        completion(token1, nil)
      case 2:
        completion(token2, nil)
      default:
        completion(token3, nil)
      }
    }

    let firstTask = Task {
      try await appCheck.token(forcingRefresh: false)
    }
    await setTokenGate.waitUntilEntered(in: self)
    await fulfillment(of: [firstCommitClaimed], timeout: 5.0)

    let secondTask = Task {
      try await appCheck.token(forcingRefresh: true)
    }
    await fulfillment(of: [secondCommitClaimed], timeout: 5.0)

    let thirdTask = Task {
      try await appCheck.token(forcingRefresh: true)
    }
    await fulfillment(of: [thirdCommitClaimed], timeout: 5.0)
    XCTAssertEqual(fakeStorage.setTokenCallCount, 1)

    setTokenGate.open(token1)
    do {
      let firstResult = try await firstTask.value
      let secondResult = try await secondTask.value
      let thirdResult = try await thirdTask.value
      XCTAssertEqual(firstResult, token1)
      XCTAssertEqual(secondResult, token2)
      XCTAssertEqual(thirdResult, token3)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    let finalWriteState = writeState.get()
    XCTAssertEqual(finalWriteState.tokens, [token1, token3])
    XCTAssertEqual(fakeStorage.setTokenCallCount, 2)
    XCTAssertEqual(finalWriteState.maxConcurrent, 1)
    XCTAssertEqual(fakeStorage.lastSetToken, token3)
    XCTAssertEqual(fakeTokenDelegate.tokenDidUpdateCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.lastToken, token3)
    XCTAssertEqual(fakeTokenRefresher.updateWithRefreshResultCallCount, 1)

    do {
      let cachedResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(cachedResult, token3)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 3)
  }

  func testGetToken_DuringForcedCommit_UnforcedWaitsForNotification() async {
    let token = validToken()
    let setTokenGate = AsyncGate<AppCheckCoreToken?>()
    defer { setTokenGate.open(token) }
    let setTokenCompleted = LockedBox(false)
    let unforcedFinished = LockedBox(false)
    let unforcedStarted = expectation(description: "unforced task started")

    fakeAppCheckProvider.tokenToReturn = token
    fakeStorage.setTokenHandler = { _ in
      let result = await setTokenGate.wait()
      setTokenCompleted.set(true)
      return result
    }

    let forcedTask = Task {
      try await self.appCheck.token(forcingRefresh: true)
    }
    await setTokenGate.waitUntilEntered(in: self)

    struct Snapshot: Sendable {
      let token: AppCheckCoreToken
      let setTokenDone: Bool
      let delegateCount: Int
      let delegateToken: AppCheckCoreToken?
      let refresherCount: Int
    }

    let unforcedTask = Task.detached { () throws -> Snapshot in
      unforcedStarted.fulfill()
      let result = try await self.appCheck.token(forcingRefresh: false)
      let snapshot = Snapshot(
        token: result,
        setTokenDone: setTokenCompleted.get(),
        delegateCount: self.fakeTokenDelegate.tokenDidUpdateCallCount,
        delegateToken: self.fakeTokenDelegate.lastToken,
        refresherCount: self.fakeTokenRefresher.updateWithRefreshResultCallCount
      )
      unforcedFinished.set(true)
      return snapshot
    }
    await fulfillment(of: [unforcedStarted], timeout: 5.0)
    for _ in 0 ..< 10 {
      await Task.yield()
    }
    XCTAssertFalse(unforcedFinished.get())

    setTokenGate.open(token)
    do {
      let forcedResult = try await forcedTask.value
      let unforcedResult = try await unforcedTask.value
      XCTAssertEqual(forcedResult, token)
      XCTAssertEqual(unforcedResult.token, token)
      XCTAssertTrue(unforcedResult.setTokenDone)
      XCTAssertEqual(unforcedResult.delegateCount, 1)
      XCTAssertEqual(unforcedResult.delegateToken, token)
      XCTAssertEqual(unforcedResult.refresherCount, 1)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeStorage.getTokenCallCount, 0)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
  }

  func testGetToken_WhenOverlappingForcedFails_EarlierForcedStillCaches() async {
    let token1 = validToken()
    let providerError = NSError(domain: "AppCheckCoreTests", code: -3, userInfo: nil)
    let providerGate = AsyncGate<AppCheckCoreToken>()
    defer { providerGate.open(token1) }
    let firstProviderCall = OnceFlag()

    fakeStorage.setTokenHandler = { token in token }
    fakeAppCheckProvider.getTokenHandler = { completion in
      if firstProviderCall.tryFire() {
        nonisolated(unsafe) let completion = completion
        Task {
          let token = await providerGate.wait()
          completion(token, nil)
        }
      } else {
        completion(nil, providerError)
      }
    }

    let firstForcedTask = Task {
      try await self.appCheck.token(forcingRefresh: true)
    }
    await providerGate.waitUntilEntered(in: self)

    do {
      _ = try await appCheck.token(forcingRefresh: true)
      XCTFail("Expected error")
    } catch {
      XCTAssertEqual(error as NSError, providerError)
    }

    providerGate.open(token1)
    do {
      let firstResult = try await firstForcedTask.value
      XCTAssertEqual(firstResult, token1)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(fakeStorage.setTokenCallCount, 1)
    XCTAssertEqual(fakeStorage.lastSetToken, token1)
    XCTAssertEqual(fakeTokenDelegate.tokenDidUpdateCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.lastToken, token1)
    XCTAssertEqual(fakeTokenRefresher.updateWithRefreshResultCallCount, 1)

    do {
      let cachedResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(cachedResult, token1)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 2)
    XCTAssertEqual(fakeStorage.getTokenCallCount, 0)
  }

  func testGetToken_WhenOverlappingForcedFails_UnforcedStillCaches() async {
    let token1 = validToken()
    let providerError = NSError(domain: "AppCheckCoreTests", code: -4, userInfo: nil)
    let providerGate = AsyncGate<AppCheckCoreToken>()
    defer { providerGate.open(token1) }
    let firstProviderCall = OnceFlag()

    fakeStorage.getTokenHandler = { nil }
    fakeStorage.setTokenHandler = { token in token }
    fakeAppCheckProvider.getTokenHandler = { completion in
      if firstProviderCall.tryFire() {
        nonisolated(unsafe) let completion = completion
        Task {
          let token = await providerGate.wait()
          completion(token, nil)
        }
      } else {
        completion(nil, providerError)
      }
    }

    let unforcedTask = Task {
      try await self.appCheck.token(forcingRefresh: false)
    }
    await providerGate.waitUntilEntered(in: self)

    do {
      _ = try await appCheck.token(forcingRefresh: true)
      XCTFail("Expected error")
    } catch {
      XCTAssertEqual(error as NSError, providerError)
    }

    providerGate.open(token1)
    do {
      let unforcedResult = try await unforcedTask.value
      XCTAssertEqual(unforcedResult, token1)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(fakeStorage.setTokenCallCount, 1)
    XCTAssertEqual(fakeStorage.lastSetToken, token1)
    XCTAssertEqual(fakeTokenDelegate.tokenDidUpdateCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.lastToken, token1)
    XCTAssertEqual(fakeTokenRefresher.updateWithRefreshResultCallCount, 1)

    do {
      let cachedResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(cachedResult, token1)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 2)
    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
  }

  func testGetToken_WhenForcedFailsDuringCommit_StillNotifiesEarlier() async {
    let token1 = validToken()
    let providerError = NSError(domain: "AppCheckCoreTests", code: -5, userInfo: nil)
    let setTokenGate = AsyncGate<AppCheckCoreToken?>()
    defer { setTokenGate.open(token1) }
    let firstProviderCall = OnceFlag()
    let storedToken = LockedBox<AppCheckCoreToken?>(nil)

    fakeStorage.getTokenHandler = { storedToken.get() }
    fakeStorage.setTokenHandler = { token in
      let result = await setTokenGate.wait()
      storedToken.set(token)
      return result
    }
    fakeAppCheckProvider.getTokenHandler = { completion in
      if firstProviderCall.tryFire() {
        completion(token1, nil)
      } else {
        completion(nil, providerError)
      }
    }

    let firstTask = Task {
      try await self.appCheck.token(forcingRefresh: false)
    }
    await setTokenGate.waitUntilEntered(in: self)

    do {
      _ = try await appCheck.token(forcingRefresh: true)
      XCTFail("Expected error")
    } catch {
      XCTAssertEqual(error as NSError, providerError)
    }

    setTokenGate.open(token1)
    do {
      let firstResult = try await firstTask.value
      XCTAssertEqual(firstResult, token1)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(storedToken.get(), token1)
    XCTAssertEqual(fakeTokenDelegate.tokenDidUpdateCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.lastToken, token1)
    XCTAssertEqual(fakeTokenRefresher.updateWithRefreshResultCallCount, 1)

    do {
      let followUp = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(followUp, token1)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeTokenDelegate.lastToken, token1)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 2)
    XCTAssertEqual(fakeStorage.getTokenCallCount, 2)
  }

  func testGetToken_WhenForcedFailsDuringCommit_DoesNotPinStaleStorage() async {
    let staleStoredToken = validToken()
    let freshToken = validToken()
    let providerError = NSError(domain: "AppCheckCoreTests", code: -7, userInfo: nil)
    let storedToken = LockedBox<AppCheckCoreToken?>(staleStoredToken)
    let setTokenGate = AsyncGate<AppCheckCoreToken?>()
    defer { setTokenGate.open(freshToken) }
    let firstProviderCall = OnceFlag()
    let unforcedStarted = expectation(description: "unforced task started")
    let unforcedFinished = LockedBox(false)

    fakeStorage.getTokenHandler = { storedToken.get() }
    fakeStorage.setTokenHandler = { token in
      let result = await setTokenGate.wait()
      storedToken.set(token)
      return result
    }
    fakeAppCheckProvider.getTokenHandler = { completion in
      if firstProviderCall.tryFire() {
        completion(freshToken, nil)
      } else {
        completion(nil, providerError)
      }
    }

    let firstForcedTask = Task {
      try await self.appCheck.token(forcingRefresh: true)
    }
    await setTokenGate.waitUntilEntered(in: self)

    do {
      _ = try await appCheck.token(forcingRefresh: true)
      XCTFail("Expected error")
    } catch {
      XCTAssertEqual(error as NSError, providerError)
    }

    let unforcedTask = Task.detached { () throws -> (AppCheckCoreToken, AppCheckCoreToken?) in
      unforcedStarted.fulfill()
      let result = try await self.appCheck.token(forcingRefresh: false)
      unforcedFinished.set(true)
      return (result, self.fakeTokenDelegate.lastToken)
    }
    await fulfillment(of: [unforcedStarted], timeout: 5.0)
    for _ in 0 ..< 10 {
      await Task.yield()
    }
    try? await Task.sleep(nanoseconds: 20_000_000)
    XCTAssertFalse(unforcedFinished.get())
    XCTAssertEqual(fakeStorage.getTokenCallCount, 0)

    setTokenGate.open(freshToken)
    do {
      let firstResult = try await firstForcedTask.value
      let (unforcedResult, delegateToken) = try await unforcedTask.value
      XCTAssertEqual(firstResult, freshToken)
      XCTAssertEqual(unforcedResult, freshToken)
      XCTAssertEqual(delegateToken, freshToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    // `unforcedTask` may start after `firstForcedTask` finishes clearing
    // `ongoingTask` (with `inMemoryToken == nil` due to the bumped
    // generation) and reload `freshToken` from storage once.
    XCTAssertLessThanOrEqual(fakeStorage.getTokenCallCount, 1)

    do {
      let followUp = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(followUp, freshToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(storedToken.get(), freshToken)
    XCTAssertEqual(fakeTokenDelegate.lastToken, freshToken)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 2)
    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
  }

  func testGetToken_WhenForcedFailsWhileCommitQueued_PersistsQueued() async {
    let token1 = validToken()
    let token2 = validToken()
    let providerError = NSError(domain: "AppCheckCoreTests", code: -6, userInfo: nil)
    let setTokenGate = AsyncGate<AppCheckCoreToken?>()
    defer { setTokenGate.open(token1) }
    let gateFirstSetToken = OnceFlag()
    let providerCalls = LockedBox(0)
    let commitClaims = LockedBox(0)
    let firstCommitClaimed = expectation(description: "first commit claimed")
    let secondCommitClaimed = expectation(description: "second commit claimed")
    let appCheck = AppCheckCore(serviceName: kAppName,
                                appCheckProvider: fakeAppCheckProvider,
                                storage: fakeStorage,
                                tokenRefresher: fakeTokenRefresher,
                                settings: fakeSettings,
                                tokenDelegate: fakeTokenDelegate,
                                onCommitClaimed: {
                                  let call = commitClaims.withLock { count -> Int in
                                    count += 1
                                    return count
                                  }
                                  switch call {
                                  case 1:
                                    firstCommitClaimed.fulfill()
                                  case 2:
                                    secondCommitClaimed.fulfill()
                                  default:
                                    XCTFail("Unexpected commit claim: \(call)")
                                  }
                                })
    let storedToken = LockedBox<AppCheckCoreToken?>(nil)

    fakeStorage.getTokenHandler = { storedToken.get() }
    fakeStorage.setTokenHandler = { token in
      if gateFirstSetToken.tryFire() {
        _ = await setTokenGate.wait()
      }
      storedToken.set(token)
      return token
    }
    fakeAppCheckProvider.getTokenHandler = { completion in
      let call = providerCalls.withLock { count -> Int in
        count += 1
        return count
      }
      switch call {
      case 1:
        completion(token1, nil)
      case 2:
        completion(token2, nil)
      default:
        completion(nil, providerError)
      }
    }

    let firstTask = Task {
      try await appCheck.token(forcingRefresh: false)
    }
    await setTokenGate.waitUntilEntered(in: self)
    await fulfillment(of: [firstCommitClaimed], timeout: 5.0)

    let secondTask = Task {
      try await appCheck.token(forcingRefresh: true)
    }
    await fulfillment(of: [secondCommitClaimed], timeout: 5.0)

    do {
      _ = try await appCheck.token(forcingRefresh: true)
      XCTFail("Expected error")
    } catch {
      XCTAssertEqual(error as NSError, providerError)
    }

    setTokenGate.open(token1)
    do {
      let firstResult = try await firstTask.value
      let secondResult = try await secondTask.value
      XCTAssertEqual(firstResult, token1)
      XCTAssertEqual(secondResult, token2)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(storedToken.get(), token2)
    XCTAssertEqual(fakeStorage.lastSetToken, token2)
    XCTAssertEqual(fakeTokenDelegate.lastToken, token2)

    do {
      let followUp = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(followUp, token2)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 3)
  }

  func testGetToken_WhenSupersededStorageMisses_ReusesForcedToken() async {
    let freshToken = validToken()
    let storageGate = AsyncGate<AppCheckCoreToken?>()
    defer { storageGate.open(nil) }
    let gateOnce = OnceFlag()

    fakeStorage.getTokenHandler = {
      if gateOnce.tryFire() {
        return await storageGate.wait()
      }
      return nil
    }
    fakeStorage.setTokenHandler = { token in token }
    fakeAppCheckProvider.tokenToReturn = freshToken

    let unforcedTask = Task {
      try await self.appCheck.token(forcingRefresh: false)
    }
    await storageGate.waitUntilEntered(in: self)

    do {
      let forcedResult = try await appCheck.token(forcingRefresh: true)
      XCTAssertEqual(forcedResult, freshToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    storageGate.open(nil)
    do {
      let unforcedResult = try await unforcedTask.value
      XCTAssertEqual(unforcedResult, freshToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
    XCTAssertEqual(fakeStorage.setTokenCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.tokenDidUpdateCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.lastToken, freshToken)
  }

  func testGetToken_WhenSupersededStorageMissesDuringCommit_ReusesToken() async {
    let freshToken = validToken()
    let storageGate = AsyncGate<AppCheckCoreToken?>()
    defer { storageGate.open(nil) }
    let setTokenGate = AsyncGate<AppCheckCoreToken?>()
    defer { setTokenGate.open(freshToken) }
    let gateGetOnce = OnceFlag()
    let gateSetOnce = OnceFlag()

    fakeStorage.getTokenHandler = {
      if gateGetOnce.tryFire() {
        return await storageGate.wait()
      }
      return nil
    }
    fakeStorage.setTokenHandler = { token in
      if gateSetOnce.tryFire() {
        return await setTokenGate.wait()
      }
      return token
    }
    fakeAppCheckProvider.tokenToReturn = freshToken

    let unforcedTask = Task { () throws -> (AppCheckCoreToken, Int) in
      let token = try await self.appCheck.token(forcingRefresh: false)
      return (token, self.fakeTokenDelegate.tokenDidUpdateCallCount)
    }
    await storageGate.waitUntilEntered(in: self)

    let forcedTask = Task {
      try await self.appCheck.token(forcingRefresh: true)
    }
    await setTokenGate.waitUntilEntered(in: self)

    storageGate.open(nil)
    // Allow `unforcedTask` to resume and coalesce onto `forcedTask`'s in-flight
    // commit before releasing `setTokenGate`; the assertions below remain
    // order-tolerant if `forcedTask` finishes committing first and
    // `unforcedTask` reuses `inMemoryToken`.
    for _ in 0 ..< 10 {
      await Task.yield()
    }
    try? await Task.sleep(nanoseconds: 20_000_000)

    setTokenGate.open(freshToken)
    do {
      let forcedResult = try await forcedTask.value
      let (unforcedResult, delegateCount) = try await unforcedTask.value
      XCTAssertEqual(forcedResult, freshToken)
      XCTAssertEqual(unforcedResult, freshToken)
      XCTAssertEqual(delegateCount, 1)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
    XCTAssertEqual(fakeStorage.setTokenCallCount, 1)
  }

  func testGetToken_WhenDetachedUnforcedFinishesDuringCommit_KeepsCommit() async {
    let staleToken = validToken()
    let freshToken = validToken()
    let storedToken = LockedBox<AppCheckCoreToken?>(staleToken)
    let storageGate = AsyncGate<AppCheckCoreToken?>()
    defer { storageGate.open(staleToken) }
    let setTokenGate = AsyncGate<AppCheckCoreToken?>()
    defer { setTokenGate.open(freshToken) }
    let gateGetOnce = OnceFlag()
    let u2Started = expectation(description: "second unforced task started")
    let u2Finished = LockedBox(false)

    fakeStorage.getTokenHandler = {
      if gateGetOnce.tryFire() {
        return await storageGate.wait()
      }
      return storedToken.get()
    }
    fakeStorage.setTokenHandler = { token in
      let result = await setTokenGate.wait()
      storedToken.set(token)
      return result
    }
    fakeAppCheckProvider.tokenToReturn = freshToken

    let u1Task = Task {
      try await self.appCheck.token(forcingRefresh: false)
    }
    await storageGate.waitUntilEntered(in: self)

    let forcedTask = Task {
      try await self.appCheck.token(forcingRefresh: true)
    }
    await setTokenGate.waitUntilEntered(in: self)

    storageGate.open(staleToken)
    do {
      let u1Result = try await u1Task.value
      XCTAssertEqual(u1Result, staleToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    let u2Task = Task.detached { () throws -> (AppCheckCoreToken, AppCheckCoreToken?, Int) in
      u2Started.fulfill()
      let result = try await self.appCheck.token(forcingRefresh: false)
      u2Finished.set(true)
      return (
        result,
        self.fakeTokenDelegate.lastToken,
        self.fakeTokenDelegate.tokenDidUpdateCallCount
      )
    }
    await fulfillment(of: [u2Started], timeout: 5.0)
    for _ in 0 ..< 10 {
      await Task.yield()
    }
    try? await Task.sleep(nanoseconds: 20_000_000)
    XCTAssertFalse(u2Finished.get())
    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)

    setTokenGate.open(freshToken)
    do {
      let forcedResult = try await forcedTask.value
      let (u2Result, delegateToken, delegateCountAtReturn) = try await u2Task.value
      XCTAssertEqual(forcedResult, freshToken)
      XCTAssertEqual(u2Result, freshToken)
      XCTAssertEqual(delegateToken, freshToken)
      XCTAssertEqual(delegateCountAtReturn, 1)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
    XCTAssertEqual(fakeTokenDelegate.tokenDidUpdateCallCount, 1)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 1)
  }

  func testGetToken_WhenForcedFailsDuringStorageRead_DetachesOngoing() async {
    let staleToken = validToken()
    let freshToken = validToken()
    let providerError = NSError(domain: "AppCheckCoreTests", code: -9, userInfo: nil)
    let storageGate = AsyncGate<AppCheckCoreToken?>()
    defer { storageGate.open(staleToken) }
    let gateGetOnce = OnceFlag()
    let firstProviderCall = OnceFlag()

    fakeStorage.getTokenHandler = {
      if gateGetOnce.tryFire() {
        return await storageGate.wait()
      }
      return nil
    }
    fakeStorage.setTokenHandler = { token in token }
    fakeAppCheckProvider.getTokenHandler = { completion in
      if firstProviderCall.tryFire() {
        completion(nil, providerError)
      } else {
        completion(freshToken, nil)
      }
    }

    let u1Task = Task {
      try await self.appCheck.token(forcingRefresh: false)
    }
    await storageGate.waitUntilEntered(in: self)

    do {
      _ = try await appCheck.token(forcingRefresh: true)
      XCTFail("Expected error")
    } catch {
      XCTAssertEqual(error as NSError, providerError)
    }

    let u2Finished = expectation(description: "second unforced task finished")
    let u2Token = LockedBox<AppCheckCoreToken?>(nil)
    let u2Task = Task {
      defer { u2Finished.fulfill() }
      do {
        let result = try await self.appCheck.token(forcingRefresh: false)
        u2Token.set(result)
      } catch {
        XCTFail("Unexpected error: \(error)")
      }
    }
    await fulfillment(of: [u2Finished], timeout: 5.0)
    XCTAssertEqual(u2Token.get(), freshToken)

    storageGate.open(staleToken)
    await u2Task.value
    do {
      let u1Result = try await u1Task.value
      XCTAssertEqual(u1Result, staleToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    do {
      let followUp = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(followUp, freshToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeStorage.getTokenCallCount, 2)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 2)
    XCTAssertEqual(fakeTokenDelegate.lastToken, freshToken)
  }

  func testGetToken_WhenUnforcedRefreshesAfterCommittedAndFailedForced() async {
    let token1 = validToken()
    let token2 = validToken()
    let providerError = NSError(domain: "AppCheckCoreTests", code: -8, userInfo: nil)
    let storageGate = AsyncGate<AppCheckCoreToken?>()
    defer { storageGate.open(nil) }
    let gateOnce = OnceFlag()
    let providerCalls = LockedBox(0)

    fakeStorage.getTokenHandler = {
      if gateOnce.tryFire() {
        return await storageGate.wait()
      }
      return nil
    }
    fakeStorage.setTokenHandler = { token in token }
    fakeAppCheckProvider.getTokenHandler = { completion in
      let call = providerCalls.withLock { count -> Int in
        count += 1
        return count
      }
      switch call {
      case 1:
        completion(token1, nil)
      case 2:
        completion(nil, providerError)
      default:
        completion(token2, nil)
      }
    }

    let unforcedTask = Task {
      try await self.appCheck.token(forcingRefresh: false)
    }
    await storageGate.waitUntilEntered(in: self)

    do {
      let firstForcedResult = try await appCheck.token(forcingRefresh: true)
      XCTAssertEqual(firstForcedResult, token1)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    do {
      _ = try await appCheck.token(forcingRefresh: true)
      XCTFail("Expected error")
    } catch {
      XCTAssertEqual(error as NSError, providerError)
    }

    storageGate.open(nil)
    do {
      let unforcedResult = try await unforcedTask.value
      XCTAssertEqual(unforcedResult, token2)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(fakeStorage.lastSetToken, token2)
    XCTAssertEqual(fakeTokenDelegate.lastToken, token2)
    XCTAssertEqual(fakeTokenRefresher.updateWithRefreshResultCallCount, 2)

    do {
      let followUp = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(followUp, token2)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeStorage.getTokenCallCount, 1)
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 3)
  }

  func testGetToken_WhenUnforcedRefreshesDuringForced_ForcedKeepsPriority() async {
    let unforcedToken = validToken()
    let forcedToken = validToken()
    let storageGate = AsyncGate<AppCheckCoreToken?>()
    defer { storageGate.open(nil) }
    let providerGate = AsyncGate<AppCheckCoreToken>()
    defer { providerGate.open(forcedToken) }
    let gateOnce = OnceFlag()
    let firstProviderCall = OnceFlag()

    fakeStorage.getTokenHandler = {
      if gateOnce.tryFire() {
        return await storageGate.wait()
      }
      return nil
    }
    fakeStorage.setTokenHandler = { token in token }
    fakeAppCheckProvider.getTokenHandler = { completion in
      if firstProviderCall.tryFire() {
        nonisolated(unsafe) let completion = completion
        Task {
          let token = await providerGate.wait()
          completion(token, nil)
        }
      } else {
        completion(unforcedToken, nil)
      }
    }

    let unforcedTask = Task {
      try await self.appCheck.token(forcingRefresh: false)
    }
    await storageGate.waitUntilEntered(in: self)
    let forcedTask = Task {
      try await self.appCheck.token(forcingRefresh: true)
    }
    await providerGate.waitUntilEntered(in: self)

    storageGate.open(nil)
    do {
      let unforcedResult = try await unforcedTask.value
      XCTAssertEqual(unforcedResult, unforcedToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeTokenDelegate.lastToken, unforcedToken)

    providerGate.open(forcedToken)
    do {
      let forcedResult = try await forcedTask.value
      XCTAssertEqual(forcedResult, forcedToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(fakeStorage.lastSetToken, forcedToken)
    XCTAssertEqual(fakeTokenDelegate.lastToken, forcedToken)
    XCTAssertEqual(fakeTokenDelegate.tokenDidUpdateCallCount, 2)
    do {
      let followUp = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(followUp, forcedToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, 2)
  }

  func testGetToken_ConcurrentForcedAndUnforcedStress() async {
    fakeStorage.getTokenHandler = { [weak fakeStorage] in
      fakeStorage?.lastSetToken
    }
    fakeStorage.setTokenHandler = { token in token }
    fakeAppCheckProvider.getTokenHandler = { completion in
      let token = AppCheckCoreToken(token: UUID().uuidString, expirationDate: .distantFuture)
      completion(token, nil)
    }

    let operationCount = 240
    await withTaskGroup(of: Void.self) { group in
      for index in 0 ..< operationCount {
        let forcingRefresh = index.isMultiple(of: 4)
        group.addTask {
          do {
            let result = try await self.appCheck.token(forcingRefresh: forcingRefresh)
            XCTAssertFalse(result.token.isEmpty)
          } catch {
            XCTFail("Unexpected error: \(error)")
          }
        }
      }
    }

    XCTAssertGreaterThan(fakeAppCheckProvider.getTokenCallCount, 0)

    let providerCallsAtQuiescence = fakeAppCheckProvider.getTokenCallCount
    let storageReadsAtQuiescence = fakeStorage.getTokenCallCount
    do {
      let cachedResult = try await appCheck.token(forcingRefresh: false)
      XCTAssertFalse(cachedResult.token.isEmpty)
      XCTAssertEqual(cachedResult, fakeStorage.lastSetToken)
      XCTAssertEqual(cachedResult, fakeTokenDelegate.lastToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, providerCallsAtQuiescence)
    XCTAssertEqual(fakeStorage.getTokenCallCount, storageReadsAtQuiescence)
  }

  func testGetToken_ConcurrentStressWithFailuresAndAsyncStorage() async {
    let persistedToken = LockedBox<AppCheckCoreToken?>(nil)
    let providerError = internalError()
    let providerCalls = LockedBox(0)
    let initialToken = validToken()

    fakeStorage.getTokenHandler = { persistedToken.get() }
    fakeStorage.setTokenHandler = { token in
      try? await Task.sleep(nanoseconds: 1_000_000)
      persistedToken.set(token)
      return token
    }
    fakeAppCheckProvider.tokenToReturn = initialToken

    do {
      let primedToken = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(primedToken, initialToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
      return
    }
    XCTAssertEqual(persistedToken.get(), initialToken)

    fakeAppCheckProvider.tokenToReturn = nil
    fakeAppCheckProvider.getTokenHandler = { completion in
      let call = providerCalls.withLock { count -> Int in
        count += 1
        return count
      }
      if call.isMultiple(of: 3) {
        completion(nil, providerError)
      } else {
        let token = AppCheckCoreToken(token: UUID().uuidString, expirationDate: .distantFuture)
        completion(token, nil)
      }
    }

    let roundCount = 25
    let operationsPerRound = 8
    var successCount = 0
    var failureCount = 0
    for round in 0 ..< roundCount {
      await withTaskGroup(of: Bool.self) { group in
        for index in 0 ..< operationsPerRound {
          let forcingRefresh = index.isMultiple(of: 2)
          group.addTask {
            try? await Task.sleep(nanoseconds: UInt64(index) * 200_000)
            do {
              let result = try await self.appCheck.token(forcingRefresh: forcingRefresh)
              XCTAssertFalse(result.token.isEmpty)
              return true
            } catch {
              XCTAssertEqual(error as NSError, providerError)
              return false
            }
          }
        }
        for await succeeded in group {
          if succeeded {
            successCount += 1
          } else {
            failureCount += 1
          }
        }
      }

      let expectedPersisted = persistedToken.get()
      XCTAssertNotNil(expectedPersisted, "round \(round)")
      let providerCallsAtQuiescence = fakeAppCheckProvider.getTokenCallCount
      do {
        let cachedResult = try await appCheck.token(forcingRefresh: false)
        XCTAssertEqual(cachedResult, expectedPersisted, "round \(round)")
        XCTAssertEqual(cachedResult, fakeTokenDelegate.lastToken, "round \(round)")
      } catch {
        XCTFail("Unexpected error in round \(round): \(error)")
      }
      XCTAssertEqual(
        fakeAppCheckProvider.getTokenCallCount,
        providerCallsAtQuiescence,
        "round \(round)"
      )
    }

    XCTAssertGreaterThan(successCount, 0)
    XCTAssertGreaterThan(failureCount, 0)
  }

  // MARK: - Helpers

  private func internalError() -> NSError {
    return NSError(domain: "com.internal.error", code: -1, userInfo: nil)
  }

  private func keychainError(file: StaticString = #filePath,
                             line: UInt = #line) -> Error {
    let underlyingError = NSError(domain: "com.google.utilities.keychain",
                                  code: -1,
                                  userInfo: nil)
    let error = AppCheckCoreErrorUtil.keychainError(with: underlyingError)
    XCTAssertEqual(
      (error as NSError).code,
      AppCheckCoreErrorCode.keychain.rawValue,
      file: file,
      line: line
    )
    return error
  }

  private func validToken() -> AppCheckCoreToken {
    return AppCheckCoreToken(token: UUID().uuidString, expirationDate: Date.distantFuture)
  }

  private func soonExpiringToken() -> AppCheckCoreToken {
    let date = Date(timeIntervalSinceNow: 4.5 * 60)
    return AppCheckCoreToken(token: "valid", expirationDate: date)
  }

  private func assertGetToken_WhenCachedTokenIsValid_Success() async {
    let initialCallCount = fakeAppCheckProvider.getTokenCallCount
    let cachedToken = validToken()

    configuredExpectation_GetTokenWhenCacheTokenIsValid(expectedToken: cachedToken)

    do {
      let result = try await appCheck.token(forcingRefresh: false)
      XCTAssertEqual(result, cachedToken)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, initialCallCount)
  }

  private func configuredExpectations_GetTokenWhenNoCache(expectedToken: AppCheckCoreToken) {
    fakeStorage.getTokenHandler = { nil }
    fakeAppCheckProvider.tokenToReturn = expectedToken
    fakeStorage.setTokenHandler = { token in expectedToken }
  }

  private func configuredExpectation_GetTokenWhenCacheTokenIsValid(expectedToken: AppCheckCoreToken) {
    fakeStorage.getTokenHandler = { expectedToken }
  }

  private func configuredExpectations_GetTokenForcingRefreshWhenCacheIsValid(expectedToken: AppCheckCoreToken) {
    fakeAppCheckProvider.tokenToReturn = expectedToken
    fakeStorage.setTokenHandler = { token in expectedToken }
  }

  private func configuredExpectations_GetTokenWhenCachedTokenExpired(expectedToken: AppCheckCoreToken) {
    let cachedToken = AppCheckCoreToken(token: "expired", expirationDate: Date())
    fakeStorage.getTokenHandler = { cachedToken }

    fakeAppCheckProvider.tokenToReturn = expectedToken
    fakeStorage.setTokenHandler = { token in expectedToken }
  }

  private func configuredExpectations_GetTokenWhenError(error: Error, token: AppCheckCoreToken?) {
    fakeStorage.getTokenHandler = { token }
    fakeAppCheckProvider.errorToReturn = error
  }
}
