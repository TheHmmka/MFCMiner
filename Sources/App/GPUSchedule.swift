import Foundation

struct GPUSchedule: Codable, Equatable {
    static let loadLevels = [25, 50, 75, 100]

    struct Period {
        let start: Date
        let load: Int
    }

    var enabled = false
    var dayStart = 8 * 60
    var nightStart = 22 * 60
    var dayLoad = 75
    var overridePeriodStart: Date?
    var overrideLoad: Int?

    var isValid: Bool {
        (0..<1440).contains(dayStart) && (0..<1440).contains(nightStart) &&
            dayStart != nightStart && Self.loadLevels.contains(dayLoad)
    }

    static func timeLabel(_ minuteOfDay: Int) -> String {
        String(format: "%02d:%02d", minuteOfDay / 60, minuteOfDay % 60)
    }

    func period(at now: Date, calendar: Calendar = .autoupdatingCurrent) -> Period? {
        guard enabled, isValid else { return nil }
        let today = calendar.startOfDay(for: now)
        guard let yesterday = calendar.date(byAdding: .day, value: -1, to: today) else { return nil }

        let transitions = [(dayStart, dayLoad), (nightStart, 100)].sorted { $0.0 < $1.0 }
        var current: Period?
        for date in [yesterday, today] {
            for (minute, load) in transitions {
                // Resolve missing times after a clock change, and use the first occurrence of repeated times.
                guard let start = calendar.date(bySettingHour: minute / 60, minute: minute % 60, second: 0,
                                                of: date, matchingPolicy: .nextTime, repeatedTimePolicy: .first),
                      calendar.isDate(start, inSameDayAs: date),
                      start <= now, start >= (current?.start ?? .distantPast) else { continue }
                current = Period(start: start, load: load)
            }
        }
        return current
    }

    func load(in period: Period) -> Int {
        if overridePeriodStart == period.start, let overrideLoad, Self.loadLevels.contains(overrideLoad) {
            return overrideLoad
        }
        return period.load
    }
}
