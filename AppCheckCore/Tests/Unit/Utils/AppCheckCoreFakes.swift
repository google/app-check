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
import Foundation
#if COCOAPODS
  import GoogleUtilities
#else
  import GoogleUtilities_Environment
  import GoogleUtilities_UserDefaults
#endif

class AppCheckCoreStorageFake: NSObject, AppCheckCoreStorageProtocol {
  private let lock = NSLock()
  private var _getTokenHandler: (() async throws -> AppCheckCoreToken?)?
  private var _setTokenHandler: ((AppCheckCoreToken?) async throws -> AppCheckCoreToken?)?
  private var _lastSetToken: AppCheckCoreToken?
  private var _getTokenCallCount = 0
  private var _setTokenCallCount = 0

  var getTokenHandler: (() async throws -> AppCheckCoreToken?)? {
    get { lock.execute { _getTokenHandler } }
    set { lock.execute { _getTokenHandler = newValue } }
  }

  var setTokenHandler: ((AppCheckCoreToken?) async throws -> AppCheckCoreToken?)? {
    get { lock.execute { _setTokenHandler } }
    set { lock.execute { _setTokenHandler = newValue } }
  }

  var lastSetToken: AppCheckCoreToken? {
    get { lock.execute { _lastSetToken } }
    set { lock.execute { _lastSetToken = newValue } }
  }

  var getTokenCallCount: Int {
    lock.execute { _getTokenCallCount }
  }

  var setTokenCallCount: Int {
    lock.execute { _setTokenCallCount }
  }

  func getToken() async throws -> AppCheckCoreToken? {
    let handler: (() async throws -> AppCheckCoreToken?)? = lock.execute {
      _getTokenCallCount += 1
      return _getTokenHandler
    }
    if let handler = handler {
      return try await handler()
    }
    return nil
  }

  func setToken(_ token: AppCheckCoreToken?) async throws -> AppCheckCoreToken? {
    let handler: ((AppCheckCoreToken?) async throws -> AppCheckCoreToken?)? = lock.execute {
      _setTokenCallCount += 1
      _lastSetToken = token
      return _setTokenHandler
    }
    if let handler = handler {
      return try await handler(token)
    }
    return token
  }
}

class AppCheckCoreProviderFake: NSObject, AppCheckCoreProvider {
  private let lock = NSLock()
  private var _tokenToReturn: AppCheckCoreToken?
  private var _errorToReturn: Error?
  private var _limitedUseTokenToReturn: AppCheckCoreToken?
  private var _limitedUseErrorToReturn: Error?
  private var _getTokenHandler: ((@escaping (AppCheckCoreToken?, Error?) -> Void) -> Void)?
  private var _getTokenCallCount = 0
  private var _getLimitedUseTokenCallCount = 0

  var tokenToReturn: AppCheckCoreToken? {
    get { lock.execute { _tokenToReturn } }
    set { lock.execute { _tokenToReturn = newValue } }
  }

  var errorToReturn: Error? {
    get { lock.execute { _errorToReturn } }
    set { lock.execute { _errorToReturn = newValue } }
  }

  var limitedUseTokenToReturn: AppCheckCoreToken? {
    get { lock.execute { _limitedUseTokenToReturn } }
    set { lock.execute { _limitedUseTokenToReturn = newValue } }
  }

  var limitedUseErrorToReturn: Error? {
    get { lock.execute { _limitedUseErrorToReturn } }
    set { lock.execute { _limitedUseErrorToReturn = newValue } }
  }

  var getTokenHandler: ((@escaping (AppCheckCoreToken?, Error?) -> Void) -> Void)? {
    get { lock.execute { _getTokenHandler } }
    set { lock.execute { _getTokenHandler = newValue } }
  }

  var getTokenCallCount: Int {
    lock.execute { _getTokenCallCount }
  }

  var getLimitedUseTokenCallCount: Int {
    lock.execute { _getLimitedUseTokenCallCount }
  }

  func getToken(completion: @escaping (AppCheckCoreToken?, Error?) -> Void) {
    let (handler, token, error): (
      ((@escaping (AppCheckCoreToken?, Error?) -> Void) -> Void)?,
      AppCheckCoreToken?,
      Error?
    ) = lock.execute {
      _getTokenCallCount += 1
      return (_getTokenHandler, _tokenToReturn, _errorToReturn)
    }
    if let handler = handler {
      handler(completion)
    } else {
      completion(token, error)
    }
  }

  func getLimitedUseToken(completion: @escaping (AppCheckCoreToken?, Error?) -> Void) {
    let (token, error): (AppCheckCoreToken?, Error?) = lock.execute {
      _getLimitedUseTokenCallCount += 1
      return (_limitedUseTokenToReturn, _limitedUseErrorToReturn)
    }
    completion(token, error)
  }
}

class AppCheckCoreTokenRefresherFake: NSObject, AppCheckCoreTokenRefresherProtocol {
  private let lock = NSLock()
  private var _updateWithRefreshResultCallCount = 0
  var tokenRefreshHandler: AppCheckCoreTokenRefreshBlock?
  var lastToken: AppCheckCoreToken?
  var lastUpdateStateTokenHandler: AppCheckCoreTokenRefreshBlock?

  var updateWithRefreshResultCallCount: Int {
    lock.execute { _updateWithRefreshResultCallCount }
  }

  func updateWithRefreshResult(_ refreshResult: AppCheckCoreTokenRefreshResult) {
    lock.execute {
      _updateWithRefreshResultCallCount += 1
    }
  }
}

class AppCheckCoreSettingsFake: NSObject, AppCheckCoreSettingsProtocol {
  var isTokenAutoRefreshEnabled: Bool = true
}

class AppCheckCoreTokenDelegateFake: NSObject, AppCheckCoreTokenDelegate {
  private let lock = NSLock()
  private var _tokenDidUpdateCallCount = 0
  private var _lastToken: AppCheckCoreToken?

  var tokenDidUpdateCallCount: Int {
    lock.execute { _tokenDidUpdateCallCount }
  }

  var lastToken: AppCheckCoreToken? {
    lock.execute { _lastToken }
  }

  func tokenDidUpdate(_ token: AppCheckCoreToken, serviceName: String) {
    lock.execute {
      _tokenDidUpdateCallCount += 1
      _lastToken = token
    }
  }
}

class AppCheckCoreFakeTimer: NSObject, AppCheckCoreTimerProtocol {
  var handler: (() -> Void)?
  var createHandler: ((Date) -> Void)?
  var isInvalidated = false
  var fireDate: Date?

  func fakeTimerProvider() -> AppCheckCoreTimerProvider {
    return { fireDate, queue, handler in
      self.fireDate = fireDate
      self.handler = handler
      self.createHandler?(fireDate)
      return self
    }
  }

  func start() {
    // do nothing
  }

  func invalidate() {
    isInvalidated = true
  }

  func fire() {
    handler?()
  }
}

class AppCheckCoreKeychainStorageFake: GULKeychainStorage {
  var keychainError: Error?
  var storedObject: NSSecureCoding?

  init() {
    super.init(service: "test")
  }

  override func getObjectForKey(_ key: String,
                                objectClass: AnyClass,
                                accessGroup: String?,
                                completionHandler: @escaping ((any NSSecureCoding)?, Error?)
                                  -> Void) {
    if let error = keychainError {
      completionHandler(nil, error)
    } else {
      completionHandler(storedObject, nil)
    }
  }

  override func setObject(_ object: any NSSecureCoding,
                          forKey key: String,
                          accessGroup: String?,
                          completionHandler: @escaping ((any NSSecureCoding)?, Error?) -> Void) {
    if let error = keychainError {
      completionHandler(nil, error)
    } else {
      storedObject = object
      completionHandler(object, nil)
    }
  }

  override func removeObject(forKey key: String,
                             accessGroup: String?,
                             completionHandler: @escaping (Error?) -> Void) {
    if let error = keychainError {
      completionHandler(error)
    } else {
      storedObject = nil
      completionHandler(nil)
    }
  }
}
