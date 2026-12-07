import Foundation

/// Validation and cycle errors returned by `DAGLayoutEngine.compute(...)`.
public enum DAGLayoutError: Error, Equatable, Hashable, Sendable {
    case emptyNodeID
    case duplicateNodeID(String)
    case selfDependency(String)
    case unknownDependency(nodeID: String, dependencyID: String)
    case cycleDetected([String])
    case tooManyNodes(count: Int, limit: Int)
}

/// Geometry and spacing parameters for pure layered-wave DAG layout calculation.
public struct DAGLayoutConfiguration: Codable, Equatable, Hashable, Sendable {
    public var nodeWidth: Double
    public var nodeHeight: Double
    public var horizontalSpacing: Double
    public var verticalSpacing: Double
    public var canvasPadding: Double

    public static let `default` = DAGLayoutConfiguration()

    public init(
        nodeWidth: Double = 220, nodeHeight: Double = 96,
        horizontalSpacing: Double = 84, verticalSpacing: Double = 28, canvasPadding: Double = 32
    ) {
        self.nodeWidth = nodeWidth.isFinite && nodeWidth > 0 ? nodeWidth : 220
        self.nodeHeight = nodeHeight.isFinite && nodeHeight > 0 ? nodeHeight : 96
        self.horizontalSpacing = horizontalSpacing.isFinite && horizontalSpacing >= 0 ? horizontalSpacing : 84
        self.verticalSpacing = verticalSpacing.isFinite && verticalSpacing >= 0 ? verticalSpacing : 28
        self.canvasPadding = canvasPadding.isFinite && canvasPadding >= 0 ? canvasPadding : 32
    }
}

/// Pure Foundation 2D point for 60/120fps SwiftUI `Canvas` rendering without UI imports.
public struct DAGPoint: Codable, Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
}

/// Pure Foundation 2D size describing the total unscaled DAG canvas bounds.
public struct DAGSize: Codable, Equatable, Hashable, Sendable {
    public var width: Double
    public var height: Double
    public init(width: Double, height: Double) { self.width = width; self.height = height }
}

/// Lightweight node descriptor passed into `DAGLayoutEngine.compute(...)`.
public struct DAGLayoutNodeInput: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var dependsOn: [String]
    public init(id: String, dependsOn: [String] = []) { self.id = id; self.dependsOn = dependsOn }
}

/// Computed point and normalized (`0...1`) position for a single node inside its wave column.
public struct DAGNodeLayout: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String { nodeId }
    public var nodeId: String
    public var waveIndex: Int
    public var rowIndex: Int
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public var normalizedX: Double
    public var normalizedY: Double

    public var centerX: Double { x + width * 0.5 }
    public var centerY: Double { y + height * 0.5 }
    public var leadingAnchor: DAGPoint { DAGPoint(x: x, y: centerY) }
    public var trailingAnchor: DAGPoint { DAGPoint(x: x + width, y: centerY) }

    public init(
        nodeId: String, waveIndex: Int, rowIndex: Int, x: Double, y: Double,
        width: Double, height: Double, normalizedX: Double, normalizedY: Double
    ) {
        self.nodeId = nodeId; self.waveIndex = waveIndex; self.rowIndex = rowIndex
        self.x = x; self.y = y; self.width = width; self.height = height
        self.normalizedX = normalizedX; self.normalizedY = normalizedY
    }
}

/// Cubic Bezier curve specification connecting a completed upstream node to its downstream target.
public struct DAGCubicEdgeLayout: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String { "\(from)->\(to)" }
    public var from: String
    public var to: String
    public var start: DAGPoint
    public var control1: DAGPoint
    public var control2: DAGPoint
    public var end: DAGPoint

    public init(from: String, to: String, start: DAGPoint, control1: DAGPoint, control2: DAGPoint, end: DAGPoint) {
        self.from = from; self.to = to
        self.start = start; self.control1 = control1; self.control2 = control2; self.end = end
    }
}

/// Deterministic layered layout output containing waves, positioned nodes, and cubic Bezier edges.
public struct DAGLayoutResult: Codable, Equatable, Hashable, Sendable {
    public var waves: [[String]]
    public var nodes: [DAGNodeLayout]
    public var edges: [DAGCubicEdgeLayout]
    public var contentSize: DAGSize

    public init(waves: [[String]], nodes: [DAGNodeLayout], edges: [DAGCubicEdgeLayout], contentSize: DAGSize) {
        self.waves = waves; self.nodes = nodes; self.edges = edges; self.contentSize = contentSize
    }

    public func node(id: String) -> DAGNodeLayout? {
        nodes.first { $0.nodeId == id }
    }
}

/// Pure deterministic layered-wave DAG layout engine using Kahn topological sort (`1...64` nodes).
public enum DAGLayoutEngine {
    public static let maxSupportedNodes = 64

    public static func compute(
        records: [DAGNodeRecord],
        configuration: DAGLayoutConfiguration = .default
    ) -> Result<DAGLayoutResult, DAGLayoutError> {
        compute(nodes: records.map { DAGLayoutNodeInput(id: $0.id, dependsOn: $0.dependsOn) }, configuration: configuration)
    }

    public static func compute(
        nodes: [DAGLayoutNodeInput],
        configuration: DAGLayoutConfiguration = .default
    ) -> Result<DAGLayoutResult, DAGLayoutError> {
        if nodes.isEmpty {
            return .success(DAGLayoutResult(waves: [], nodes: [], edges: [], contentSize: DAGSize(width: 0, height: 0)))
        }
        guard nodes.count <= maxSupportedNodes else {
            return .failure(.tooManyNodes(count: nodes.count, limit: maxSupportedNodes))
        }

        var depsByID: [String: [String]] = [:]
        depsByID.reserveCapacity(nodes.count)
        for node in nodes {
            let trimmed = node.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed == node.id else { return .failure(.emptyNodeID) }
            guard depsByID[node.id] == nil else { return .failure(.duplicateNodeID(node.id)) }
            depsByID[node.id] = Array(Set(node.dependsOn)).sorted()
        }

        let allIDs = depsByID.keys.sorted()
        var dependents: [String: [String]] = Dictionary(uniqueKeysWithValues: allIDs.map { ($0, []) })
        var inDegree: [String: Int] = Dictionary(uniqueKeysWithValues: allIDs.map { ($0, 0) })

        for id in allIDs {
            for dep in depsByID[id] ?? [] {
                if dep == id { return .failure(.selfDependency(id)) }
                guard depsByID[dep] != nil else { return .failure(.unknownDependency(nodeID: id, dependencyID: dep)) }
                dependents[dep, default: []].append(id)
                inDegree[id, default: 0] += 1
            }
        }
        for id in allIDs { dependents[id]?.sort() }

        // Kahn topological sort + longest-path wave assignment.
        var ready = allIDs.filter { inDegree[$0] == 0 }
        var waveOf: [String: Int] = [:]
        var visitedCount = 0
        while !ready.isEmpty {
            let current = ready.removeFirst()
            visitedCount += 1
            let currentWave = waveOf[current] ?? 0
            waveOf[current] = currentWave
            for next in dependents[current] ?? [] {
                waveOf[next] = max(waveOf[next] ?? 0, currentWave + 1)
                let remaining = (inDegree[next] ?? 1) - 1
                inDegree[next] = remaining
                if remaining == 0 {
                    let insertIndex = ready.firstIndex(where: { $0 > next }) ?? ready.endIndex
                    ready.insert(next, at: insertIndex)
                }
            }
        }
        if visitedCount < allIDs.count {
            return .failure(.cycleDetected(allIDs.filter { (inDegree[$0] ?? 0) > 0 }))
        }

        let maxWave = waveOf.values.max() ?? 0
        var waves = Array(repeating: [String](), count: maxWave + 1)
        for id in allIDs { waves[waveOf[id] ?? 0].append(id) }

        var rowOf: [String: Int] = [:]
        for w in waves.indices {
            if w == 0 {
                waves[w].sort()
            } else {
                waves[w].sort { lhs, rhs in
                    let lb = barycenter(of: lhs, depsByID: depsByID, rowOf: rowOf)
                    let rb = barycenter(of: rhs, depsByID: depsByID, rowOf: rowOf)
                    return lb != rb ? lb < rb : lhs < rhs
                }
            }
            for (row, id) in waves[w].enumerated() { rowOf[id] = row }
        }

        return .success(buildGeometry(
            allIDs: allIDs, waves: waves, dependents: dependents, configuration: configuration
        ))
    }

    private static func buildGeometry(
        allIDs: [String],
        waves: [[String]],
        dependents: [String: [String]],
        configuration: DAGLayoutConfiguration
    ) -> DAGLayoutResult {
        let maxRows = waves.map(\.count).max() ?? 1
        let contentWidth = configuration.canvasPadding * 2
            + Double(waves.count) * configuration.nodeWidth
            + Double(max(0, waves.count - 1)) * configuration.horizontalSpacing
        let maxColHeight = Double(maxRows) * configuration.nodeHeight
            + Double(max(0, maxRows - 1)) * configuration.verticalSpacing
        let contentHeight = configuration.canvasPadding * 2 + maxColHeight

        var positioned: [DAGNodeLayout] = []
        positioned.reserveCapacity(allIDs.count)
        var layoutByID: [String: DAGNodeLayout] = [:]
        layoutByID.reserveCapacity(allIDs.count)

        for (w, wave) in waves.enumerated() {
            let colHeight = Double(wave.count) * configuration.nodeHeight
                + Double(max(0, wave.count - 1)) * configuration.verticalSpacing
            let yOffset = configuration.canvasPadding + (maxColHeight - colHeight) * 0.5
            let x = configuration.canvasPadding + Double(w) * (configuration.nodeWidth + configuration.horizontalSpacing)
            for (row, id) in wave.enumerated() {
                let y = yOffset + Double(row) * (configuration.nodeHeight + configuration.verticalSpacing)
                let item = DAGNodeLayout(
                    nodeId: id, waveIndex: w, rowIndex: row, x: x, y: y,
                    width: configuration.nodeWidth, height: configuration.nodeHeight,
                    normalizedX: waves.count == 1 ? 0.5 : Double(w) / Double(waves.count - 1),
                    normalizedY: wave.count == 1 ? 0.5 : Double(row) / Double(wave.count - 1)
                )
                positioned.append(item)
                layoutByID[id] = item
            }
        }

        var edges: [DAGCubicEdgeLayout] = []
        for fromID in allIDs {
            guard let src = layoutByID[fromID] else { continue }
            for toID in dependents[fromID] ?? [] {
                guard let dst = layoutByID[toID] else { continue }
                let start = src.trailingAnchor
                let end = dst.leadingAnchor
                let dx = max(configuration.horizontalSpacing * 0.5, (end.x - start.x) * 0.45)
                edges.append(DAGCubicEdgeLayout(
                    from: fromID, to: toID, start: start,
                    control1: DAGPoint(x: start.x + dx, y: start.y),
                    control2: DAGPoint(x: end.x - dx, y: end.y),
                    end: end
                ))
            }
        }
        return DAGLayoutResult(
            waves: waves, nodes: positioned, edges: edges,
            contentSize: DAGSize(width: contentWidth, height: contentHeight)
        )
    }

    private static func barycenter(of id: String, depsByID: [String: [String]], rowOf: [String: Int]) -> Double {
        let deps = depsByID[id] ?? []
        guard !deps.isEmpty else { return 0 }
        return deps.reduce(0.0) { $0 + Double(rowOf[$1] ?? 0) } / Double(deps.count)
    }
}
