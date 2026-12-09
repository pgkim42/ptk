@MainActor
final class RefreshState {
    struct Request {
        let generation: Int
        let completion: @MainActor () -> Void
    }

    struct Active {
        let request: Request
        var task: Task<Void, Never>?
    }

    private(set) var newestRequestedGeneration: Int?
    private(set) var activeRefreshes: [Int: Active] = [:]
    private(set) var pendingRefresh: Request?
    private var nextGeneration = 0

    var isRefreshing: Bool {
        guard let newestRequestedGeneration else { return false }
        return pendingRefresh?.generation == newestRequestedGeneration ||
            activeRefreshes[newestRequestedGeneration] != nil
    }

    func request(completion: @escaping @MainActor () -> Void) -> Request? {
        nextGeneration += 1
        let request = Request(generation: nextGeneration, completion: completion)
        newestRequestedGeneration = request.generation
        if activeRefreshes.count < 2 {
            activeRefreshes[request.generation] = Active(request: request)
            return request
        }

        let replaced = pendingRefresh
        pendingRefresh = request
        replaced?.completion()
        return nil
    }

    func attachTask(_ task: Task<Void, Never>, to request: Request) {
        activeRefreshes[request.generation]?.task = task
    }

    func finish(generation: Int) -> Request? {
        guard let finished = activeRefreshes.removeValue(forKey: generation) else { return nil }
        finished.request.completion()
        guard let pendingRefresh else { return nil }
        self.pendingRefresh = nil
        activeRefreshes[pendingRefresh.generation] = Active(request: pendingRefresh)
        return pendingRefresh
    }

    func stop() {
        for refresh in activeRefreshes.values {
            refresh.task?.cancel()
        }
        newestRequestedGeneration = nil
        pendingRefresh = nil
        activeRefreshes.removeAll()
    }
}
