import Foundation
import HealthKit

enum HealthKitTypeRegistry {
    /// Workouts read their heart rate, energy, effort and distances, so selecting workouts asks
    /// for those types too. Routes are a separate permission and are asked for only on request.
    static func readTypes(
        for selectedTypes: Set<HealthDataType>, includeWorkoutRoutes: Bool = false
    ) -> Set<HKObjectType> {
        var types = selectedTypes
        if types.contains(.workouts) {
            types.formUnion([
                .heartRate, .activeEnergy, .basalEnergy, .physicalEffort,
                .workoutEffortScore, .estimatedWorkoutEffortScore,
                .distanceWalkingRunning, .distanceCycling, .distanceSwimming, .distanceWheelchair,
                .distanceCrossCountrySkiing, .distanceDownhillSnowSports, .distancePaddleSports,
                .distanceRowing, .distanceSkatingSports
            ])
        }
        assert(types.isSuperset(of: selectedTypes), "Workout types only add to the selection.")
        var readTypes = Set(types.compactMap { objectType(for: $0) })
        if includeWorkoutRoutes, selectedTypes.contains(.workouts) {
            readTypes.insert(HKSeriesType.workoutRoute())
        }
        assert(readTypes.count <= types.count + 1, "At most one object type for each data type.")
        return readTypes
    }

    static func sampleType(for type: HealthDataType) -> HKSampleType? {
        objectType(for: type) as? HKSampleType
    }

    static func objectType(for type: HealthDataType) -> HKObjectType? {
        switch type.kind {
        case .quantity:
            guard let rawValue = type.healthKitIdentifierRawValue else { return nil }
            let identifier = HKQuantityTypeIdentifier(rawValue: rawValue)
            return HKQuantityType.quantityType(forIdentifier: identifier)
        case .category:
            guard let rawValue = type.healthKitIdentifierRawValue else { return nil }
            let identifier = HKCategoryTypeIdentifier(rawValue: rawValue)
            return HKCategoryType.categoryType(forIdentifier: identifier)
        case .workout:
            return HKObjectType.workoutType()
        }
    }

    /// The HealthKit unit to read a quantity type in, paired with the unit HealthSync reports.
    static func preferredQuantityUnit(
        for type: HealthDataType
    ) -> (hkUnit: HKUnit, sampleUnit: HealthSampleUnit)? {
        guard let sampleUnit = type.preferredSampleUnit else { return nil }
        assert(type.kind == .quantity, "Only quantity types have a preferred unit.")
        return (HKUnit(from: sampleUnit.healthKitUnitString), sampleUnit)
    }
}
