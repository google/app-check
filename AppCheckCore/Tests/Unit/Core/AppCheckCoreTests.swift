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

class AppCheckCoreTests: XCTestCase {
  /// A deterministic, lock-protected async gate for synchronizing concurrent tests without sleeps.
  private final class AsyncGate<T: Sendable>: @unchecked Sendable {
    private enum GateState {
      case closed
      case opened(T)
    }

    private let lock = NSLock()
    private var hasEntered = false
    private var state: GateState = .closed
    private var waiters: [CheckedContinuation<T, Never>] = []
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async -> T {
      await withCheckedContinuation { continuation in
        let (immediateValue, enteredToResume): (T?, [CheckedContinuation<Void, Never>]) =
          lock.execute {
            hasEntered = true
            let toResume = enteredWaiters
            enteredWaiters.removeAll()
            switch state {
            case let .opened(value):
              return (value, toResume)
            case .closed:
              waiters.append(continuation)
              return (nil, toResume)
            }
          }
        for waiter in enteredToResume {
          waiter.resume()
        }
        if let value = immediateValue {
          continuation.resume(returning: value)
        }
      }
    }

    func waitUntilEntered() async {
      await withCheckedContinuation { continuation in
        let alreadyEntered: Bool = lock.execute {
          if hasEntered {
            return true
          }
          enteredWaiters.append(continuation)
          return false
        }
        if alreadyEntered {
          continuation.resume()
        }
      }
    }

    func open(_ value: T) {
      let waitersToResume: [CheckedContinuation<T, Never>] = lock.execute {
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

    let keychainError = AppCheckCoreErrorUtil.keychainError(with: internalError())
    fakeStorage.setTokenHandler = { _ in throw keychainError }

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

    await fulfillment(of: [completionExpectation], timeout: 0.5)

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

    await fulfillment(of: [completionExpectation], timeout: 0.5)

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

    // Request token several times concurrently
    Task {
      await setTokenGate.waitUntilEntered()
      await fulfillment(of: [allTasksStartedExpectation], timeout: 5.0)
      setTokenGate.open(expectedToken)
    }

    await withTaskGroup(of: Void.self) { group in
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

    Task {
      await storageGate.waitUntilEntered()
      await fulfillment(of: [allTasksStartedExpectation], timeout: 5.0)
      storageGate.open(nil)
    }

    await withTaskGroup(of: Void.self) { group in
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
    let keychainError = AppCheckCoreErrorUtil.keychainError(with: internalError())
    fakeStorage.getTokenHandler = { nil }
    fakeStorage.setTokenHandler = { _ in throw keychainError }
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
    let keychainError = AppCheckCoreErrorUtil.keychainError(with: internalError())
    fakeStorage.getTokenHandler = { throw keychainError }
    fakeStorage.setTokenHandler = { _ in throw keychainError }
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

  func testGetToken_WhenForcedRefreshCompletesDuringInFlightUnforcedStorageRead_ThenStaleTokenDoesNotOverwriteCache(
  )
    async {
    let staleToken = validToken()
    let freshToken = validToken()
    let storageGate = AsyncGate<AppCheckCoreToken?>()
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
    await storageGate.waitUntilEntered()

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

  func testGetToken_WhenUnforcedStartsDuringForcedRefresh_ThenStaleStorageTokenDoesNotOverwriteCache(
  )
    async {
    let staleToken = validToken()
    let freshToken = validToken()
    let providerGate = AsyncGate<AppCheckCoreToken>()
    let storageGate = AsyncGate<AppCheckCoreToken?>()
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
    await providerGate.waitUntilEntered()

    let unforcedTask = Task {
      try await self.appCheck.token(forcingRefresh: false)
    }
    await storageGate.waitUntilEntered()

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

  func testGetToken_WhenOlderUnforcedRefreshLandsAfterForcedRefresh_ThenStorageAndDelegateStayConsistent(
  )
    async {
    let olderToken = validToken()
    let newerToken = validToken()
    let providerGate1 = AsyncGate<AppCheckCoreToken>()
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
    await providerGate1.waitUntilEntered()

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
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    XCTAssertEqual(fakeAppCheckProvider.getTokenCallCount, providerCallsAtQuiescence)
    XCTAssertEqual(fakeStorage.getTokenCallCount, storageReadsAtQuiescence)
  }

  // MARK: - Helpers

  private func internalError() -> NSError {
    return NSError(domain: "com.internal.error", code: -1, userInfo: nil)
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
