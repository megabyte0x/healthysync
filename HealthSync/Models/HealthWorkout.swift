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

    static func make(
        routes: [HealthWorkoutRoute],
        deletedRouteIDs: [String],
        deviceID: String
    ) -> [WorkoutRouteUploadPayload] {
        var payloads: [WorkoutRouteUploadPayload] = []
        for route in routes {
            let chunks = stride(from: 0, to: route.points.count, by: 2_000).map { start in
                Array(route.points[start..<min(start + 2_000, route.points.count)])
            }
            guard !chunks.isEmpty else { continue }
            let exportID = UUID()
            for (index, points) in chunks.enumerated() {
                payloads.append(WorkoutRouteUploadPayload(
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
        }
        for ids in stride(from: 0, to: deletedRouteIDs.count, by: 2_000).map({ start in
            Array(deletedRouteIDs[start..<min(start + 2_000, deletedRouteIDs.count)])
        }) {
            payloads.append(WorkoutRouteUploadPayload(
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
                deletedRouteIDs: ids
            ))
        }
        return payloads
    }
}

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
    }
}
