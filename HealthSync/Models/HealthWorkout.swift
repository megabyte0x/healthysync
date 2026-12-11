import Foundation

struct HealthWorkout: Codable, Identifiable, Equatable {
    let id: String
    let activityType: String
    let startAt: Date
    let endAt: Date
    let durationSeconds: Double
    let totalEnergyKcal: Double?
    let activeEnergyKcal: Double?
    let distanceMeters: Double?
    let sourceName: String
    let sourceBundleID: String?
    let metadata: [String: String]

    enum CodingKeys: String, CodingKey {
        case id
        case activityType = "activity_type"
        case startAt = "start_at"
        case endAt = "end_at"
        case durationSeconds = "duration_seconds"
        case totalEnergyKcal = "total_energy_kcal"
        case activeEnergyKcal = "active_energy_kcal"
        case distanceMeters = "distance_meters"
        case sourceName = "source_name"
        case sourceBundleID = "source_bundle_id"
        case metadata
    }
}

struct HealthWorkoutRoutePoint: Codable, Equatable {
    let t: Date
    let lat: Double
    let lon: Double
    let alt: Double?
    let hAcc: Double?
    let vAcc: Double?
    let speed: Double?
    let course: Double?

    enum CodingKeys: String, CodingKey {
        case t
        case lat
        case lon
        case alt
        case hAcc = "h_acc"
        case vAcc = "v_acc"
        case speed
        case course
    }
}

struct HealthWorkoutRoute: Codable, Equatable {
    let routeID: String
    let workoutID: String
    let startAt: Date
    let endAt: Date
    let sourceName: String
    let points: [HealthWorkoutRoutePoint]
}

enum WorkoutRouteLimits {
    static let maximumPointsPerExport = 100_000
    /// One upload part of a route carries at most this many points, so a request stays small.
    static let pointsPerPartMax = 2_000
    /// One deletion payload carries at most this many route IDs.
    static let deletedRouteIDsPerPayloadMax = 2_000
}

struct WorkoutRouteUploadPayload: Codable, Equatable {
    let deviceID: String
    let exportID: UUID
    let routeID: String?
    let workoutID: String?
    let startAt: Date?
    let endAt: Date?
    let sourceName: String?
    let part: Int?
    let parts: Int?
    let points: [HealthWorkoutRoutePoint]
    let deletedRouteIDs: [String]

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case exportID = "export_id"
        case routeID = "route_id"
        case workoutID = "workout_id"
        case startAt = "start_at"
        case endAt = "end_at"
        case sourceName = "source_name"
        case part
        case parts
        case points
        case deletedRouteIDs = "deleted_route_ids"
    }

    /// Builds the upload payloads for routes and route deletions. A route is split into parts
    /// of at most `WorkoutRouteLimits.pointsPerPartMax` points that share one export ID, and a
    /// route without points is skipped. Deletions follow in payloads of their own.
    static func make(
        routes: [HealthWorkoutRoute],
        deletedRouteIDs: [String],
        deviceID: String
    ) -> [WorkoutRouteUploadPayload] {
        var payloads: [WorkoutRouteUploadPayload] = []
        for route in routes {
            payloads.append(contentsOf: makeRouteParts(route, deviceID: deviceID))
        }
        let deletionCountMax = WorkoutRouteLimits.deletedRouteIDsPerPayloadMax
        for ids in slices(of: deletedRouteIDs, countMax: deletionCountMax) {
            payloads.append(makeDeletion(routeIDs: ids, deviceID: deviceID))
        }
        assert(
            payloads.allSatisfy { $0.points.count <= WorkoutRouteLimits.pointsPerPartMax },
            "Every part is within the point limit"
        )
        assert(
            payloads.allSatisfy { $0.deletedRouteIDs.count <= deletionCountMax },
            "Every deletion payload is within the ID limit"
        )
        return payloads
    }

    private static func makeRouteParts(
        _ route: HealthWorkoutRoute, deviceID: String
    ) -> [WorkoutRouteUploadPayload] {
        let chunks = slices(of: route.points, countMax: WorkoutRouteLimits.pointsPerPartMax)
        guard !chunks.isEmpty else { return [] }
        let exportID = UUID()
        var partPayloads: [WorkoutRouteUploadPayload] = []
        partPayloads.reserveCapacity(chunks.count)
        for (index, points) in chunks.enumerated() {
            assert(!points.isEmpty, "Every part carries points")
            partPayloads.append(WorkoutRouteUploadPayload(
                deviceID: deviceID,
                exportID: exportID,
                routeID: route.routeID,
                workoutID: route.workoutID,
                startAt: route.startAt,
                endAt: route.endAt,
                sourceName: route.sourceName,
                part: index + 1,
                parts: chunks.count,
                points: points,
                deletedRouteIDs: []
            ))
        }
        assert(partPayloads.count == chunks.count, "Every chunk becomes one part")
        return partPayloads
    }

    private static func makeDeletion(
        routeIDs: [String], deviceID: String
    ) -> WorkoutRouteUploadPayload {
        assert(!routeIDs.isEmpty, "A deletion payload deletes at least one route")
        return WorkoutRouteUploadPayload(
            deviceID: deviceID,
            exportID: UUID(),
            routeID: nil,
            workoutID: nil,
            startAt: nil,
            endAt: nil,
            sourceName: nil,
            part: nil,
            parts: nil,
            points: [],
            deletedRouteIDs: routeIDs
        )
    }

    /// Splits `elements` into consecutive slices of at most `countMax` elements, in order.
    private static func slices<Element>(of elements: [Element], countMax: Int) -> [[Element]] {
        precondition(countMax > 0, "A slice holds at least one element")
        var sliced: [[Element]] = []
        var startIndex = 0
        // Each pass advances by at least one element, so the loop runs at most `count` times.
        while startIndex < elements.count {
            let endIndex = min(startIndex + countMax, elements.count)
            assert(endIndex > startIndex, "Every slice holds at least one element")
            sliced.append(Array(elements[startIndex..<endIndex]))
            startIndex = endIndex
        }
        assert(sliced.count <= elements.count, "There are never more slices than elements")
        return sliced
    }
}

/// A route upload part queued in the local store for one destination.
struct WorkoutRouteBatch: Codable, Identifiable, Equatable {
    let id: UUID
    let payload: WorkoutRouteUploadPayload
    let destination: String
    let createdAt: Date
    var attemptCount: Int
    var lastError: String?

    init(
        id: UUID = UUID(),
        payload: WorkoutRouteUploadPayload,
        destination: String,
        createdAt: Date = Date(),
        attemptCount: Int = 0,
        lastError: String? = nil
    ) {
        self.id = id
        self.payload = payload
        self.destination = destination
        self.createdAt = createdAt
        self.attemptCount = attemptCount
        self.lastError = lastError
        // Only our own code calls this initializer; decoding stored batches uses the synthesized
        // `init(from:)`, so these checks never see database contents.
        assert(attemptCount >= 0, "A route batch's attempt count is never negative")
        assert(!destination.isEmpty, "A route batch is queued for a destination")
    }
}
