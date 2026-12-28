import Foundation
import NetFS
import Testing
@testable import GliderEngine

@Suite struct ScheduleTests {
    private static func calendar(_ zone: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    private let berlin = calendar("Europe/Berlin")

    private func date(_ text: String, _ zone: String = "Europe/Berlin") -> Date {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: zone)
        format.dateFormat = "yyyy-MM-dd HH:mm"
        return format.date(from: text)!
    }

    private func at(_ hour: Int, _ minute: Int = 0, _ days: Set<Int> = Set(1...7)) -> Automation {
        var automation = Automation()
        automation.schedule = .at(minutes: [hour * 60 + minute], weekdays: days)
        automation.since = .distantPast
        return automation
    }

    private func every(_ minutes: Int) -> Automation {
        var automation = Automation()
        automation.schedule = .every(minutes: minutes)
        return automation
    }

    @Test func anIntervalCountsFromTheLastStart() {
        let now = date("2027-01-04 12:00")
        #expect(every(60).nextStart(after: now - 600, now: now, calendar: berlin) == now + 3000)
        #expect(every(60).nextStart(after: nil, now: now, calendar: berlin) == now)
        #expect(Automation().nextStart(after: nil, now: now, calendar: berlin) == nil)
        // A clock that was wrong says the last start is next year.
        #expect(every(60).nextStart(after: date("2028-01-01 00:00"), now: now, calendar: berlin) == now + 3600)
    }

    @Test func daysOfTheWeekCount() {
        // January 1, 2027 is a Friday.
        let workdays = at(20, 30, [2, 3, 4, 5, 6])
        #expect(workdays.nextStart(after: date("2027-01-01 20:30"), now: date("2027-01-01 21:00"), calendar: berlin) == date("2027-01-04 20:30"))
        var twice = at(9)
        twice.schedule = .at(minutes: [18 * 60, 9 * 60], weekdays: [6])
        #expect(twice.nextStart(after: date("2027-01-01 09:00"), now: date("2027-01-01 10:00"), calendar: berlin) == date("2027-01-01 18:00"))
        #expect(twice.nextStart(after: date("2027-01-01 18:00"), now: date("2027-01-01 18:10"), calendar: berlin) == date("2027-01-08 09:00"))
    }

    @Test func missedTimesAreCaughtUpOnce() {
        let daily = at(20), now = date("2027-01-10 08:00")
        let missed = daily.nextStart(after: date("2027-01-05 20:00"), now: now, calendar: berlin)
        #expect(missed == date("2027-01-06 20:00"))
        #expect(daily.nextStart(after: now, now: now + 60, calendar: berlin) == date("2027-01-10 20:00"))
    }

    @Test func missedTimesCanBeSkipped() {
        var daily = at(20), hourly = every(60)
        daily.catchesUp = false
        hourly.catchesUp = false
        let last = date("2027-01-05 20:00")
        #expect(daily.nextStart(after: last, now: date("2027-01-10 08:00"), calendar: berlin) == date("2027-01-10 20:00"))
        #expect(daily.nextStart(after: last, now: date("2027-01-10 20:05"), calendar: berlin) == date("2027-01-10 20:00"))   // a little late
        #expect(hourly.nextStart(after: last, now: date("2027-01-10 08:00"), calendar: berlin) == last + 3600)
    }

    @Test func aNewScheduleHasMissedNothing() {
        var daily = at(20)
        daily.since = date("2027-01-10 21:00")
        #expect(daily.nextStart(after: date("2027-01-01 10:00"), now: date("2027-01-10 21:01"), calendar: berlin) == date("2027-01-11 20:00"))
    }

    /// Clocks go from 2:00 to 3:00 on March 28 and from 3:00 back to 2:00 on October 31.
    @Test func daylightSavingNeitherSkipsNorRepeatsADay() {
        let night = at(2, 30)
        #expect(night.nextStart(after: date("2027-03-27 02:30"), now: date("2027-03-27 12:00"), calendar: berlin) == date("2027-03-28 03:00"))
        #expect(night.nextStart(after: date("2027-03-28 03:00"), now: date("2027-03-28 12:00"), calendar: berlin) == date("2027-03-29 02:30"))
        let first = night.nextStart(after: date("2027-10-30 02:30"), now: date("2027-10-30 12:00"), calendar: berlin)!
        #expect(first == date("2027-10-31 00:30", "UTC"))
        #expect(night.nextStart(after: first, now: first + 60, calendar: berlin) == date("2027-11-01 02:30"))
        let evening = at(20)
        #expect(evening.nextStart(after: date("2027-03-27 20:00"), now: date("2027-03-28 08:00"), calendar: berlin) == date("2027-03-28 20:00"))
    }

    @Test func aTimeMeansTheClockWhereTheMacIs() {
        let evening = at(20), last = date("2027-01-04 20:00")
        let tokyo = Self.calendar("Asia/Tokyo")
        #expect(evening.nextStart(after: last, now: last + 3600, calendar: tokyo) == date("2027-01-05 20:00", "Asia/Tokyo"))
        let newYork = Self.calendar("America/New_York")
        // Back in time: 20:00 comes again on the same day.
        #expect(evening.nextStart(after: last, now: last + 3600, calendar: newYork) == date("2027-01-04 20:00", "America/New_York"))
    }

    @Test func impossibleSchedulesAreRefused() {
        for schedule in [Schedule.every(minutes: 0), .at(minutes: [], weekdays: [1]), .at(minutes: [60], weekdays: []), .at(minutes: [1440], weekdays: [1]), .at(minutes: [0], weekdays: [8])] {
            #expect(!schedule.isValid)
        }
    }
}

@Suite struct ShareAddressTests {
    @Test func aPasswordNeverStays() throws {
        let address = try #require(ShareAddress(URL(string: "smb://me:SECRET@server.local/backup?x=1")!))
        #expect(address.text == "smb://server.local/backup" && address.server == "server.local")
        // Also not one that someone has put into a file.
        let read = try JSONDecoder().decode([ShareAddress].self, from: Data(#"["smb://me:SECRET@server.local/backup"]"#.utf8))
        #expect(read == [address])
        #expect(ShareAddress(URL(string: "smb://server.local")!) == nil)
        #expect(ShareAddress(URL(filePath: "/Volumes/backup")) == nil)
        #expect(ShareAddress(of: FileManager.default.temporaryDirectory) == nil)
    }

    @Test func errorsThatOnlyTheUserCanSolve() {
        for status in [EAUTH, EACCES, -128, -5045, -5997] { #expect(ShareError(status: status) == .loginNeeded) }
        #expect(ShareError(status: -5998) == .noSuchShare)
        #expect(ShareError(status: EHOSTUNREACH) == .unreachable(status: EHOSTUNREACH))
    }

    @Test func aFolderIsFoundUnderAnotherMountPoint() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "share-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appending(path: "home-1/Backups/Mac"), withIntermediateDirectories: true)
        let old = FolderReference(bookmark: Data(), lastKnownPath: "/Volumes/home/Backups/Mac")
        #expect(old.moved(to: root.appending(path: "home-1"))?.lastKnownPath == root.path + "/home-1/Backups/Mac")
        #expect(old.moved(to: root) == nil)
        #expect(FolderReference(bookmark: Data(), lastKnownPath: "/Users/me/Backups").moved(to: root) == nil)
    }

    @Test func automationIsSavedWithThePreset() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "presets-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        var preset = Preset(name: "Work", sources: [], destination: FolderReference(bookmark: Data(), lastKnownPath: "/Volumes/home"), strategy: .versioned)
        preset.automation = Automation()
        preset.automation?.schedule = .at(minutes: [1200], weekdays: [2, 3])
        preset.automation?.wifiNetworks = ["Home"]
        preset.destinationShare = ShareAddress(URL(string: "smb://server.local/home")!)
        try PresetStore(folder: folder).save(preset)
        #expect(try PresetStore(folder: folder).load().presets == [preset])
        preset.automation?.schedule = .every(minutes: 0)
        #expect(preset.problems == [.invalidAutomation])
        #expect(try JSONDecoder().decode(Automation.self, from: Data("{}".utf8)) == Automation())
    }
}
