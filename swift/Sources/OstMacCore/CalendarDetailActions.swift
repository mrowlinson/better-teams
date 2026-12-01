// CalendarDetailActions.swift — CALDETAIL lane: the details popup's
// actions on `CalendarWeekStore` past RSVP/edit: personal fields (show
// as, reminder, categories, private) on any copy, forward, remove an
// invitation from the calendar, attachment download, free/busy for the
// scheduling assistant, duplicate and webinar drafts. Live calls run
// detached (blocking Graph); demo (`localEdits`) stays in memory.
import Foundation

extension CalendarWeekStore {
    // MARK: personal fields

    /// Show as / reminder / categories / private on `row` (organizer or
    /// attendee: these live on the user's own copy). Applied at once;
    /// a failure rolls back and sets `personalError`.
    @discardableResult
    public func setPersonal(_ row: MeetingItem, _ patch: CalendarEventPatch) async -> Bool {
        guard patch.isPersonal, !patch.isEmpty else { return false }
        guard overlayCalendarID(for: row.id) == nil else {
            personalError = Self.readOnlyOverlayMessage
            return false
        }
        let id = row.id
        // B10 initiation binding: the mailbox at initiation, plus this
        // event's write generation. A switch mid-flight, or a newer
        // same-event write, drops this op's local application (the
        // server write already landed or failed closed on its own).
        let account = accountID
        personalGen[id, default: 0] &+= 1
        let gen = personalGen[id]!
        let snap = snapshotEntity(id: id)
        let change: (MeetingItem) -> MeetingItem? = { patch.applied(to: $0) }
        mutateRows({ $0.id == id }, change)
        personalError = nil
        if localEdits { return true }
        let runner = runners.update
        do {
            var updated = try await Task.blocking { try runner(id, patch) }.value
            // B10 stale drop: a switch or a newer same-event write owns
            // the rows now. The server write landed; report success
            // without touching B's (or the newer op's) state.
            guard gen == personalGen[id], account == accountID else { return true }
            if let r = patch.reminderMinutes, r < 0, updated.info?.reminderMinutes != nil {
                // Reminder off: confirm with a fresh read (the PATCH reply
                // can still carry the old reminder). This is a second
                // request in the same op: re-verify currency first (B10).
                let detail = runners.detail
                let fresh: CalendarEventDetail? = try? await Task.blocking { try detail(id) }.value
                guard gen == personalGen[id], account == accountID else { return true }
                if let fresh { updated = fresh.event }
                if updated.info?.reminderMinutes != nil {
                    // The write did not stick: report failure, not
                    // success-with-an-error-message.
                    personalError = "Outlook kept the reminder on for this event"
                    let final = updated
                    mutateRows({ $0.id == row.id }, { _ in final })
                    return false
                }
            }
            // A write that lands after an account switch still landed,
            // but its rows belong to the old mailbox.
            guard account == accountID else { return true }
            let final = updated
            mutateRows({ $0.id == id }, { _ in final })
            return true
        } catch {
            // B10 stale drop: never restore A's snapshot or surface A's
            // error under B (or over a newer same-event write — the
            // CAS restore below already skips touched copies).
            guard gen == personalGen[id], account == accountID else { return false }
            // Per-entity restore: only this row's copies roll back, and
            // only where no concurrent edit has since touched them.
            let stateAfterMutation = restoreEntity(snap, id: id, change: change)
            if state == stateAfterMutation { state = snap.stateBefore }
            personalError = Self.message(for: error)
            return false
        }
    }

    public func clearPersonalError() {
        personalError = nil
        removeError = nil
    }

    /// Categorize: read the master list once (fallback: Outlook's
    /// defaults plus names in use), keeping what's shown meanwhile.
    /// `categoriesLoaded` sets only after a successful load (C9): a
    /// failure leaves it clear so the next call retries.
    public func loadCategories() {
        let seen = meetings + monthMeetings
        if categoryList.isEmpty { categoryList = CalendarCategory.merged(nil, seen: seen) }
        guard !categoriesLoaded, !categoriesLoading, !localEdits else { return }
        categoriesLoading = true
        let runner = runners.categories
        let account = accountID
        Task {
            defer { categoriesLoading = false }
            let master = try? await Task.blocking { try runner() }.value
            guard let master, account == accountID else { return }
            categoryList = CalendarCategory.merged(master, seen: meetings + monthMeetings)
            categoriesLoaded = true
        }
    }

    // MARK: forward

    /// Forward the invitation to `recipients` (SMTP addresses).
    @discardableResult
    public func forward(_ row: MeetingItem, to recipients: [String], comment: String = "") async -> Bool {
        let to = recipients.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !to.isEmpty else {
            forwardError = "Add at least one recipient"
            return false
        }
        guard to.allSatisfy(Self.looksLikeAddress) else {
            forwardError = "Enter email addresses"
            return false
        }
        guard !forwarding else { return false }
        guard overlayCalendarID(for: row.id) == nil else {
            forwardError = Self.readOnlyOverlayMessage
            return false
        }
        // B10 initiation binding: A's error must not surface under B.
        let account = accountID
        forwardError = nil
        if localEdits { return true }
        forwarding = true
        defer { forwarding = false }
        let runner = runners.forward
        let id = row.id
        do {
            try await Task.blocking { try runner(id, to, comment) }.value
            return true
        } catch {
            guard account == accountID else { return false }
            forwardError = Self.message(for: error)
            return false
        }
    }

    public func clearForwardError() { forwardError = nil }

    /// One address rule, shared with the send boundary: exactly one
    /// `@` (split drops empties, so `a@@b` passed), no whitespace
    /// anywhere, and a dotted domain with non-empty labels.
    nonisolated static func looksLikeAddress(_ s: String) -> Bool {
        ShareOutlookDraft.isValidAddress(s)
    }

    /// Recipients typed as "a@x.com; b@y.com" / commas / newlines.
    nonisolated public static func recipients(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == ";" || $0 == "," || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    // MARK: remove (attendee Delete)

    /// Attendee "Delete": `decline` answers the organizer (Decline and
    /// delete); otherwise the event leaves only this calendar, no
    /// response sent. Organizers cancel instead (`cancel(eventID:)`).
    public func removeFromCalendar(_ row: MeetingItem, decline: Bool, series: Bool = false) {
        guard !row.isOrganizer else { return }
        guard overlayCalendarID(for: row.id) == nil else {
            removeError = Self.readOnlyOverlayMessage
            return
        }
        // B10 initiation binding for the failure path below.
        let account = accountID
        if decline {
            respond(to: row, .decline, series: series)
            return
        }
        let master = row.info?.seriesMasterID
        let target = series ? (master ?? row.id) : row.id
        let match: (MeetingItem) -> Bool = series && master != nil
            ? { $0.info?.seriesMasterID == master || $0.id == row.id }
            : { $0.id == row.id }
        // Snapshot the removed rows by match (every copy in every
        // collection): on failure only these come back (a concurrent
        // re-fetch or edit of any copy wins).
        let snap = snapshotEntity(matching: match)
        let removeChange: (MeetingItem) -> MeetingItem? = { _ in nil }
        mutateRows(match, removeChange)
        let stateAfterMutation = state
        removeError = nil
        if localEdits { return }
        let runner = runners.remove
        Task {
            do {
                try await Task.blocking { try runner(target) }.value
            } catch {
                // B10 stale drop: A's snapshots and error stay with A —
                // a failure landing after a switch must not restore the
                // old mailbox's rows over the new account.
                guard account == accountID else { return }
                _ = restoreEntity(snap, change: removeChange)
                if state == stateAfterMutation { state = snap.stateBefore }
                removeError = Self.message(for: error)
            }
        }
    }

    // MARK: attachments

    /// Download `file` of `eventID` into `downloadsFolder()` (never
    /// overwriting: "name 2.ext"); returns the saved file.
    @discardableResult
    public func downloadAttachment(eventID: String, _ file: EventAttachment) async -> URL? {
        if let done = savedAttachments[file.id], FileManager.default.fileExists(atPath: done.path) { return done }
        guard !downloading.contains(file.id) else { return nil }
        downloading.insert(file.id)
        attachmentErrors[file.id] = nil
        defer { downloading.remove(file.id) }
        let account = accountID
        let bytes: Data
        if localEdits {
            bytes = Data("Demo attachment: \(file.name)\n".utf8)
        } else {
            let runner = runners.attachment
            do {
                bytes = try await Task.blocking { try runner(eventID, file.id) }.value
            } catch {
                guard account == accountID else { return nil }
                attachmentErrors[file.id] = Self.message(for: error)
                return nil
            }
            // Bytes fetched for the old mailbox are not filed under the
            // new account's attachment map.
            guard account == accountID else { return nil }
        }
        let dir = downloadsFolder()
        // D13: sanitize the remote leaf, prove containment, and write
        // through an exclusively claimed name (no TOCTOU, no overwrite).
        guard let dest = SaveDestinations.reserveAndWrite(
            dir: dir, leaf: file.fileName, bytes: bytes)
        else {
            attachmentErrors[file.id] = "Couldn\u{2019}t save \u{201C}\(file.fileName)\u{201D}"
            return nil
        }
        savedAttachments[file.id] = dest
        return dest
    }

    // MARK: scheduling assistant

    /// Free/busy for `emails` over `[from, to)`. Empty input clears the
    /// grid (no stale rows); otherwise the previous grid stays on screen
    /// until the new one lands (no blank flash). Each call owns a request
    /// identity (C9): a slower earlier call landing after a newer one is
    /// dropped, and an account switch invalidates in-flight reads.
    public func loadFreeBusy(_ emails: [String], from: Date, to: Date) {
        let list = Array(Set(emails.map { $0.lowercased() }.filter { !$0.isEmpty })).sorted()
        freeBusyGeneration &+= 1
        let gen = freeBusyGeneration
        let account = accountID
        // The visible rows (or the in-flight read) belong to exactly
        // this request; the assistant treats anything else as stale.
        freeBusyEmails = list
        freeBusyFrom = from
        freeBusyTo = to
        guard !list.isEmpty else {
            freeBusy = []
            freeBusyError = nil
            freeBusyLoading = false
            return
        }
        freeBusyError = nil
        if localEdits {
            freeBusy = CalendarDemo.freeBusy(list, rows: meetings, from: from, to: to)
            freeBusyLoading = false
            return
        }
        freeBusyLoading = true
        let runner = runners.schedule
        Task {
            do {
                let got = try await Task.blocking { try runner(list, from, to) }.value
                guard gen == freeBusyGeneration, account == accountID else { return }
                freeBusy = got
            } catch {
                guard gen == freeBusyGeneration, account == accountID else { return }
                freeBusyError = Self.message(for: error)
            }
            guard gen == freeBusyGeneration, account == accountID else { return }
            freeBusyLoading = false
        }
    }

    // MARK: duplicate / webinar

    /// Create `draft` (Duplicate). Returns the row, or nil with
    /// `createError` set.
    public func create(_ draft: CalendarEventDraft) async -> MeetingItem? {
        let name = draft.subject.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            createError = "Title is required"
            return nil
        }
        guard draft.end > draft.start else {
            createError = "End must be after start"
            return nil
        }
        guard !creating else { return nil }
        createError = nil
        // B10 initiation binding (/me POST; see meetNow): a switch
        // mid-flight creates the event in the wrong mailbox. Stale
        // completions are compensated and never inserted locally.
        let account = accountID
        let row: MeetingItem
        if localEdits {
            meetNowCount += 1
            let tz = calendar.timeZone
            let id = (demoGate != nil ? "demo-cal-copy-" : "local-copy-") + "\(meetNowCount)"
            row = MeetingItem(
                meetingId: id, subject: name,
                start: CalendarTime.wallClock(draft.start, in: tz), end: CalendarTime.wallClock(draft.end, in: tz),
                joinURL: draft.online ? "https://teams.microsoft.com/l/meetup-join/19:meeting_\(id)@thread.v2/0" : nil,
                organizer: demoGate != nil ? CalendarDemo.owner : nil,
                organizerEmail: demoGate != nil ? CalendarDemo.ownerEmail : nil,
                isOrganizer: true, isOnline: draft.online, categories: draft.categories, isAllDay: draft.isAllDay,
                info: CalendarEventInfo(location: draft.location, myResponse: .organizer, showAs: draft.showAs ?? "busy",
                                        attendees: draft.attendees, sensitivity: draft.sensitivity,
                                        reminderMinutes: draft.reminderMinutes))
        } else {
            creating = true
            defer { creating = false }
            let runner = runners.create
            var d = draft
            d.subject = name
            let sent = d
            let account = accountID
            do {
                row = try await Task.blocking { try runner(sent) }.value
            } catch {
                guard account == accountID else { return nil }
                createError = Self.message(for: error)
                return nil
            }
            // A creation landing after a switch belongs to the old
            // mailbox: compensate server-side and report nil rather
            // than leaking the row (or the server event) cross-account.
            guard account == accountID else {
                await CalendarWeekStore.compensateStaleCreate(row, remove: runners.remove)
                return nil
            }
        }
        insert(row)
        return row
    }

    /// Create a draft Teams webinar; returns its id (publishing stays
    /// in Teams).
    public func createWebinar(title: String, start: Date, end: Date,
                              description: String? = nil,
                              audience: WebinarAudience = .organization) async -> String? {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if let err = WebinarPatch.error(title: name, start: start, end: end, description: description) {
            createError = err
            return nil
        }
        guard !creating else { return nil }
        createError = nil
        if localEdits { return "demo-webinar-\(Int(start.timeIntervalSince1970))" }
        creating = true
        defer { creating = false }
        let runner = runners.webinar
        let draft = WebinarDraft(title: name, start: start, end: end,
                                 description: CalendarEvents.nonEmpty(description), audience: audience)
        let account = accountID
        do {
            return try await Task.blocking { try runner(draft) }.value
        } catch {
            guard account == accountID else { return nil }
            createError = Self.message(for: error)
            return nil
        }
    }

    /// Configure a draft webinar (title / description / audience).
    /// Guards first; true when the PATCH landed.
    public func saveWebinar(id: String, patch: WebinarPatch) async -> Bool {
        if patch.isEmpty {
            webinarSaveError = "Nothing to save"
            return false
        }
        if let title = patch.title,
           title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            webinarSaveError = "Title is required"
            return false
        }
        if let description = patch.description, description.count > 2000 {
            webinarSaveError = "Description is too long"
            return false
        }
        guard !webinarSaving else { return false }
        // B10 initiation binding: A's error must not surface under B.
        let account = accountID
        webinarSaveError = nil
        if localEdits { return true }
        webinarSaving = true
        defer { webinarSaving = false }
        let runner = runners.updateWebinar
        do {
            try await Task.blocking { try runner(id, patch) }.value
            return true
        } catch {
            guard account == accountID else { return false }
            webinarSaveError = Self.message(for: error)
            return false
        }
    }

    /// Evidence only: demo registrations for a draft webinar (demo
    /// hosting; never live data).
    public func seedDemoRegistrations(id: String) {
        guard localEdits else { return }
        webinarRegs[id] = WebinarDemo.registrations
    }

    /// Read `id`'s registrants once (registration list view).
    public func loadWebinarRegistrations(id: String, force: Bool = false) {
        guard force || webinarRegs[id] == nil, !webinarRegsLoading.contains(id) else { return }
        if localEdits { return }
        webinarRegsLoading.insert(id)
        webinarRegsError[id] = nil
        let runner = runners.webinarRegistrations
        let account = accountID
        Task {
            do {
                let regs = try await Task.blocking { try runner(id) }.value
                guard account == accountID else { webinarRegsLoading.remove(id); return }
                webinarRegs[id] = regs
            } catch {
                guard account == accountID else { webinarRegsLoading.remove(id); return }
                webinarRegsError[id] = Self.message(for: error)
            }
            webinarRegsLoading.remove(id)
        }
    }

    /// The series master id of `m` (itself when it is the master); nil
    /// for a one-off.
    public static func seriesID(of m: MeetingItem) -> String? {
        guard let info = m.info, info.kind.isSeries else { return nil }
        return info.kind == .seriesMaster ? m.id : info.seriesMasterID
    }

    /// Read a series' occurrences once (-30 days ... +180 days).
    public func loadInstances(series id: String, force: Bool = false) {
        guard force || seriesInstances[id] == nil, !instancesLoading.contains(id) else { return }
        let from = Date().addingTimeInterval(-30 * 86_400)
        let to = Date().addingTimeInterval(180 * 86_400)
        instancesError[id] = nil
        if localEdits {
            if let gate = demoGate {
                seriesInstances[id] = CalendarDemo.instances(gate, series: id, from: from, to: to, calendar: calendar)
            }
            return
        }
        instancesLoading.insert(id)
        let runner = runners.instances
        let account = accountID
        Task {
            do {
                let rows = try await Task.blocking { try runner(id, from, to) }.value
                guard account == accountID else { instancesLoading.remove(id); return }
                seriesInstances[id] = rows.sorted { ($0.start ?? "") < ($1.start ?? "") }
            } catch {
                guard account == accountID else { instancesLoading.remove(id); return }
                instancesError[id] = Self.message(for: error)
            }
            instancesLoading.remove(id)
        }
    }

    public func clearCreateError() { createError = nil }

    // MARK: overlay (read-only extra calendars)

    /// Read the mailbox's calendar list once (the default calendar is
    /// dropped: its events come from the week read).
    public func loadCalendars(force: Bool = false) {
        guard overlayCalendars.isEmpty || force else { return }
        guard !calendarsLoading else { return }
        if localEdits {
            overlayCalendars = CalendarDemo.overlayCalendars()
            calendarsError = nil
            return
        }
        calendarsGeneration &+= 1
        let gen = calendarsGeneration
        let account = accountID
        calendarsLoading = true
        let runner = runners.calendars
        Task {
            do {
                let cals = try await Task.blocking { try runner() }.value
                    .filter { !$0.isDefault }
                guard gen == calendarsGeneration, account == accountID else { return }
                overlayCalendars = cals
                calendarsError = nil
                overlayIDs = overlayIDs.intersection(cals.map(\.id))
            } catch {
                guard gen == calendarsGeneration, account == accountID else { return }
                calendarsError = Self.message(for: error)
            }
            guard gen == calendarsGeneration, account == accountID else { return }
            calendarsLoading = false
        }
    }

    /// Overlay `id` on/off, then reload the shown week and month for it.
    public func setOverlay(id: String, on: Bool) {
        if on { overlayIDs.insert(id) } else {
            overlayIDs.remove(id)
            // B10: clearing an overlay must not leave its cached details
            // behind as apparently-writable primary-calendar events.
            // Evict them with the overlay (refetchable on demand).
            let ids = Set((overlayMeetings[id] ?? []).map(\.id)
                + (overlayMonthMeetings[id] ?? []).map(\.id))
            overlayMeetings[id] = nil
            overlayMonthMeetings[id] = nil
            for e in ids {
                details.removeValue(forKey: e)
                detailErrors.removeValue(forKey: e)
            }
        }
        refreshOverlay()
        refreshMonthOverlay()
    }

    /// (Re)read every overlaid calendar for the shown week. No-op when
    /// nothing is overlaid. Read-only: overlay rows are never written.
    public func refreshOverlay() {
        overlayWeekGeneration &+= 1
        let gen = overlayWeekGeneration
        let account = accountID
        let ids = overlayIDs.intersection(overlayCalendars.map(\.id))
        guard !ids.isEmpty else {
            overlayMeetings = [:]
            overlayWeekError = nil
            overlayWeekLoading = false
            return
        }
        let from = weekStart
        let to = calendar.date(byAdding: .day, value: 7, to: from) ?? from.addingTimeInterval(7 * 86_400)
        if localEdits {
            overlayWeekError = nil
            overlayMeetings = Dictionary(uniqueKeysWithValues: ids.map {
                ($0, CalendarDemo.overlayMeetings(weekStart: key(from), calendar: calendar))
            })
            return
        }
        overlayWeekLoading = true
        overlayWeekError = nil
        let runner = runners.calendarRange
        Task {
            var rows: [String: [MeetingItem]] = [:]
            var firstError: String?
            for id in ids.sorted() {
                do {
                    rows[id] = try await Task.blocking { try runner(id, from, to) }.value
                } catch {
                    firstError = firstError ?? Self.message(for: error)
                }
            }
            guard gen == overlayWeekGeneration, account == accountID else { return }
            // Only rows still selected land: a toggle mid-flight must not
            // restore deselected calendars (C9).
            overlayMeetings = rows.filter { overlayIDs.contains($0.key) }
            overlayWeekError = firstError
            overlayWeekLoading = false
        }
    }

    /// Overlay rows merged for the shown week (source-marked by calendar
    /// id order; the grid styles them secondary).
    public var overlayRows: [MeetingItem] {
        overlayIDs.sorted().compactMap { overlayMeetings[$0] }.flatMap { $0 }
            .sorted { ($0.start ?? "~") < ($1.start ?? "~") }
    }

    /// (Re)read every overlaid calendar for the shown month. No-op when
    /// nothing is overlaid. Read-only: overlay rows are never written.
    public func refreshMonthOverlay() {
        overlayMonthGeneration &+= 1
        let gen = overlayMonthGeneration
        let account = accountID
        let ids = overlayIDs.intersection(overlayCalendars.map(\.id))
        guard !ids.isEmpty else {
            overlayMonthMeetings = [:]
            overlayMonthError = nil
            overlayMonthLoading = false
            return
        }
        let from = monthGridStart
        let to = calendar.date(byAdding: .day, value: monthWeeks * 7, to: from)
            ?? from.addingTimeInterval(Double(monthWeeks * 7) * 86_400)
        if localEdits {
            overlayMonthError = nil
            overlayMonthMeetings = Dictionary(uniqueKeysWithValues: ids.map {
                ($0, CalendarDemo.overlayMeetings(weekStart: key(from), calendar: calendar))
            })
            return
        }
        overlayMonthLoading = true
        overlayMonthError = nil
        let runner = runners.calendarRange
        Task {
            var rows: [String: [MeetingItem]] = [:]
            var firstError: String?
            for id in ids.sorted() {
                do {
                    rows[id] = try await Task.blocking { try runner(id, from, to) }.value
                } catch {
                    firstError = firstError ?? Self.message(for: error)
                }
            }
            guard gen == overlayMonthGeneration, account == accountID else { return }
            overlayMonthMeetings = rows.filter { overlayIDs.contains($0.key) }
            overlayMonthError = firstError
            overlayMonthLoading = false
        }
    }

    /// Overlay rows merged for the shown month (the month grid styles
    /// them secondary, like the week grid).
    public var overlayMonthRows: [MeetingItem] {
        overlayIDs.sorted().compactMap { overlayMonthMeetings[$0] }.flatMap { $0 }
            .sorted { ($0.start ?? "~") < ($1.start ?? "~") }
    }
}
