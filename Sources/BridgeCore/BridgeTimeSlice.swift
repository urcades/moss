import Foundation

internal let bridgeTimeSliceTimeZoneIdentifier = "America/New_York"

package enum BridgeTimeSlicePhase: String, Equatable, Sendable {
    case day
    case night
}

package struct BridgeTimeSlice: Equatable, Sendable {
    package var id: String
    package var title: String
    package var startsAt: Date
    package var endsAt: Date
    package var phase: BridgeTimeSlicePhase

    package init(id: String, title: String, startsAt: Date, endsAt: Date, phase: BridgeTimeSlicePhase) {
        self.id = id
        self.title = title
        self.startsAt = startsAt
        self.endsAt = endsAt
        self.phase = phase
    }
}

/// Resolves the fixed civil-time bucket that owns an Apple Message.
/// Day is 06:00–18:00; night is 18:00–06:00 and is dated by its evening.
internal func bridgeTimeSlice(
    containing date: Date,
    timeZone: TimeZone = TimeZone(identifier: bridgeTimeSliceTimeZoneIdentifier)!
) -> BridgeTimeSlice {
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = Locale(identifier: "en_US_POSIX")
    calendar.timeZone = timeZone

    let startOfDay = calendar.startOfDay(for: date)
    let hour = calendar.component(.hour, from: date)
    let phase: BridgeTimeSlicePhase
    let startsAt: Date
    let endsAt: Date

    if hour < 6 {
        phase = .night
        let previousDay = calendar.date(byAdding: .day, value: -1, to: startOfDay)!
        startsAt = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: previousDay)!
        endsAt = calendar.date(bySettingHour: 6, minute: 0, second: 0, of: startOfDay)!
    } else if hour < 18 {
        phase = .day
        startsAt = calendar.date(bySettingHour: 6, minute: 0, second: 0, of: startOfDay)!
        endsAt = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: startOfDay)!
    } else {
        phase = .night
        startsAt = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: startOfDay)!
        let nextDay = calendar.date(byAdding: .day, value: 1, to: startOfDay)!
        endsAt = calendar.date(bySettingHour: 6, minute: 0, second: 0, of: nextDay)!
    }

    let components = calendar.dateComponents([.year, .month, .day], from: startsAt)
    let id = String(
        format: "slice-%04d-%02d-%02d-%@",
        components.year!, components.month!, components.day!, phase.rawValue
    )
    let formatter = DateFormatter()
    formatter.calendar = calendar
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = timeZone
    formatter.dateFormat = "MMMM d"
    let title = "\(formatter.string(from: startsAt)) (\(phase == .day ? "Day" : "Night"))"
    return BridgeTimeSlice(id: id, title: title, startsAt: startsAt, endsAt: endsAt, phase: phase)
}
