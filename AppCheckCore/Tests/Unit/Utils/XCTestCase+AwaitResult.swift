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
import XCTest

/// Holds the result of an operation that runs in a separate task.
private final class ResultBox<T>: @unchecked Sendable {
  private let lock = NSLock()
  private var storedResult: Result<T, Error>?

  var result: Result<T, Error>? {
    get {
      lock.lock()
      defer { lock.unlock() }
      return storedResult
    }
    set {
      lock.lock()
      defer { lock.unlock() }
      storedResult = newValue
    }
  }
}

extension XCTestCase {
  /// Runs `operation` and returns its result. If it doesn't finish within `timeout` seconds,
  /// records a test failure and returns `nil` instead of suspending the test forever.
  func awaitResult<T>(timeout: TimeInterval = 5,
                      _ operation: @escaping () async throws -> T) async
    -> Result<T, Error>? {
    let finished = expectation(description: "operation finished")
    let box = ResultBox<T>()
    let task = Task {
      do {
        box.result = try .success(await operation())
      } catch {
        box.result = .failure(error)
      }
      finished.fulfill()
    }
    defer { task.cancel() }
    await fulfillment(of: [finished], timeout: timeout)
    return box.result
  }
}
