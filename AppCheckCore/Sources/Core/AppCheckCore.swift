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
  private let dateProvider: @Sendable () -> Date
  private let onCommitClaimed: (@Sendable () -> Void)?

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
    dateProvider = { Date() }
    onCommitClaimed = nil
    super.init()

    tokenRefresher.tokenRefreshHandler = { [weak self] completion in
      self?.periodicTokenRefresh(completion: completion)
    }
  }

  /// Creates an instance with injected dependencies for unit testing.
  ///
  /// - Note: `dateProvider` may be invoked while holding the non-recursive `lock` and must not
  ///   re-enter `AppCheckCore`. `onCommitClaimed` is invoked outside `lock` immediately after a
  ///   provider refresh claims a commit.
  init(serviceName: String,
       appCheckProvider: AppCheckCoreProvider,
       storage: AppCheckCoreStorageProtocol,
       tokenRefresher: AppCheckCoreTokenRefresherProtocol,
       settings: AppCheckCoreSettingsProtocol,
       tokenDelegate: AppCheckCoreTokenDelegate?,
       dateProvider: @escaping @Sendable () -> Date = { Date() },
       onCommitClaimed: (@Sendable () -> Void)? = nil) {
    self.serviceName = serviceName
    self.appCheckProvider = appCheckProvider
    self.storage = storage
    self.tokenRefresher = tokenRefresher
    self.settings = settings
    self.tokenDelegate = tokenDelegate
    self.dateProvider = dateProvider
    self.onCommitClaimed = onCommitClaimed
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

  /// In-flight unforced request or commit task, tagged with a monotonic ID so a
  /// detached task never clears a newer `ongoingTask` in `defer`. Guarded by
  /// `lock`.
  private var ongoingTask: (id: UInt64, task: Task<AppCheckCoreToken, Error>)?
  /// Monotonic ID generator shared by request tasks and commit tasks. Guarded
  /// by `lock`.
  private var nextTaskID: UInt64 = 0
  /// The most recently fetched or loaded token cached in memory. Published only
  /// after persistence (which is non-fatal on failure) and main-queue
  /// notification finish for provider refreshes, or after a valid storage read.
  /// Guarded by `lock`.
  private var inMemoryToken: AppCheckCoreToken?
  /// Monotonic generation bumped on forced refresh invalidation and on every
  /// provider token commit. Guards storage reads (`cacheGeneration ==
  /// startCacheGeneration`) and `inMemoryToken` publication
  /// (`cacheGeneration == expectedGeneration`). Guarded by `lock`.
  private var cacheGeneration: UInt64 = 0
  /// Request ID of the most recent provider refresh that claimed a commit.
  /// Updated only on commit claim (never on forced-refresh start or storage
  /// reads) and checked before claiming, persisting, and notifying so a failed
  /// forced refresh cannot suppress an overlapping valid provider token, while
  /// a newer claimed commit still supersedes stale stages. Guarded by `lock`.
  private var lastCommittedRequestID: UInt64 = 0
  /// Tail of the serialized persistence and notification commit chain, ensuring
  /// `storage.setToken` and `notifyTokenUpdateOnMainQueue` execute strictly in
  /// commit order without holding `lock` across `await`.
  ///
  /// Invariant relied upon by `token(forcingRefresh:)`: whenever
  /// `lastCommitTask != nil`, `ongoingTask?.id == lastCommitTask?.id`. Both are
  /// set together on commit claim, `token(forcingRefresh: true)` preserves
  /// `ongoingTask` while they match, unforced callers return `.wait` instead of
  /// replacing `ongoingTask`, and the tail commit's `defer` clears both
  /// together. Guarded by `lock`.
  private var lastCommitTask: (id: UInt64, task: Task<AppCheckCoreToken, Error>)?
  private let lock = NSLock()
  private let kTokenExpirationThreshold: TimeInterval = 5 * 60 // 5 minutes

  private enum GetTokenAction {
    /// A valid token was already available in `inMemoryToken`.
    case cached(AppCheckCoreToken)
    case wait(Task<AppCheckCoreToken, Error>)
    case run(Task<AppCheckCoreToken, Error>)
  }

  private enum StorageMissAction {
    case cached(AppCheckCoreToken)
    case wait(Task<AppCheckCoreToken, Error>)
    case refresh(UInt64)
  }

  public func token(forcingRefresh: Bool) async throws -> AppCheckCoreToken {
    let action: GetTokenAction = lock.execute {
      if forcingRefresh {
        // The forced refresh path itself bypasses `inMemoryToken`; clearing
        // `inMemoryToken` prevents concurrent or subsequent unforced callers
        // from continuing to serve the pre-refresh `inMemoryToken`, and
        // detaching a non-commit `ongoingTask` (leaving `ongoingTask` intact
        // when it points to an active `lastCommitTask`) keeps it from eclipsing
        // a newer cached token. Preserving an active `lastCommitTask` in
        // `ongoingTask` keeps concurrent unforced reads waiting on the
        // in-flight commit instead of reading stale storage, publishing an
        // unnotified token, or issuing a redundant provider fetch. Persistent
        // `storage` (including `GULKeychainStorage`'s internal `NSCache`, which
        // is populated before the Keychain write even if Keychain persistence
        // fails) is intentionally not cleared on forced refresh to match
        // `main`; when no commit is in flight, a concurrent unforced call may
        // therefore still reload a valid stored token (and if `NSCache` evicts
        // a newer unpersisted token before a forced refresh fails, an unforced
        // read can reload an older persisted token from Keychain). Advancing
        // `cacheGeneration` prevents an in-flight storage read or commit from
        // writing a stale token back into `inMemoryToken` (while an in-flight
        // commit still finishes persisting and notifying unless a newer refresh
        // actually claims a commit).
        self.inMemoryToken = nil
        if self.ongoingTask?.id != self.lastCommitTask?.id {
          self.ongoingTask = nil
        }
        self.cacheGeneration &+= 1
      } else {
        // If not forcing refresh and there is an ongoing task, return it.
        if let ongoing = ongoingTask {
          return .wait(ongoing.task)
        }
        if let cachedToken = inMemoryToken {
          if isTokenValid(cachedToken) {
            return .cached(cachedToken)
          }
          self.inMemoryToken = nil
        }
      }

      self.nextTaskID &+= 1
      let requestID = self.nextTaskID
      let startCacheGeneration = self.cacheGeneration

      // Create a new task and store it only if not forcing refresh.
      let task = Task { () -> AppCheckCoreToken in
        defer {
          if !forcingRefresh {
            self.lock.execute {
              if self.ongoingTask?.id == requestID {
                self.ongoingTask = nil
              }
            }
          }
        }
        return try await self.createRetrieveOrRefreshToken(
          forcingRefresh: forcingRefresh,
          requestID: requestID,
          startCacheGeneration: startCacheGeneration
        )
      }

      if !forcingRefresh {
        self.ongoingTask = (id: requestID, task: task)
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
    let now = dateProvider()
    let isTokenExpiredOrExpiresSoon = token.expirationDate
      .timeIntervalSince(now) < kTokenExpirationThreshold
    if isTokenExpiredOrExpiresSoon {
      return false
    }

    // A token cannot have been received in the future. If it was, the device clock was
    // ahead when it was fetched and its stored dates can't be trusted.
    if token.receivedAtDate.timeIntervalSince(now) > 0 {
      return false
    }

    return true
  }

  private func createRetrieveOrRefreshToken(forcingRefresh: Bool,
                                            requestID: UInt64,
                                            startCacheGeneration: UInt64) async throws
    -> AppCheckCoreToken {
    do {
      return try await getCachedValidToken(
        forcingRefresh: forcingRefresh,
        startCacheGeneration: startCacheGeneration
      )
    } catch {
      var effectiveRequestID = requestID
      if !forcingRefresh {
        let action: StorageMissAction = lock.execute {
          guard cacheGeneration != startCacheGeneration else {
            return .refresh(requestID)
          }
          // Prefer a strictly newer in-flight task (strict `>` guarantees
          // acyclicity) before reading `inMemoryToken`, matching
          // `token(forcingRefresh:)`.
          if let ongoing = ongoingTask, ongoing.id > requestID {
            return .wait(ongoing.task)
          }
          if let cachedToken = inMemoryToken {
            if isTokenValid(cachedToken) {
              return .cached(cachedToken)
            }
            self.inMemoryToken = nil
          }
          // If a newer commit already completed (and was subsequently cleared
          // or invalidated without an active replacement), mint a fresh ID so
          // this new fetch can commit; it then also supersedes any forced
          // refresh still in flight, which returns its token without
          // committing. Otherwise keep `requestID` so any still-uncommitted
          // newer forced refresh keeps priority (and in both cases the `defer`
          // check in `token(forcingRefresh:)` compares the original
          // `requestID`).
          if requestID <= self.lastCommittedRequestID {
            self.nextTaskID &+= 1
            return .refresh(self.nextTaskID)
          }
          return .refresh(requestID)
        }

        switch action {
        case let .cached(cachedToken):
          return cachedToken
        case let .wait(ongoingTask):
          return try await ongoingTask.value
        case let .refresh(refreshRequestID):
          effectiveRequestID = refreshRequestID
        }
      }
      return try await refreshToken(requestID: effectiveRequestID)
    }
  }

  private func getCachedValidToken(forcingRefresh: Bool,
                                   startCacheGeneration: UInt64) async throws -> AppCheckCoreToken {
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
      if cacheGeneration == startCacheGeneration {
        inMemoryToken = token
      }
    }

    return token
  }

  private func refreshToken(requestID: UInt64) async throws -> AppCheckCoreToken {
    let token = try await appCheckProvider.getToken()

    let commitTask: Task<AppCheckCoreToken, Error>? = lock.execute {
      guard requestID > self.lastCommittedRequestID else {
        return nil
      }

      self.lastCommittedRequestID = requestID
      // Advance the generation on provider commits so a concurrent unforced
      // storage read that captured the prior generation cannot overwrite this
      // freshly fetched token; advancing `lastCommittedRequestID` causes any
      // earlier in-flight commit to skip remaining persistence and notification
      // stages.
      self.cacheGeneration &+= 1
      let commitGeneration = self.cacheGeneration
      self.nextTaskID &+= 1
      let commitTaskID = self.nextTaskID
      let previousCommit = self.lastCommitTask?.task
      // Defensive reset: installing the commit task as `ongoingTask` already
      // prevents unforced readers from reading `inMemoryToken` before
      // `notifyTokenUpdateOnMainQueue` overwrites it.
      self.inMemoryToken = nil

      let task = Task<AppCheckCoreToken, Error> {
        defer {
          self.lock.execute {
            if self.ongoingTask?.id == commitTaskID {
              self.ongoingTask = nil
            }
            if self.lastCommitTask?.id == commitTaskID {
              self.lastCommitTask = nil
            }
          }
        }

        if let previousCommit = previousCommit {
          _ = try? await previousCommit.value
        }

        guard self.lock.execute({ self.lastCommittedRequestID == requestID }) else {
          return token
        }

        do {
          _ = try await self.storage.setToken(token)
        } catch {
          #if DEBUG
            let logMessage = "Failed to cache App Check token: \(error)"
            AppCheckCoreLogger.log(
              code: .tokenStorageFailed,
              logLevel: .warning,
              message: logMessage
            )
          #endif
        }

        guard self.lock.execute({ self.lastCommittedRequestID == requestID }) else {
          return token
        }

        let refreshResult = AppCheckCoreTokenRefreshResult(status: .success,
                                                           expirationDate: token.expirationDate,
                                                           receivedAtDate: token.receivedAtDate)

        // Parity with v11: both of these ran inside a bare `FBLPromise.then`,
        // which dispatches onto `FBLPromise.defaultDispatchQueue` (the main
        // queue). They are awaited rather than fire-and-forget — and
        // `inMemoryToken` is published only after they run while `ongoingTask`
        // points to this commit task — so the winning commit (and callers
        // waiting on it) are guaranteed the delegate has already been notified
        // before receiving the token. A superseded refresh (or an unforced
        // caller already coalesced onto a superseded task) intentionally skips
        // any remaining persistence and notification stages (a superseding
        // commit rewrites after any `setToken` already in flight) and returns
        // its fetched token without waiting on the superseding commit.
        await self.notifyTokenUpdateOnMainQueue(
          token,
          refreshResult: refreshResult,
          requestID: requestID,
          expectedGeneration: commitGeneration
        )

        return token
      }

      self.lastCommitTask = (id: commitTaskID, task: task)
      self.ongoingTask = (id: commitTaskID, task: task)
      return task
    }

    guard let commitTask = commitTask else {
      return token
    }

    onCommitClaimed?()

    return try await commitTask.value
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
    refreshResult: AppCheckCoreTokenRefreshResult,
    requestID: UInt64,
    expectedGeneration: UInt64
  ) async {
    // `nonisolated(unsafe)` is an explicit acknowledgement that these cross a
    // queue boundary without compiler-checked isolation. The refresher and
    // delegate are arbitrary caller-supplied objects, so neither can honestly
    // be declared `Sendable` here. This is the same hand-off v11 performed via
    // `dispatch_async` with no synchronization at all, so it is parity rather
    // than a new hazard. `core` is accessed solely under `core.lock`.
    nonisolated(unsafe) let core = self
    nonisolated(unsafe) let tokenRefresher = self.tokenRefresher
    nonisolated(unsafe) let tokenDelegate = self.tokenDelegate
    nonisolated(unsafe) let result = refreshResult
    let serviceName = self.serviceName

    await withCheckedContinuation { continuation in
      DispatchQueue.main.async {
        // Re-check `lastCommittedRequestID == requestID` here to cover the
        // narrow window where a superseding commit claims while this main-queue
        // block is queued.
        let shouldNotify = core.lock.execute {
          core.lastCommittedRequestID == requestID
        }
        if shouldNotify {
          tokenRefresher.updateWithRefreshResult(result)
          tokenDelegate?.tokenDidUpdate(token, serviceName: serviceName)
          core.lock.execute {
            if core.cacheGeneration == expectedGeneration {
              core.inMemoryToken = token
            }
          }
        }
        continuation.resume()
      }
    }
  }
}
