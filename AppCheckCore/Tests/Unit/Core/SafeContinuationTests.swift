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

final class SafeContinuationTests: XCTestCase {
  func testTimeoutContinuationCancelsTimerAndReleasesPromptlyOnNormalResume() async throws {
    weak var weakContinuation: SafeContinuation<Int, Error>?

    let value = try await withSafeCheckedThrowingContinuation(
      timeout: 60,
      operationName: "testOperation"
    ) { (continuation: SafeContinuation<Int, Error>) in
      weakContinuation = continuation
      continuation.resume(returning: 42)
    }

    XCTAssertEqual(value, 42)

    // Cancelling the DispatchSourceTimer releases its event handler (which captures
    // `safeContinuation`) asynchronously on the timer queue. Wait briefly for deallocation; if
    // the 60-second timer weren't cancelled, `weakContinuation` would stay alive for 60 seconds.
    let deadline = Date().addingTimeInterval(2)
    while weakContinuation != nil, Date() < deadline {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertNil(
      weakContinuation,
      "SafeContinuation should be deallocated promptly once resumed, without waiting for the timeout."
    )
  }

  func testTimeoutContinuationThrowsOnTimeoutAndIgnoresLateResume() async throws {
    var capturedContinuation: SafeContinuation<Int, Error>?

    let result = await awaitResult {
      try await withSafeCheckedThrowingContinuation(
        timeout: 0.1,
        operationName: "testOperation"
      ) { (continuation: SafeContinuation<Int, Error>) in
        capturedContinuation = continuation
      }
    }

    guard case let .failure(error)? = result else {
      return XCTFail("Expected a timeout error, got \(String(describing: result))")
    }
    XCTAssertEqual((error as NSError).domain, AppCheckCoreErrorDomain)
    XCTAssertEqual(
      error.localizedDescription,
      "testOperation did not call its completion handler within 0.1 seconds."
    )

    // A late resume must be ignored rather than trapping.
    try XCTUnwrap(capturedContinuation).resume(returning: 99)
  }
}
