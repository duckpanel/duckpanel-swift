import Foundation

final class NetworkDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  // Set once during client initialization, before the delegate is exposed.
  weak var client: DuckpanelClient?

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics
  ) {
    if let request = task.originalRequest, let url = request.url {
      let start = metrics.transactionMetrics.first?.fetchStartDate ?? metrics.taskInterval.start
      let end = metrics.transactionMetrics.last?.responseStartDate ?? metrics.taskInterval.end
      client?.recordRequest(
        url: url.absoluteString, method: request.httpMethod ?? "GET",
        ms: end.timeIntervalSince(start) * 1000,
        status: (task.response as? HTTPURLResponse)?.statusCode)
    }
    if let delegate = session.delegate as? URLSessionTaskDelegate, delegate !== self {
      delegate.urlSession?(session, task: task, didFinishCollecting: metrics)
    }
  }
}
