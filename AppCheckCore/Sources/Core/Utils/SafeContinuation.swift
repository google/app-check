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

/// A wrapper around `CheckedContinuation` that ensures it is resumed exactly once.
/// If the underlying completion block is invoked multiple times (e.g. by a misbehaving
/// third-party provider), subsequent resumes are safely ignored instead of trapping.
/// Note: Like `CheckedContinuation`, this does not enforce that a resume is ever
/// called. If the underlying block never invokes the handler, the awaiting task will hang;
/// use `withSafeCheckedThrowingContinuation(timeout:operationName:_:)` to bound the wait.
public final class SafeContinuation<T: Sendable, E: Error>: @unchecked Sendable {
  private var continuation: CheckedContinuation<T, E>?
  private var timeoutTimer: DispatchSourceTimer?
  private let lock = NSLock()

  init(_ continuation: CheckedContinuation<T, E>, timeoutTimer: DispatchSourceTimer? = nil) {
    self.continuation = continuation
    self.timeoutTimer = timeoutTimer
  }

  public func resume(returning value: T) {
    let (cont, timer) = takeContinuation()
    timer?.cancel()
    cont?.resume(returning: value)
  }

  public func resume(throwing error: E) {
    let (cont, timer) = takeContinuation()
    timer?.cancel()
    cont?.resume(throwing: error)
  }

  private func takeContinuation() -> (CheckedContinuation<T, E>?, DispatchSourceTimer?) {
    lock.lock()
    let cont = continuation
    let timer = timeoutTimer
    continuation = nil
    timeoutTimer = nil
    lock.unlock()
    return (cont, timer)
  }
}

public func withSafeCheckedThrowingContinuation<T: Sendable>(_ body: (SafeContinuation<T, Error>)
  -> Void) async throws -> T {
  return try await withCheckedThrowingContinuation { continuation in
    let safeContinuation = SafeContinuation(continuation)
    body(safeContinuation)
  }
}

/// Like `withSafeCheckedThrowingContinuation(_:)`, but throws a timeout error if `body` doesn't
/// resume the continuation within `timeout` seconds.
///
/// Use this for system APIs that don't guarantee their completion handler is called, so a
/// missing callback fails the request instead of suspending the caller forever. If the
/// completion handler runs after the timeout, its result is ignored.
///
/// - Parameters:
///   - timeout: The number of seconds to wait for `body` to resume the continuation.
///   - operationName: The name of the wrapped call, used in the timeout error's description.
func withSafeCheckedThrowingContinuation<T: Sendable>(timeout: TimeInterval,
                                                      operationName: String,
                                                      _ body: (SafeContinuation<T, Error>)
                                                        -> Void) async throws -> T {
  return try await withCheckedThrowingContinuation { continuation in
    let timer = DispatchSource.makeTimerSource(queue: .global())
    let safeContinuation = SafeContinuation(continuation, timeoutTimer: timer)
    timer.schedule(deadline: .now() + timeout)
    timer.setEventHandler {
      safeContinuation.resume(throwing: AppCheckCoreErrorUtil.timeoutError(
        operationName: operationName,
        timeout: timeout
      ))
    }
    // Resume the timer before calling `body` so a synchronous `resume` inside `body` never
    // cancels or releases a suspended `DispatchSource`.
    timer.resume()
    body(safeContinuation)
  }
}
