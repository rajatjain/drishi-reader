import Foundation

/// HTTP transaction counters supplied by URLSession, including retries and redirects.
final class TransferMetrics: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  struct Counts {
    var transactions = 0
    var sentBody: Int64 = 0
    var sentHeaders: Int64 = 0
    var received: Int64 = 0
  }
  private let lock = NSLock()
  private var totals = Counts()
  var snapshot: Counts { lock.withLock { totals } }
  func urlSession(
    _ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics
  ) {
    lock.withLock {
      for entry in metrics.transactionMetrics where entry.resourceFetchType == .networkLoad {
        totals.transactions += 1
        totals.sentBody += max(0, entry.countOfRequestBodyBytesSent)
        totals.sentHeaders += max(0, entry.countOfRequestHeaderBytesSent)
        totals.received +=
          max(0, entry.countOfResponseHeaderBytesReceived)
          + max(0, entry.countOfResponseBodyBytesReceived)
      }
    }
  }
}
