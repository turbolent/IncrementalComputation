import Foundation

/// Reasons to reject an external update or a new evaluation.
public enum RevisionUpdateError: Error, Equatable {
    case emptyInvalidation
    case evaluationsActive
    case updateInProgress
}

/// Reuses cached query results across revisions by checking their dependencies.
/// Use one interceptor per engine and declare every external change through `update`.
/// Queries must return consistent results within a revision.
///
/// Each cache entry records when the engine last verified its value (`verifiedAt`)
/// and when the value last changed (`changedAt`).
/// By default, an equal result advances only `verifiedAt`.
/// This rule, called backdating, lets callers reuse their results.
///
/// For example, suppose `Report` reads `IsEven`, which reads `Number`.
/// Changing `Number` from 2 to 4 reruns `IsEven`, but its answer stays true.
/// The engine reuses `Report` because its input stayed the same.
/// Changing `Number` to 5 changes the answer, so the engine reruns `Report` too.
///
/// The engine checks dependencies in the order their fetches began.
/// It stops at the first change and runs the query again.
/// Each successful computation replaces the query's dependencies,
/// even when it returns the same result.
/// If a fetch fails or the caller cancels it before publication, the previous entry survives.
/// If a query catches a dependency's failure, the engine retries that query in the next revision.
///
/// Results must be immutable snapshots.
/// `Query.valuesEqual` must compare everything a caller can observe.
/// A wrapper or a waiting caller can bypass the memoizer.
/// The engine reuses the caller's result across revisions only if the value it received
/// compares equal to the cached value.
///
/// See `Examples/Memoization/main.swift` for examples of backdating and value-based keys.
public actor RedGreenInterceptor: MemoizingInterceptor {
    /// A dependency read, ordered by fetch start, including failures caught by its parent.
    private struct Read: Sendable {
        /// The dependency's identity and the query to replay during validation.
        let query: AnyQuery

        /// The engine's sequence number for this read, used to recover fetch-start order.
        let order: UInt64

        /// The parent must run again unless this read yields a verified result.
        var requiresExecution: Bool
    }

    /// The last successful result and the dependencies that produced it.
    private struct Memo: Sendable {
        /// The inner result returned to outer interceptors on a cache hit.
        let value: Sendable

        /// The final result seen by callers, used to compare executions for backdating.
        /// Outer interceptors may transform the inner result.
        let observedValue: Sendable

        /// Latest revision in which the query was executed or its result validated.
        let verifiedAt: UInt64

        /// Latest revision in which execution produced a different result.
        let changedAt: UInt64

        /// Computation dependencies and later hook reads, in fetch-start order.
        let reads: [Read]

        /// An explicit invalidation forces execution even if all dependencies stay the same.
        var dirty: Bool

        /// An unverified read forces this query and its dependents to run again.
        var requiresExecution: Bool {
            reads.contains(where: \.requiresExecution)
        }
    }

    /// An inner result awaiting the full interceptor chain's outcome before publication.
    private enum Resolution {
        case computed(Sendable)
        case validated(Memo)
    }

    /// Collects each invocation's reads separately, even for concurrent reads of one key.
    private struct Frame {
        /// This invocation's dependency reads, keyed by each child's invocation ID.
        /// Distinct IDs keep parallel reads of the same query separate.
        var reads: [UUID: Read]

        /// The result to publish only if the complete fetch succeeds.
        /// Waiting callers and outer short-circuits never enter this interceptor's resolution.
        var resolution: Resolution?

        /// Whether a validation replay failed or returned without a reliable memo.
        /// Kept separate from semantic reads so validation cannot add dependency edges.
        var validationFailed: Bool

        init() {
            self.reads = [:]
            self.resolution = nil
            self.validationFailed = false
        }

        /// Collected reads sorted by fetch start, regardless of hook or completion order.
        var orderedReads: [Read] {
            reads.values.sorted { $0.order < $1.order }
        }
    }

    /// Cached values and validation records by query, including explicitly dirtied memos.
    private var memos: [AnyQuery: Memo]

    /// Dependency collection and pending results for each fetch attempt through completion.
    /// A nonempty dictionary prevents external updates.
    private var frames: [UUID: Frame]

    /// Whether an admitted external update is running and new evaluations must be rejected.
    private var updating: Bool

    /// Current revision, advanced once after each admitted update, even when its body throws.
    private(set) var revision: UInt64

    /// Whether an equal result keeps its previous change revision.
    private let backdating: Bool

    /// Reuses dependent results when a recomputed value compares equal.
    public init() {
        self.init(backdating: true)
    }

    /// Controls whether equal results stop invalidation.
    /// Pass `false` to rerun dependents whenever the engine recomputes a dependency.
    public init(backdating: Bool) {
        self.init(backdating: backdating, memos: [:], revision: 1)
    }

    private init(backdating: Bool, memos: [AnyQuery: Memo], revision: UInt64) {
        self.backdating = backdating
        self.memos = memos
        self.revision = revision
        self.frames = [:]
        self.updating = false
    }

    /// Starts a new cache with the committed results, dependencies, and pending invalidations.
    /// Active computations and waiting callers stay with the original engine.
    ///
    /// Fork before changing inputs.
    /// Use a separate engine with the same query semantics and its own deduplicator.
    /// Isolate the old tasks' writes before calling `update` on the copy.
    public func fork() throws -> RedGreenInterceptor {
        guard !updating else {
            throw RevisionUpdateError.updateInProgress
        }
        return RedGreenInterceptor(backdating: backdating, memos: memos, revision: revision)
    }

    /// Changes external inputs and marks the listed queries for recomputation.
    /// The next fetch checks dependencies and runs any queries that need fresh results.
    /// Even if the body throws, the engine advances the revision and invalidates the queries
    /// because the body may have changed some inputs.
    ///
    /// Supply at least one key.
    /// An empty list, an active evaluation, or another update causes a `RevisionUpdateError`.
    /// Cancellation before admission throws `CancellationError` without running the body.
    /// Fetches and nested updates during the body throw `RevisionUpdateError.updateInProgress`.
    ///
    /// This example changes a number and invalidates the query that reads it.
    ///
    /// ```swift
    /// try await incremental.update(invalidating: [AnyQuery(sourceQuery)]) {
    ///     await sourceStore.setNumber(4)
    /// }
    /// ```
    public func update<T: Sendable>(
        invalidating queries: [AnyQuery],
        body: @Sendable () async throws -> T
    ) async throws -> T {
        guard !queries.isEmpty else {
            throw RevisionUpdateError.emptyInvalidation
        }
        guard !updating else {
            throw RevisionUpdateError.updateInProgress
        }
        guard frames.isEmpty else {
            throw RevisionUpdateError.evaluationsActive
        }
        try Task.checkCancellation()
        updating = true
        defer {
            revision += 1
            for query in queries {
                memos[query]?.dirty = true
            }
            updating = false
        }
        return try await body()
    }

    public func beginEvaluation(
        query: AnyQuery,
        context: ExecutionContext
    ) async throws {
        let id = context.invocationID!
        frames[id] = Frame()

        // Hooks can suspend, so record the order in which fetches began.
        // Validation checks existing dependencies without adding new ones.
        if !context.isValidationRead,
            let parent = context.parentInvocationID
        {
            frames[parent]?.reads[id] = Read(
                query: query,
                order: context.fetchOrder,
                requiresExecution: true
            )
        }
        guard !updating else {
            throw RevisionUpdateError.updateInProgress
        }
        // Register the read even if the caller catches this cycle error.
        guard !context.ancestors.contains(query) else {
            throw CyclicDependencyError()
        }
    }

    public func intercept(
        query: AnyQuery,
        context: ExecutionContext,
        engine: QueryEngine,
        next: QueryContinuation
    ) async throws -> Sendable {
        try Task.checkCancellation()
        let id = context.invocationID!
        let old = memos[query]
        if let old,
            old.verifiedAt == revision
        {
            frames[id]?.resolution = Resolution.validated(old)
            return old.value
        }

        if let old,
            !old.dirty,
            try await dependenciesUnchanged(in: old, engine: engine, context: context)
        {
            try Task.checkCancellation()
            frames[id]?.resolution = Resolution.validated(old)
            return old.value
        }

        let value = try await next()
        try Task.checkCancellation()
        frames[id]?.resolution = Resolution.computed(value)
        return value
    }

    /// Checks dependencies in fetch order and stops at the first change or failure.
    private func dependenciesUnchanged(
        in memo: Memo,
        engine: QueryEngine,
        context: ExecutionContext
    ) async throws -> Bool {
        for read in memo.reads {
            guard !read.requiresExecution else {
                return false
            }
            do {
                _ = try await read.query.fetch(
                    with: engine,
                    context: context.validatingDependencies()
                )
                try Task.checkCancellation()
            } catch {
                if error is CancellationError {
                    throw error
                }
                try Task.checkCancellation()
                // Execute the parent so its body can handle this dependency error.
                return false
            }

            // An equal result retains its change revision even if the engine recomputed it.
            guard frames[context.invocationID!]?.validationFailed == false,
                let dependency = memos[read.query],
                dependency.verifiedAt == revision,
                !dependency.requiresExecution,
                dependency.changedAt <= memo.verifiedAt
            else {
                return false
            }
        }
        return true
    }

    public func didResolve(
        query: AnyQuery,
        result: QueryResult,
        context: ExecutionContext
    ) async {
        let id = context.invocationID!
        guard case QueryResult.success(let observedValue) = result,
            let frame = frames[id]
        else {
            // Failed reads retain requiresExecution, even when the parent catches the error.
            // Rerun that parent in a later revision so its body can handle the error again.
            if context.isValidationRead,
                let parent = context.parentInvocationID
            {
                frames[parent]?.validationFailed = true
            }
            return
        }

        let hasUnverifiedReads = frame.reads.values.contains(where: \.requiresExecution)
        if let resolution = frame.resolution {
            memos[query] = makeMemo(
                query: query,
                resolution: resolution,
                observedValue: observedValue,
                frame: frame,
                hasUnverifiedReads: hasUnverifiedReads
            )
        }

        guard let parent = context.parentInvocationID else {
            return
        }

        // A waiter and a wrapper that substitutes a value both skip resolution.
        // Verify what the caller received before trusting another invocation's memo.
        var reliable = false
        if !hasUnverifiedReads,
            let memo = memos[query],
            memo.verifiedAt == revision,
            !memo.requiresExecution
        {
            reliable = frame.resolution != nil
                || (!frame.validationFailed && query.valuesEqual(memo.observedValue, observedValue))
        }

        if context.isValidationRead {
            if !reliable {
                frames[parent]?.validationFailed = true
            }
        } else if reliable {
            frames[parent]?.reads[id]?.requiresExecution = false
        }
    }

    /// Records the result that callers saw and the reads that produced it.
    private func makeMemo(
        query: AnyQuery,
        resolution: Resolution,
        observedValue: Sendable,
        frame: Frame,
        hasUnverifiedReads: Bool
    ) -> Memo {
        let value: Sendable
        let dependencies: [Read]
        let previous: Memo?
        let validated: Bool

        switch resolution {
            case Resolution.computed(let computed):
                // A query can switch branches and still return the same value.
                value = computed
                dependencies = frame.orderedReads
                previous = memos[query]
                validated = false

            case Resolution.validated(let old):
                // A wrapper can catch a failed read and return a different value.
                value = old.value
                dependencies = frame.reads.isEmpty
                    ? old.reads
                    : mergingReads(old.reads, frame.orderedReads)
                previous = old
                validated = !hasUnverifiedReads
        }

        let changedAt: UInt64
        if let previous,
            validated || (backdating && query.valuesEqual(previous.observedValue, observedValue))
        {
            changedAt = previous.changedAt
        } else {
            changedAt = revision
        }

        return Memo(
            value: value,
            observedValue: observedValue,
            verifiedAt: revision,
            changedAt: changedAt,
            reads: dependencies,
            dirty: false
        )
    }

    /// Combines cached computation reads with current hook reads without accumulating duplicates.
    private func mergingReads(_ previous: [Read], _ current: [Read]) -> [Read] {
        var reads: [AnyQuery: Read] = [:]
        for read in previous + current {
            if var existing = reads[read.query] {
                existing.requiresExecution = existing.requiresExecution || read.requiresExecution
                reads[read.query] = existing
            } else {
                reads[read.query] = read
            }
        }
        return reads.values.sorted { $0.order < $1.order }
    }

    public func endEvaluation(context: ExecutionContext) async {
        frames.removeValue(forKey: context.invocationID!)
    }

    /// Reports a cached result's verification and change revisions for tests.
    func memoRevisions(for key: AnyQuery) -> (verifiedAt: UInt64, changedAt: UInt64)? {
        guard let memo = memos[key] else {
            return nil
        }
        return (memo.verifiedAt, memo.changedAt)
    }
}
