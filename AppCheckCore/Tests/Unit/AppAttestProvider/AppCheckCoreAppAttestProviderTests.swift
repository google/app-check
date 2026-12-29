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
import DeviceCheck
import XCTest

@available(iOS 14.0, macOS 11.0, tvOS 15.0, watchOS 9.0, *)
class MockAppCheckCoreAppAttestService: NSObject, AppCheckCoreAppAttestService {
  private let lock = NSLock()
  var isSupportedResult = true
  var isSupported: Bool { return isSupportedResult }

  var generateKeyResults: [Result<String, Error>] = []
  private var _generateKeyCallCount = 0
  var generateKeyCallCount: Int {
    lock.withLock { _generateKeyCallCount }
  }

  /// When `true`, `generateKey` keeps its completion handler without calling it.
  var generateKeyNeverCompletes = false
  private var _unansweredGenerateKeyHandlers: [(String?, Error?) -> Void] = []
  var unansweredGenerateKeyHandlers: [(String?, Error?) -> Void] {
    lock.withLock { _unansweredGenerateKeyHandlers }
  }

  func generateKey(completionHandler: @escaping (String?, Error?) -> Void) {
    let result: Result<String, Error>? = lock.withLock {
      _generateKeyCallCount += 1
      if generateKeyNeverCompletes {
        _unansweredGenerateKeyHandlers.append(completionHandler)
        return nil
      }
      return generateKeyResults[_generateKeyCallCount - 1 - _unansweredGenerateKeyHandlers.count]
    }
    guard let result else { return }
    switch result {
    case let .success(keyId): completionHandler(keyId, nil)
    case let .failure(error): completionHandler(nil, error)
    }
  }

  var attestKeyResults: [Result<Data, Error>] = []
  private var _attestKeyCallCount = 0
  var attestKeyCallCount: Int {
    lock.withLock { _attestKeyCallCount }
  }

  var attestKeyArgs: [(keyId: String, clientDataHash: Data)] = []
  /// When `true`, `attestKey` keeps its completion handler without calling it.
  var attestKeyNeverCompletes = false
  /// When set, opened as soon as `attestKey` is entered so concurrent tests can synchronize
  /// without polling.
  var attestKeyEnteredGate: AsyncGate?
  private var _unansweredAttestKeyHandlers: [(Data?, Error?) -> Void] = []
  var unansweredAttestKeyHandlers: [(Data?, Error?) -> Void] {
    lock.withLock { _unansweredAttestKeyHandlers }
  }

  func attestKey(_ keyId: String, clientDataHash: Data,
                 completionHandler: @escaping (Data?, Error?) -> Void) {
    let (result, gate): (Result<Data, Error>?, AsyncGate?) = lock.withLock {
      _attestKeyCallCount += 1
      attestKeyArgs.append((keyId, clientDataHash))
      if attestKeyNeverCompletes {
        _unansweredAttestKeyHandlers.append(completionHandler)
        return (nil, attestKeyEnteredGate)
      }
      let nextResult = attestKeyResults[
        _attestKeyCallCount - 1 - _unansweredAttestKeyHandlers.count
      ]
      return (nextResult, attestKeyEnteredGate)
    }
    if let gate {
      Task { await gate.open() }
    }
    guard let result else { return }
    switch result {
    case let .success(data): completionHandler(data, nil)
    case let .failure(error): completionHandler(nil, error)
    }
  }

  var generateAssertionResults: [Result<Data, Error>] = []
  private var _generateAssertionCallCount = 0
  var generateAssertionCallCount: Int {
    lock.withLock { _generateAssertionCallCount }
  }

  var generateAssertionArgs: [(keyId: String, clientDataHash: Data)] = []
  /// When `true`, `generateAssertion` keeps its completion handler without calling it.
  var generateAssertionNeverCompletes = false
  private var _unansweredGenerateAssertionHandlers: [(Data?, Error?) -> Void] = []
  var unansweredGenerateAssertionHandlers: [(Data?, Error?) -> Void] {
    lock.withLock { _unansweredGenerateAssertionHandlers }
  }

  func generateAssertion(_ keyId: String, clientDataHash: Data,
                         completionHandler: @escaping (Data?, Error?) -> Void) {
    let result: Result<Data, Error>? = lock.withLock {
      _generateAssertionCallCount += 1
      generateAssertionArgs.append((keyId, clientDataHash))
      if generateAssertionNeverCompletes {
        _unansweredGenerateAssertionHandlers.append(completionHandler)
        return nil
      }
      return generateAssertionResults[
        _generateAssertionCallCount - 1 - _unansweredGenerateAssertionHandlers.count
      ]
    }
    guard let result else { return }
    switch result {
    case let .success(data): completionHandler(data, nil)
    case let .failure(error): completionHandler(nil, error)
    }
  }
}

/// Lets a test hold an in-flight operation open until it chooses to release
/// it, so coalescing behavior can be exercised deterministically.
actor AsyncGate {
  private var isOpen = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func wait() async {
    if isOpen { return }
    await withCheckedContinuation { continuation in
      waiters.append(continuation)
    }
  }

  func open() {
    isOpen = true
    let resumable = waiters
    waiters = []
    for continuation in resumable {
      continuation.resume()
    }
  }
}

@available(iOS 14.0, macOS 11.0, tvOS 15.0, watchOS 9.0, *)
class MockAppAttestAPIService: NSObject, AppCheckCoreAppAttestAPIServiceProtocol {
  /// When set, `getRandomChallenge()` blocks until the gate is opened.
  var getRandomChallengeGate: AsyncGate?

  var getRandomChallengeResults: [Result<Data, Error>] = []
  var getRandomChallengeCallCount = 0
  func getRandomChallenge() async throws -> Data {
    let result = getRandomChallengeResults[getRandomChallengeCallCount]
    getRandomChallengeCallCount += 1
    await getRandomChallengeGate?.wait()
    return try result.get()
  }

  var attestKeyResults: [Result<AppCheckCoreAppAttestAttestationResponse, Error>] = []
  var attestKeyCallCount = 0
  var attestKeyArgs: [(attestation: Data, keyId: String, challenge: Data, limitedUse: Bool)] = []
  func attestKey(withAttestation attestation: Data, keyID: String, challenge: Data,
                 limitedUse: Bool) async throws -> AppCheckCoreAppAttestAttestationResponse {
    let result = attestKeyResults[attestKeyCallCount]
    attestKeyCallCount += 1
    attestKeyArgs.append((attestation, keyID, challenge, limitedUse))
    return try result.get()
  }

  var getAppCheckCoreTokenResults: [Result<AppCheckCoreToken, Error>] = []
  var getAppCheckCoreTokenCallCount = 0
  var getAppCheckCoreTokenArgs: [(
    artifact: Data,
    challenge: Data,
    assertion: Data,
    limitedUse: Bool
  )] = []
  func getAppCheckToken(withArtifact artifact: Data, challenge: Data, assertion: Data,
                        limitedUse: Bool) async throws -> AppCheckCoreToken {
    let result = getAppCheckCoreTokenResults[getAppCheckCoreTokenCallCount]
    getAppCheckCoreTokenCallCount += 1
    getAppCheckCoreTokenArgs.append((artifact, challenge, assertion, limitedUse))
    try? await Task.sleep(nanoseconds: 20_000_000)
    return try result.get()
  }
}

@available(iOS 14.0, macOS 11.0, tvOS 15.0, watchOS 9.0, *)
class MockAppAttestKeyIDStorage: NSObject, AppCheckCoreAppAttestKeyIDStorageProtocol {
  var getAppAttestKeyIDResults: [Result<String?, Error>] = []
  var getAppAttestKeyIDCallCount = 0
  func getAppAttestKeyID() async throws -> String? {
    let result = getAppAttestKeyIDResults[getAppAttestKeyIDCallCount]
    getAppAttestKeyIDCallCount += 1
    return try result.get()
  }

  var setAppAttestKeyIDResults: [Result<String?, Error>] = []
  var setAppAttestKeyIDCallCount = 0
  var setAppAttestKeyIDArgs: [String?] = []
  func setAppAttestKeyID(_ keyID: String?) async throws -> String? {
    let result = setAppAttestKeyIDResults[setAppAttestKeyIDCallCount]
    setAppAttestKeyIDCallCount += 1
    setAppAttestKeyIDArgs.append(keyID)
    return try result.get()
  }
}

@available(iOS 14.0, macOS 11.0, tvOS 15.0, watchOS 9.0, *)
class MockAppAttestArtifactStorage: NSObject, AppCheckCoreAppAttestArtifactStorageProtocol {
  var getArtifactResults: [Result<Data?, Error>] = []
  var getArtifactCallCount = 0
  var getArtifactArgs: [String] = []
  func getArtifact(forKey keyID: String) async throws -> Data? {
    let result = getArtifactResults[getArtifactCallCount]
    getArtifactCallCount += 1
    getArtifactArgs.append(keyID)
    return try result.get()
  }

  var setArtifactResults: [Result<Data?, Error>] = []
  var setArtifactCallCount = 0
  var setArtifactArgs: [(artifact: Data?, keyId: String)] = []
  func setArtifact(_ artifact: Data?, forKey keyID: String) async throws -> Data? {
    let result = setArtifactResults[setArtifactCallCount]
    setArtifactCallCount += 1
    setArtifactArgs.append((artifact, keyID))
    return try result.get()
  }
}

@available(iOS 14.0, macOS 11.0, tvOS 15.0, watchOS 9.0, *)
class FakeAppCheckBackoffWrapper: NSObject, AppCheckCoreBackoffWrapperProtocol {
  var isNextOperationAllowed: Bool = true
  var backoffCalledCount = 0
  var defaultErrorHandler: ((Error) -> AppCheckCoreBackoffType)?

  func defaultAppCheckProviderErrorHandler() -> (Error) -> AppCheckCoreBackoffType {
    return { error in .none }
  }

  func applyBackoffToOperation<T>(_ operation: @escaping () async throws -> T,
                                  errorHandler: @escaping (Error)
                                    -> AppCheckCoreBackoffType) async throws -> T {
    backoffCalledCount += 1
    guard isNextOperationAllowed else {
      throw NSError(domain: "FakeBackoff", code: -1, userInfo: nil)
    }
    do {
      return try await operation()
    } catch {
      if let defaultErrorHandler = defaultErrorHandler {
        _ = defaultErrorHandler(error)
      } else {
        _ = errorHandler(error)
      }
      throw error
    }
  }
}

@available(iOS 14.0, macOS 11.0, tvOS 15.0, watchOS 9.0, *)
class AppCheckCoreAppAttestProviderTests: XCTestCase {
  var provider: AppCheckCoreProvider!
  var mockAppCheckCoreAppAttestService: MockAppCheckCoreAppAttestService!
  var mockAPIService: MockAppAttestAPIService!
  var mockStorage: MockAppAttestKeyIDStorage!
  var mockArtifactStorage: MockAppAttestArtifactStorage!
  var fakeBackoffWrapper: FakeAppCheckBackoffWrapper!

  var randomChallenge: Data!
  var randomChallengeHash: Data!

  override func setUp() {
    super.setUp()
    resetMocks()
  }

  func resetMocks() {
    mockAppCheckCoreAppAttestService = MockAppCheckCoreAppAttestService()
    mockAPIService = MockAppAttestAPIService()
    mockStorage = MockAppAttestKeyIDStorage()
    mockArtifactStorage = MockAppAttestArtifactStorage()
    fakeBackoffWrapper = FakeAppCheckBackoffWrapper()

    provider = AppCheckCoreAppAttestProvider(
      appAttestService: mockAppCheckCoreAppAttestService,
      apiService: mockAPIService,
      keyIDStorage: mockStorage,
      artifactStorage: mockArtifactStorage,
      backoffWrapper: fakeBackoffWrapper
    )
    randomChallenge = "random challenge".data(using: .utf8)!
    randomChallengeHash = Data(base64Encoded: "vEq8yE9g+WwfifNqC2wsXN9M3NIDeOKpDBVYLpGbUDY=")!
  }

  override func tearDown() {
    provider = nil
    mockArtifactStorage = nil
    mockStorage = nil
    mockAPIService = nil
    mockAppCheckCoreAppAttestService = nil
    fakeBackoffWrapper = nil
    super.tearDown()
  }

  func dataHashForAssertion(withArtifactData artifact: Data) -> Data {
    var statement = artifact
    statement.append(randomChallenge)
    return AppCheckCoreCryptoUtils.sha256Hash(from: statement)
  }

  func attestationRejectionHTTPError() -> AppCheckCoreHTTPError {
    let response = HTTPURLResponse(
      url: URL(string: "http://localhost")!,
      statusCode: 403,
      httpVersion: "HTTP/1.1",
      headerFields: nil
    )!
    let responseBody = "Could not verify attestation".data(using: .utf8)!
    return AppCheckCoreHTTPError(httpResponse: response, data: responseBody)
  }

  func expectAppAttestAvailabilityToBeCheckedAndNotExistingStoredKeyRequested() {
    mockAppCheckCoreAppAttestService.isSupportedResult = true
    // The real `AppCheckCoreAppAttestKeyIDStorage` signals "no key stored" by
    // throwing `appAttestKeyIDNotFound`, never by returning `nil`. Mirror that
    // here so the suite exercises the actual storage contract.
    mockStorage.getAppAttestKeyIDResults
      .append(.failure(AppCheckCoreErrorUtil.appAttestKeyIDNotFound()))
  }

  func expectAppAttestKeyGeneratedAndAttested(withKeyID keyID: String, attestationData: Data) {
    mockAppCheckCoreAppAttestService.generateKeyResults.append(.success(keyID))
    mockStorage.setAppAttestKeyIDResults.append(.success(keyID))
    mockAPIService.getRandomChallengeResults.append(.success(randomChallenge))
    mockAppCheckCoreAppAttestService.attestKeyResults.append(.success(attestationData))
  }

  func expectAttestationReset() {
    mockStorage.setAppAttestKeyIDResults.append(.success(nil))
    mockArtifactStorage.setArtifactResults.append(.success(nil))
  }

  // MARK: - Initial handshake (attestation)

  func testGetTokenWhenAppAttestIsNotSupported() async {
    mockAppCheckCoreAppAttestService.isSupportedResult = false

    let expectedError = AppCheckCoreErrorUtil.unsupportedAttestationProvider("AppAttestProvider")

    do {
      _ = try await provider.getToken()
      XCTFail("Should throw")
    } catch {
      XCTAssertEqual((error as NSError).code, (expectedError as NSError).code)
    }

    XCTAssertEqual(fakeBackoffWrapper.backoffCalledCount, 1)
    XCTAssertEqual(mockAppCheckCoreAppAttestService.generateKeyCallCount, 0)
    XCTAssertEqual(mockStorage.getAppAttestKeyIDCallCount, 0)
  }

  func testGetToken_WhenNoExistingKey_Success() async throws {
    try await assertGetToken_WhenNoExistingKey_Success()
  }

  func testGetToken_WhenExistingUnregisteredKey_Success() async throws {
    mockAppCheckCoreAppAttestService.isSupportedResult = true

    let existingKeyID = "existingKeyID"
    mockStorage.getAppAttestKeyIDResults.append(.success(existingKeyID))

    mockArtifactStorage.getArtifactResults.append(.success(nil))

    mockAPIService.getRandomChallengeResults.append(.success(randomChallenge))

    let attestationData = "attestation data".data(using: .utf8)!
    mockAppCheckCoreAppAttestService.attestKeyResults.append(.success(attestationData))

    let facToken = AppCheckCoreToken(token: "FAC token", expirationDate: Date())
    let artifactData = "attestation artifact".data(using: .utf8)!
    let attestKeyResponse = AppCheckCoreAppAttestAttestationResponse(
      artifact: artifactData,
      token: facToken
    )
    mockAPIService.attestKeyResults.append(.success(attestKeyResponse))

    mockArtifactStorage.setArtifactResults.append(.success(artifactData))

    let token = try await provider.getToken()

    XCTAssertEqual(token.token, facToken.token)
    XCTAssertEqual(token.expirationDate, facToken.expirationDate)

    XCTAssertEqual(fakeBackoffWrapper.backoffCalledCount, 1)
    XCTAssertEqual(mockAppCheckCoreAppAttestService.generateKeyCallCount, 0)
    XCTAssertEqual(mockStorage.setAppAttestKeyIDCallCount, 0)
    XCTAssertEqual(mockAppCheckCoreAppAttestService.attestKeyArgs.first?.keyId, existingKeyID)
    XCTAssertEqual(
      mockAppCheckCoreAppAttestService.attestKeyArgs.first?.clientDataHash,
      randomChallengeHash
    )

    XCTAssertEqual(mockAPIService.attestKeyArgs.first?.attestation, attestationData)
    XCTAssertEqual(mockAPIService.attestKeyArgs.first?.keyId, existingKeyID)
    XCTAssertEqual(mockAPIService.attestKeyArgs.first?.challenge, randomChallenge)
    XCTAssertEqual(mockAPIService.attestKeyArgs.first?.limitedUse, false)
    XCTAssertEqual(mockArtifactStorage.setArtifactArgs.first?.artifact, artifactData)
    XCTAssertEqual(mockArtifactStorage.setArtifactArgs.first?.keyId, existingKeyID)
  }

  func testGetToken_WhenUnregisteredKeyAndRandomChallengeError() async throws {
    mockAppCheckCoreAppAttestService.isSupportedResult = true
    let existingKeyID = "existingKeyID"
    mockStorage.getAppAttestKeyIDResults.append(.success(existingKeyID))
    mockArtifactStorage.getArtifactResults.append(.success(nil))

    let challengeError = NSError(domain: "testGetToken_WhenRandomChallengeError", code: NSNotFound)
    mockAPIService.getRandomChallengeResults.append(.failure(challengeError))

    do {
      _ = try await provider.getToken()
      XCTFail("Should throw")
    } catch {
      XCTAssertEqual((error as NSError).domain, challengeError.domain)
    }

    XCTAssertEqual(fakeBackoffWrapper.backoffCalledCount, 1)
    XCTAssertEqual(mockStorage.setAppAttestKeyIDCallCount, 0)
    XCTAssertEqual(mockAppCheckCoreAppAttestService.attestKeyCallCount, 0)
    XCTAssertEqual(mockAPIService.attestKeyCallCount, 0)
  }

  func testGetToken_WhenUnregisteredKeyAndKeyAttestationError() async throws {
    mockAppCheckCoreAppAttestService.isSupportedResult = true
    let existingKeyID = "existingKeyID"
    mockStorage.getAppAttestKeyIDResults.append(.success(existingKeyID))
    mockArtifactStorage.getArtifactResults.append(.success(nil))
    mockAPIService.getRandomChallengeResults.append(.success(randomChallenge))

    let attestationError = NSError(domain: "test", code: 0)
    let expectedError = AppCheckCoreErrorUtil.appAttestAttestKeyFailed(
      with: attestationError,
      keyId: existingKeyID,
      clientDataHash: randomChallengeHash
    )
    mockAppCheckCoreAppAttestService.attestKeyResults.append(.failure(attestationError))

    do {
      _ = try await provider.getToken()
      XCTFail("Should throw")
    } catch {
      XCTAssertEqual((error as NSError).code, (expectedError as NSError).code)
    }

    XCTAssertEqual(fakeBackoffWrapper.backoffCalledCount, 1)
    XCTAssertEqual(mockAPIService.attestKeyCallCount, 0)
  }

  func testGetToken_WhenUnregisteredKeyAndKeyAttestationExchangeError() async throws {
    mockAppCheckCoreAppAttestService.isSupportedResult = true
    let existingKeyID = "existingKeyID"
    mockStorage.getAppAttestKeyIDResults.append(.success(existingKeyID))
    mockArtifactStorage.getArtifactResults.append(.success(nil))
    mockAPIService.getRandomChallengeResults.append(.success(randomChallenge))
    let attestationData = "attestation data".data(using: .utf8)!
    mockAppCheckCoreAppAttestService.attestKeyResults.append(.success(attestationData))

    let exchangeError = NSError(domain: "test", code: 0)
    mockAPIService.attestKeyResults.append(.failure(exchangeError))

    do {
      _ = try await provider.getToken()
      XCTFail("Should throw")
    } catch {
      XCTAssertEqual((error as NSError).domain, exchangeError.domain)
    }

    XCTAssertEqual(fakeBackoffWrapper.backoffCalledCount, 1)
  }

  // MARK: - Rejected Attestation

  func testGetToken_WhenAttestationIsRejected_ThenAttestationIsResetAndRetriedOnceSuccess() async throws {
    expectAppAttestAvailabilityToBeCheckedAndNotExistingStoredKeyRequested()

    let keyID1 = "keyID1"
    let attestationData1 = UUID().uuidString.data(using: .utf8)!
    expectAppAttestKeyGeneratedAndAttested(withKeyID: keyID1, attestationData: attestationData1)

    let apiError = attestationRejectionHTTPError()
    mockAPIService.attestKeyResults.append(.failure(apiError))

    expectAttestationReset()
    expectAppAttestAvailabilityToBeCheckedAndNotExistingStoredKeyRequested()

    let keyID2 = "keyID2"
    let attestationData2 = UUID().uuidString.data(using: .utf8)!
    expectAppAttestKeyGeneratedAndAttested(withKeyID: keyID2, attestationData: attestationData2)

    let facToken = AppCheckCoreToken(token: "FAC token", expirationDate: Date())
    let artifactData = "attestation artifact".data(using: .utf8)!
    let attestKeyResponse = AppCheckCoreAppAttestAttestationResponse(
      artifact: artifactData,
      token: facToken
    )
    mockAPIService.attestKeyResults.append(.success(attestKeyResponse))

    mockArtifactStorage.setArtifactResults.append(.success(artifactData))

    let token = try await provider.getToken()

    XCTAssertEqual(token.token, facToken.token)
    XCTAssertEqual(token.expirationDate, facToken.expirationDate)
  }

  func testGetToken_WhenAttestationIsRejected_ThenAttestationIsResetAndRetriedOnceError() async throws {
    expectAppAttestAvailabilityToBeCheckedAndNotExistingStoredKeyRequested()

    let keyID1 = "keyID1"
    let attestationData1 = UUID().uuidString.data(using: .utf8)!
    expectAppAttestKeyGeneratedAndAttested(withKeyID: keyID1, attestationData: attestationData1)

    let apiError = attestationRejectionHTTPError()
    mockAPIService.attestKeyResults.append(.failure(apiError))

    expectAttestationReset()
    expectAppAttestAvailabilityToBeCheckedAndNotExistingStoredKeyRequested()

    let keyID2 = "keyID2"
    let attestationData2 = UUID().uuidString.data(using: .utf8)!
    expectAppAttestKeyGeneratedAndAttested(withKeyID: keyID2, attestationData: attestationData2)

    mockAPIService.attestKeyResults.append(.failure(apiError))

    expectAttestationReset()

    do {
      _ = try await provider.getToken()
      XCTFail("Should throw")
    } catch {
      XCTAssertTrue(error is AppCheckCoreHTTPError)
    }
  }

  func testGetToken_WhenExistingKeyIsRejectedByApple_ThenAttestationIsResetAndRetriedOnce_Success() async throws {
    let invalidKeyError = NSError(
      domain: DCErrorDomain,
      code: DCError.invalidKey.rawValue,
      userInfo: nil
    )
    try await assertAttestationResetAndGetTokenRetryWhenExistingKeyIsRejectedWithAttestationError(
      invalidKeyError
    )

    resetMocks()
    let invalidInputError = NSError(
      domain: DCErrorDomain,
      code: DCError.invalidInput.rawValue,
      userInfo: nil
    )
    try await assertAttestationResetAndGetTokenRetryWhenExistingKeyIsRejectedWithAttestationError(
      invalidInputError
    )
  }

  // MARK: - FAC token refresh (assertion)

  func testGetToken_WhenKeyRegistered_Success() async throws {
    try await assertGetToken_WhenKeyRegistered_Success()
  }

  func testGetToken_WhenKeyRegisteredAndChallengeRequestError() async throws {
    mockAppCheckCoreAppAttestService.isSupportedResult = true
    let existingKeyID = "existingKeyID"
    mockStorage.getAppAttestKeyIDResults.append(.success(existingKeyID))

    let storedArtifact = "storedArtifact".data(using: .utf8)!
    mockArtifactStorage.getArtifactResults.append(.success(storedArtifact))

    let challengeError = NSError(domain: "testGetToken_WhenRandomChallengeError", code: NSNotFound)
    mockAPIService.getRandomChallengeResults.append(.failure(challengeError))

    do {
      _ = try await provider.getToken()
      XCTFail("Should throw")
    } catch {
      XCTAssertEqual((error as NSError).domain, challengeError.domain)
    }

    XCTAssertEqual(mockAppCheckCoreAppAttestService.generateAssertionCallCount, 0)
    XCTAssertEqual(mockAPIService.getAppCheckCoreTokenCallCount, 0)
  }

  func testGetToken_WhenKeyRegisteredAndGenerateAssertionError() async throws {
    mockAppCheckCoreAppAttestService.isSupportedResult = true
    let existingKeyID = "existingKeyID"
    mockStorage.getAppAttestKeyIDResults.append(.success(existingKeyID))

    let storedArtifact = "storedArtifact".data(using: .utf8)!
    mockArtifactStorage.getArtifactResults.append(.success(storedArtifact))

    mockAPIService.getRandomChallengeResults.append(.success(randomChallenge))

    let generateAssertionError = NSError(
      domain: "testGetToken_WhenKeyRegisteredAndGenerateAssertionError",
      code: 0
    )
    let clientDataHash = dataHashForAssertion(withArtifactData: storedArtifact)
    let expectedError = AppCheckCoreErrorUtil.appAttestGenerateAssertionFailed(
      with: generateAssertionError,
      keyId: existingKeyID,
      clientDataHash: clientDataHash
    )

    mockAppCheckCoreAppAttestService.generateAssertionResults
      .append(.failure(generateAssertionError))

    do {
      _ = try await provider.getToken()
      XCTFail("Should throw")
    } catch {
      XCTAssertEqual((error as NSError).code, (expectedError as NSError).code)
    }

    XCTAssertEqual(mockAPIService.getAppCheckCoreTokenCallCount, 0)
  }

  func testGetToken_WhenKeyRegisteredAndTokenExchangeRequestError() async throws {
    mockAppCheckCoreAppAttestService.isSupportedResult = true
    let existingKeyID = "existingKeyID"
    mockStorage.getAppAttestKeyIDResults.append(.success(existingKeyID))

    let storedArtifact = "storedArtifact".data(using: .utf8)!
    mockArtifactStorage.getArtifactResults.append(.success(storedArtifact))

    mockAPIService.getRandomChallengeResults.append(.success(randomChallenge))

    let assertion = "generatedAssertion".data(using: .utf8)!
    mockAppCheckCoreAppAttestService.generateAssertionResults.append(.success(assertion))

    let tokenExchangeError = NSError(
      domain: "testGetToken_WhenKeyRegisteredAndTokenExchangeRequestError",
      code: 0
    )
    mockAPIService.getAppCheckCoreTokenResults.append(.failure(tokenExchangeError))

    do {
      _ = try await provider.getToken()
      XCTFail("Should throw")
    } catch {
      XCTAssertEqual((error as NSError).domain, tokenExchangeError.domain)
    }
  }

  // MARK: - Rejected Assertion

  func testGetToken_WhenAssertionIsRejectedByApple_ThenResetToAttestationAndRetryOnceSuccess() async throws {
    let invalidKeyError = NSError(
      domain: DCErrorDomain,
      code: DCError.invalidKey.rawValue,
      userInfo: nil
    )
    try await assertAttestationResetAndGetTokenRetryWhenExistingKeyIsRejectedWithAssertionError(
      invalidKeyError
    )

    resetMocks()
    let invalidInputError = NSError(
      domain: DCErrorDomain,
      code: DCError.invalidInput.rawValue,
      userInfo: nil
    )
    try await assertAttestationResetAndGetTokenRetryWhenExistingKeyIsRejectedWithAssertionError(
      invalidInputError
    )

    resetMocks()
    let systemFailureError = NSError(
      domain: DCErrorDomain,
      code: DCError.unknownSystemFailure.rawValue,
      userInfo: nil
    )
    try await assertAttestationResetAndGetTokenRetryWhenExistingKeyIsRejectedWithAssertionError(
      systemFailureError
    )
  }

  // MARK: - Request merging

  func testGetToken_WhenCalledSeveralTimesSuccess_ThenThereIsOnlyOneOngoingHandshake() async throws {
    mockAppCheckCoreAppAttestService.isSupportedResult = true
    let existingKeyID = "existingKeyID"
    mockStorage.getAppAttestKeyIDResults.append(.success(existingKeyID))

    let storedArtifact = "storedArtifact".data(using: .utf8)!
    mockArtifactStorage.getArtifactResults.append(.success(storedArtifact))

    mockAPIService.getRandomChallengeResults.append(.success(randomChallenge))

    let assertion = "generatedAssertion".data(using: .utf8)!
    mockAppCheckCoreAppAttestService.generateAssertionResults.append(.success(assertion))

    let facToken = AppCheckCoreToken(token: "FAC token", expirationDate: Date())
    mockAPIService.getAppCheckCoreTokenResults.append(.success(facToken))

    let callsCount = 10
    async let results = withTaskGroup(of: AppCheckCoreToken?.self) { group in
      for _ in 0 ..< callsCount {
        group.addTask {
          try? await self.provider.getToken()
        }
      }
      var tokens = [AppCheckCoreToken?]()
      for await token in group {
        tokens.append(token)
      }
      return tokens
    }

    let tokens = await results
    for token in tokens {
      XCTAssertEqual(token?.token, facToken.token)
      XCTAssertEqual(token?.expirationDate, facToken.expirationDate)
    }

    XCTAssertEqual(mockStorage.getAppAttestKeyIDCallCount, 1)
    XCTAssertEqual(mockArtifactStorage.getArtifactCallCount, 1)
    XCTAssertEqual(mockAPIService.getRandomChallengeCallCount, 1)
    XCTAssertEqual(mockAppCheckCoreAppAttestService.generateAssertionCallCount, 1)
    XCTAssertEqual(mockAPIService.getAppCheckCoreTokenCallCount, 1)
  }

  func testGetToken_WhenCalledSeveralTimesError_ThenThereIsOnlyOneOngoingHandshake() async throws {
    mockAppCheckCoreAppAttestService.isSupportedResult = true
    let existingKeyID = "existingKeyID"
    mockStorage.getAppAttestKeyIDResults.append(.success(existingKeyID))

    let storedArtifact = "storedArtifact".data(using: .utf8)!
    mockArtifactStorage.getArtifactResults.append(.success(storedArtifact))

    mockAPIService.getRandomChallengeResults.append(.success(randomChallenge))

    let assertion = "generatedAssertion".data(using: .utf8)!
    mockAppCheckCoreAppAttestService.generateAssertionResults.append(.success(assertion))

    let assertionRequestError = NSError(domain: "test", code: 0)
    mockAPIService.getAppCheckCoreTokenResults.append(.failure(assertionRequestError))

    let callsCount = 10
    async let results = withTaskGroup(of: Error?.self) { group in
      for _ in 0 ..< callsCount {
        group.addTask {
          do {
            _ = try await self.provider.getToken()
            return nil
          } catch {
            return error
          }
        }
      }
      var errors = [Error?]()
      for await error in group {
        errors.append(error)
      }
      return errors
    }

    let errors = await results
    for error in errors {
      XCTAssertEqual((error as NSError?)?.domain, assertionRequestError.domain)
    }

    XCTAssertEqual(mockStorage.getAppAttestKeyIDCallCount, 1)
    XCTAssertEqual(mockArtifactStorage.getArtifactCallCount, 1)
    XCTAssertEqual(mockAPIService.getRandomChallengeCallCount, 1)
    XCTAssertEqual(mockAppCheckCoreAppAttestService.generateAssertionCallCount, 1)
    XCTAssertEqual(mockAPIService.getAppCheckCoreTokenCallCount, 1)
  }

  // MARK: - Backoff tests

  func testGetTokenBackoff() async {
    fakeBackoffWrapper.isNextOperationAllowed = false

    do {
      _ = try await provider.getToken()
      XCTFail("Should throw")
    } catch {
      XCTAssertEqual((error as NSError).domain, "FakeBackoff")
    }

    XCTAssertEqual(fakeBackoffWrapper.backoffCalledCount, 1)
    XCTAssertEqual(mockAppCheckCoreAppAttestService.generateKeyCallCount, 0)
    XCTAssertEqual(mockStorage.getAppAttestKeyIDCallCount, 0)
  }

  // MARK: - Helpers

  func assertGetToken_WhenNoExistingKey_Success() async throws {
    expectAppAttestAvailabilityToBeCheckedAndNotExistingStoredKeyRequested()

    let generatedKeyID = "generatedKeyID"
    mockAppCheckCoreAppAttestService.generateKeyResults.append(.success(generatedKeyID))

    mockStorage.setAppAttestKeyIDResults.append(.success(generatedKeyID))

    mockAPIService.getRandomChallengeResults.append(.success(randomChallenge))

    let attestationData = "attestation data".data(using: .utf8)!
    mockAppCheckCoreAppAttestService.attestKeyResults.append(.success(attestationData))

    let facToken = AppCheckCoreToken(token: "FAC token", expirationDate: Date())
    let artifactData = "attestation artifact".data(using: .utf8)!
    let attestKeyResponse = AppCheckCoreAppAttestAttestationResponse(
      artifact: artifactData,
      token: facToken
    )
    mockAPIService.attestKeyResults.append(.success(attestKeyResponse))

    mockArtifactStorage.setArtifactResults.append(.success(artifactData))

    let token = try await provider.getToken()

    XCTAssertEqual(token.token, facToken.token)
    XCTAssertEqual(token.expirationDate, facToken.expirationDate)
  }

  func assertGetToken_WhenKeyRegistered_Success() async throws {
    mockAppCheckCoreAppAttestService.isSupportedResult = true
    let existingKeyID = UUID().uuidString
    mockStorage.getAppAttestKeyIDResults.append(.success(existingKeyID))

    let storedArtifact = UUID().uuidString.data(using: .utf8)!
    mockArtifactStorage.getArtifactResults.append(.success(storedArtifact))

    mockAPIService.getRandomChallengeResults.append(.success(randomChallenge))

    let assertion = UUID().uuidString.data(using: .utf8)!
    mockAppCheckCoreAppAttestService.generateAssertionResults.append(.success(assertion))

    let facToken = AppCheckCoreToken(token: UUID().uuidString, expirationDate: Date())
    mockAPIService.getAppCheckCoreTokenResults.append(.success(facToken))

    let token = try await provider.getToken()

    XCTAssertEqual(token.token, facToken.token)
    XCTAssertEqual(token.expirationDate, facToken.expirationDate)
  }

  func assertAttestationResetAndGetTokenRetryWhenExistingKeyIsRejectedWithAttestationError(_ error: NSError) async throws {
    mockAppCheckCoreAppAttestService.isSupportedResult = true
    let existingKeyID = "existingKeyID"
    mockStorage.getAppAttestKeyIDResults.append(.success(existingKeyID))

    mockArtifactStorage.getArtifactResults.append(.success(nil))

    mockAPIService.getRandomChallengeResults.append(.success(randomChallenge))

    mockAppCheckCoreAppAttestService.attestKeyResults.append(.failure(error))

    expectAttestationReset()
    expectAppAttestAvailabilityToBeCheckedAndNotExistingStoredKeyRequested()

    let newKeyID = "newKeyID"
    let attestationData = UUID().uuidString.data(using: .utf8)!
    expectAppAttestKeyGeneratedAndAttested(withKeyID: newKeyID, attestationData: attestationData)

    let appCheckToken = AppCheckCoreToken(token: "App Check Token", expirationDate: Date())
    let artifactData = "attestation artifact".data(using: .utf8)!
    let attestKeyResponse = AppCheckCoreAppAttestAttestationResponse(
      artifact: artifactData,
      token: appCheckToken
    )
    mockAPIService.attestKeyResults.append(.success(attestKeyResponse))

    mockArtifactStorage.setArtifactResults.append(.success(artifactData))

    let token = try await provider.getToken()

    XCTAssertEqual(token.token, appCheckToken.token)
    XCTAssertEqual(token.expirationDate, appCheckToken.expirationDate)
  }

  func assertAttestationResetAndGetTokenRetryWhenExistingKeyIsRejectedWithAssertionError(_ error: NSError) async throws {
    mockAppCheckCoreAppAttestService.isSupportedResult = true
    let existingKeyID = "existingKeyID"
    mockStorage.getAppAttestKeyIDResults.append(.success(existingKeyID))

    let storedArtifact = "storedArtifact".data(using: .utf8)!
    mockArtifactStorage.getArtifactResults.append(.success(storedArtifact))

    mockAPIService.getRandomChallengeResults.append(.success(randomChallenge))

    mockAppCheckCoreAppAttestService.generateAssertionResults.append(.failure(error))

    expectAttestationReset()

    // Assert that attestation is tried successfully.
    try await assertGetToken_WhenNoExistingKey_Success()
  }

  // MARK: - Concurrent request handling (coalescing)

  /// Documented contract (docs/providers/app-attest.md, "Concurrent Request
  /// Handling"): a limited-use request chains behind an in-flight operation.
  /// If that in-flight operation fails, the chaining caller must fail with the
  /// same error. Objective-C got this from `.thenOn`, which only runs on
  /// success, so the rejection propagated to the chained caller.
  func testGetToken_WhenChainedBehindFailingOperation_ThenFailsWithSameError() async throws {
    let gate = AsyncGate()
    mockAPIService.getRandomChallengeGate = gate

    let networkError = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut, userInfo: nil)

    // First (standard) sequence: fresh install -> generate key -> challenge fails.
    mockAppCheckCoreAppAttestService.isSupportedResult = true
    mockStorage.getAppAttestKeyIDResults
      .append(.failure(AppCheckCoreErrorUtil.appAttestKeyIDNotFound()))
    mockAppCheckCoreAppAttestService.generateKeyResults.append(.success("key_id"))
    mockStorage.setAppAttestKeyIDResults.append(.success("key_id"))
    mockAPIService.getRandomChallengeResults.append(.failure(networkError))

    // Deliberately script a *second*, fully successful sequence. If the
    // chaining caller incorrectly swallows the first error and starts over, it
    // would consume these and succeed - which is exactly what we assert
    // against.
    mockStorage.getAppAttestKeyIDResults
      .append(.failure(AppCheckCoreErrorUtil.appAttestKeyIDNotFound()))
    mockAppCheckCoreAppAttestService.generateKeyResults.append(.success("key_id_2"))
    mockStorage.setAppAttestKeyIDResults.append(.success("key_id_2"))
    mockAPIService.getRandomChallengeResults.append(.success(randomChallenge))

    // Start the standard request and wait until it is genuinely in flight.
    async let standardResult: AppCheckCoreToken = provider.getToken()
    while mockAPIService.getRandomChallengeCallCount < 1 {
      await Task.yield()
    }

    // Now issue a limited-use request, which must chain behind it.
    async let limitedResult: AppCheckCoreToken = provider.getLimitedUseToken()

    // Give the limited-use request a moment to reach the chaining branch,
    // then let the in-flight operation fail.
    try await Task.sleep(nanoseconds: 50_000_000)
    await gate.open()

    var standardError: NSError?
    do {
      _ = try await standardResult
      XCTFail("Expected the standard request to fail")
    } catch {
      standardError = error as NSError
    }

    var limitedError: NSError?
    do {
      _ = try await limitedResult
      XCTFail("Expected the chained limited-use request to fail with the same error")
    } catch {
      limitedError = error as NSError
    }

    XCTAssertEqual(standardError?.domain, NSURLErrorDomain)
    XCTAssertEqual(standardError?.code, NSURLErrorTimedOut)

    // The chained caller must surface the in-flight failure, not start over.
    XCTAssertEqual(limitedError?.domain, NSURLErrorDomain)
    XCTAssertEqual(limitedError?.code, NSURLErrorTimedOut)

    // And no second attestation sequence should have been attempted.
    XCTAssertEqual(mockAPIService.getRandomChallengeCallCount, 1)
  }

  /// Two concurrent *standard* requests must be coalesced into a single fetch
  /// and both receive the same token.
  func testGetToken_WhenTwoConcurrentStandardRequests_ThenOperationIsCoalesced() async throws {
    let gate = AsyncGate()
    mockAPIService.getRandomChallengeGate = gate

    let keyID = "key_id"
    let attestationData = "attestation".data(using: .utf8)!
    let artifact = "artifact".data(using: .utf8)!
    let expectedToken = AppCheckCoreToken(token: "coalesced_token",
                                          expirationDate: .distantFuture)

    mockAppCheckCoreAppAttestService.isSupportedResult = true
    mockStorage.getAppAttestKeyIDResults
      .append(.failure(AppCheckCoreErrorUtil.appAttestKeyIDNotFound()))
    mockAppCheckCoreAppAttestService.generateKeyResults.append(.success(keyID))
    mockStorage.setAppAttestKeyIDResults.append(.success(keyID))
    mockAPIService.getRandomChallengeResults.append(.success(randomChallenge))
    mockAppCheckCoreAppAttestService.attestKeyResults.append(.success(attestationData))
    mockAPIService.attestKeyResults.append(.success(
      AppCheckCoreAppAttestAttestationResponse(artifact: artifact, token: expectedToken)
    ))
    mockArtifactStorage.setArtifactResults.append(.success(artifact))

    async let firstResult: AppCheckCoreToken = provider.getToken()
    while mockAPIService.getRandomChallengeCallCount < 1 {
      await Task.yield()
    }

    async let secondResult: AppCheckCoreToken = provider.getToken()
    try await Task.sleep(nanoseconds: 50_000_000)
    await gate.open()

    let firstToken = try await firstResult
    let secondToken = try await secondResult

    XCTAssertEqual(firstToken.token, expectedToken.token)
    XCTAssertEqual(secondToken.token, expectedToken.token)

    // Exactly one underlying attestation sequence should have run.
    XCTAssertEqual(mockAPIService.getRandomChallengeCallCount, 1)
    XCTAssertEqual(mockAppCheckCoreAppAttestService.generateKeyCallCount, 1)
  }

  // MARK: - Unanswered App Attest calls

  func testGetToken_WhenAttestKeyNeverCompletes_ThenFailsAndNextRequestAttestsAgain() async throws {
    useShortAppAttestTimeouts()
    let existingKeyID = "existingKeyID"
    mockAppCheckCoreAppAttestService.isSupportedResult = true
    mockStorage.getAppAttestKeyIDResults.append(.success(existingKeyID))
    mockArtifactStorage.getArtifactResults.append(.success(nil))
    mockAPIService.getRandomChallengeResults.append(.success(randomChallenge))
    mockAppCheckCoreAppAttestService.attestKeyNeverCompletes = true

    let result = await awaitResult { try await self.provider.getToken() }

    assertTimeoutError(result, operationName: "DCAppAttestService.attestKey")
    XCTAssertEqual(mockAPIService.attestKeyCallCount, 0)

    // A completion handler that runs after the timeout is ignored.
    let lateHandler = try XCTUnwrap(
      mockAppCheckCoreAppAttestService.unansweredAttestKeyHandlers.first
    )
    lateHandler(Data("late".utf8), nil)

    // The next request starts a new attestation instead of waiting for the unanswered call.
    mockAppCheckCoreAppAttestService.attestKeyNeverCompletes = false
    mockStorage.getAppAttestKeyIDResults.append(.success(existingKeyID))
    mockArtifactStorage.getArtifactResults.append(.success(nil))
    mockAPIService.getRandomChallengeResults.append(.success(randomChallenge))
    let attestationData = Data("attestation data".utf8)
    mockAppCheckCoreAppAttestService.attestKeyResults.append(.success(attestationData))
    let facToken = AppCheckCoreToken(token: "FAC token", expirationDate: Date())
    let artifactData = Data("attestation artifact".utf8)
    mockAPIService.attestKeyResults.append(.success(
      AppCheckCoreAppAttestAttestationResponse(artifact: artifactData, token: facToken)
    ))
    mockArtifactStorage.setArtifactResults.append(.success(artifactData))

    let secondResult = await awaitResult { try await self.provider.getToken() }
    let token = try XCTUnwrap(secondResult).get()

    XCTAssertEqual(token.token, facToken.token)
    XCTAssertEqual(mockAppCheckCoreAppAttestService.attestKeyCallCount, 2)
    XCTAssertEqual(mockAPIService.attestKeyArgs.first?.attestation, attestationData)
  }

  func testGetToken_WhenGenerateAssertionNeverCompletes_ThenFailsAndNextRequestAssertsAgain() async throws {
    useShortAppAttestTimeouts()
    let existingKeyID = "existingKeyID"
    let storedArtifact = Data("storedArtifact".utf8)
    mockAppCheckCoreAppAttestService.isSupportedResult = true
    mockStorage.getAppAttestKeyIDResults.append(.success(existingKeyID))
    mockArtifactStorage.getArtifactResults.append(.success(storedArtifact))
    mockAPIService.getRandomChallengeResults.append(.success(randomChallenge))
    mockAppCheckCoreAppAttestService.generateAssertionNeverCompletes = true

    let result = await awaitResult { try await self.provider.getToken() }

    assertTimeoutError(result, operationName: "DCAppAttestService.generateAssertion")
    XCTAssertEqual(mockAPIService.getAppCheckCoreTokenCallCount, 0)
    // A timeout isn't a rejection, so the attestation isn't reset.
    XCTAssertEqual(mockStorage.setAppAttestKeyIDCallCount, 0)
    XCTAssertEqual(mockArtifactStorage.setArtifactCallCount, 0)

    // A completion handler that runs after the timeout is ignored.
    let lateHandler = try XCTUnwrap(
      mockAppCheckCoreAppAttestService.unansweredGenerateAssertionHandlers.first
    )
    lateHandler(Data("late".utf8), nil)

    mockAppCheckCoreAppAttestService.generateAssertionNeverCompletes = false
    mockStorage.getAppAttestKeyIDResults.append(.success(existingKeyID))
    mockArtifactStorage.getArtifactResults.append(.success(storedArtifact))
    mockAPIService.getRandomChallengeResults.append(.success(randomChallenge))
    let assertion = Data("generatedAssertion".utf8)
    mockAppCheckCoreAppAttestService.generateAssertionResults.append(.success(assertion))
    let facToken = AppCheckCoreToken(token: "FAC token", expirationDate: Date())
    mockAPIService.getAppCheckCoreTokenResults.append(.success(facToken))

    let secondResult = await awaitResult { try await self.provider.getToken() }
    let token = try XCTUnwrap(secondResult).get()

    XCTAssertEqual(token.token, facToken.token)
    XCTAssertEqual(mockAppCheckCoreAppAttestService.generateAssertionCallCount, 2)
    XCTAssertEqual(mockAPIService.getAppCheckCoreTokenArgs.first?.assertion, assertion)
  }

  func testGetToken_WhenGenerateKeyNeverCompletes_ThenFailsAndNextRequestSucceeds() async throws {
    useShortAppAttestTimeouts()
    expectAppAttestAvailabilityToBeCheckedAndNotExistingStoredKeyRequested()
    mockAPIService.getRandomChallengeResults.append(.success(randomChallenge))
    mockAppCheckCoreAppAttestService.generateKeyNeverCompletes = true

    let result = await awaitResult { try await self.provider.getToken() }

    assertTimeoutError(result, operationName: "DCAppAttestService.generateKey")
    XCTAssertEqual(mockStorage.setAppAttestKeyIDCallCount, 0)
    XCTAssertEqual(mockAppCheckCoreAppAttestService.attestKeyCallCount, 0)

    // A completion handler that runs after the timeout is ignored.
    let lateHandler = try XCTUnwrap(
      mockAppCheckCoreAppAttestService.unansweredGenerateKeyHandlers.first
    )
    lateHandler("lateKeyID", nil)
    XCTAssertEqual(mockStorage.setAppAttestKeyIDCallCount, 0)

    // The next request generates a key and completes the attestation.
    mockAppCheckCoreAppAttestService.generateKeyNeverCompletes = false
    expectAppAttestAvailabilityToBeCheckedAndNotExistingStoredKeyRequested()
    let generatedKeyID = "generatedKeyID"
    let attestationData = Data("attestation data".utf8)
    expectAppAttestKeyGeneratedAndAttested(
      withKeyID: generatedKeyID,
      attestationData: attestationData
    )
    let facToken = AppCheckCoreToken(token: "FAC token", expirationDate: Date())
    let artifactData = Data("attestation artifact".utf8)
    mockAPIService.attestKeyResults.append(.success(
      AppCheckCoreAppAttestAttestationResponse(artifact: artifactData, token: facToken)
    ))
    mockArtifactStorage.setArtifactResults.append(.success(artifactData))

    let secondResult = await awaitResult { try await self.provider.getToken() }
    let token = try XCTUnwrap(secondResult).get()

    XCTAssertEqual(token.token, facToken.token)
    XCTAssertEqual(mockAppCheckCoreAppAttestService.generateKeyCallCount, 2)
    XCTAssertEqual(mockStorage.setAppAttestKeyIDArgs, [generatedKeyID])
  }

  /// Requests that wait for an in-flight operation fail with it when an App Attest call never
  /// completes, instead of waiting forever.
  func testGetToken_WhenRequestsWaitForUnansweredAttestKey_ThenAllFail() async throws {
    let coalescingTimeout: TimeInterval = 1
    useShortAppAttestTimeouts(attestKeyTimeout: coalescingTimeout)
    let attestKeyEntered = AsyncGate()
    mockAppCheckCoreAppAttestService.isSupportedResult = true
    mockStorage.getAppAttestKeyIDResults.append(.success("existingKeyID"))
    mockArtifactStorage.getArtifactResults.append(.success(nil))
    mockAPIService.getRandomChallengeResults.append(.success(randomChallenge))
    mockAppCheckCoreAppAttestService.attestKeyNeverCompletes = true
    mockAppCheckCoreAppAttestService.attestKeyEnteredGate = attestKeyEntered

    let provider = try XCTUnwrap(self.provider)
    let result = await awaitResult { () async -> [Result<AppCheckCoreToken, Error>] in
      async let first = Self.tokenResult { try await provider.getToken() }
      await attestKeyEntered.wait()
      async let second = Self.tokenResult { try await provider.getToken() }
      async let limitedUse = Self.tokenResult { try await provider.getLimitedUseToken() }
      return await [first, second, limitedUse]
    }

    let results = try XCTUnwrap(result).get()
    XCTAssertEqual(results.count, 3)
    for tokenResult in results {
      assertTimeoutError(
        tokenResult,
        operationName: "DCAppAttestService.attestKey",
        timeout: coalescingTimeout
      )
    }
    XCTAssertEqual(mockAppCheckCoreAppAttestService.attestKeyCallCount, 1)
  }

  /// The scenario from https://github.com/google/app-check/issues/143, through `AppCheckCore`
  /// with a real `AppCheckCoreBackoffWrapper` to verify that timeout errors don't trigger backoff.
  func testAppCheckCoreToken_WhenAttestKeyNeverCompletes_ThenRequestsFailAndLaterRequestSucceeds() async throws {
    let coalescingTimeout: TimeInterval = 1
    useShortAppAttestTimeouts(
      backoffWrapper: AppCheckCoreBackoffWrapper(),
      attestKeyTimeout: coalescingTimeout
    )
    let appCheck = try AppCheckCore(
      serviceName: "test",
      appCheckProvider: XCTUnwrap(provider),
      storage: AppCheckCoreStorageFake(),
      tokenRefresher: AppCheckCoreTokenRefresherFake(),
      settings: AppCheckCoreSettingsFake(),
      tokenDelegate: nil
    )

    let attestKeyEntered = AsyncGate()
    let generatedKeyID = "generatedKeyID"
    expectAppAttestAvailabilityToBeCheckedAndNotExistingStoredKeyRequested()
    mockAppCheckCoreAppAttestService.generateKeyResults.append(.success(generatedKeyID))
    mockStorage.setAppAttestKeyIDResults.append(.success(generatedKeyID))
    mockAPIService.getRandomChallengeResults.append(.success(randomChallenge))
    mockAppCheckCoreAppAttestService.attestKeyNeverCompletes = true
    mockAppCheckCoreAppAttestService.attestKeyEnteredGate = attestKeyEntered

    let result = await awaitResult { () async -> [Result<AppCheckCoreToken, Error>] in
      async let first = Self.tokenResult { try await appCheck.token(forcingRefresh: false) }
      await attestKeyEntered.wait()
      async let second = Self.tokenResult { try await appCheck.token(forcingRefresh: false) }
      async let forced = Self.tokenResult { try await appCheck.token(forcingRefresh: true) }
      async let limitedUse = Self.tokenResult { try await appCheck.limitedUseToken() }
      return await [first, second, forced, limitedUse]
    }

    let results = try XCTUnwrap(result).get()
    XCTAssertEqual(results.count, 4)
    for tokenResult in results {
      assertTimeoutError(
        tokenResult,
        operationName: "DCAppAttestService.attestKey",
        timeout: coalescingTimeout
      )
    }

    // The next request asks App Attest again and gets a token.
    mockAppCheckCoreAppAttestService.attestKeyNeverCompletes = false
    mockAppCheckCoreAppAttestService.attestKeyEnteredGate = nil
    mockStorage.getAppAttestKeyIDResults.append(.success(generatedKeyID))
    mockArtifactStorage.getArtifactResults.append(.success(nil))
    mockAPIService.getRandomChallengeResults.append(.success(randomChallenge))
    mockAppCheckCoreAppAttestService.attestKeyResults.append(.success(Data("attestation".utf8)))
    let facToken = AppCheckCoreToken(token: "FAC token", expirationDate: .distantFuture)
    let artifactData = Data("attestation artifact".utf8)
    mockAPIService.attestKeyResults.append(.success(
      AppCheckCoreAppAttestAttestationResponse(artifact: artifactData, token: facToken)
    ))
    mockArtifactStorage.setArtifactResults.append(.success(artifactData))

    let laterResult = await awaitResult { try await appCheck.token(forcingRefresh: false) }
    let token = try XCTUnwrap(laterResult).get()

    XCTAssertEqual(token.token, facToken.token)
    XCTAssertEqual(mockAppCheckCoreAppAttestService.attestKeyCallCount, 2)
  }

  // MARK: - Unanswered App Attest call helpers

  /// Short enough for tests to run quickly, and long enough that the mock's answered calls
  /// always finish first. They differ so the tests can check which limit each call uses.
  static let shortAttestKeyTimeout: TimeInterval = 0.2
  static let shortOnDeviceCallTimeout: TimeInterval = 0.3

  func useShortAppAttestTimeouts(backoffWrapper: AppCheckCoreBackoffWrapperProtocol? = nil,
                                 attestKeyTimeout: TimeInterval = shortAttestKeyTimeout,
                                 onDeviceCallTimeout: TimeInterval = shortOnDeviceCallTimeout) {
    provider = AppCheckCoreAppAttestProvider(
      appAttestService: mockAppCheckCoreAppAttestService,
      apiService: mockAPIService,
      keyIDStorage: mockStorage,
      artifactStorage: mockArtifactStorage,
      backoffWrapper: backoffWrapper ?? fakeBackoffWrapper,
      attestKeyTimeout: attestKeyTimeout,
      onDeviceCallTimeout: onDeviceCallTimeout
    )
  }

  static func tokenResult(_ operation: () async throws -> AppCheckCoreToken) async
    -> Result<AppCheckCoreToken, Error> {
    do {
      return try await .success(operation())
    } catch {
      return .failure(error)
    }
  }

  /// Asserts that `result` is the provider's error for an App Attest call that timed out after
  /// `timeout` seconds (defaulting to the limit set by `useShortAppAttestTimeouts()`).
  func assertTimeoutError(_ result: Result<AppCheckCoreToken, Error>?,
                          operationName: String,
                          timeout: TimeInterval? = nil,
                          file: StaticString = #filePath,
                          line: UInt = #line) {
    guard case let .failure(error)? = result else {
      return XCTFail(
        "Expected a timeout error, got \(String(describing: result))",
        file: file,
        line: line
      )
    }
    let expectedTimeout = timeout ?? (
      operationName == "DCAppAttestService.attestKey"
        ? Self.shortAttestKeyTimeout
        : Self.shortOnDeviceCallTimeout
    )
    let underlyingError = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
    XCTAssertEqual(underlyingError?.domain, AppCheckCoreErrorDomain, file: file, line: line)
    XCTAssertEqual(
      underlyingError?.localizedDescription,
      "\(operationName) did not call its completion handler within \(String(format: "%g", expectedTimeout)) seconds.",
      file: file,
      line: line
    )
  }
}
