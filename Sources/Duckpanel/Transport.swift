import Foundation
import zlib

func gzip(_ data: Data) -> Data? {
  var stream = z_stream()
  guard data.count < Int(UInt32.max),
    deflateInit2_(
      &stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 31, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION,
      Int32(MemoryLayout<z_stream>.size)) == Z_OK
  else { return nil }
  defer { deflateEnd(&stream) }
  let size = deflateBound(&stream, UInt(data.count))
  guard size < UInt32.max else { return nil }
  var output = Data(count: Int(size))
  let result = data.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
    output.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
      stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
      stream.avail_in = UInt32(input.count)
      stream.next_out = buffer.bindMemory(to: UInt8.self).baseAddress
      stream.avail_out = UInt32(buffer.count)
      return deflate(&stream, Z_FINISH)
    }
  }
  guard result == Z_STREAM_END else { return nil }
  return output.prefix(Int(stream.total_out))
}

final class Transport: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
  static func session(timeout: TimeInterval) -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForResource = timeout
    return URLSession(configuration: config, delegate: Transport(), delegateQueue: nil)
  }
}
