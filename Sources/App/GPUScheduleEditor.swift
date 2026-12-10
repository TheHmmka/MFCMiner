import AppKit

@MainActor
func editGPUSchedule(_ schedule: GPUSchedule) -> GPUSchedule? {
    let alert = NSAlert()
    alert.messageText = Copy.text("Расписание GPU", "GPU schedule")
    alert.informativeText = Copy.text("По местному времени Mac. Ночью нагрузка 100%.",
                                      "Uses this Mac's local time. Nighttime load is 100%.")
    alert.addButton(withTitle: Copy.text("Сохранить", "Save"))
    alert.addButton(withTitle: Copy.text("Отмена", "Cancel"))

    let enabled = NSButton(checkboxWithTitle: Copy.text("Автоматически менять нагрузку", "Automatically change load"), target: nil, action: nil)
    enabled.state = schedule.enabled ? .on : .off

    let dayTime = timePicker(label: Copy.text("Начало дня", "Day start"), minutes: schedule.dayStart)
    let nightTime = timePicker(label: Copy.text("Начало ночи", "Night start"), minutes: schedule.nightStart)

    let dayLoad = NSPopUpButton(frame: .zero, pullsDown: false)
    for level in GPUSchedule.loadLevels {
        dayLoad.addItem(withTitle: "\(level)%")
        dayLoad.itemArray.last?.tag = level
    }
    dayLoad.selectItem(withTag: schedule.dayLoad)
    dayLoad.setAccessibilityLabel(Copy.text("Нагрузка днём", "Daytime GPU load"))

    let fields = NSGridView(views: [
        [NSTextField(labelWithString: Copy.text("Начало дня", "Day start")), dayTime],
        [NSTextField(labelWithString: Copy.text("Начало ночи", "Night start")), nightTime],
        [NSTextField(labelWithString: Copy.text("Нагрузка днём", "Daytime GPU load")), dayLoad],
    ])
    fields.columnSpacing = 16
    fields.rowSpacing = 8
    fields.column(at: 0).xPlacement = .leading
    fields.column(at: 1).xPlacement = .leading
    let stack = NSStackView(views: [enabled, fields])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 10
    stack.edgeInsets = NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
    stack.setFrameSize(stack.fittingSize)
    alert.accessoryView = stack

    NSApp.activate(ignoringOtherApps: true)
    while true {
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        _ = alert.window.makeFirstResponder(nil)

        var result = schedule
        result.enabled = enabled.state == .on
        result.dayStart = timeMinutes(dayTime)
        result.nightStart = timeMinutes(nightTime)
        result.dayLoad = dayLoad.selectedItem?.tag ?? schedule.dayLoad

        guard result.isValid else {
            alert.informativeText = Copy.text("Выбери разное время начала дня и ночи.",
                                              "Choose different day and night start times.")
            continue
        }
        return result
    }
}

@MainActor
private func timePicker(label: String, minutes: Int) -> NSDatePicker {
    let picker = NSDatePicker()
    picker.datePickerElements = [.hourMinute]
    picker.datePickerStyle = .textFieldAndStepper
    picker.locale = Locale(identifier: "en_GB")
    picker.timeZone = TimeZone(secondsFromGMT: 0)
    // The fields store only a time of day. A UTC reference date avoids DST normalization in the picker.
    picker.dateValue = Date(timeIntervalSince1970: 946684800 + TimeInterval(minutes * 60))
    picker.setAccessibilityLabel(label)
    return picker
}

@MainActor
private func timeMinutes(_ picker: NSDatePicker) -> Int {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    return calendar.component(.hour, from: picker.dateValue) * 60 + calendar.component(.minute, from: picker.dateValue)
}
