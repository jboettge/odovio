import SwiftUI

/// Bestätigen Karte für Karte (Kap. 7): Vorschlag prüfen, Kategorie wählen, Kilometerstand ablesen, bestätigen.
/// Seitlich wischen (oder Vor/Zurück, VoiceOver: anpassbares Element) wechselt zwischen den offenen Fahrten
/// (TestFlight 0.3.2). Eingaben gelten je Fahrt und bleiben beim Wischen erhalten.
/// Eine laufende Fahrt des Fahrzeugs erscheint als letzte Seite («Fahrt läuft seit …», `RunningTripPage`): dort den
/// Kilometerstand Ende eintragen und die Fahrt beenden – die Seite wird danach zur Karte des Entwurfs (gleiche
/// Fahrt-ID). Endet die Fahrt während der Eingabe automatisch, wird die Eingabe auf ihren Entwurf angewendet.
/// Ohne eigenen NavigationStack (wird gepusht oder in `ModalNavigation` gezeigt).
@MainActor
struct TripReviewView: View {
    @Environment(TenantStore.self) private var store
    @Environment(TripCoordinator.self) private var coordinator
    @Environment(\.dismiss) private var dismiss
    let vehicle: Vehicle
    /// Beim Öffnen die Seite der laufenden Fahrt zeigen (Zeile «Fahrt läuft …», Mitteilung)
    let focusRunning: Bool

    /// Reihenfolge der Karten: chronologisch beim Öffnen, später erkannte Fahrten hinten angehängt
    @State private var queue: [String] = []
    /// Sichtbare Karte (Fahrt-ID)
    @State private var currentId: String?
    @State private var started = false
    @State private var confirmedCount = 0
    /// Eingaben je Fahrt (bleiben beim Wischen erhalten). Ohne Eintrag gilt der gespeicherte Stand der Fahrt.
    @State private var drafts: [String: ReviewDraft] = [:]
    @State private var confirmBulk = false
    @State private var ruleOffer: PurposeRule?
    @State private var offeredRules: Set<String> = []
    @State private var edit: EditTarget<Trip>?
    /// Stand der Fahrt beim Öffnen des Formulars (danach geändert → Eingaben dieser Karte neu laden)
    @State private var editBaseline: Trip?
    /// Bestätigung in einem abgeschlossenen Monat → Begründung
    @State private var reasonTarget: EditTarget<Trip>?
    /// Laufende Fahrten, deren Seite hier gezeigt wurde (Fahrt-ID, Startreihenfolge)
    @State private var liveIds: [String] = []
    /// Eingabe «Kilometerstand Ende» je laufender Fahrt (bis sie auf den Entwurf angewendet bzw. übernommen ist)
    @State private var liveInput: [String: String] = [:]
    /// Hinweis je Fahrt nach dem Beenden (Ergebnis, automatisch beendet, verworfen)
    @State private var liveNotices: [String: ReviewNotice] = [:]
    /// Beenden bzw. Warten auf den Entwurf läuft (Seite bleibt sichtbar)
    @State private var endingIds: Set<String> = []
    /// Geschlossene Seiten eben beendeter Fahrten (verworfen, anderes Fahrzeugbuch)
    @State private var closedLive: Set<String> = []
    /// Verworfene Fahrten, deren Eingabe als km-Stand gespeichert wurde
    @State private var savedReadings: Set<String> = []

    init(vehicle: Vehicle, focusRunning: Bool = false) {
        self.vehicle = vehicle
        self.focusRunning = focusRunning
    }

    /// Laufende Fahrt dieses Fahrzeugs im geöffneten Fahrzeugbuch (immer die eigene Aufzeichnung dieses Geräts)
    private var runningId: String? {
        guard store.canWriteVehicle(vehicle.id) else { return nil }
        return coordinator.runningTripId(vehicleId: vehicle.id, tenant: store.tenant.slug)
    }

    /// Seiten: offene Fahrten, danach die laufende bzw. eben beendete(n) Fahrt(en)
    private func pageIds(running: String?) -> [String] {
        var live = liveIds
        if let running { live.append(running) }
        return ReviewPager.pages(open: openIds, live: live) { id in
            livePageVisible(id, running: running)
        }
    }

    /// Seite einer laufenden bzw. eben beendeten Fahrt zeigen?
    private func livePageVisible(_ id: String, running: String?) -> Bool {
        if id == running { return true }
        if let t = store.trip(id: id) { return !t.deleted && t.needsReview && !store.isForeign(t) }
        if closedLive.contains(id) { return false }
        return endingIds.contains(id) || coordinator.finishState(tripId: id) != nil
    }

    /// Noch offene Fahrten der Warteschlange (bestätigte/stornierte fallen weg)
    private var openIds: [String] {
        queue.filter { id in
            guard let t = store.trip(id: id) else { return false }
            return !t.deleted && t.needsReview
        }
    }

    /// Offene Fahrten, die als Arbeitsweg vorgeschlagen/eingestuft sind.
    private func commuteIds(_ ids: [String]) -> [String] {
        ids.filter { id in
            guard let t = store.trip(id: id), !t.deleted, t.needsReview,
                  !store.isMonthClosed(vehicleId: t.vehicleId, month: t.monthKey) else { return false }
            return t.category == TripCategory.commute.rawValue || t.suggestionCategory == TripCategory.commute.rawValue
        }
    }

    private func bulkTitle(_ n: Int) -> String {
        n == 1 ? "1 Arbeitsweg bestätigen" : "Alle \(n) Arbeitswege bestätigen"
    }

    private var doneText: String {
        confirmedCount == 0
            ? "Keine Fahrten zu bestätigen."
            : (confirmedCount == 1 ? "1 Fahrt bestätigt." : "\(confirmedCount) Fahrten bestätigt.")
    }

    var body: some View {
        let running = runningId
        let ids = pageIds(running: running)
        let storeIds = store.reviewTrips(for: vehicle.id).map(\.id)
        let proposals = store.kmBackwardProposals(for: vehicle.id)
        let commutes = commuteIds(ids)
        Group {
            if ids.isEmpty {
                ContentUnavailableView {
                    Label("Alles bestätigt", systemImage: "checkmark.seal.fill")
                } description: {
                    Text(doneText)
                } actions: {
                    Button("Fertig") { dismiss() }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                VStack(spacing: 0) {
                    pagerBar(ids)
                    Divider()
                    ScrollView(.horizontal) {
                        LazyHStack(spacing: 0) {
                            ForEach(ids, id: \.self) { id in
                                page(id, running: running, proposal: proposals[id], commutes: commutes)
                                    .containerRelativeFrame([.horizontal, .vertical])
                            }
                        }
                        .scrollTargetLayout()
                    }
                    .scrollTargetBehavior(.paging)
                    .scrollPosition(id: $currentId)
                    .scrollIndicators(.hidden)
                }
                .background(Color(uiColor: .systemGroupedBackground))
            }
        }
        .navigationTitle("Fahrten bestätigen")
        .keyboardDoneToolbar()   // Kilometerstand per Zahlentastatur (U7); Wischen schliesst die Tastatur
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: begin)
        .onDisappear { coordinator.refreshReminders() }   // Erinnerung an offene Bestätigungen aktualisieren
        .onChange(of: storeIds) { _, newIds in appendNew(newIds) }
        .onChange(of: ids) { old, new in reposition(old: old, new: new) }
        .onChange(of: currentId) { _, _ in endEditing() }
        .onChange(of: running) { old, new in runningChanged(from: old, to: new) }
        .sheet(item: $edit, onDismiss: editDismissed) { target in
            TripFormView(vehicle: vehicle, trip: target.value)
        }
        .confirmationDialog(bulkTitle(commutes.count) + "?", isPresented: $confirmBulk, titleVisibility: .visible) {
            Button(bulkTitle(commutes.count)) { confirmAllCommutes(commutes) }
        } message: {
            Text("Die Fahrten werden als Arbeitsweg bestätigt (Zweck aus dem Vorschlag). Fahrten mit geschätztem "
                 + "Kilometerstand bleiben zum Ablesen markiert.")
        }
        .sheet(item: $reasonTarget) { target in
            ReasonSheet(title: "Korrektur begründen",
                        message: "Diese Fahrt gehört zu einem abgeschlossenen Monat. Die Bestätigung wird mit "
                            + "Begründung im Änderungsprotokoll vermerkt.",
                        confirmTitle: "Bestätigen", destructive: false) { reason in
                if let t = target.value { confirm(t, reason: reason) }
            }
        }
        .alert("Regel vorschlagen?", isPresented: Binding(
            get: { ruleOffer != nil }, set: { if !$0 { ruleOffer = nil } }), presenting: ruleOffer) { rule in
            Button("Regel speichern") { saveRule(rule) }
            Button("Nein", role: .cancel) {}
        } message: { rule in
            Text(ruleQuestion(rule))
        }
    }

    // MARK: Blättern

    /// «2 von 5» mit Vor/Zurück; für VoiceOver ein anpassbares Element (nach oben/unten wischen).
    private func pagerBar(_ ids: [String]) -> some View {
        let index = currentId.flatMap { ids.firstIndex(of: $0) } ?? 0
        return HStack(spacing: 8) {
            Button {
                go(-1, in: ids)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.body.weight(.semibold))
                    .frame(minWidth: 44, minHeight: 44)
            }
            .disabled(index == 0)
            .accessibilityLabel("Vorherige Fahrt")
            Spacer()
            Text("\(index + 1) von \(ids.count)")
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .accessibilityLabel("Offene Fahrt \(index + 1) von \(ids.count)")
                .accessibilityHint("Nach oben oder unten wischen, um die Fahrt zu wechseln.")
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: go(1, in: ids)
                    case .decrement: go(-1, in: ids)
                    @unknown default: break
                    }
                }
            Spacer()
            Button {
                go(1, in: ids)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.body.weight(.semibold))
                    .frame(minWidth: 44, minHeight: 44)
            }
            .disabled(index >= ids.count - 1)
            .accessibilityLabel("Nächste Fahrt")
        }
        .padding(.horizontal, 8)
        .background(Color(uiColor: .systemGroupedBackground))
    }

    private func go(_ delta: Int, in ids: [String]) {
        endEditing()
        guard let target = ReviewPager.step(from: currentId, by: delta, in: ids), target != currentId else { return }
        withAnimation(.easeInOut(duration: 0.25)) {
            currentId = target
        }
    }

    /// Tastatur schliessen (Feld der vorherigen Karte); die Eingabe bleibt im Entwurf der Fahrt erhalten.
    private func endEditing() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    // MARK: Karte

    @ViewBuilder
    private func page(_ id: String, running: String?, proposal: KmChain.Proposal?, commutes: [String]) -> some View {
        if id == running {
            RunningTripPage(vehicle: vehicle, input: liveBinding(id), ending: endingIds.contains(id)) { startKm in
                endRunning(id, startKm: startKm)
            }
        } else if let t = store.trip(id: id) {
            ScrollView {
                VStack(spacing: 16) {
                    if let notice = liveNotices[id] {
                        noticeBox(notice)
                    }
                    card(t)
                    if t.kmEstimated && store.canWrite {
                        odometerPrompt(t, proposal: proposal)
                    }
                    classification(t)
                    actions(t, proposal: proposal)
                    if store.canWrite && commutes.count > 1 {
                        Button {
                            confirmBulk = true
                        } label: {
                            Label(bulkTitle(commutes.count), systemImage: TripCategory.commute.systemImage)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(Color.infoText)
                    }
                }
                .padding()
            }
        } else {
            endedPage(id)
        }
    }

    private func card(_ t: Trip) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(dateLine(t))
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
            Text(store.routeLabel(t))
                .font(.title3.weight(.semibold))
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { kmFacts(t) }
                VStack(alignment: .leading, spacing: 4) { kmFacts(t) }
            }
            .font(.subheadline)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { tags(t) }
                VStack(alignment: .leading, spacing: 4) { tags(t) }
            }
            Divider()
            if let s = t.suggestionCategory {
                let cat = TripCategory.of(s)
                VStack(alignment: .leading, spacing: 4) {
                    Label("Vorschlag: \(cat.uiLabel.uppercased())", systemImage: cat.systemImage)
                        .font(.headline)
                        .foregroundStyle(cat.textColor)
                    if let p = t.suggestionPurpose?.nilIfEmpty { Text("Zweck: \(p)") }
                    if let c = t.suggestionCustomerId {
                        Text("Kunde: \(store.customer(id: c)?.name ?? "Unbekannt")")
                    }
                    if let r = t.suggestionReason?.nilIfEmpty { Text("Grund: \(r)") }
                    Text(TripSuggestionText.meta(t)).font(.footnote).foregroundStyle(Color.neutralText)
                }
                .font(.subheadline)
                .accessibilityElement(children: .combine)
            } else {
                suggestionRequest(t)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    @ViewBuilder
    private func kmFacts(_ t: Trip) -> some View {
        Label(KmText.distance(t), systemImage: "road.lanes")
        if let range = KmText.range(t) {
            Text(range).foregroundStyle(Color.neutralText)
        }
    }

    @ViewBuilder
    private func tags(_ t: Trip) -> some View {
        StatusTag(text: Trip.sourceLabel(t.source), color: .blue)
        StatusTag(text: Trip.statusLabel(t.status), color: .secondary)
        if t.kmEstimated {
            StatusTag(text: "km geschätzt", color: .orange, systemImage: "gauge.with.dots.needle.33percent")
        }
        if t.privateMode { StatusTag(text: "Privatmodus", color: .gray, systemImage: "eye.slash") }
    }

    /// „Vorschlag holen“ mit Rückmeldung (lädt / kein Vorschlag).
    @ViewBuilder
    private func suggestionRequest(_ t: Trip) -> some View {
        let state = draft(t.id).suggestState
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Kein Vorschlag").foregroundStyle(Color.neutralText)
                Spacer()
                if store.canWrite {
                    Button {
                        Task { await requestSuggestion(t) }
                    } label: {
                        if state == .loading {
                            HStack(spacing: 6) {
                                ProgressView()
                                Text("Sucht …")
                            }
                        } else {
                            Text("Vorschlag holen")
                        }
                    }
                    .disabled(state == .loading || AppMode.isDemo)
                }
            }
            if state == .notFound {
                Label(notFoundText, systemImage: "info.circle")
                    .font(.footnote)
                    .foregroundStyle(Color.warningText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var notFoundText: String {
        store.isLocal
            ? "Kein passender Vorschlag gefunden (keine Regel, kein Termin, kein Muster – auf diesem iPhone ohne KI). "
                + "Bitte Kategorie selbst wählen."
            : "Kein passender Vorschlag gefunden (keine Regel, kein Termin, kein Muster – oder offline). "
                + "Bitte Kategorie selbst wählen."
    }

    // MARK: Kilometerstand ablesen (U3) und Rückwärtskette

    /// km-Stände, die «OK» jetzt speichern würde (mit Eingabe: Eingabe als Anker der Rückwärtskette).
    private func kmPlan(_ t: Trip, _ d: ReviewDraft, _ proposal: KmChain.Proposal?) -> ReviewKmPlan {
        let entered = d.odometerValue
        let enteredProposal: KmChain.Proposal? = entered.flatMap { km in
            store.kmBackwardProposals(for: t.vehicleId, enteredEnd: (tripId: t.id, km: km))[t.id]
        }
        let values = KmChain.confirmValues(kmStart: t.kmStart, kmEnd: t.kmEnd, entered: entered, proposal: proposal,
                                           enteredProposal: enteredProposal, acceptConflict: d.acceptConflict)
        return ReviewKmPlan(proposal: entered == nil ? proposal : enteredProposal, kmStart: values.kmStart,
                            kmEnd: values.kmEnd, estimated: values.estimated)
    }

    private func odometerPrompt(_ t: Trip, proposal: KmChain.Proposal?) -> some View {
        let urgent = coordinator.odometerPromptNeeded(vehicleId: t.vehicleId)
        let d = draft(t.id)
        let plan = kmPlan(t, d, proposal)
        let entered = d.odometerValue
        // Vorschlag ohne Eingabe, der etwas ändert (oder einen Konflikt zeigt)
        let showsBackward = entered == nil
            && (proposal.map { $0.differs(kmStart: t.kmStart, kmEnd: t.kmEnd) || $0.hasConflict } ?? false)
        let backward: KmChain.Proposal? = showsBackward ? proposal : nil
        let placeholder = (backward.map(\.kmEnd) ?? t.kmEnd).map { String($0) } ?? "km"
        return VStack(alignment: .leading, spacing: 8) {
            Label(urgent ? "Bitte jetzt den Kilometerstand ablesen" : "Kilometerstand geschätzt",
                  systemImage: "gauge.with.dots.needle.33percent")
                .font(.headline)
                .foregroundStyle(Color.warningText)
            Text("Der Kilometerstand wurde aus der GPS-Distanz geschätzt. Massgebend ist der Tacho – mit dem "
                 + "abgelesenen Wert bleibt die Kilometerkette korrekt.")
                .font(.footnote)
                .foregroundStyle(Color.neutralText)
                .fixedSize(horizontal: false, vertical: true)
            if let p = backward {
                backwardBox(t, p)
            }
            HStack(spacing: 8) {
                Text("Kilometerstand Ende")
                Spacer(minLength: 8)
                TextField(placeholder, text: binding(t.id, \.odometerText))
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 140)
                Text("km").foregroundStyle(.secondary)
            }
            if let entered {
                enteredFeedback(t, entered: entered, plan: plan)
            }
            Text(footerText(entered: entered, plan: plan))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.warningText.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.warningText.opacity(urgent ? 0.6 : 0.25)))
    }

    /// Vorschlag aus der Rückwärtskette (ohne Eingabe): Bereich, Herkunft, Konflikt, Übernehmen.
    private func backwardBox(_ t: Trip, _ p: KmChain.Proposal) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Vorschlag: \(KmChainText.range(p))", systemImage: "arrow.uturn.backward")
                .font(.subheadline.weight(.semibold))
            Text(KmChainText.source(p.anchor))
                .font(.footnote)
                .foregroundStyle(Color.neutralText)
                .fixedSize(horizontal: false, vertical: true)
            if let conflict = KmChainText.conflict(p) {
                Label(conflict, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(Color.warningText)
                    .fixedSize(horizontal: false, vertical: true)
                Toggle("Rückwärtskette trotzdem verwenden", isOn: binding(t.id, \.acceptConflict))
                    .font(.footnote)
            } else {
                Button {
                    update(t.id) { $0.odometerText = String(p.kmEnd) }
                } label: {
                    Label("Als abgelesen übernehmen", systemImage: "checkmark.circle")
                        .font(.footnote.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .accessibilityHint(Text("Setzt den Kilometerstand Ende auf " + Fmt.km(p.kmEnd)
                                        + ". Beim Bestätigen gilt er als abgelesen."))
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func enteredFeedback(_ t: Trip, entered: Int, plan: ReviewKmPlan) -> some View {
        if let start = plan.kmStart, entered < start {
            Label("Kleiner als der Kilometerstand Beginn (\(Fmt.km(start))).", systemImage: "xmark.octagon")
                .font(.footnote)
                .foregroundStyle(Color.dangerText)
        } else if let est = t.kmEnd {
            let diff = entered - est
            if diff != 0 {
                Text("Abweichung zur Schätzung: " + KmText.signed(diff))
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(abs(diff) > 5 ? Color.warningText : Color.neutralText)
            } else {
                Text("Entspricht der Schätzung.").font(.footnote).foregroundStyle(Color.successText)
            }
        }
        if let start = plan.kmStart, start != t.kmStart, entered >= start, let p = plan.proposal {
            Text("Kilometerstand Beginn wird \(Fmt.km(start)) (\(KmChainText.source(p.anchor))).")
                .font(.footnote)
                .foregroundStyle(Color.neutralText)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let p = plan.proposal, let conflict = KmChainText.conflict(p) {
            Label(conflict, systemImage: "exclamationmark.triangle")
                .font(.footnote)
                .foregroundStyle(Color.warningText)
                .fixedSize(horizontal: false, vertical: true)
            Toggle("Kilometerstand Beginn rückwärts rechnen", isOn: binding(t.id, \.acceptConflict))
                .font(.footnote)
        }
    }

    private func footerText(entered: Int?, plan: ReviewKmPlan) -> String {
        if entered != nil { return "Wird beim Bestätigen als abgelesen übernommen." }
        if plan.estimated, let p = plan.proposal, p.kmStart == plan.kmStart, p.kmEnd == plan.kmEnd {
            return "Ohne Eingabe wird beim Bestätigen der Vorschlag übernommen – weiterhin «geschätzt»."
        }
        return "Wird beim Bestätigen übernommen. Ohne Eingabe bleibt der Wert «geschätzt»."
    }

    private func dateLine(_ t: Trip) -> String {
        guard let s = t.startDate else { return t.startAt }
        var text = "\(Fmt.weekdayDay(s)) \(Fmt.time(s))"
        if let e = t.endDate { text += "–\(Fmt.time(e))" }
        return text
    }

    // MARK: Zuordnung

    private func classification(_ t: Trip) -> some View {
        let d = draft(t.id)
        return VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                ForEach(TripCategory.selectable) { c in
                    categoryButton(c, tripId: t.id, selected: d.category == c)
                }
            }
            if d.category == .business || d.category == .field {
                TextField("Zweck (z. B. Offerte Meier)", text: binding(t.id, \.purpose))
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Text("Kunde")
                    Spacer()
                    CustomerPicker(selection: binding(t.id, \.customerId))
                        .labelsHidden()
                        .pickerStyle(.menu)
                }
                if d.needsPurpose {
                    purposeHint(t.id)
                }
            }
        }
        .disabled(!store.canWrite)
    }

    /// Hinweis: geschäftliche Fahrt ohne Zweck (U11)
    private func purposeHint(_ id: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Zweck fehlt. Ohne Zweck ist der Monatsabschluss nicht möglich.",
                  systemImage: "exclamationmark.triangle")
                .font(.footnote)
                .foregroundStyle(Color.warningText)
                .fixedSize(horizontal: false, vertical: true)
            Toggle("Trotzdem ohne Zweck bestätigen", isOn: binding(id, \.allowWithoutPurpose))
                .font(.footnote)
        }
    }

    private func categoryButton(_ c: TripCategory, tripId: String, selected: Bool) -> some View {
        Button {
            update(tripId) { $0.category = c }
        } label: {
            Label(c.uiLabel, systemImage: c.systemImage)
                .font(.subheadline.weight(.semibold))
                .multilineTextAlignment(.center)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(selected ? Color(uiColor: .systemBackground) : c.textColor)
                .background(selected ? c.textColor : c.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? AccessibilityTraits.isSelected : [])
    }

    private func actions(_ t: Trip, proposal: KmChain.Proposal?) -> some View {
        let d = draft(t.id)
        let reasonNeeded = store.requiresReason(for: t)
        let plan = kmPlan(t, d, proposal)
        let odometerInvalid = t.kmEstimated
            && (d.odometerValue.map { v in plan.kmStart.map { v < $0 } ?? false } ?? false)
        let blocked = !store.canWrite || d.category == .unknown || (d.needsPurpose && !d.allowWithoutPurpose)
            || odometerInvalid
        return VStack(spacing: 8) {
            if reasonNeeded {
                Label("Monat abgeschlossen – die Bestätigung braucht eine Korrekturbegründung.",
                      systemImage: "lock.fill")
                    .font(.footnote)
                    .foregroundStyle(Color.warningText)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    editButton(t)
                    Spacer()
                    okButton(t, category: d.category, reasonNeeded: reasonNeeded, blocked: blocked)
                }
                VStack(spacing: 10) {
                    okButton(t, category: d.category, reasonNeeded: reasonNeeded, blocked: blocked)
                    editButton(t)
                }
            }
        }
    }

    private func editButton(_ t: Trip) -> some View {
        Button("Bearbeiten") {
            endEditing()
            editBaseline = store.trip(id: t.id) ?? t
            edit = EditTarget(value: t)
        }
        .buttonStyle(.bordered)
        .disabled(!store.canWrite)
    }

    private func okButton(_ t: Trip, category: TripCategory, reasonNeeded: Bool, blocked: Bool) -> some View {
        Button {
            endEditing()
            if reasonNeeded {
                reasonTarget = EditTarget(value: t)
            } else {
                confirm(t, reason: nil)
            }
        } label: {
            Label(reasonNeeded ? "OK …" : "OK", systemImage: "checkmark").frame(minWidth: 70)
        }
        .buttonStyle(.borderedProminent)
        .disabled(blocked)
        .accessibilityLabel("Als \(category.uiLabel) bestätigen")
    }

    // MARK: Entwürfe je Fahrt

    private func draft(_ id: String) -> ReviewDraft {
        if let d = drafts[id] { return d }
        return store.trip(id: id).map { ReviewDraft(trip: $0) } ?? ReviewDraft()
    }

    private func update(_ id: String, _ change: (inout ReviewDraft) -> Void) {
        var d = draft(id)
        change(&d)
        drafts[id] = d
    }

    private func binding<V>(_ id: String, _ key: WritableKeyPath<ReviewDraft, V>) -> Binding<V> {
        Binding(get: { draft(id)[keyPath: key] },
                set: { value in update(id) { $0[keyPath: key] = value } })
    }

    // MARK: Ablauf

    private func begin() {
        guard !started else { return }
        started = true
        queue = store.reviewTrips(for: vehicle.id).map(\.id)
        let running = runningId
        if let running { liveIds = [running] }
        currentId = (focusRunning ? running : nil) ?? queue.first ?? running
    }

    /// Inzwischen erkannte Fahrten hinten anhängen (Reihenfolge der übrigen Karten bleibt).
    private func appendNew(_ ids: [String]) {
        guard started else { return }
        let known = Set(queue)
        let added = ids.filter { !known.contains($0) }
        if !added.isEmpty { queue += added }
    }

    /// Sichtbare Fahrt bestätigt/storniert → nächste offene danach, sonst die letzte davor.
    private func reposition(old: [String], new: [String]) {
        let target = ReviewPager.neighbor(of: currentId, old: old, new: new)
        if target != currentId { currentId = target }
    }

    private func editDismissed() {
        if let base = editBaseline, store.trip(id: base.id) != base {
            drafts[base.id] = nil   // im Formular geändert → Karte aus dem gespeicherten Stand neu laden
        }
        editBaseline = nil
    }

    private func confirm(_ t: Trip, reason: String?) {
        let d = draft(t.id)
        guard d.category != .unknown else { return }
        var n = store.trip(id: t.id) ?? t
        n.category = d.category.rawValue
        n.status = "confirmed"
        // Tacho abgelesen bzw. Rückwärtskette (ohne Eingabe weiterhin geschätzt); nie abgelesene Werte ändern
        if n.kmEstimated && store.canEdit(n) {
            let plan = kmPlan(n, d, store.kmBackwardProposals(for: n.vehicleId)[n.id])
            let invalid = d.odometerValue.map { v in plan.kmStart.map { v < $0 } ?? false } ?? false
            if !invalid {
                n.kmStart = plan.kmStart
                n.kmEnd = plan.kmEnd
                n.kmEstimated = plan.estimated
            }
        }
        // Korrektur in abgeschlossenem Monat: Begründung (Op) und – falls leer – als Notiz
        if let reason = reason?.nilIfEmpty, n.note?.nilIfEmpty == nil {
            n.note = reason
        }
        if d.category == .business || d.category == .field {
            n.purpose = d.purpose.nilIfEmpty
            n.customerId = d.customerId
        } else if d.category == .personal {
            n.customerId = nil
        } else if n.purpose == nil {
            n.purpose = n.suggestionPurpose
        }
        store.save(n, reason: reason)
        if let saved = store.trip(id: n.id), !saved.needsReview {
            confirmedCount += 1
            drafts[n.id] = nil
        }
        offerRule()
    }

    private func confirmAllCommutes(_ ids: [String]) {
        store.performBatch {
            for id in ids {
                guard let t = store.trip(id: id) else { continue }
                store.confirm(t, as: .commute, purpose: t.purpose == nil ? t.suggestionPurpose : nil)
            }
        }
        let done = ids.filter { store.trip(id: $0).map { !$0.needsReview } ?? false }
        confirmedCount += done.count
        for id in done { drafts[id] = nil }
    }

    private func requestSuggestion(_ t: Trip) async {
        update(t.id) { $0.suggestState = .loading }
        guard let s = await coordinator.suggest(for: t) else {
            update(t.id) { $0.suggestState = .notFound }
            return
        }
        var n = store.trip(id: t.id) ?? t
        n.suggestionCategory = s.category
        n.suggestionPurpose = s.purpose
        n.suggestionCustomerId = s.customerId
        n.suggestionConfidence = s.confidence
        n.suggestionReason = s.reason
        n.suggestionSource = s.source
        if n.status == "draft" { n.status = "suggested" }
        store.save(n)
        // Kategorie/Zweck/Kunde aus dem Vorschlag, Kilometer-Eingabe behalten
        let old = draft(t.id)
        var fresh = ReviewDraft(trip: store.trip(id: t.id) ?? n)
        fresh.odometerText = old.odometerText
        fresh.acceptConflict = old.acceptConflict
        fresh.suggestState = .applied
        drafts[t.id] = fresh
    }

    // MARK: Laufende Fahrt beenden

    private func liveBinding(_ id: String) -> Binding<String> {
        Binding(get: { liveInput[id] ?? "" }, set: { liveInput[id] = $0 })
    }

    /// «Fahrt beenden» auf der Seite der laufenden Fahrt (mit oder ohne Kilometerstand Ende).
    private func endRunning(_ id: String, startKm: Int?) {
        endEditing()
        guard !endingIds.contains(id) else { return }
        let text = liveInput[id] ?? ""
        let km: Int? = text.trimmed.isEmpty ? nil : text.asInt
        let tenant = store.tenant.slug
        endingIds.insert(id)   // vor dem Stopp: das Ende gilt nicht als «automatisch»
        Task {
            let outcome = await coordinator.finishRunningTrip(tripId: id, tenant: tenant, endKm: km,
                                                              fallbackStartKm: startKm)
            endingIds.remove(id)
            show(outcome, id: id, input: text, automatic: false)
        }
    }

    /// Laufende Fahrt gewechselt: neue Seite merken; an einer Lücke geteilt → Eingabe gilt der weiterlaufenden
    /// Fahrt; automatisch beendet (Stopp-Erkennung, Trennen) → Eingabe auf den Entwurf anwenden.
    private func runningChanged(from old: String?, to new: String?) {
        if let new, !liveIds.contains(new) { liveIds.append(new) }
        guard let old, old != new else { return }
        if let new {
            if let text = liveInput.removeValue(forKey: old) { liveInput[new] = text }
            if currentId == old { currentId = new }
            return
        }
        guard !endingIds.contains(old) else { return }   // «Fahrt beenden» dieser Seite läuft
        let text = liveInput[old] ?? ""
        guard !text.trimmed.isEmpty else {
            liveInput[old] = nil
            return
        }
        endingIds.insert(old)
        let tenant = store.tenant.slug
        Task { await autoEnded(old, input: text, tenant: tenant) }
    }

    /// Fahrt endete während der Eingabe automatisch: auf ihren Entwurf warten (Fahrt-ID), einen gültigen, plausiblen
    /// Stand als abgelesen speichern, sonst ins Feld der Karte übernehmen – die Eingabe geht nie verloren.
    private func autoEnded(_ id: String, input: String, tenant: String) async {
        let first = await coordinator.finishRunningTrip(tripId: id, tenant: tenant, endKm: nil, fallbackStartKm: nil)
        guard case .ended = first else {
            endingIds.remove(id)
            show(first, id: id, input: input, automatic: true)
            return
        }
        guard let t = store.trip(id: id) else {
            endingIds.remove(id)
            liveNotices[id] = ReviewNotice(text: "Die Fahrt wurde automatisch beendet und gespeichert, erscheint aber "
                                           + "in einem anderen Fahrzeugbuch. Den Kilometerstand dort beim Bestätigen "
                                           + "eintragen.", warning: true)
            return
        }
        switch RunningTripEnd.afterAutoStop(input: input, startKm: t.kmStart, gpsKm: t.distanceGps) {
        case .apply(let km):
            let outcome = await coordinator.finishRunningTrip(tripId: id, tenant: tenant, endKm: km,
                                                              fallbackStartKm: nil)
            endingIds.remove(id)
            show(outcome, id: id, input: input, automatic: true)
        case .prefill(let text):
            endingIds.remove(id)
            prefill(id, text)
            liveNotices[id] = ReviewNotice(text: "Die Fahrt wurde automatisch beendet. Dein eingegebener Kilometerstand "
                                           + "(\(text.trimmed)) ist unten eingetragen – bitte prüfen und mit OK "
                                           + "bestätigen.", warning: true)
        case .nothing:
            endingIds.remove(id)
            liveInput[id] = nil
        }
    }

    private func show(_ outcome: RunningTripEnd.Outcome, id: String, input: String, automatic: Bool) {
        let prefix: String = automatic ? "Die Fahrt wurde automatisch beendet. " : "Fahrt beendet. "
        switch outcome {
        case .applied(_, let km):
            liveInput[id] = nil
            drafts[id] = nil
            liveNotices[id] = ReviewNotice(text: prefix + "Kilometerstand Ende \(Fmt.km(km)) als abgelesen gespeichert – "
                                           + "jetzt Kategorie wählen und bestätigen.", warning: false)
        case .ended:
            liveInput[id] = nil
            liveNotices[id] = ReviewNotice(text: prefix + "Kilometerstand ablesen, Kategorie wählen und bestätigen.",
                                           warning: false)
        case .notApplied(_, let reason):
            prefill(id, input)
            liveNotices[id] = ReviewNotice(text: prefix + reason, warning: true)
        case .discarded:
            // Eingabe bleibt (die Seite «Fahrt verworfen» bietet sie als km-Stand an)
            liveNotices[id] = nil
        case .failed(let text):
            liveNotices[id] = ReviewNotice(text: text, warning: true)
        }
    }

    /// Eingabe ins Feld «Kilometerstand Ende» der Karte übernehmen (gespeichert erst mit OK).
    private func prefill(_ id: String, _ input: String) {
        guard let t = store.trip(id: id), !input.trimmed.isEmpty else { return }
        liveInput[id] = nil
        var d = drafts[id] ?? ReviewDraft(trip: t)
        d.odometerText = input.trimmed
        drafts[id] = d
    }

    private func noticeBox(_ n: ReviewNotice) -> some View {
        let color: Color = n.warning ? .warningText : .successText
        return Label(n.text, systemImage: n.warning ? "exclamationmark.triangle" : "checkmark.circle")
            .font(.subheadline)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 16))
    }

    /// Seite einer eben beendeten Fahrt ohne Entwurf in diesem Fahrzeugbuch: wird abgeschlossen, verworfen, anderswo
    /// gespeichert bzw. nicht gespeichert.
    @ViewBuilder
    private func endedPage(_ id: String) -> some View {
        let state = coordinator.finishState(tripId: id)
        let enteredKm: Int? = liveInput[id].flatMap { $0.trimmed.isEmpty ? nil : $0.asInt }
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let notice = liveNotices[id] {
                    noticeBox(notice)
                }
                if state == .discarded {
                    discardedBox(id, km: enteredKm)
                } else if state == .saved || state == .failed {
                    endedInfoBox(id, saved: state == .saved, km: enteredKm)
                } else {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Fahrt wird abgeschlossen …").foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 120)
                }
            }
            .padding()
        }
    }

    /// Gespeichert, aber nicht in diesem Fahrzeugbuch bzw. nicht gespeichert.
    private func endedInfoBox(_ id: String, saved: Bool, km: Int?) -> some View {
        let text: String = saved ? "Fahrt gespeichert – sie erscheint in ihrem Fahrzeugbuch."
            : (coordinator.lastError ?? "Die Fahrt wurde nicht gespeichert.")
        return VStack(alignment: .leading, spacing: 10) {
            if liveNotices[id] == nil {
                Label(text, systemImage: "info.circle")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let km {
                Text("Dein eingegebener Kilometerstand: " + Fmt.km(km))
            }
            Button("Schliessen") { closedLive.insert(id) }
                .buttonStyle(.bordered)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    /// Fahrt verworfen (zu kurz): klare Meldung, Eingabe als km-Stand speichern anbieten.
    private func discardedBox(_ id: String, km: Int?) -> some View {
        let minimum = Fmt.kmD(TripKeepRule.minDistanceKm) + " bzw. \(Int(TripKeepRule.minDuration)) Sekunden"
        let explanation = "Die automatisch erkannte Fahrt war zu kurz (unter " + minimum
            + ") und wurde nicht gespeichert."
        return VStack(alignment: .leading, spacing: 10) {
            Label("Fahrt verworfen", systemImage: "xmark.circle")
                .font(.headline)
                .foregroundStyle(Color.warningText)
            Text(explanation)
                .fixedSize(horizontal: false, vertical: true)
            if let km {
                if savedReadings.contains(id) {
                    Label("Kilometerstand " + Fmt.km(km) + " gespeichert.", systemImage: "checkmark.circle")
                        .foregroundStyle(Color.successText)
                } else {
                    Text("Dein eingegebener Kilometerstand: " + Fmt.km(km))
                    Button {
                        saveReading(id, km: km)
                    } label: {
                        Label("Als Kilometerstand speichern", systemImage: "gauge.with.dots.needle.67percent")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!store.canWriteVehicle(vehicle.id) || AppMode.isDemo)
                }
            }
            Button("Schliessen") { closedLive.insert(id) }
                .buttonStyle(.bordered)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    private func saveReading(_ id: String, km: Int) {
        let reading = OdometerReading(vehicleId: vehicle.id, date: Date(), km: km,
                                      note: "Bei Fahrtende abgelesen (Fahrt zu kurz, verworfen)")
        guard !store.requiresReason(odometer: reading) else {
            liveNotices[id] = ReviewNotice(text: "Monat abgeschlossen – den Kilometerstand bitte unter "
                                           + "«Kilometerstände» mit Begründung erfassen.", warning: true)
            return
        }
        store.save(reading)
        savedReadings.insert(id)
    }

    // MARK: Regelvorschlag

    private func offerRule() {
        guard store.canWrite else { return }
        let candidates = coordinator.ruleCandidates().filter { r in
            !offeredRules.contains(TenantStore.ruleSignature(r)) && !store.hasSimilarRule(r)
        }
        guard let rule = candidates.first else { return }
        offeredRules.insert(TenantStore.ruleSignature(rule))
        ruleOffer = rule
    }

    private func ruleQuestion(_ r: PurposeRule) -> String {
        "\(store.ruleConditionText(r)): immer als «\(store.ruleResultText(r))» vorschlagen? "
            + "Die Regel bestätigt nie automatisch."
    }

    private func saveRule(_ r: PurposeRule) {
        var rule = r
        rule.autoConfirm = false   // nie automatisch bestätigen ohne explizite Zustimmung
        store.save(rule)
    }
}

/// Eingaben einer Karte im Review (je Fahrt; bleiben beim Wischen erhalten).
struct ReviewDraft: Equatable {
    enum SuggestState: Equatable {
        case idle, loading, notFound, applied
    }

    var category: TripCategory = .unknown
    var purpose = ""
    var customerId: String?
    /// Abgelesener Kilometerstand Ende (bei geschätzten Werten)
    var odometerText = ""
    /// Geschäftlich/Aussendienst ausdrücklich ohne Zweck bestätigen
    var allowWithoutPurpose = false
    /// Rückwärtskette trotz Konflikt mit der Vorwärtskette verwenden
    var acceptConflict = false
    var suggestState: SuggestState = .idle

    var odometerValue: Int? { odometerText.asInt }

    var needsPurpose: Bool {
        (category == .business || category == .field) && purpose.trimmed.isEmpty
    }
}

extension ReviewDraft {
    /// Ausgangslage aus der gespeicherten Fahrt: eigene Kategorie, sonst Vorschlag
    init(trip t: Trip) {
        self.init()
        let own = t.categoryValue
        category = own != .unknown ? own : TripCategory.of(t.suggestionCategory)
        purpose = t.purpose ?? t.suggestionPurpose ?? ""
        customerId = t.customerId ?? t.suggestionCustomerId
    }
}

/// Hinweis auf der Seite einer eben beendeten Fahrt.
struct ReviewNotice: Equatable {
    var text: String
    var warning: Bool
}

/// km-Stände, die «OK» speichern würde, und der massgebende Rückwärtsvorschlag.
struct ReviewKmPlan: Equatable {
    var proposal: KmChain.Proposal?
    var kmStart: Int?
    var kmEnd: Int?
    var estimated: Bool
}

/// Blättern in der Warteschlange (reine Logik, getestet).
enum ReviewPager {
    /// Ziel nach einer Änderung der offenen Fahrten: die sichtbare, falls noch offen; sonst die nächste danach
    /// (auch neu angehängte), sonst die letzte davor.
    static func neighbor(of id: String?, old: [String], new: [String]) -> String? {
        guard !new.isEmpty else { return nil }
        guard let id else { return new.first }
        if new.contains(id) { return id }
        guard let index = old.firstIndex(of: id) else { return new.first }
        let after = new.first { e in old.firstIndex(of: e).map { $0 > index } ?? true }
        return after ?? new.last
    }

    /// Ziel beim Blättern um `delta` (auf die Liste begrenzt).
    static func step(from id: String?, by delta: Int, in ids: [String]) -> String? {
        guard !ids.isEmpty else { return nil }
        let index = id.flatMap { ids.firstIndex(of: $0) } ?? 0
        return ids[min(max(index + delta, 0), ids.count - 1)]
    }
}
