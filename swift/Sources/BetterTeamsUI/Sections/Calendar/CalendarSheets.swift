// CalendarSheets.swift — New Meeting… and Join with ID or Link…
// (UI-SPEC §6.4, §9.5). Presented by SheetPresenter; Cancel + a
// default action. New Meeting schedules through `CalendarWeekStore`
// (demo: in-memory); Join parses through `MeetingsViewModel`
// (`JoinParse`) and opens the call pre-join in the chosen presentation.
import OstMacCore
import SwiftUI

private struct CalendarSheetFrame<Content: View>: View {
    let title: String
    let action: String
    let enabled: Bool
    let busy: String?
    let error: String?
    let perform: () -> Void
    @ViewBuilder let content: Content
    @Environment(\.windowModel) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            content
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    if let busy {
                        ProgressView().controlSize(.small)
                        Text(busy).foregroundStyle(.secondary)
                    } else if let error {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.failed)
                        Text(error).foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
                .lineLimit(2)
                // A real spacer: the status stack is empty when idle, and a
                // frame on empty content does not render, which pinned the
                // buttons leading. Buttons trail (HIG).
                Spacer(minLength: 0)
                Button("Cancel", role: .cancel) {
                    model?.app?.calWeek.clearUpdateError()
                    model?.dismissSheet()
                }
                .keyboardShortcut(.cancelAction)
                Button(action, action: perform)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!enabled || busy != nil)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}

private func prompt(_ s: String) -> Text {
    Text(s).foregroundStyle(Color(nsColor: .placeholderTextColor))
}

private func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

/// New Meeting (§6.4): subject, start, end, Teams-meeting toggle.
struct NewMeetingSheet: View {
    @ObservedObject var week: CalendarWeekStore
    @State private var subject = ""
    @State private var start = NewMeetingSheet.nextHalfHour(RelativeClock.shared.now)
    @State private var end = NewMeetingSheet.nextHalfHour(RelativeClock.shared.now).addingTimeInterval(1800)
    @State private var online = true
    @State private var channel: ChannelTarget?
    @State private var submitted = false
    /// The presentation this submit belongs to: the landing event closes
    /// only it, never a sheet opened meanwhile.
    @State private var submitGeneration: Int?
    @Environment(\.windowModel) private var model

    var body: some View {
        CalendarSheetFrame(title: "New Meeting", action: "Schedule",
                           enabled: !trimmed(subject).isEmpty && end > start,
                           busy: week.scheduling ? "Scheduling…" : nil,
                           error: submitted ? week.scheduleError : nil, perform: schedule) {
            Form {
                TextField("Subject", text: $subject, prompt: prompt("Add a title"))
                DatePicker("Starts", selection: $start)
                DatePicker("Ends", selection: $end)
                Toggle("Teams meeting", isOn: $online)
                channelPicker
            }
            .formStyle(.columns)
            if let channel {
                Text("Also posts to \(channel.teamName) / \(channel.channelName).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .onChange(of: week.scheduling) { _, busy in
            // Async (live) path: close once the created event landed.
            if !busy, submitted, week.scheduleError == nil { model?.dismissSheet(generation: submitGeneration) }
        }
    }

    /// Channel picker ("schedule in a channel"): the event stays on the
    /// organizer calendar; scheduling also posts it to the channel.
    @ViewBuilder private var channelPicker: some View {
        if let teams = model?.app?.teams {
            ChannelPickerRow(teams: teams, channel: $channel)
        }
    }

    private func schedule() {
        submitted = true
        submitGeneration = model?.sheetGeneration
        week.schedule(subject: subject, start: CalWeek.graphDateTime(start),
                      end: CalWeek.graphDateTime(end), online: online, channel: channel)
        // Local (demo) path completes synchronously.
        if !week.scheduling, week.scheduleError == nil { model?.dismissSheet() }
    }

    /// The next :00 or :30 after `d`, on the exact boundary. Truncates
    /// to the minute first: `date(bySetting: .second, value: 0, of:)`
    /// searches forward, so a non-zero second landed a minute late
    /// (10:01 / 10:31).
    static func nextHalfHour(_ d: Date, calendar cal: Calendar = .current) -> Date {
        let minute = cal.dateInterval(of: .minute, for: d)?.start ?? d
        let m = cal.component(.minute, from: minute)
        let add = m < 30 ? 30 - m : 60 - m
        return cal.date(byAdding: .minute, value: add, to: minute) ?? minute
    }
}

/// Channel picker row for the New Meeting sheet: a native picker over
/// the joined teams' channels. Loads the list on first open (the
/// calendar route does not fetch teams itself).
private struct ChannelPickerRow: View {
    @ObservedObject var teams: TeamsViewModel
    @Binding var channel: ChannelTarget?

    var body: some View {
        Group {
            if !teams.teams.isEmpty {
                Picker("Channel", selection: $channel) {
                    Text("No channel").tag(nil as ChannelTarget?)
                    ForEach(teams.teams) { team in
                        ForEach(team.channels) { ch in
                            Text("\(team.name) / \(ch.name)")
                                .tag(ChannelTarget(teamID: team.teamId, channelID: ch.channelId,
                                                   teamName: team.name, channelName: ch.name) as ChannelTarget?)
                        }
                    }
                }
            }
        }
        .task { load() }
    }

    private func load() {
        if teams.teams.isEmpty { teams.refresh() }
    }
}

/// Join with ID or Link (§6.4): a meeting ID + passcode, or a pasted
/// Teams link / meeting thread. An ID resolves through Graph
/// (`MeetingsViewModel.joinByMeetingID`) to the meeting's join link and
/// joins in-app; an ID that can't be resolved shows an error (never a
/// browser hand-off).
struct JoinMeetingSheet: View {
    enum Mode: String, CaseIterable, Identifiable {
        case meetingID = "Meeting ID"
        case link = "Link"
        var id: Self { self }
    }

    @ObservedObject var meetings: MeetingsViewModel
    @State private var mode = Mode.meetingID
    @State private var meetingID = ""
    @State private var passcode = ""
    @State private var text = ""
    @State private var submitted = false
    @Environment(\.windowModel) private var model

    private var joinText: String? {
        switch mode {
        case .meetingID: Self.meetURL(id: meetingID, passcode: passcode)
        case .link: trimmed(text).isEmpty ? nil : trimmed(text)
        }
    }

    var body: some View {
        CalendarSheetFrame(title: "Join with ID or Link", action: "Join", enabled: joinText != nil,
                           busy: meetings.resolvingMeetingID ? "Finding meeting\u{2026}" : nil,
                           error: submitted && mode == .meetingID ? meetings.meetingIDError : nil,
                           perform: join) {
            Picker("Join with", selection: $mode) {
                ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Form {
                switch mode {
                case .meetingID:
                    TextField("Meeting ID", text: $meetingID, prompt: prompt("123 456 789 012"))
                    TextField("Passcode", text: $passcode, prompt: prompt("Required"))
                case .link:
                    TextField("Meeting link", text: $text, prompt: prompt("Paste a Teams meeting link"))
                }
            }
            .formStyle(.columns)
            HStack {
                Spacer()
                InfoButton(subject: "joining by link",
                           text: "The meeting opens where you chose to show calls in Settings.")
            }
        }
        .onChange(of: meetings.resolvingMeetingID) { _, busy in
            guard !busy, submitted, mode == .meetingID, meetings.meetingIDError == nil else { return }
            resolved()
        }
    }

    /// `https://teams.microsoft.com/meet/<digits>?p=<passcode>` for a
    /// meeting ID (spaces allowed, 9–15 digits) and a non-blank passcode;
    /// nil when either is missing or malformed.
    static func meetURL(id: String, passcode: String) -> String? {
        let digits = id.filter { !$0.isWhitespace }
        let pass = passcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (9 ... 15).contains(digits.count), digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber),
              !pass.isEmpty,
              let p = pass.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(["&", "=", "+", "#"]))
        else { return nil }
        return "https://teams.microsoft.com/meet/\(digits)?p=\(p)"
    }

    private func join() {
        guard let m = model, let raw = joinText else { return }
        if mode == .meetingID {
            // One call at a time: a running call comes forward instead.
            if let running = m.call, !running.ended {
                m.dismissSheet()
                running.show()
                return
            }
            submitted = true
            meetings.joinByMeetingID(meetingID, passcode: passcode)
            return
        }
        m.dismissSheet()
        guard m.beginCall(.meeting(id: raw, subject: "Meeting")) != nil else { return }
        meetings.joinText = raw
        meetings.submitJoin()
    }

    /// Meeting ID lookup finished without error: close the sheet. Found →
    /// the call opens on its pre-join. Not found / failed keep the sheet
    /// open with the error (never a browser hand-off).
    private func resolved() {
        guard let m = model else { return }
        m.dismissSheet()
        guard meetings.lastMeetingIDRoute == .inApp else { return }
        _ = m.beginCall(.meeting(id: meetings.joinText, subject: "Meeting"))
    }
}

/// Meet now (Teams calendar): name the meeting, then start it at once
/// or get a link to share. Creates an online meeting from now in the
/// signed-in user's calendar with no one else invited.
struct MeetNowSheet: View {
    @ObservedObject var week: CalendarWeekStore
    @State private var name = ""
    @State private var created: MeetingItem?
    @State private var copied = false
    @Environment(\.windowModel) private var model

    private var defaultName: String { "Meeting with \(model?.ownDisplayName ?? "You")" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Start a meeting now").font(.headline)
            Form {
                TextField("Meeting name", text: $name, prompt: prompt(defaultName))
                    .disabled(created != nil)
            }
            .formStyle(.columns)
            if let created, let link = created.joinURL {
                HStack(spacing: 6) {
                    Image(systemName: copied ? "checkmark.circle.fill" : "link").foregroundStyle(.tint)
                    Text(copied ? "Meeting link copied" : "Meeting link").foregroundStyle(.secondary)
                    Text(link).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(link)
                }
                .font(.caption)
            }
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    if week.meetingNow {
                        ProgressView().controlSize(.small)
                        Text("Creating meeting\u{2026}").foregroundStyle(.secondary)
                    } else if let error = week.meetNowError {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.failed)
                        Text(error).foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
                .lineLimit(2)
                Spacer(minLength: 0)
                Button("Cancel", role: .cancel) { close() }
                    .keyboardShortcut(.cancelAction)
                if created == nil {
                    Button("Get a link to share") { Task { await create(start: false) } }
                        .disabled(week.meetingNow)
                }
                Button("Start meeting") {
                    if let created { start(created) } else { Task { await create(start: true) } }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(week.meetingNow)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func close() {
        week.clearMeetNowError()
        model?.dismissSheet()
    }

    private func create(start now: Bool) async {
        let subject = trimmed(name).isEmpty ? defaultName : trimmed(name)
        guard let row = await week.meetNow(subject: subject) else { return }
        created = row
        if now {
            start(row)
        } else {
            CalendarSection.copyJoinLink(row)
            copied = row.joinURL != nil
        }
    }

    private func start(_ row: MeetingItem) {
        guard let m = model else { return }
        m.dismissSheet()
        CalendarSection.join(row, m)
    }
}

/// Edit an event you organize: title, time, location. A series
/// occurrence edits this event or (title/location) the whole series.
struct EditEventSheet: View {
    @ObservedObject var week: CalendarWeekStore
    let meeting: MeetingItem
    @State private var subject: String
    @State private var start: Date
    @State private var end: Date
    @State private var location: String
    @State private var responseRequested: Bool
    @State private var newTimeProposals: Bool
    @State private var hideAttendees: Bool
    @State private var lobby: MeetingLobbyBypass?
    @State private var presenters: MeetingPresenters?
    @State private var wholeSeries = false
    @Environment(\.windowModel) private var model

    init(week: CalendarWeekStore, meeting: MeetingItem) {
        self.week = week
        self.meeting = meeting
        let s = CalendarFormat.date(meeting.start) ?? RelativeClock.shared.now
        _subject = State(initialValue: meeting.subject)
        _start = State(initialValue: s)
        _end = State(initialValue: CalendarFormat.date(meeting.end) ?? s.addingTimeInterval(1800))
        _location = State(initialValue: meeting.info?.location ?? "")
        _responseRequested = State(initialValue: meeting.info?.responseRequested ?? true)
        _newTimeProposals = State(initialValue: meeting.info?.allowNewTimeProposals ?? true)
        _hideAttendees = State(initialValue: meeting.info?.hideAttendees ?? false)
        _lobby = State(initialValue: week.optionsSelections[meeting.id]?.lobby)
        _presenters = State(initialValue: week.optionsSelections[meeting.id]?.presenters)
    }

    /// The lobby/presenter choice changed since the last load or save.
    private var optionsChanged: Bool {
        let sel = week.optionsSelections[meeting.id]
        return (lobby != nil && lobby != sel?.lobby)
            || (presenters != nil && presenters != sel?.presenters)
    }

    /// The options write the user asked for, when both sides resolve to a
    /// performable choice. Nil when nothing changed — see `optionsBlocked`
    /// for the requested-but-unperformable case.
    private var optionsRequest: (lobby: MeetingLobbyBypass, presenters: MeetingPresenters)? {
        guard optionsChanged else { return nil }
        let sel = week.optionsSelections[meeting.id]
        guard let l = lobby ?? sel?.lobby, let pr = presenters ?? sel?.presenters else { return nil }
        // "Specific people" can only be echoed back untouched (the app
        // collects no presenter identities); newly choosing it is blocked.
        if pr == .specific, sel?.presenters != .specific { return nil }
        return (l, pr)
    }

    /// An options change was requested but cannot be performed yet (a side
    /// never loaded, failed to load, came back unrecognized, or newly
    /// picks "Specific people"). Save stays off until it resolves — the
    /// sheet never skips the write silently.
    private var optionsBlocked: Bool { optionsChanged && optionsRequest == nil }

    /// Why the options write is blocked (shown inline while blocked).
    private var optionsBlockedNote: String? {
        guard optionsBlocked else { return nil }
        let sel = week.optionsSelections[meeting.id]
        if !(sel?.unrecognized.isEmpty ?? true) {
            return "The server sent meeting options this app doesn’t recognize — they can’t be saved yet."
        }
        if week.optionsLoading.contains(meeting.id) { return "Meeting options are still loading." }
        return "Meeting options didn’t load — they can’t be saved yet."
    }

    /// Picker bindings: the user's pick, else the last loaded choice (the
    /// sheet opens before the load lands, so `@State` alone stays blank).
    private var lobbyBinding: Binding<MeetingLobbyBypass?> {
        Binding(get: { lobby ?? week.optionsSelections[meeting.id]?.lobby },
                set: { lobby = $0 })
    }

    private var presentersBinding: Binding<MeetingPresenters?> {
        Binding(get: { presenters ?? week.optionsSelections[meeting.id]?.presenters },
                set: { presenters = $0 })
    }

    private var patch: CalendarEventPatch {
        var p = CalendarEventPatch()
        if trimmed(subject) != meeting.subject { p.subject = trimmed(subject) }
        if trimmed(location) != (meeting.info?.location ?? "") { p.location = trimmed(location) }
        if !wholeSeries, !meeting.isAllDay {
            let s = CalWeek.graphDateTime(start), e = CalWeek.graphDateTime(end)
            if s != meeting.start.map({ String($0.prefix(19)) }) { p.start = s }
            if e != meeting.end.map({ String($0.prefix(19)) }) { p.end = e }
            // A moved meeting always sends both ends.
            if p.start != nil || p.end != nil { p.start = s; p.end = e }
        }
        // Organizer meeting options (lobby/presenter need the ungranted
        // OnlineMeetings scope; these are the event-level knobs).
        if meeting.isOrganizer {
            let info = meeting.info
            if responseRequested != (info?.responseRequested ?? true) { p.responseRequested = responseRequested }
            if newTimeProposals != (info?.allowNewTimeProposals ?? true) { p.allowNewTimeProposals = newTimeProposals }
            if hideAttendees != (info?.hideAttendees ?? false) { p.hideAttendees = hideAttendees }
        }
        return p
    }

    var body: some View {
        CalendarSheetFrame(title: "Edit Meeting", action: "Save",
                           enabled: !trimmed(subject).isEmpty && end > start && (!patch.isEmpty || optionsChanged) && !optionsBlocked,
                           busy: week.updating || week.savingOptionsID != nil ? "Saving\u{2026}" : nil,
                           error: week.updateError ?? week.optionsError, perform: save) {
            Form {
                if meeting.isSeries {
                    Picker("Apply to", selection: $wholeSeries) {
                        Text("This event").tag(false)
                        Text("All events in the series").tag(true)
                    }
                    .pickerStyle(.segmented)
                }
                TextField("Title", text: $subject, prompt: prompt("Add a title"))
                if !meeting.isAllDay {
                    DatePicker("Starts", selection: $start)
                        .disabled(wholeSeries)
                    DatePicker("Ends", selection: $end)
                        .disabled(wholeSeries)
                }
                TextField("Location", text: $location, prompt: prompt("Add a location"))
                if meeting.isOrganizer {
                    Section("Meeting options") {
                        Toggle("Request responses", isOn: $responseRequested)
                        Toggle("Allow new time proposals", isOn: $newTimeProposals)
                        Toggle("Hide attendee list", isOn: $hideAttendees)
                        if meeting.isOnline, meeting.joinURL != nil {
                            if week.optionsLoading.contains(meeting.id),
                               lobbyBinding.wrappedValue == nil,
                               presentersBinding.wrappedValue == nil {
                                ProgressView("Loading meeting options")
                                    .controlSize(.small)
                            } else {
                                if let note = optionsBlockedNote {
                                    Text(note)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Picker("Who can bypass the lobby", selection: lobbyBinding) {
                                    ForEach(MeetingLobbyBypass.allCases, id: \.self) { v in
                                        Text(MeetingLobbyLabel.label(v)).tag(Optional(v))
                                    }
                                }
                                Picker("Who can present", selection: presentersBinding) {
                                    ForEach(MeetingPresenters.allCases, id: \.self) { v in
                                        Text(MeetingLobbyLabel.label(v))
                                            .tag(Optional(v))
                                            .disabled(v == .specific)
                                    }
                                }
                                Text("“Specific people” isn’t offered — the app collects no presenter names yet.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .formStyle(.columns)
            .onAppear {
                if meeting.isOrganizer, meeting.isOnline {
                    week.loadOptions(meeting)
                }
            }
            if wholeSeries {
                HStack {
                    Spacer()
                    InfoButton(subject: "editing a series",
                               text: "Series times stay as they are; title and location change for every event.")
                }
            }
        }
    }

    private func save() {
        let p = patch
        let request = optionsRequest
        let wantOptions = optionsChanged
        let gen = model?.sheetGeneration
        Task {
            if !p.isEmpty {
                guard await week.update(meeting, patch: p, series: wholeSeries) else { return }
            }
            if wantOptions {
                // Never silently skip: without a performable request the
                // sheet stays open on the inline note instead of
                // dismissing a change it never wrote.
                guard let request,
                      await week.saveOptions(meeting, lobby: request.lobby, presenters: request.presenters) != nil
                else { return }
            }
            model?.dismissSheet(generation: gen)
        }
    }
}

/// Duplicate event (CALDETAIL): the new-event form prefilled with a copy
/// of an event — title, time, Teams meeting, location, people and rooms;
/// the description, categories, show-as, reminder and sensitivity carry
/// over unseen. Also the scheduling assistant's "New meeting at this time".
struct DuplicateEventSheet: View {
    @ObservedObject var week: CalendarWeekStore
    let draft: CalendarEventDraft
    var title = "Duplicate Event"
    /// Why the draft may be missing the source's description or people:
    /// the details read failed or had not landed when the draft was
    /// built. Shown instead of the "copied" note — never a silent copy
    /// without its promised description or attendees.
    var detailWarning: String?
    @State private var subject: String
    @State private var start: Date
    @State private var end: Date
    @State private var online: Bool
    @State private var location: String
    @State private var people: [EventAttendee]
    @State private var typed = ""
    @Environment(\.windowModel) private var model

    init(week: CalendarWeekStore, draft: CalendarEventDraft, title: String = "Duplicate Event",
         detailWarning: String? = nil) {
        self.week = week
        self.draft = draft
        self.title = title
        self.detailWarning = detailWarning
        _subject = State(initialValue: draft.subject)
        _start = State(initialValue: draft.start)
        _end = State(initialValue: draft.end)
        _online = State(initialValue: draft.online)
        _location = State(initialValue: draft.location ?? "")
        _people = State(initialValue: draft.attendees.filter { !$0.isRoom })
    }

    /// The draft as edited: the chips plus any address still typed.
    var edited: CalendarEventDraft {
        var d = draft
        d.subject = trimmed(subject)
        d.start = start
        d.end = end
        d.online = online
        d.location = trimmed(location).isEmpty ? nil : trimmed(location)
        let pending = CalendarWeekStore.recipients(typed)
            .filter { a in !people.contains { $0.email.lowercased() == a.lowercased() } }
            .map { EventAttendee(name: $0, email: $0) }
        d.attendees = people + pending + draft.attendees.filter(\.isRoom)
        return d
    }

    var body: some View {
        CalendarSheetFrame(title: title, action: "Save",
                           enabled: !trimmed(subject).isEmpty && end > start,
                           busy: week.creating ? "Saving\u{2026}" : nil,
                           error: week.createError, perform: save) {
            Form {
                TextField("Title", text: $subject, prompt: prompt("Add a title"))
                if draft.isAllDay {
                    DatePicker("Starts", selection: $start, displayedComponents: .date)
                    DatePicker("Ends", selection: $end, displayedComponents: .date)
                } else {
                    DatePicker("Starts", selection: $start)
                    DatePicker("Ends", selection: $end)
                }
                AttendeeChipsEditor(people: $people, typed: $typed)
                TextField("Location", text: $location, prompt: prompt("Add a location"))
                Toggle("Teams meeting", isOn: $online)
            }
            .formStyle(.columns)
            if let detailWarning {
                Text(detailWarning)
                    .font(.caption)
                    .foregroundStyle(Palette.failed)
            } else if !draft.attendees.isEmpty || draft.bodyHTML != nil {
                Text("Saving sends the invitation to the attendees. The description and categories are copied.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear { week.clearCreateError() }
    }

    private func save() {
        let d = edited
        let gen = model?.sheetGeneration
        Task {
            if await week.create(d) != nil { model?.dismissSheet(generation: gen) }
        }
    }
}

/// New webinar (CAL2-4): a draft Teams webinar (title, time, audience).
/// Graph virtual events create it unpublished; publishing stays in
/// Teams. After the draft lands the sheet offers configure (title /
/// description PATCH) and the registration list.
struct NewWebinarSheet: View {
    @ObservedObject var week: CalendarWeekStore
    @State private var title = ""
    @State private var description = ""
    @State private var audience = WebinarAudience.organization
    @State private var start = NewMeetingSheet.nextHalfHour(RelativeClock.shared.now).addingTimeInterval(86_400)
    @State private var end = NewMeetingSheet.nextHalfHour(RelativeClock.shared.now).addingTimeInterval(86_400 + 3600)
    @State private var createdID: String?
    @State private var savedNote = false
    @Environment(\.windowModel) private var model

    /// Evidence: `calendar?sheet=newWebinar&contact=<id>` opens the
    /// sheet on an existing draft (configure + registrations).
    init(week: CalendarWeekStore, createdID: String? = nil) {
        self.week = week
        _createdID = State(initialValue: createdID)
    }

    var body: some View {
        CalendarSheetFrame(title: "New Webinar", action: createdID == nil ? "Create Draft" : "Done",
                           enabled: createdID != nil || (!trimmed(title).isEmpty && end > start),
                           busy: week.creating ? "Creating\u{2026}" : nil,
                           error: week.createError, perform: create) {
            if let id = createdID {
                WebinarConfigureView(week: week, webinarID: id, title: $title,
                                     description: $description, savedNote: $savedNote)
                Divider()
                WebinarRegistrationsView(week: week, webinarID: id)
            } else {
                Form {
                    TextField("Title", text: $title, prompt: prompt("Webinar title"))
                    TextField("Description", text: $description, prompt: prompt("What the webinar covers"),
                              axis: .vertical)
                        .lineLimit(2 ... 4)
                    Picker("Audience", selection: $audience) {
                        ForEach(WebinarAudience.allCases, id: \.self) { a in
                            Text(a.label).tag(a)
                        }
                    }
                    DatePicker("Starts", selection: $start)
                    DatePicker("Ends", selection: $end)
                }
                .formStyle(.columns)
                Text("Webinars need a Teams webinar license. Attendees register on the event page.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear { week.clearCreateError() }
    }

    private func create() {
        if createdID != nil {
            model?.dismissSheet()
            return
        }
        Task {
            createdID = await week.createWebinar(
                title: title, start: start, end: end,
                description: trimmed(description).isEmpty ? nil : trimmed(description),
                audience: audience)
        }
    }
}

/// Configure a draft webinar (PATCH title / description; audience is
/// chosen at create time — the update endpoint does not list it).
private struct WebinarConfigureView: View {
    @ObservedObject var week: CalendarWeekStore
    let webinarID: String
    @Binding var title: String
    @Binding var description: String
    @Binding var savedNote: Bool

    var body: some View {
        Form {
            TextField("Title", text: $title)
            TextField("Description", text: $description, axis: .vertical)
                .lineLimit(2 ... 4)
        }
        .formStyle(.columns)
        HStack {
            if savedNote {
                Label("Saved", systemImage: "checkmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button("Save Changes") { save() }
                .disabled(week.webinarSaving || trimmed(title).isEmpty)
        }
        .font(.caption)
        if let err = week.webinarSaveError {
            Text(err).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func save() {
        savedNote = false
        Task {
            let patch = WebinarPatch(title: trimmed(title),
                                     description: trimmed(description).isEmpty ? nil : trimmed(description))
            if await week.saveWebinar(id: webinarID, patch: patch) { savedNote = true }
        }
    }
}

/// Registration list for a draft webinar (native List; refresh reads
/// Graph again).
struct WebinarRegistrationsView: View {
    @ObservedObject var week: CalendarWeekStore
    let webinarID: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Registrations\(countSuffix)")
                    .font(.headline)
                Spacer(minLength: 0)
                if week.webinarRegsLoading.contains(webinarID) {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Refresh") { week.loadWebinarRegistrations(id: webinarID, force: true) }
                        .font(.caption)
                }
            }
            if let err = week.webinarRegsError[webinarID] {
                Text(err).font(.caption).foregroundStyle(.secondary)
            } else if let regs = week.webinarRegs[webinarID] {
                if regs.isEmpty {
                    Text("No registrations yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    List(regs, id: \.id) { r in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.displayName)
                            Text(r.email).font(.caption).foregroundStyle(.secondary)
                        }
                        .badge(statusLabel(r.status))
                    }
                    .frame(minHeight: 120, maxHeight: 240)
                }
            } else {
                Text("Registration opens after publishing in Teams.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear { week.loadWebinarRegistrations(id: webinarID) }
    }

    private var countSuffix: String {
        guard let regs = week.webinarRegs[webinarID] else { return "" }
        return regs.isEmpty ? "" : " (\(regs.count))"
    }

    private func statusLabel(_ status: String?) -> Text {
        Text((status ?? "registered").capitalized)
    }
}
