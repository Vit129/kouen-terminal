import AppKit
import Foundation
import KouenCore
import KouenIPC

@MainActor
final class AutomationFormAccessory: NSStackView, NSTextFieldDelegate {
    struct FormResult {
        let prompt: String
        let agent: String
        let intervalMinutes: Int
        let schedule: AutomationSchedule
        let options: AutomationOptions
    }

    private static let repeatTitles = [
        "Manual (On-demand only)",
        "Every 15 minutes",
        "Every 30 minutes",
        "Every 1 hour",
        "Every 2 hours",
        "Every 24 hours",
        "Hourly",
        "Daily",
        "Weekdays",
        "Weekly",
        "Custom cron..."
    ]

    private static let agentKeys = ["claude", "codex", "gemini", "auto"]
    private static let effortTitles = ["Default", "low", "medium", "high", "xhigh", "max"]

    let promptInput = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 22))
    private let agentPopup = NSPopUpButton()
    private let repeatPopup = NSPopUpButton()

    private let timeRow = NSStackView()
    private let timeField = NSTextField(frame: NSRect(x: 0, y: 0, width: 90, height: 22))

    private let minuteRow = NSStackView()
    private let minuteField = NSTextField(frame: NSRect(x: 0, y: 0, width: 70, height: 22))

    private let weekdayRow = NSStackView()
    private let weekdayPopup = NSPopUpButton()

    private let cronRow = NSStackView()
    private let cronField = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 22))

    private let previewLabel = NSTextField(labelWithString: "")

    private let precheckField = NSTextField(frame: NSRect(x: 0, y: 0, width: 250, height: 22))
    private let timeoutField = NSTextField(frame: NSRect(x: 0, y: 0, width: 60, height: 22))

    private let modelField = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 22))
    private let effortPopup = NSPopUpButton()

    private weak var createButton: NSButton?
    private var draft = AutomationScheduleDraft()

    init(createButton: NSButton?) {
        self.createButton = createButton
        super.init(frame: NSRect(x: 0, y: 0, width: 340, height: 320))
        setupUI()
        refreshState()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var result: FormResult? {
        let prompt = promptInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return nil }
        guard case let .valid(schedule, _, _) = draft.resolve() else { return nil }
        let agent = Self.agentKeys[max(0, min(agentPopup.indexOfSelectedItem, Self.agentKeys.count - 1))]
        let interval = schedule.kind == .interval ? (schedule.intervalMinutes ?? 0) : 0
        let precheck = precheckField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let timeoutVal = Int(timeoutField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        let modelVal = modelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let effortIdx = effortPopup.indexOfSelectedItem
        let effortVal: String? = effortIdx > 0 ? Self.effortTitles[effortIdx] : nil

        let options = AutomationOptions(
            precheckCommand: precheck.isEmpty ? nil : precheck,
            precheckTimeoutSeconds: timeoutVal,
            model: modelVal.isEmpty ? nil : modelVal,
            effort: effortVal
        )
        return FormResult(prompt: prompt, agent: agent, intervalMinutes: interval, schedule: schedule, options: options)
    }

    func validateForSubmit() -> String? {
        let prompt = promptInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if prompt.isEmpty {
            return "Prompt cannot be empty."
        }
        if case let .invalid(msg) = draft.resolve() {
            return msg
        }
        let modelVal = modelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !modelVal.isEmpty && !AutomationOptions.isValidModel(modelVal) {
            return "Model contains invalid characters (allowed: letters, digits, . _ : / -)."
        }
        return nil
    }

    private func setupUI() {
        orientation = .vertical
        alignment = .leading
        spacing = 8

        let promptLabel = NSTextField(labelWithString: "Task / Prompt:")
        promptLabel.font = .systemFont(ofSize: 11, weight: .medium)
        promptInput.placeholderString = "e.g. Run test suite & report failures"
        promptInput.delegate = self
        addArrangedSubview(promptLabel)
        addArrangedSubview(promptInput)

        agentPopup.addItems(withTitles: ["Claude (claude)", "Codex (codex)", "Gemini (gemini)", "Auto-Routed (auto)"])
        addArrangedSubview(labeledRow("AI Agent:", control: agentPopup))

        repeatPopup.addItems(withTitles: Self.repeatTitles)
        repeatPopup.target = self
        repeatPopup.action = #selector(repeatChanged)
        addArrangedSubview(labeledRow("Repeat:", control: repeatPopup))

        // Conditional: Time (Daily/Weekdays/Weekly)
        timeRow.orientation = .horizontal
        timeRow.spacing = 8
        let timeLabel = NSTextField(labelWithString: "Time (24h HH:mm):")
        timeLabel.font = .systemFont(ofSize: 11, weight: .medium)
        timeField.placeholderString = "09:00"
        timeField.stringValue = draft.timeText
        timeField.delegate = self
        timeRow.addArrangedSubview(timeLabel)
        timeRow.addArrangedSubview(timeField)
        addArrangedSubview(timeRow)

        // Conditional: Minute (Hourly)
        minuteRow.orientation = .horizontal
        minuteRow.spacing = 8
        let minLabel = NSTextField(labelWithString: "At minute (0-59):")
        minLabel.font = .systemFont(ofSize: 11, weight: .medium)
        minuteField.placeholderString = "0"
        minuteField.stringValue = draft.minuteText
        minuteField.delegate = self
        minuteRow.addArrangedSubview(minLabel)
        minuteRow.addArrangedSubview(minuteField)
        addArrangedSubview(minuteRow)

        // Conditional: Weekday (Weekly)
        weekdayRow.orientation = .horizontal
        weekdayRow.spacing = 8
        let wdLabel = NSTextField(labelWithString: "Weekday:")
        wdLabel.font = .systemFont(ofSize: 11, weight: .medium)
        weekdayPopup.addItems(withTitles: ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"])
        weekdayPopup.selectItem(at: draft.weekday)
        weekdayPopup.target = self
        weekdayPopup.action = #selector(weekdayChanged)
        weekdayRow.addArrangedSubview(wdLabel)
        weekdayRow.addArrangedSubview(weekdayPopup)
        addArrangedSubview(weekdayRow)

        // Conditional: Custom cron
        cronRow.orientation = .vertical
        cronRow.alignment = .leading
        cronRow.spacing = 2
        let cronInputRow = NSStackView()
        cronInputRow.orientation = .horizontal
        cronInputRow.spacing = 8
        let cronLabel = NSTextField(labelWithString: "Cron:")
        cronLabel.font = .systemFont(ofSize: 11, weight: .medium)
        cronField.placeholderString = "*/30 * * * *"
        cronField.toolTip = "Examples:\n0 9 * * 1-5 (weekdays 09:00)\n*/15 * * * * (every 15 min)\n0 0 1 * * (monthly)"
        cronField.delegate = self
        cronInputRow.addArrangedSubview(cronLabel)
        cronInputRow.addArrangedSubview(cronField)
        let cronHint = NSTextField(labelWithString: "minute hour day-of-month month day-of-week")
        cronHint.font = .systemFont(ofSize: 10)
        cronHint.textColor = .secondaryLabelColor
        cronRow.addArrangedSubview(cronInputRow)
        cronRow.addArrangedSubview(cronHint)
        addArrangedSubview(cronRow)

        previewLabel.font = .systemFont(ofSize: 11)
        previewLabel.lineBreakMode = .byTruncatingTail
        addArrangedSubview(previewLabel)

        // Precheck + timeout
        let precheckLabel = NSTextField(labelWithString: "Precheck command (optional, runs in repo; non-zero exit skips the run):")
        precheckLabel.font = .systemFont(ofSize: 11, weight: .medium)
        precheckField.placeholderString = "e.g. git status --porcelain | grep -q ."
        let timeoutLabel = NSTextField(labelWithString: "Timeout (s):")
        timeoutLabel.font = .systemFont(ofSize: 11)
        let numFmt = NumberFormatter()
        numFmt.allowsFloats = false
        numFmt.minimum = 1
        numFmt.maximum = 600
        timeoutField.formatter = numFmt
        timeoutField.stringValue = "60"
        let precheckH = NSStackView()
        precheckH.orientation = .horizontal
        precheckH.spacing = 6
        precheckH.addArrangedSubview(precheckField)
        precheckH.addArrangedSubview(timeoutLabel)
        precheckH.addArrangedSubview(timeoutField)
        addArrangedSubview(precheckLabel)
        addArrangedSubview(precheckH)

        // Model + Effort
        modelField.placeholderString = "e.g. claude-opus-4-5"
        modelField.delegate = self
        effortPopup.addItems(withTitles: Self.effortTitles)
        let aiRow = NSStackView()
        aiRow.orientation = .horizontal
        aiRow.spacing = 8
        let modelLabel = NSTextField(labelWithString: "Model:")
        modelLabel.font = .systemFont(ofSize: 11, weight: .medium)
        let effortLabel = NSTextField(labelWithString: "Effort:")
        effortLabel.font = .systemFont(ofSize: 11, weight: .medium)
        aiRow.addArrangedSubview(modelLabel)
        aiRow.addArrangedSubview(modelField)
        aiRow.addArrangedSubview(effortLabel)
        aiRow.addArrangedSubview(effortPopup)
        addArrangedSubview(aiRow)
    }

    private func labeledRow(_ title: String, control: NSView) -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 8
        let lbl = NSTextField(labelWithString: title)
        lbl.font = .systemFont(ofSize: 11, weight: .medium)
        row.addArrangedSubview(lbl)
        row.addArrangedSubview(control)
        return row
    }

    @objc private func repeatChanged() {
        switch repeatPopup.indexOfSelectedItem {
        case 0: draft.choice = .manual
        case 1: draft.choice = .interval(15)
        case 2: draft.choice = .interval(30)
        case 3: draft.choice = .interval(60)
        case 4: draft.choice = .interval(120)
        case 5: draft.choice = .interval(1440)
        case 6: draft.choice = .hourly
        case 7: draft.choice = .daily
        case 8: draft.choice = .weekdays
        case 9: draft.choice = .weekly
        default: draft.choice = .cron
        }
        refreshState()
    }

    @objc private func weekdayChanged() {
        draft.weekday = max(0, min(6, weekdayPopup.indexOfSelectedItem))
        refreshState()
    }

    func controlTextDidChange(_ obj: Notification) {
        draft.timeText = timeField.stringValue
        draft.minuteText = minuteField.stringValue
        draft.cronText = cronField.stringValue
        refreshState()
    }

    private func refreshState() {
        switch draft.choice {
        case .manual, .interval:
            timeRow.isHidden = true
            minuteRow.isHidden = true
            weekdayRow.isHidden = true
            cronRow.isHidden = true
        case .hourly:
            timeRow.isHidden = true
            minuteRow.isHidden = false
            weekdayRow.isHidden = true
            cronRow.isHidden = true
        case .daily, .weekdays:
            timeRow.isHidden = false
            minuteRow.isHidden = true
            weekdayRow.isHidden = true
            cronRow.isHidden = true
        case .weekly:
            timeRow.isHidden = false
            minuteRow.isHidden = true
            weekdayRow.isHidden = false
            cronRow.isHidden = true
        case .cron:
            timeRow.isHidden = true
            minuteRow.isHidden = true
            weekdayRow.isHidden = true
            cronRow.isHidden = false
        }

        let outcome = draft.resolve()
        switch outcome {
        case .valid(_, let cron, let nextRun):
            previewLabel.textColor = .secondaryLabelColor
            previewLabel.stringValue = AutomationScheduleFormatter.previewLine(
                choice: draft.choice, cron: cron, nextRun: nextRun
            )
            let promptOk = !promptInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let modelVal = modelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let modelOk = modelVal.isEmpty || AutomationOptions.isValidModel(modelVal)
            createButton?.isEnabled = promptOk && modelOk
        case .invalid(let msg):
            previewLabel.textColor = .systemRed
            previewLabel.stringValue = msg
            createButton?.isEnabled = false
        }

        layoutSubtreeIfNeeded()
        let size = fittingSize
        frame = NSRect(x: 0, y: 0, width: max(340, size.width), height: size.height)
    }
}
