import Foundation
import os

/// Multi-producer, demand-driven bounded queue with strict dual event-count and byte-budget caps.
/// Used uniquely for both L1 (`AirTTYClientPTY`) and L2 (`AirTTYTerminalAttachment`).
final class AirTTYStreamBuffer<Element: Sendable>: Sendable {
    /// Consumable, cancellable atomic capacity reservation (1 event slot + `minBytes` floor).
    /// Automatically cancels on `deinit` if never committed or explicitly cancelled.
    final class Reservation: Sendable {
        fileprivate let id: UUID
        private let owner: OSAllocatedUnfairLock<AirTTYStreamBuffer<Element>?>

        fileprivate init(id: UUID, owner: AirTTYStreamBuffer<Element>) { self.id = id; self.owner = OSAllocatedUnfairLock(initialState: owner) }
        fileprivate func takeOwner() -> AirTTYStreamBuffer<Element>? { owner.withLock { current in defer { current = nil }; return current } }
        func cancel() { if let buffer = takeOwner() { buffer.cancelReservation(id) } }
        deinit { if let buffer = takeOwner() { buffer.cancelReservation(id) } }
    }

    private struct Item: Sendable {
        let element: Element; let cost: Int; let onDelivered: (@Sendable () -> Void)?
    }
    private struct CapacityWaiter: Sendable { let id: UUID; let minBytes: Int; let continuation: CheckedContinuation<Reservation?, Never> }
    private struct EnqueueWaiter: Sendable {
        let id: UUID; var remaining: ArraySlice<Item>; let prioritized: Bool
        let continuation: CheckedContinuation<Bool, Never>
    }

    private struct PostActions: Sendable {
        var callbacks: [@Sendable () -> Void] = []
        var boolResumes: [(CheckedContinuation<Bool, Never>, Bool)] = []
        var reservationResumes: [(CheckedContinuation<Reservation?, Never>, Reservation?)] = []
        var consumerResume: (CheckedContinuation<Element?, Never>, Element?)?
        static var empty: PostActions { PostActions() }

        mutating func add(_ hook: (@Sendable (AirTTYStreamBufferMetrics) -> Void)?, _ metrics: AirTTYStreamBufferMetrics) {
            if let hook { callbacks.append { hook(metrics) } }
        }

        func run() {
            for callback in callbacks { callback() }
            if let (continuation, value) = consumerResume { continuation.resume(returning: value) }
            for (continuation, result) in boolResumes { continuation.resume(returning: result) }
            for (continuation, reservation) in reservationResumes { continuation.resume(returning: reservation) }
        }
    }

    private struct State: Sendable {
        let maxEvents: Int; let maxBytes: Int; let maxSingleEventBytes: Int
        var buffered: [Item?] = []; var readIndex = 0
        var bufferedBytes = 0; var reservedBytes = 0
        var activeReservations: [UUID: Int] = [:]; var reservedMinBytes = 0
        var ownerConsumerID: UUID?; var consumer: CheckedContinuation<Element?, Never>?
        var capacityWaiters: [CapacityWaiter] = []; var enqueueWaiters: [EnqueueWaiter] = []
        var producing = true; var finished = false; var aborted = false
        var terminalElement: Element?
        var enqueueCount = 0; var dequeueCount = 0; var capacityWaitCount = 0
        var peakBufferedEvents = 0; var peakBufferedBytes = 0; var peakInFlightBytes = 0
        var hooks: AirTTYStreamBufferHooks?; var onConsumerCancel: (@Sendable () -> Void)?

        var bufferedCount: Int { buffered.count - readIndex }
        var inFlightBytes: Int { bufferedBytes + reservedBytes }

        func validateCost(_ raw: Int) throws -> Int {
            guard raw >= 0, raw <= maxSingleEventBytes else {
                throw AirTTYConnectionHTTP.protocolError("Stream event cost (\(raw)) exceeds \(maxSingleEventBytes)-byte budget")
            }
            return raw
        }

        func canAdmitToBuffer(cost: Int) -> Bool {
            guard cost >= 0, cost <= maxSingleEventBytes, bufferedCount + activeReservations.count < maxEvents else { return false }
            let occupied = bufferedBytes + reservedMinBytes
            return cost == 0 ? occupied < maxBytes : occupied + cost <= maxBytes
        }

        func canGrantReservation(minBytes: Int) -> Bool {
            guard producing, !finished, enqueueWaiters.isEmpty, minBytes >= 1, minBytes <= maxBytes else { return false }
            return bufferedCount + activeReservations.count < maxEvents
                && bufferedBytes + reservedMinBytes + minBytes <= maxBytes
        }

        func metrics() -> AirTTYStreamBufferMetrics {
            AirTTYStreamBufferMetrics(
                bufferedEvents: bufferedCount, bufferedBytes: bufferedBytes, reservedBytes: reservedBytes,
                activeReservations: activeReservations.count, peakBufferedEvents: peakBufferedEvents,
                peakBufferedBytes: peakBufferedBytes, peakInFlightBytes: peakInFlightBytes,
                enqueueCount: enqueueCount, dequeueCount: dequeueCount, capacityWaitCount: capacityWaitCount,
                waitingProducers: capacityWaiters.count + enqueueWaiters.count
            )
        }

        mutating func updatePeaks() {
            peakBufferedEvents = max(peakBufferedEvents, bufferedCount)
            peakBufferedBytes = max(peakBufferedBytes, bufferedBytes)
            peakInFlightBytes = max(peakInFlightBytes, inFlightBytes)
        }

        mutating func grantReservation(minBytes: Int, buffer: AirTTYStreamBuffer<Element>, actions: inout PostActions) -> Reservation {
            let id = UUID()
            activeReservations[id] = minBytes; reservedMinBytes += minBytes
            actions.add(hooks?.onReserve, metrics())
            return Reservation(id: id, owner: buffer)
        }

        @discardableResult
        mutating func releaseReservation(_ id: UUID) -> Bool {
            guard let floor = activeReservations.removeValue(forKey: id) else { return false }
            reservedMinBytes -= floor; return true
        }

        func canAdmitAll(_ items: [Item], releasing reservationID: UUID?) -> Bool {
            guard !finished else { return false }
            var count = bufferedCount + activeReservations.count
            var bytes = bufferedBytes + reservedMinBytes
            if let reservationID {
                guard let floor = activeReservations[reservationID] else { return false }
                count -= 1; bytes -= floor
            } else if !enqueueWaiters.isEmpty { return false }
            var direct = consumer != nil
            for item in items {
                guard item.cost >= 0, item.cost <= maxSingleEventBytes else { return false }
                if direct { direct = false }
                else if count < maxEvents && (item.cost == 0 ? bytes < maxBytes : bytes + item.cost <= maxBytes) {
                    count += 1; bytes += item.cost
                } else { return false }
            }
            return true
        }

        mutating func admitPrefix(_ slice: inout ArraySlice<Item>, trackInFlight: Bool, actions: inout PostActions) {
            while let item = slice.first {
                if let waitingConsumer = consumer {
                    slice.removeFirst(); consumer = nil
                    if trackInFlight { reservedBytes -= item.cost }
                    enqueueCount += 1; dequeueCount += 1; updatePeaks()
                    let snap = metrics(); actions.add(hooks?.onEnqueue, snap); actions.add(hooks?.onDequeue, snap)
                    if let onDelivered = item.onDelivered { actions.callbacks.append(onDelivered) }
                    actions.consumerResume = (waitingConsumer, item.element)
                } else if canAdmitToBuffer(cost: item.cost) {
                    slice.removeFirst()
                    if trackInFlight { reservedBytes -= item.cost }
                    buffered.append(item); bufferedBytes += item.cost
                    enqueueCount += 1; updatePeaks(); actions.add(hooks?.onEnqueue, metrics())
                } else { break }
            }
        }

        mutating func insertEnqueueWaiter(_ waiter: EnqueueWaiter) {
            if waiter.prioritized {
                enqueueWaiters.insert(waiter, at: enqueueWaiters.firstIndex(where: { !$0.prioritized }) ?? enqueueWaiters.endIndex)
            } else { enqueueWaiters.append(waiter) }
        }

        mutating func popNext(buffer: AirTTYStreamBuffer<Element>) -> (Element, PostActions)? {
            var actions = PostActions()
            if readIndex < buffered.count, let item = buffered[readIndex] {
                buffered[readIndex] = nil; readIndex += 1; bufferedBytes -= item.cost
                if readIndex >= buffered.count { buffered.removeAll(keepingCapacity: true); readIndex = 0 }
                else if readIndex >= 64 && readIndex * 2 >= buffered.count { buffered.removeFirst(readIndex); readIndex = 0 }
                dequeueCount += 1; promoteWaiters(buffer: buffer, actions: &actions)
                actions.add(hooks?.onDequeue, metrics())
                if let onDelivered = item.onDelivered { actions.callbacks.append(onDelivered) }
                return (item.element, actions)
            }
            if !enqueueWaiters.isEmpty, let item = enqueueWaiters[0].remaining.popFirst() {
                reservedBytes -= item.cost; enqueueCount += 1; dequeueCount += 1; updatePeaks()
                actions.add(hooks?.onEnqueue, metrics())
                if enqueueWaiters[0].remaining.isEmpty {
                    let completed = enqueueWaiters.removeFirst()
                    actions.add(hooks?.onCapacityWaitExit, metrics())
                    actions.boolResumes.append((completed.continuation, true))
                }
                promoteWaiters(buffer: buffer, actions: &actions)
                actions.add(hooks?.onDequeue, metrics())
                if let onDelivered = item.onDelivered { actions.callbacks.append(onDelivered) }
                return (item.element, actions)
            }
            if finished, let terminal = terminalElement {
                terminalElement = nil; dequeueCount += 1; actions.add(hooks?.onDequeue, metrics())
                return (terminal, actions)
            }
            return nil
        }

        mutating func promoteWaiters(buffer: AirTTYStreamBuffer<Element>, actions: inout PostActions) {
            while !enqueueWaiters.isEmpty {
                var head = enqueueWaiters[0]
                admitPrefix(&head.remaining, trackInFlight: true, actions: &actions)
                if head.remaining.isEmpty {
                    enqueueWaiters.removeFirst()
                    actions.add(hooks?.onCapacityWaitExit, metrics())
                    actions.boolResumes.append((head.continuation, true))
                } else {
                    enqueueWaiters[0] = head
                    break
                }
            }
            // Wake ONLY producers that can actually obtain an atomic reservation (no wake-all).
            while producing && !finished && enqueueWaiters.isEmpty && !capacityWaiters.isEmpty {
                let head = capacityWaiters[0]
                guard canGrantReservation(minBytes: head.minBytes) else { break }
                capacityWaiters.removeFirst()
                let reservation = grantReservation(minBytes: head.minBytes, buffer: buffer, actions: &actions)
                actions.add(hooks?.onCapacityWaitExit, metrics())
                actions.reservationResumes.append((head.continuation, reservation))
            }
        }

        mutating func failCapacityWaiters(actions: inout PostActions) {
            guard !capacityWaiters.isEmpty else { return }
            let waiters = capacityWaiters; capacityWaiters.removeAll(keepingCapacity: false); let snap = metrics()
            for waiter in waiters { actions.add(hooks?.onCapacityWaitExit, snap); actions.reservationResumes.append((waiter.continuation, nil)) }
        }

        mutating func failAllWaiters(actions: inout PostActions) {
            activeReservations.removeAll(keepingCapacity: false); reservedMinBytes = 0
            failCapacityWaiters(actions: &actions)
            guard !enqueueWaiters.isEmpty else { return }
            let waiters = enqueueWaiters; enqueueWaiters.removeAll(keepingCapacity: false)
            for waiter in waiters { reservedBytes -= waiter.remaining.reduce(0) { $0 + $1.cost } }
            let snap = metrics()
            for waiter in waiters { actions.add(hooks?.onCapacityWaitExit, snap); actions.boolResumes.append((waiter.continuation, false)) }
        }
    }

    private let byteCost: @Sendable (Element) throws -> Int
    private let lock: OSAllocatedUnfairLock<State>

    init(
        maxEvents: Int, maxBytes: Int, maxSingleEventBytes: Int? = nil,
        byteCost: @escaping @Sendable (Element) throws -> Int = { _ in 0 },
        hooks: AirTTYStreamBufferHooks? = nil
    ) {
        let singleLimit = maxSingleEventBytes ?? maxBytes
        precondition(maxEvents > 0 && maxBytes > 0 && singleLimit > 0 && singleLimit <= maxBytes)
        self.byteCost = byteCost
        var initial = State(maxEvents: maxEvents, maxBytes: maxBytes, maxSingleEventBytes: singleLimit)
        initial.hooks = hooks
        self.lock = OSAllocatedUnfairLock(initialState: initial)
    }

    deinit { abort() }

    func setHooks(_ hooks: AirTTYStreamBufferHooks?) { lock.withLock { $0.hooks = hooks } }
    func setOnConsumerCancel(_ handler: (@Sendable () -> Void)?) { lock.withLock { $0.onConsumerCancel = handler } }
    func metrics() -> AirTTYStreamBufferMetrics { lock.withLock { $0.metrics() } }
    var isAborted: Bool { lock.withLock { $0.aborted } }
    var isFinished: Bool { lock.withLock { $0.finished } }

    nonisolated func stream() -> AsyncStream<Element> { stream(compactMap: { $0 }) }

    nonisolated func stream<Output: Sendable>(
        compactMap transform: @escaping @Sendable (Element) -> Output?
    ) -> AsyncStream<Output> {
        let consumerID = UUID()
        return AsyncStream(unfolding: { [weak self] in
            guard let self else { return nil }
            while let value = await self.next(for: consumerID) {
                if let output = transform(value) { return output }
            }
            return nil
        }, onCancel: { [weak self] in self?.cancelConsumer(consumerID) })
    }

    private enum ReserveFastOutcome { case immediate(Reservation?, PostActions), wait }

    /// Atomically reserves 1 event slot + `minBytes` floor before reading/pulling from upstream.
    func reserveCapacity(minBytes: Int = 1) async -> Reservation? {
        if Task.isCancelled || minBytes < 1 { return nil }
        let fast: ReserveFastOutcome = lock.withLock { state in
            if !state.producing || state.finished || minBytes > state.maxBytes { return .immediate(nil, .empty) }
            guard state.capacityWaiters.isEmpty, state.canGrantReservation(minBytes: minBytes) else { return .wait }
            var post = PostActions()
            let reservation = state.grantReservation(minBytes: minBytes, buffer: self, actions: &post)
            return .immediate(reservation, post)
        }
        if case .immediate(let reservation, let actions) = fast { actions.run(); return reservation }

        let waiterID = UUID()
        let acquired: Reservation? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                runLocked { state in
                    var post = PostActions()
                    if Task.isCancelled || !state.producing || state.finished {
                        post.reservationResumes.append((continuation, nil)); return post
                    }
                    if state.capacityWaiters.isEmpty && state.canGrantReservation(minBytes: minBytes) {
                        let reservation = state.grantReservation(minBytes: minBytes, buffer: self, actions: &post)
                        post.reservationResumes.append((continuation, reservation)); return post
                    }
                    state.capacityWaiters.append(.init(id: waiterID, minBytes: minBytes, continuation: continuation))
                    state.capacityWaitCount += 1
                    post.add(state.hooks?.onCapacityWaitEnter, state.metrics())
                    return post
                }
            }
        } onCancel: {
            runLocked { state in
                guard let idx = state.capacityWaiters.firstIndex(where: { $0.id == waiterID }) else { return .empty }
                let waiter = state.capacityWaiters.remove(at: idx)
                var post = PostActions()
                post.add(state.hooks?.onCapacityWaitExit, state.metrics())
                post.reservationResumes.append((waiter.continuation, nil))
                return post
            }
        }
        if let acquired, Task.isCancelled { acquired.cancel(); return nil }
        return acquired
    }

    @discardableResult
    func commit(_ reservation: Reservation, element: Element, byteCost overrideCost: Int? = nil, onDelivered: (@Sendable () -> Void)? = nil) async throws -> Bool {
        let rawCost: Int
        do { rawCost = try overrideCost ?? byteCost(element) } catch { reservation.cancel(); throw error }
        return try await commitFrame(reservation, items: [(element, rawCost, onDelivered)])
    }
    @discardableResult
    func commitFrame(_ reservation: Reservation, items: [(element: Element, byteCost: Int)]) async throws -> Bool {
        try await commitFrame(reservation, items: items.map { ($0.element, $0.byteCost, nil) })
    }
    @discardableResult
    func commitFrame(_ reservation: Reservation, items: [(element: Element, byteCost: Int, onDelivered: (@Sendable () -> Void)?)]) async throws -> Bool {
        let validated: [Item]
        do {
            validated = try lock.withLock { state in
                try items.map { Item(element: $0.element, cost: try state.validateCost($0.byteCost), onDelivered: $0.onDelivered) }
            }
        } catch { reservation.cancel(); throw error }
        guard reservation.takeOwner() === self else { return false }
        return await enqueueItems(validated, consumingReservation: reservation.id)
    }
    @discardableResult
    func tryEnqueue(_ element: Element, byteCost overrideCost: Int? = nil, onDelivered: (@Sendable () -> Void)? = nil) -> Bool {
        guard let rawCost = try? overrideCost ?? byteCost(element) else { return false }
        let result: (Bool, PostActions) = lock.withLock { state in
            guard let cost = try? state.validateCost(rawCost) else { return (false, .empty) }
            let item = Item(element: element, cost: cost, onDelivered: onDelivered)
            guard state.canAdmitAll([item], releasing: nil) else { return (false, .empty) }
            var slice = [item][...]; var post = PostActions()
            state.admitPrefix(&slice, trackInFlight: false, actions: &post)
            return (true, post)
        }
        result.1.run()
        return result.0
    }
    @discardableResult
    func enqueue(_ element: Element, byteCost overrideCost: Int? = nil, onDelivered: (@Sendable () -> Void)? = nil) async throws -> Bool {
        let rawCost = try overrideCost ?? byteCost(element)
        let item = try lock.withLock { Item(element: element, cost: try $0.validateCost(rawCost), onDelivered: onDelivered) }
        return await enqueueItems([item], consumingReservation: nil)
    }
    private func enqueueItems(_ items: [Item], consumingReservation reservationID: UUID?) async -> Bool {
        if Task.isCancelled {
            if let reservationID { cancelReservation(reservationID) }
            return false
        }
        let fast: (Bool, PostActions)? = lock.withLock { state in
            var post = PostActions()
            if let reservationID, state.activeReservations[reservationID] == nil { return (false, .empty) }
            if state.finished || items.isEmpty {
                if let reservationID { state.releaseReservation(reservationID); state.promoteWaiters(buffer: self, actions: &post) }
                return (!state.finished, post)
            }
            guard state.canAdmitAll(items, releasing: reservationID) else { return nil }
            if let reservationID { state.releaseReservation(reservationID) }
            var slice = items[...]
            state.admitPrefix(&slice, trackInFlight: false, actions: &post)
            if reservationID != nil { state.promoteWaiters(buffer: self, actions: &post) }
            return (true, post)
        }
        if let (result, actions) = fast { actions.run(); return result }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                runLocked { state in
                    var post = PostActions()
                    if let reservationID, !state.releaseReservation(reservationID) {
                        post.boolResumes.append((continuation, false)); return post
                    }
                    if Task.isCancelled || state.finished || items.isEmpty {
                        state.promoteWaiters(buffer: self, actions: &post)
                        post.boolResumes.append((continuation, !Task.isCancelled && !state.finished))
                        return post
                    }
                    state.reservedBytes += items.reduce(0) { $0 + $1.cost }
                    state.updatePeaks()
                    var slice = items[...]
                    if reservationID != nil || state.enqueueWaiters.isEmpty {
                        state.admitPrefix(&slice, trackInFlight: true, actions: &post)
                    }
                    if slice.isEmpty {
                        state.promoteWaiters(buffer: self, actions: &post)
                        post.boolResumes.append((continuation, true)); return post
                    }
                    state.insertEnqueueWaiter(.init(
                        id: waiterID, remaining: slice, prioritized: reservationID != nil, continuation: continuation
                    ))
                    state.capacityWaitCount += 1
                    post.add(state.hooks?.onCapacityWaitEnter, state.metrics())
                    return post
                }
            }
        } onCancel: {
            runLocked { state in
                guard let idx = state.enqueueWaiters.firstIndex(where: { $0.id == waiterID }) else { return .empty }
                let waiter = state.enqueueWaiters.remove(at: idx)
                state.reservedBytes -= waiter.remaining.reduce(0) { $0 + $1.cost }
                var post = PostActions()
                state.promoteWaiters(buffer: self, actions: &post)
                post.add(state.hooks?.onCapacityWaitExit, state.metrics())
                post.boolResumes.append((waiter.continuation, false))
                return post
            }
        }
    }

    private func runLocked(_ body: @Sendable (inout State) -> PostActions) { lock.withLock(body).run() }
    private func cancelReservation(_ id: UUID) {
        runLocked { state in
            guard state.releaseReservation(id) else { return .empty }
            var post = PostActions(); state.promoteWaiters(buffer: self, actions: &post); return post
        }
    }
    func stopProducing() {
        runLocked { state in state.producing = false; var post = PostActions(); state.failCapacityWaiters(actions: &post); return post }
    }
    func finish() { finishValidated(nil) }
    func finish(delivering terminal: Element) where Element == AirTTYTerminalEvent {
        do {
            let raw = try byteCost(terminal)
            _ = try lock.withLock { try $0.validateCost(raw) }
            finishValidated(terminal)
        } catch {
            finishValidated(.ended(exitCode: nil, error: AirTTYConnectionHTTP.protocolError("Invalid PTY terminal event cost")))
        }
    }
    private func finishValidated(_ terminal: Element?) {
        runLocked { state in
            guard !state.finished else { return .empty }
            state.finished = true; state.producing = false
            var post = PostActions(); state.failAllWaiters(actions: &post)
            if let waitingConsumer = state.consumer {
                state.consumer = nil
                if terminal != nil { state.dequeueCount += 1; post.add(state.hooks?.onDequeue, state.metrics()) }
                post.consumerResume = (waitingConsumer, terminal)
            } else { state.terminalElement = terminal }
            return post
        }
    }
    func abort(notifyConsumerCancel: Bool = false) { runLocked { abortLocked(&$0, notifyConsumerCancel: notifyConsumerCancel) } }
    private func cancelConsumer(_ consumerID: UUID) {
        runLocked { state in
            guard state.ownerConsumerID == nil || state.ownerConsumerID == consumerID else { return .empty }
            return abortLocked(&state, notifyConsumerCancel: true)
        }
    }
    private func abortLocked(_ state: inout State, notifyConsumerCancel: Bool) -> PostActions {
        guard !state.aborted else { return .empty }
        state.aborted = true; state.finished = true; state.producing = false
        state.buffered.removeAll(keepingCapacity: false); state.readIndex = 0
        state.bufferedBytes = 0; state.terminalElement = nil
        var post = PostActions()
        state.failAllWaiters(actions: &post)
        if let waitingConsumer = state.consumer { state.consumer = nil; post.consumerResume = (waitingConsumer, nil) }
        post.add(state.hooks?.onAbort, state.metrics())
        if notifyConsumerCancel, let handler = state.onConsumerCancel { state.onConsumerCancel = nil; post.callbacks.append(handler) }
        return post
    }

    private enum NextFastOutcome { case item(Element, PostActions), end(PostActions), wait }

    private func next(for consumerID: UUID) async -> Element? {
        let fast: NextFastOutcome = lock.withLock { state in
            if state.aborted { return .end(.empty) }
            if let owner = state.ownerConsumerID { guard owner == consumerID else { return .end(.empty) } }
            else { state.ownerConsumerID = consumerID }
            if Task.isCancelled { return .end(abortLocked(&state, notifyConsumerCancel: true)) }
            if let (element, actions) = state.popNext(buffer: self) { return .item(element, actions) }
            return (state.finished || state.consumer != nil) ? .end(.empty) : .wait
        }
        switch fast {
        case .item(let element, let actions): actions.run(); return element
        case .end(let actions): actions.run(); return nil
        case .wait: break
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: (Element?, PostActions)? = lock.withLock { state in
                    if state.aborted || state.ownerConsumerID != consumerID { return (nil, .empty) }
                    if Task.isCancelled { return (nil, abortLocked(&state, notifyConsumerCancel: true)) }
                    if let (element, actions) = state.popNext(buffer: self) { return (element, actions) }
                    if state.finished || state.consumer != nil { return (nil, .empty) }
                    state.consumer = continuation; return nil
                }
                if let (element, actions) = immediate { actions.run(); continuation.resume(returning: element) }
            }
        } onCancel: { self.cancelConsumer(consumerID) }
    }
}
