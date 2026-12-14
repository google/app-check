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

import Foundation

public typealias AppCheckCoreTokenHandler = (AppCheckCoreTokenResult) -> Void

@objc(GACAppCheckProtocol)
public protocol AppCheckCoreProtocol: NSObjectProtocol {
  @objc(tokenForcingRefresh:completion:)
  func token(forcingRefresh: Bool, completion: @escaping AppCheckCoreTokenHandler)

  @objc(limitedUseTokenWithCompletion:)
  func limitedUseToken(completion: @escaping AppCheckCoreTokenHandler)
}

@objc(GACAppCheck)
public class AppCheckCore: NSObject, AppCheckCoreProtocol {
  let serviceName: String
  let appCheckProvider: AppCheckCoreProvider
  let settings: AppCheckCoreSettingsProtocol
  weak var tokenDelegate: AppCheckCoreTokenDelegate?
  let storage: AppCheckCoreStorageProtocol
  let tokenRefresher: AppCheckCoreTokenRefresherProtocol

  @objc(
    initWithServiceName:resourceName:appCheckProvider:settings:tokenDelegate:keychainAccessGroup:
  )
  public init(serviceName: String,
              resourceName: String,
              appCheckProvider: AppCheckCoreProvider,
              settings: AppCheckCoreSettingsProtocol,
              tokenDelegate: AppCheckCoreTokenDelegate?,
              keychainAccessGroup: String?) {
    self.serviceName = serviceName
    self.appCheckProvider = appCheckProvider
    self.settings = settings
    self.tokenDelegate = tokenDelegate
    let tokenKey = "app_check_token.\(serviceName).\(resourceName)"
    storage = AppCheckCoreStorage(tokenKey: tokenKey, accessGroup: keychainAccessGroup)
    let refreshResult = AppCheckCoreTokenRefreshResult(
      status: .never,
      expirationDate: nil,
      receivedAtDate: nil
    )
    tokenRefresher = AppCheckCoreTokenRefresher(refreshResult: refreshResult, settings: settings)
    super.init()

    tokenRefresher.tokenRefreshHandler = { [weak self] completion in
      self?.periodicTokenRefresh(completion: completion)
    }
  }

  init(serviceName: String,
       appCheckProvider: AppCheckCoreProvider,
       storage: AppCheckCoreStorageProtocol,
       tokenRefresher: AppCheckCoreTokenRefresherProtocol,
       settings: AppCheckCoreSettingsProtocol,
       tokenDelegate: AppCheckCoreTokenDelegate?) {
    self.serviceName = serviceName
    self.appCheckProvider = appCheckProvider
    self.storage = storage
    self.tokenRefresher = tokenRefresher
    self.settings = settings
    self.tokenDelegate = tokenDelegate
    super.init()

    self.tokenRefresher.tokenRefreshHandler = { [weak self] completion in
      self?.periodicTokenRefresh(completion: completion)
    }
  }

  private func periodicTokenRefresh(completion: @escaping AppCheckCoreTokenRefreshCompletion) {
    Task {
      let refreshResult: AppCheckCoreTokenRefreshResult
      do {
        let token = try await self.token(forcingRefresh: false)
        refreshResult = AppCheckCoreTokenRefreshResult(status: .success,
                                                       expirationDate: token.expirationDate,
                                                       receivedAtDate: token.receivedAtDate)
      } catch {
        refreshResult = AppCheckCoreTokenRefreshResult(status: .failure,
                                                       expirationDate: nil,
                                                       receivedAtDate: nil)
      }
      // Parity with v11: `-[GACAppCheck periodicTokenRefreshWithCompletion:]`
      // used bare `.then` / `.catch`, so this ran on the main queue.
      //
      // `nonisolated(unsafe)` is an explicit acknowledgement that the result
      // crosses a queue boundary without compiler-checked isolation. That is
      // the same boundary v11 crossed via `dispatch_async`, with the same
      // absence of synchronization, and the value is an immutable holder.
      nonisolated(unsafe) let result = refreshResult
      nonisolated(unsafe) let completion = completion
      DispatchQueue.main.async {
        completion(result)
      }
    }
  }

  private var ongoingTask: Task<AppCheckCoreToken, Error>?
  /// The most recently fetched or loaded token cached in memory.
  /// Guarded by `lock`.
  private var inMemoryToken: AppCheckCoreToken?
  /// Monotonic generation bumped on forced refresh invalidation and when
  /// caching a newly fetched token, preventing stale operations from
  /// overwriting newer cache state. Guarded by `lock`.
  private var cacheGeneration: UInt64 = 0
  private let lock = NSLock()
  private let kTokenExpirationThreshold: TimeInterval = 5 * 60 // 5 minutes

  private enum GetTokenAction {
    /// A valid token was already available in `inMemoryToken`.
    case cached(AppCheckCoreToken)
    case wait(Task<AppCheckCoreToken, Error>)
    case run(Task<AppCheckCoreToken, Error>)
  }

  public func token(forcingRefresh: Bool) async throws -> AppCheckCoreToken {
    let action: GetTokenAction = lock.execute {
      if forcingRefresh {
        // Invalidate the in-memory token synchronously so the forced refresh
        // itself never serves the previous in-memory token (persistent storage
        // behavior is unchanged, so a concurrent unforced call may still reload
        // a valid stored token, matching PR #114 and `main`), and advance the
        // generation so an in-flight operation cannot write a stale token back
        // into memory.
        self.inMemoryToken = nil
        self.cacheGeneration &+= 1
      } else {
        // If not forcing refresh and there is an ongoing task, return it.
        if let ongoing = ongoingTask {
          return .wait(ongoing)
        }
        if let cachedToken = inMemoryToken, isTokenValid(cachedToken) {
          return .cached(cachedToken)
        }
      }

      let generation = self.cacheGeneration

      // Create a new task and store it only if not forcing refresh.
      let task = Task { () -> AppCheckCoreToken in
        defer {
          if !forcingRefresh {
            self.lock.execute {
              self.ongoingTask = nil
            }
          }
        }
        return try await self.createRetrieveOrRefreshToken(
          forcingRefresh: forcingRefresh,
          generation: generation
        )
      }

      if !forcingRefresh {
        self.ongoingTask = task
      }

      return .run(task)
    }

    switch action {
    case let .cached(token):
      return token
    case let .wait(ongoingTask):
      return try await ongoingTask.value
    case let .run(newTask):
      return try await newTask.value
    }
  }

  /// Returns `true` if `token` is not expired/expiring soon and was not
  /// received in the future.
  private func isTokenValid(_ token: AppCheckCoreToken) -> Bool {
    let isTokenExpiredOrExpiresSoon = token.expirationDate
      .timeIntervalSinceNow < kTokenExpirationThreshold
    if isTokenExpiredOrExpiresSoon {
      return false
    }

    // A token cannot have been received in the future. If it was, the device clock was
    // ahead when it was fetched and its stored dates can't be trusted.
    if token.receivedAtDate.timeIntervalSinceNow > 0 {
      return false
    }

    return true
  }

  private func createRetrieveOrRefreshToken(forcingRefresh: Bool,
                                            generation: UInt64) async throws
    -> AppCheckCoreToken {
    do {
      let token = try await getCachedValidToken(
        forcingRefresh: forcingRefresh,
        generation: generation
      )
      return token
    } catch {
      return try await refreshToken(generation: generation)
    }
  }

  private func getCachedValidToken(forcingRefresh: Bool,
                                   generation: UInt64) async throws -> AppCheckCoreToken {
    if forcingRefresh {
      throw AppCheckCoreErrorUtil.cachedTokenNotFound()
    }

    guard let token = try await storage.getToken() else {
      throw AppCheckCoreErrorUtil.cachedTokenNotFound()
    }

    guard isTokenValid(token) else {
      throw AppCheckCoreErrorUtil.cachedTokenExpired()
    }

    lock.execute {
      if cacheGeneration == generation {
        inMemoryToken = token
      }
    }

    return token
  }

  private func refreshToken(generation: UInt64) async throws -> AppCheckCoreToken {
    let token = try await appCheckProvider.getToken()

    let isCurrentGeneration: Bool = lock.execute {
      guard cacheGeneration == generation else {
        return false
      }
      // Advance the generation on provider writes so a concurrent unforced
      // storage read that captured `generation` during a forced refresh cannot
      // overwrite this freshly fetched token with an older stored token.
      cacheGeneration &+= 1
      inMemoryToken = token
      return true
    }

    guard isCurrentGeneration else {
      return token
    }

    do {
      _ = try await storage.setToken(token)
    } catch {
      let logMessage = "Failed to cache App Check token: \(error)"
      AppCheckCoreLogger.log(
        code: .tokenStorageFailed,
        logLevel: .warning,
        message: logMessage
      )
    }

    let refreshResult = AppCheckCoreTokenRefreshResult(status: .success,
                                                       expirationDate: token.expirationDate,
                                                       receivedAtDate: token.receivedAtDate)

    // Parity with v11: both of these ran inside a bare `FBLPromise.then`, which
    // dispatches onto `FBLPromise.defaultDispatchQueue` (the main queue). They
    // are awaited rather than fire-and-forget because the v11 promise only
    // resolved *after* this block completed, so callers were guaranteed the
    // delegate had already been notified by the time they received the token.
    await notifyTokenUpdateOnMainQueue(token, refreshResult: refreshResult)

    return token
  }

  @objc(tokenForcingRefresh:completion:)
  public func token(forcingRefresh: Bool, completion: @escaping AppCheckCoreTokenHandler) {
    Task {
      do {
        let token = try await self.token(forcingRefresh: forcingRefresh)
        Self.deliverOnMainQueue(AppCheckCoreTokenResult(token: token), to: completion)
      } catch {
        Self.deliverOnMainQueue(AppCheckCoreTokenResult(error: error), to: completion)
      }
    }
  }

  public func limitedUseToken() async throws -> AppCheckCoreToken {
    return try await appCheckProvider.getLimitedUseToken()
  }

  @objc(limitedUseTokenWithCompletion:)
  public func limitedUseToken(completion: @escaping AppCheckCoreTokenHandler) {
    Task {
      do {
        let token = try await self.limitedUseToken()
        Self.deliverOnMainQueue(AppCheckCoreTokenResult(token: token), to: completion)
      } catch {
        Self.deliverOnMainQueue(AppCheckCoreTokenResult(error: error), to: completion)
      }
    }
  }

  // MARK: - Main-queue delivery (v11 parity)

  /// Delivers a completion handler on the main queue.
  ///
  /// In v11 every public completion handler was invoked from a bare
  /// `FBLPromise` `.then` / `.catch`, which dispatches onto
  /// `FBLPromise.defaultDispatchQueue`. That default is `dispatch_get_main_queue()`
  /// (set in `+[FBLPromise initialize]`) and is never reassigned by this library
  /// or its known consumers, so handlers were always delivered on the main
  /// queue — and always asynchronously, since `FBLPromise` used an
  /// unconditional `dispatch_group_async` with no same-queue fast path.
  ///
  /// `DispatchQueue.main.async` is used rather than `MainActor.run` to reproduce
  /// that "always async" behavior exactly, including when the caller is already
  /// on the main thread.
  ///
  /// Note this applies only to the completion-handler API. The `async` variants
  /// resume on the cooperative pool as normal; `async` callers are expected to
  /// hop to the main actor themselves, and forcing a hop would be a new
  /// divergence rather than parity.
  static func deliverOnMainQueue<T: Sendable>(_ result: T,
                                              to completion: @escaping (T) -> Void) {
    // See the note in `notifyTokenUpdateOnMainQueue` — the caller's handler crosses
    // the same queue boundary v11 crossed, and the handler is arbitrary
    // caller-supplied code that cannot be declared `Sendable` on their behalf.
    nonisolated(unsafe) let completion = completion
    DispatchQueue.main.async {
      completion(result)
    }
  }

  static func deliverOnMainQueue<T: Sendable, E: Sendable>(_ result: T,
                                                           error: E?,
                                                           to completion: @escaping (T, E?)
                                                             -> Void) {
    nonisolated(unsafe) let completion = completion
    DispatchQueue.main.async {
      completion(result, error)
    }
  }

  /// Notifies the token refresher and token delegate on the main queue.
  ///
  /// Mirrors the v11 bare `.then` in `-[GACAppCheck refreshToken]`, which ran
  /// both of these on the main queue before resolving the promise. Suspends
  /// until they have run so that ordering relative to the returned token is
  /// preserved.
  private func notifyTokenUpdateOnMainQueue(
    _ token: AppCheckCoreToken,
    refreshResult: AppCheckCoreTokenRefreshResult
  ) async {
    // `nonisolated(unsafe)` is an explicit acknowledgement that these cross a
    // queue boundary without compiler-checked isolation. The refresher and
    // delegate are arbitrary caller-supplied objects, so neither can honestly
    // be declared `Sendable` here. This is the same hand-off v11 performed via
    // `dispatch_async` with no synchronization at all, so it is parity rather
    // than a new hazard.
    nonisolated(unsafe) let tokenRefresher = self.tokenRefresher
    nonisolated(unsafe) let tokenDelegate = self.tokenDelegate
    nonisolated(unsafe) let result = refreshResult
    let serviceName = self.serviceName

    await withCheckedContinuation { continuation in
      DispatchQueue.main.async {
        tokenRefresher.updateWithRefreshResult(result)
        tokenDelegate?.tokenDidUpdate(token, serviceName: serviceName)
        continuation.resume()
      }
    }
  }
}
