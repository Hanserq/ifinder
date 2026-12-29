import Foundation

/// Stable, local identifiers. A gallery preview never needs a device, file, or permission.
enum NativeWidget: String, CaseIterable, Sendable, Codable {
    case focus, audio, battery, reminders, moods, capture, shortcuts, workspace
    case shelf, downloads, pins, countdown, today, storage, connection, swatches
    case daylight, year, photo, habit, word, breathing, sensors, trash

    static let breathingTimerTag = "Breathing Break"

    static func isBreathing(_ snapshot: TimerSnapshot) -> Bool {
        snapshot.kind == .countdown && snapshot.label == breathingTimerTag
    }

    var title: String {
        switch self {
        case .focus: String(localized: "Focus Timer")
        case .audio: String(localized: "Audio & AirPods")
        case .battery: String(localized: "Battery")
        case .reminders: String(localized: "Reminders")
        case .moods: String(localized: "Mood Modes")
        case .capture: String(localized: "Quick Capture")
        case .shortcuts: String(localized: "Apple Shortcuts")
        case .workspace: String(localized: "Rooms")
        case .shelf: String(localized: "File Shelf")
        case .downloads: String(localized: "Downloads")
        case .pins: String(localized: "Clipboard Favorites")
        case .countdown: String(localized: "Countdown")
        case .today: String(localized: "Today")
        case .storage: String(localized: "Storage")
        case .connection: String(localized: "Wi-Fi")
        case .swatches: String(localized: "Color Palette")
        case .daylight: String(localized: "Daylight")
        case .year: String(localized: "Year Progress")
        case .photo: String(localized: "Photo")
        case .habit: String(localized: "Habit")
        case .word: String(localized: "Daily Word")
        case .breathing: String(localized: "Breathing Break")
        case .sensors: String(localized: "Mic & Camera")
        case .trash: String(localized: "Trash")
        }
    }

    var symbol: String {
        switch self {
        case .focus: "timer"
        case .audio: "airpodspro"
        case .battery: "battery.75percent"
        case .reminders: "checklist"
        case .moods: "moon.stars.fill"
        case .capture: "square.and.pencil"
        case .shortcuts: "square.2.layers.3d"
        case .workspace: "door.left.hand.open"
        case .shelf: "tray.full.fill"
        case .downloads: "arrow.down.circle.fill"
        case .pins: "pin.fill"
        case .countdown: "calendar.badge.clock"
        case .today: "calendar"
        case .storage: "internaldrive.fill"
        case .connection: "wifi"
        case .swatches: "paintpalette.fill"
        case .daylight: "sun.horizon.fill"
        case .year: "chart.bar.fill"
        case .photo: "photo.fill"
        case .habit: "checkmark.seal.fill"
        case .word: "book.closed.fill"
        case .breathing: "wind"
        case .sensors: "video.badge.checkmark"
        case .trash: "trash.fill"
        }
    }

    var tint: IconTint {
        switch self {
        case .focus, .daylight, .countdown: .orange
        case .battery, .habit, .breathing, .sensors: .mint
        case .moods, .shortcuts, .workspace, .storage: .indigo
        case .pins, .capture, .word: .yellow
        case .today, .photo, .swatches: .pink
        case .trash: .gray
        default: .blue
        }
    }

    var detail: String {
        switch self {
        case .focus: String(localized: "Pomodoro") + " · " + String(localized: "Focus History")
        case .audio: String(localized: "Switch audio output")
        case .battery: String(localized: "Charge and time remaining")
        case .reminders: String(localized: "Today") + " · " + String(localized: "Reminders")
        case .moods: CommandID.cycleMoodMode.name + " · " + CommandID.restoreMoodMode.name
        case .capture: CommandID.createNote.name + " · " + String(localized: "Reminders")
        case .shortcuts: String(localized: "Run a shortcut")
        case .workspace: CommandID.switchRoom.name
        case .shelf: String(localized: "Drop files here to keep them together.")
        case .downloads: String(localized: "Recent files in Downloads")
        case .pins: CommandID.clipboardHistory.name
        case .countdown: String(localized: "Days until a date you choose")
        case .today: String(localized: "Agenda") + " · " + String(localized: "Focus History")
        case .storage: String(localized: "Available disk space")
        case .connection: String(localized: "Wi-Fi") + " · IPv4"
        case .swatches: String(localized: "Pick Color") + " · HEX"
        case .daylight: String(localized: "Sunrise and sunset for your weather city")
        case .year: String(localized: "Year Progress") + " · %"
        case .photo: String(localized: "Choose a photo on this Mac")
        case .habit: String(localized: "Check in once a day")
        case .word: CommandID.define.name
        case .breathing: String(localized: "One minute to breathe")
        case .sensors: String(localized: "Active mic and camera check")
        case .trash: String(localized: "Space used by Trash")
        }
    }
}

extension NativeWidget {
    var sample: String {
        switch self {
        case .focus: "25:00  •  1/4"
        case .audio: "AirPods Pro"
        case .battery: "82%  ·  5h 10m"
        case .storage: "127 GB"
        case .connection: "192.168.1.1"
        case .daylight: "06:08 → 18:22"
        case .swatches: "#FF6B35"
        case .year: "68%"
        case .word: "Serendipity"
        case .breathing: "01:00"
        case .habit: "✓ 5/7"
        case .sensors: String(localized: "All clear")
        case .trash: "2.4 GB"
        default: detail
        }
    }

    static func dayKey(_ date: Date) -> String {
        String(PomodoroDay.key(date, calendar: .current))
    }

    static func yearFraction(_ date: Date, in calendar: Calendar = .current) -> Double {
        guard let year = calendar.dateInterval(of: .year, for: date) else { return 0 }
        return min(1, max(0, date.timeIntervalSince(year.start) / year.duration))
    }

    static func word(on date: Date) -> String {
        let words = ["serendipity", "ethereal", "halcyon", "sonder", "mellifluous", "resilience",
                     "clarity", "luminous", "effervescent", "curiosity", "solitude", "reverie",
                     "petrichor", "cadence", "tranquility", "ephemeral", "radiant", "verdant",
                     "luminescence", "eloquence", "equinox", "alacrity", "euphoria", "aurora",
                     "gossamer", "crescendo", "vivacious", "pristine", "mirth", "kinetic", "zenith"]
        return words[(Calendar.current.ordinality(of: .day, in: .year, for: date) ?? 1) % words.count]
    }

    /// Approximate solar time in the configured city. Avoid fake times for polar day/night.
    static func daylight(_ place: WeatherPlace, date: Date) -> (Date, Date)? {
        guard let zone = TimeZone(identifier: place.zone), place.isValid else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        guard let day = calendar.ordinality(of: .day, in: .year, for: date),
            let noon = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: date) else { return nil }
        let angle = Double(day - 1) * 2 * Double.pi / 365
        let dec = 0.006918 - 0.399912 * cos(angle) + 0.070257 * sin(angle)
            - 0.006758 * cos(2 * angle) + 0.000907 * sin(2 * angle)
            - 0.002697 * cos(3 * angle) + 0.00148 * sin(3 * angle)
        let equation = 229.18 * (0.000075 + 0.001868 * cos(angle) - 0.032077 * sin(angle)
            - 0.014615 * cos(2 * angle) - 0.040849 * sin(2 * angle))
        let lat = place.latitude * .pi / 180
        let cosine = cos(90.833 * .pi / 180) / (cos(lat) * cos(dec)) - tan(lat) * tan(dec)
        guard (-1.0...1.0).contains(cosine) else { return nil }
        let offset = Double(zone.secondsFromGMT(for: noon)) - 60 * (4 * place.longitude + equation)
        let solarNoon = noon.addingTimeInterval(offset - (offset / 86400).rounded() * 86400)
        let radius = acos(cosine) * 43200 / .pi
        return (solarNoon.addingTimeInterval(-radius), solarNoon.addingTimeInterval(radius))
    }
}
