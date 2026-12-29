import Cocoa
import Combine
import Foundation

class ImageLoader: ObservableObject {
    @Published var imageData: Data?

    init(url: URL?, session: URLSession = Agent.uncachedSession, cache: URLCache = .shared) {
        guard let url else { return }
        let request = URLRequest(url: url, cachePolicy: URLRequest.CachePolicy.returnCacheDataElseLoad, timeoutInterval: 60.0)
        if let cachedResponse = cache.cachedResponse(for: request), Self.isSuccess(cachedResponse.response) {
            imageData = cachedResponse.data
        } else {
            session.dataTask(with: request, completionHandler: { [weak self] data, response, _ in
                if let data, let response, Self.isSuccess(response) {
                    let cachedData = CachedURLResponse(response: response, data: data)
                    cache.storeCachedResponse(cachedData, for: request)
                    DispatchQueue.main.async {
                        self?.imageData = data
                    }
                }
            }).resume()
        }
    }

    private static func isSuccess(_ response: URLResponse) -> Bool {
        guard let response = response as? HTTPURLResponse else { return true }
        return (200 ..< 300).contains(response.statusCode)
    }
}
