import AppKit
import ScreenCaptureKit
import SwiftUI
import VerseAudio
import VersePrompter

/// Renders the overlay states to PNG for review (`Verse --render-screens DIR`).
///
/// Liquid Glass is drawn by the window server, so `ImageRenderer` can't show it. Each shot is a borderless window placed
/// almost entirely below the bottom edge of the screen and behind other windows (desktop level), holding the same scene
/// the approved mockups use (wallpaper, menu bar, a document page or a video call, 1100 x 440 pt), a black stand-in for
/// the notch and the real `OverlayView`. ScreenCaptureKit captures only that window
/// (`SCShareableContent.currentProcess`: this process's own windows, no Screen Recording permission), then the window
/// is closed at once. Nothing stays on screen.
@MainActor
public enum ScreenRenderer {
    public enum Backdrop: String, CaseIterable { case white, dark }

    public struct Shot {
        public var name: String
        public var state: OverlayState
        public var width: Double = 600
        /// T-UI: a teleprompter shown in the panel (see `PrompterModel.presentForPreview`).
        public var prompter: PrompterModel?
        /// Island opacity (spec 2.4); nil: the default.
        var islandOpacity: Double?
        /// Reduce Transparency / Increase Contrast / Reduce Motion, forced (the renderer cannot flip the system's).
        var a11y: IslandA11y?
        /// The practice states as the bare capsule (spec 3.2, state 6).
        var practiceCapsule = false
        /// The pointer is over the island (the control rows show). Renders show the at-rest state; the hover ones are named `-hover`.
        var hover = false
        /// Whole words of the card's SAY line already said (the prompter-style card, mid-reading).
        var spokenWords = 0
        /// The page of `sampleUpdate` that covers the card, from 0.
        var updatePage: Int?
        var updatePages: [UpdatePage]?
        /// Taller than the scene's own height for an answer that would not fit there.
        var canvasHeight: CGFloat = 440
        public init(name: String, state: OverlayState, width: Double = 600, prompter: PrompterModel? = nil) {
            self.name = name
            self.state = state
            self.width = width
            self.prompter = prompter
        }
    }

    /// The mockup scene's size (spec 7): wallpaper, menu bar, the app under the island and the notch.
    static let canvas = CGSize(width: 1100, height: 440)

    public static func sampleShots() -> [Shot] {
        var idle = OverlayState()
        idle.running = true
        idle.activity = .listening

        var marco = idle
        marco.addresseeTag = L10n.tr("for \("Marco")")
        marco.tagDimmed = true

        var q = idle
        q.addresseeTag = L10n.tr("for you")
        var card = OverlayCard(turnID: "r3", question: "Can you walk me through how Lantern handled bad invoices?")
        card.say = "In Lantern, bad invoices never blocked the pipeline — they went to a review queue."
        card.sayTier = "S"
        card.bullets = ["Schema-validated extraction with one retry on a failed field",
                        "Low-confidence fields went to an operator, not straight to the ERP",
                        "Manual entry fell from 11 minutes to 2 per invoice"]
        card.chips = [OverlayChip(text: "38,000 invoices a month", source: L10n.tr("prep note"), kind: "number"),
                      OverlayChip(text: "Lantern", source: L10n.tr("glossary"), kind: "term")]
        q.card = card

        var d = q
        d.card?.deepPoints = ["For credit data the decision stays in code; the model only extracts (prep)",
                              "Every retry is logged with the field and the reason, so the queue can be audited (f004)"]

        // More deep points than the card has room for: the oldest drop until it fits under 420 pt.
        var overflow = q
        overflow.card?.deepPoints = ["For credit data the decision stays in code; the model only extracts (prep)",
                                     "Every retry is logged with the field and the reason, so the queue can be audited (f004)",
                                     "Operators saw the extractor's confidence next to each flagged field (prep:L14)",
                                     "The review queue was cleared twice a day by one person, 40 invoices at a time (vault)"]

        var corrected = q
        corrected.card?.say = "Lantern didn't reject invoices; it flagged them and kept the rest of the batch moving."
        corrected.card?.sayTier = "D"
        corrected.card?.sayCorrected = true
        corrected.card?.deepPoints = ["Flagged fields carried the extractor's confidence score into the review UI (prep:L14)"]

        // Follow my answer: the original card, the follow card with its mark, and the follow card with one point said.
        var followOriginal = idle
        followOriginal.addresseeTag = L10n.tr("for you")
        var fCard = OverlayCard(turnID: "r5", question: "What was the hardest project you worked on?")
        fCard.say = "The hardest was Lantern: bad invoices had to be flagged without blocking the batch."
        fCard.sayTier = "F"
        fCard.bullets = ["Schema-validated extraction with one retry on a failed field",
                         "Low-confidence fields went to an operator, not straight to the ERP",
                         "Manual entry fell from 11 minutes to 2 per invoice"]
        fCard.chips = [OverlayChip(text: "38,000 invoices a month", source: L10n.tr("prep note"), kind: "number")]
        followOriginal.card = fCard
        var followCard = followOriginal
        followCard.card?.say = "And on the route optimiser I built the first pilot on my own, in six weeks."
        followCard.card?.sayTier = "C"
        followCard.card?.bullets = ["12 depots in the pilot, ETA drift down by a third",
                                    "I wrote the re-plan loop that runs every 90 seconds",
                                    "Dispatchers kept an override on every route"]
        followCard.card?.following = true
        var followCovered = followCard
        followCovered.card?.struck = [0]

        var credit = idle
        credit.status = .creditExhausted("Max API credit used up until 1 December. Verse keeps transcribing locally.")

        var topics = idle
        topics.topics = [OverlayChip(text: "ETA drift", source: L10n.tr("glossary"), kind: "topic"),
                         OverlayChip(text: "Compass re-plans every 90 s", source: L10n.tr("prep note"), kind: "topic")]

        var perm = idle
        perm.activity = .offline
        perm.status = .permission("audioCapture")

        var offline = q
        offline.status = .offline
        offline.activity = .offline
        offline.card = nil

        var starting = OverlayState()
        starting.running = true
        starting.activity = .warming
        starting.startup = StartupPanel(phase: .starting(step: "Starting the brain and loading models"), session: "mara-northwindlabs", app: "Comet")
        var ready = idle
        ready.startup = StartupPanel(phase: .ready, session: "mara-northwindlabs", app: "Comet")
        var listening = idle
        listening.startup = StartupPanel(phase: .listening, session: "mara-northwindlabs", app: "Comet")
        var failed = OverlayState()
        failed.status = .error("The session ended: brain did not become ready (timeout); stopping")

        let reading = Self.prompterSample(idle)

        // W2: the notch questions before and after a meeting (nothing is running).
        var detected = OverlayState()
        detected.meetingPrompt = .detected(appName: "Comet", eventTitle: "Mara · Northwind Labs", plan: .prepared("mara-northwindlabs"))
        var detectedNoEvent = OverlayState()
        detectedNoEvent.meetingPrompt = .detected(appName: "Comet", eventTitle: nil, plan: .selected("mara-northwindlabs"))
        var detectedInvite = OverlayState()
        detectedInvite.meetingPrompt = .detected(appName: "Zoom", eventTitle: "Design review with Ingrid", plan: .unprepared)
        var upcoming = OverlayState()
        upcoming.meetingPrompt = .upcoming(eventTitle: "Mara · Northwind Labs", minutes: 4, plan: .prepared("mara-northwindlabs"))
        var saveSummary = OverlayState()
        saveSummary.meetingPrompt = .saveSummary(session: "mara-northwindlabs", folder: "📥 000-Inbox/Verse")
        var listeningHeard = idle
        listeningHeard.startup = StartupPanel(phase: .listening, session: "mara-northwindlabs", app: "Comet", transcribing: true)

        // The spec 3.2 states, with the content of the approved mockups (design/mockups Island.swift) so each render can
        // be compared with `island-*` there.
        let question = "Can you walk me through how Lantern handled bad invoices?"
        var i0 = OverlayState()
        i0.meetingPrompt = .detected(appName: "Comet", eventTitle: "Mara · Northwind Labs", plan: .prepared("mara-northwindlabs"), questionCount: 14)
        let i1 = idle
        var i2 = idle
        i2.remoteSpeaking = true
        i2.remoteBars = [0.45, 0.9, 0.6]
        i2.addresseeTag = "Ingrid"
        i2.tagDimmed = true
        var i3 = idle
        i3.addresseeTag = "for you"
        i3.remoteSpeaking = true
        i3.remoteBars = [0.7, 1, 0.5]
        i3.card = OverlayCard(turnID: "r3", question: question)
        var i4 = q
        i4.card?.chips = [OverlayChip(text: "38,000 invoices / month", source: L10n.tr("prep note"), kind: "number"),
                          OverlayChip(text: "Lantern", source: L10n.tr("glossary"), kind: "term")]
        i4.card?.bullets = ["Schema-validated extraction, one retry on a failed field",
                            "Low-confidence fields went to an operator, not the ERP",
                            "Manual entry fell from 11 minutes to 2 per invoice"]
        var i4m = i4
        i4m.card?.struck = [0]
        var i5 = followCovered
        i5.meBars = [0.3, 0.55, 0.4]
        i5.card?.chips = []
        i5.card?.bullets = ["12 depots in the pilot, ETA drift down by a third",
                            "I wrote the re-plan loop that runs every 90 seconds",
                            "Dispatchers kept an override on every route"]
        var sim6 = SimOverlay(startedAt: Date().addingTimeInterval(-252), voice: "text", showCaption: false)
        sim6.qIndex = 3
        sim6.qTotal = 8
        sim6.listening = true
        var i6 = idle
        i6.sim = sim6
        var sim6b = sim6
        sim6b.listening = false
        sim6b.coach = ["- Good structure. Lead with the result: “manual entry fell from 11 minutes to 2” before the how."]
        var i6b = idle
        i6b.sim = sim6b
        var i8 = idle
        i8.status = .creditExhausted("Max API credit is used up until 1 December. Verse keeps transcribing on this Mac; answers pause.")
        let page7 = PrompterModel(settings: PrompterSettings(defaults: .init(suiteName: "\(AppIdentity.bundleID).render")!))
        page7.presentForPreview(page: PromptPage(text: "Northwind Labs keeps shops on the first screen. I build the tools that turn that into a product your team can sell without me in the room."),
                                state: { var st = PrompterState(); st.pageCount = 5; st.pageIndex = 1; st.wordCount = 28; st.wordPosition = 14.2
                                    st.isPaused = false; st.isSpeaking = true; st.mode = .voicePaced; st.requestedMode = .voicePaced; return st }())
        // Anytime calls: the start card (route chip, "Unprepared"), the stop confirmation, the profile status.
        var startRoom = OverlayState()
        startRoom.running = true
        startRoom.activity = .listening
        startRoom.route = .room
        startRoom.unprepared = true
        startRoom.startup = StartupPanel(phase: .ready, session: "adhoc-20261016-1432-room", app: nil, route: .room, lang: "en")
        var startMeetingIt = startRoom
        startMeetingIt.route = .meeting
        startMeetingIt.lang = "it"
        startMeetingIt.startup = StartupPanel(phase: .listening, session: "adhoc-20261016-1432-meeting", app: "Comet", transcribing: true,
                                              route: .meeting, lang: "it")
        var startStarting = startRoom
        startStarting.activity = .warming
        startStarting.startup = StartupPanel(phase: .starting(step: "Starting the brain and loading models"), session: "adhoc-20261016-1432-room",
                                             app: nil, route: .room, lang: "en")
        var listeningUnprepared = idle
        listeningUnprepared.unprepared = true
        listeningUnprepared.route = .room
        listeningUnprepared.remoteSpeaking = true
        listeningUnprepared.remoteBars = [0.45, 0.9, 0.6]
        var stopConfirm = i4
        stopConfirm.status = .stopConfirm
        var stopConfirmIdle = idle
        stopConfirmIdle.status = .stopConfirm
        var meMissing = startRoom
        meMissing.startup = nil
        meMissing.status = .meMissing
        func shot(_ name: String, _ st: OverlayState, prompter: PrompterModel? = nil, _ tweak: (inout Shot) -> Void = { _ in }) -> Shot {
            var sh = Shot(name: name, state: st, prompter: prompter)
            tweak(&sh)
            return sh
        }
        let islandShots: [Shot] = [
            shot("island-0-meeting-detected", i0),
            shot("island-1-idle", i1),
            shot("island-2-listening", i2),
            shot("island-3-hearing-question", i3),
            shot("island-4-answer-card", i4),
            shot("island-4-answer-card-mid-reading", i4m) { $0.spokenWords = 6 },
            shot("island-5-following-you", i5) { $0.spokenWords = 5 },
            shot("island-6-practice-capsule", i6) { $0.practiceCapsule = true },
            shot("island-6b-practice-coach-note", i6b),
            shot("island-7-teleprompter", idle, prompter: page7),
            shot("island-8-status-credit", i8),
            shot("island-6b-practice-coach-note-hover", i6b) { $0.hover = true },
            shot("island-4-answer-card-hover", i4) { $0.hover = true },
            shot("island-7-teleprompter-hover", idle, prompter: page7) { $0.hover = true },
            shot("island-start-room-unprepared", startRoom),
            shot("island-start-meeting-unprepared-it", startMeetingIt),
            shot("island-start-starting", startStarting),
            shot("island-2-listening-unprepared", listeningUnprepared),
            shot("island-stop-confirm", stopConfirmIdle),
            shot("island-stop-confirm-over-card", stopConfirm),
            shot("island-me-missing", meMissing),
            shot("island-a1-answer-veil-35", i4) { $0.islandOpacity = 0.35 },
            shot("island-a2-answer-reduce-transparency", i4) { $0.a11y = IslandA11y(reduceTransparency: true) },
            shot("island-a3-answer-increase-contrast", i4) { $0.a11y = IslandA11y(increaseContrast: true) },
            shot("island-a4-answer-reduce-motion", i4) { $0.a11y = IslandA11y(reduceMotion: true) },
        ]

        return islandShots + readingShots(card: i4, idle: idle) + [
            Shot(name: "prompter-reading", state: idle, prompter: reading.reading),
            Shot(name: "prompter-lost", state: idle, prompter: reading.lost),
            Shot(name: "prompter-fallback", state: idle, prompter: reading.fallback),
            Shot(name: "starting", state: starting),
            Shot(name: "ready", state: ready),
            Shot(name: "listening", state: listening),
            Shot(name: "error", state: failed),
            Shot(name: "meeting-detected", state: detected),
            Shot(name: "meeting-detected-no-event", state: detectedNoEvent),
            Shot(name: "meeting-detected-invite", state: detectedInvite),
            Shot(name: "meeting-upcoming", state: upcoming),
            Shot(name: "summary-save", state: saveSummary),
            Shot(name: "listening-transcribing", state: listeningHeard),
            Shot(name: "card-persistent", state: q),
            Shot(name: "capsule-idle", state: idle),
            Shot(name: "capsule-for-marco", state: marco),
            Shot(name: "card-question", state: q),
            Shot(name: "card-follow-original", state: followOriginal),
            Shot(name: "card-follow", state: followCard),
            Shot(name: "card-follow-covered", state: followCovered),
            Shot(name: "card-sonnet-points", state: d),
            Shot(name: "card-opener-corrected", state: corrected),
            Shot(name: "credit-exhausted", state: credit),
            Shot(name: "topic-chips", state: topics),
            Shot(name: "permission-needed", state: perm),
            Shot(name: "capsule-offline", state: offline),
            Shot(name: "card-deep-overflow", state: overflow, width: AppSettings.cardWidthRange.lowerBound),
            Shot(name: "card-min-width", state: d, width: AppSettings.cardWidthRange.lowerBound),
            Shot(name: "card-max-width", state: d, width: AppSettings.cardWidthRange.upperBound),
        ]
    }

    /// His own update as a daily note has it: the first part is as long as one gets.
    static let sampleUpdate = [
        UpdatePage(part: .sinceLast, say: "The import tool now reads every file type, and the error messages say what to fix.",
                   points: ["I moved the slow check behind the upload, so a big file no longer blocks the page",
                            "Two testers ran it on their own files; one odd date format came up, and I fixed it the same day",
                            "The review queue is empty again, and the old import page is switched off for new customers"]),
        UpdatePage(part: .today, say: "Today I write the short guide for the pilot.", points: ["Then I look at the two open comments on the search page"]),
        UpdatePage(part: .need, say: "I need one review from Dana before the pilot starts."),
    ]

    /// What the length of a text and the wing do to the card: a short and a long answer, the longer words of the other two languages, a
    /// cue from the notes, every message in the wing, and the pages of his own update.
    private static func readingShots(card i4: OverlayState, idle: OverlayState) -> [Shot] {
        func answer(_ question: String, _ say: String, _ points: [String], deep: [String] = []) -> OverlayState {
            var s = idle
            s.addresseeTag = L10n.tr("for you")
            s.card = OverlayCard(turnID: "r3", question: question)
            s.card?.say = say
            s.card?.bullets = points
            s.card?.deepPoints = deep
            return s
        }
        func with(_ s: OverlayState, _ change: (inout OverlayState) -> Void) -> OverlayState {
            var s = s
            change(&s)
            return s
        }
        let nudge = OverlayNudge(id: "n1", title: "They ask for a start date", lines: ["Say the first of March, after the notice period."])
        let short = answer("How did Lantern handle bad invoices?",
                           "Bad invoices never blocked the batch; they went to a review queue that one person cleared twice a day.",
                           ["One retry on a failed field, then an operator looked at it with the scan beside it",
                            "Manual entry fell from 11 minutes to 2 per invoice"])
        let long = answer("Can you walk me through how Lantern handled bad invoices?",
                          "In Lantern, bad invoices never blocked the pipeline; they went to a review queue, and the rest of the batch moved on.",
                          ["Every field was checked against a schema, with one retry when a field failed the check",
                           "Fields with low confidence went to an operator and never straight into the accounting system",
                           "Manual entry fell from 11 minutes to 2 per invoice within the first two months"],
                          deep: ["For credit data the decision stays in code; the model only extracts the values and says how sure it is",
                                 "Every retry is logged with the field and the reason, so anyone can audit the queue later",
                                 "One person cleared the queue twice a day, about forty invoices at a time"])
        let italian = answer("Come avete gestito le fatture sbagliate?",
                             "Le fatture sbagliate non bloccavano mai il lotto: finivano in una coda di revisione controllata due volte al giorno.",
                             ["Un solo nuovo tentativo per ogni campo non riconosciuto, poi decideva un operatore",
                              "L’inserimento manuale è sceso da 11 minuti a 2 per fattura"])
        let turkish = answer("Hatalı faturaları nasıl ele aldınız?",
                             "Hatalı faturalar hiçbir zaman akışı durdurmadı; günde iki kez temizlenen bir inceleme kuyruğuna gittiler.",
                             ["Okunamayan her alan bir kez daha denendi, sonra kararı bir çalışan verdi",
                              "Elle giriş fatura başına 11 dakikadan 2 dakikaya indi"])
        let wings: [(String, OverlayState)] = [
            ("answering", with(i4) { $0.keyNote = .answering }), ("new-answer", with(i4) { $0.keyNote = .newAnswer }),
            ("nothing-heard", with(i4) { $0.keyNote = .nothingHeard }), ("no-answer", with(i4) { $0.keyNote = .noAnswer }),
            ("no-update", with(i4) { $0.keyNote = .noUpdate }), ("offline", with(i4) { $0.status = .offline }),
            ("answers-off", with(i4) { $0.status = OverlayReducer.errorStatus(reason: OverlayReducer.answersOffReason) }),
        ]
        func tall(_ name: String, _ s: OverlayState, width: Double = 600) -> Shot {
            var shot = Shot(name: name, state: s, width: width)
            shot.canvasHeight = 640
            return shot
        }
        func update(_ name: String, _ page: Int, _ s: OverlayState, width: Double = 600) -> Shot {
            var shot = tall(name, s, width: width)
            shot.updatePage = page
            return shot
        }
        let narrow = AppSettings.cardWidthRange.lowerBound
        var hovered = update("update-1-narrow-hover", 0, idle, width: narrow)
        hovered.hover = true
        return [tall("card-short", short), tall("card-long", long), tall("card-short-it", italian), tall("card-short-tr", turkish),
                Shot(name: "nudge", state: with(idle) { $0.nudge = nudge }), tall("card-nudge", with(short) { $0.nudge = nudge })]
            + wings.map { Shot(name: "card-wing-" + $0.0, state: $0.1) }
            + [update("update-1", 0, idle), update("update-1-narrow", 0, idle, width: narrow), update("update-2-answer-waiting", 1, i4),
               update("update-2-answer-waiting-narrow", 1, i4, width: narrow), update("update-3", 2, idle), hovered]
    }

    /// What the short card says in the renders, in the three languages: one line at its limit of 18 words, points at theirs of 14.
    private struct ShortText {
        var ask: String, say: String, long: String, points: [String], openAsk: String, openSay: String, add: String, unknownAsk: String, hint: String
        var update: UpdatePage

        static func of(_ lang: String) -> ShortText {
            switch lang {
            case "it":
                return ShortText(ask: "Come hai spostato gli orari dei traghetti", say: "Abbiamo spostato una linea alla volta, con il vecchio orario sempre attivo.",
                                 long: "Abbiamo spostato una linea alla volta, tenendo attivo il vecchio orario finché ogni partenza non corrispondeva per due settimane.",
                                 points: ["Un controllo notturno confrontava tutte le partenze dei due orari.",
                                          "Ogni differenza veniva corretta al mattino, prima che partisse il primo traghetto della giornata.",
                                          "L’ultima linea è passata dopo due settimane senza errori."],
                                 openAsk: "Quando è iniziato il progetto", openSay: "È iniziato in primavera, subito dopo il progetto del porto.",
                                 add: "il mese esatto", unknownAsk: "Se hai la patente nautica", hint: "La tua idea sui traghetti notturni",
                                 update: UpdatePage(part: .today, say: "Oggi scrivo la guida breve per il porto.", points: ["Poi guardo i due commenti aperti sulla pagina di ricerca."]))
            case "tr":
                return ShortText(ask: "Vapur tarifesini nasıl taşıdığın", say: "Her seferinde tek bir hattı taşıdık, eski tarife de yanında çalışmaya devam etti.",
                                 long: "Her seferinde tek bir hattı taşıdık ve bütün kalkışlar iki hafta boyunca birebir tutana kadar eski tarifeyi açık bıraktık.",
                                 points: ["Her gece bir kontrol iki tarifedeki bütün kalkışları karşılaştırdı.",
                                          "Farkları her sabah, günün ilk vapuru kalkmadan önce tek tek düzelttik.",
                                          "Son hat, hatasız geçen iki haftadan sonra taşındı."],
                                 openAsk: "Projenin ne zaman başladığı", openSay: "İlkbaharda, liman projesinin hemen ardından başladı.",
                                 add: "tam olarak hangi ay", unknownAsk: "Tekne ehliyetin olup olmadığı", hint: "Gece vapurları hakkında görüşün",
                                 update: UpdatePage(part: .today, say: "Bugün liman için kısa kılavuzu yazıyorum.", points: ["Sonra arama sayfasındaki iki açık yoruma bakacağım."]))
            default:
                return ShortText(ask: "How you moved the ferry timetable", say: "We moved one route at a time, and kept the old timetable running beside it.",
                                 long: "We moved one route at a time, and kept the old timetable running until every departure matched for two weeks.",
                                 points: ["A nightly check compared every departure in both timetables.",
                                          "We fixed each difference in the morning, before the first ferry of the day left.",
                                          "The last route moved after two weeks without an error."],
                                 openAsk: "When the ferry project started", openSay: "It started in spring, right after the harbour project.",
                                 add: "the exact month", unknownAsk: "Whether you have a boat licence", hint: "Your view on night boats",
                                 update: UpdatePage(part: .today, say: "Today I write the short guide for the harbour.", points: ["Then I look at the two open comments on the search page."]))
            }
        }
    }

    /// Every state of the short card, in the language of the interface.
    static func shortCardShots(width: Double = 600) -> [Shot] {
        let t = ShortText.of(L10n.code)
        var idle = OverlayState()
        idle.running = true
        idle.activity = .listening
        idle.answerRoute = .single
        func card(_ ask: String, _ say: String? = nil, _ points: [String] = [], phase: ShortCard.Phase = .answer, add: String? = nil) -> OverlayState {
            var s = idle
            var c = OverlayCard(turnID: "r3", question: ask)
            c.cardID = "k1"
            c.say = say
            c.bullets = points
            c.short = ShortCard(phase: phase, add: add)
            s.card = c
            s.addresseeTag = L10n.tr("for you")
            return s
        }
        func with(_ s: OverlayState, _ change: (inout OverlayState) -> Void) -> OverlayState {
            var s = s
            change(&s)
            return s
        }
        func shot(_ name: String, _ s: OverlayState, _ tweak: (inout Shot) -> Void = { _ in }) -> Shot {
            var sh = Shot(name: "short-" + name, state: s, width: width)
            tweak(&sh)
            return sh
        }
        let two = card(t.ask, t.say, Array(t.points.prefix(2)))
        let failing = with(idle) { $0.status = OverlayReducer.errorStatus(reason: OverlayReducer.answersFailingReason) }
        return [
            shot("01-asking", with(card(t.ask, phase: .waiting)) { $0.activity = .thinking }),
            shot("02-partial", card(t.ask, t.say)),
            shot("03-final-0-points", card(t.openAsk, t.openSay)),
            shot("04-final-2-points", two),
            shot("05-final-3-points", card(t.ask, t.long, t.points)),
            shot("06-you-add", card(t.openAsk, t.openSay, add: t.add)),
            shot("07-not-in-notes", with(card(t.unknownAsk, phase: .nothingInNotes)) { $0.keyNote = .notInNotes }),
            shot("08-hint", with(idle) { $0.keyNote = .hint(t.hint) }),
            shot("09-failed", with(idle) { $0.keyNote = .noAnswer }),
            shot("10-folded", with(idle) { $0.keyNote = .folded }),
            shot("11-update-over-new-answer", two) { $0.updatePage = 0; $0.updatePages = [t.update] },
            shot("12-reading", with(two) { $0.card?.struck = [0] }) { $0.spokenWords = 8 },
            shot("13-next-answer-coming", with(two) { $0.activity = .thinking }),
            shot("14-hint-over-card", with(two) { $0.keyNote = .hint(t.hint) }),
            shot("15-pressed-again", with(two) { $0.keyNote = .newAnswer }),
            shot("16-hover", card(t.ask, t.long, t.points)) { $0.hover = true },
            shot("17-all-lines-and-add", card(t.ask, t.long, t.points, add: t.add)),
            shot("18-answers-failing", failing),
            shot("19-contrast", card(t.openAsk, t.openSay, [t.points[0]], add: t.add)) { $0.a11y = IslandA11y(reduceTransparency: true, increaseContrast: true) },
        ]
    }

    /// Shows the named sample states one after the other in the real notch panel (`--preview-overlay`), then closes
    /// it. The panel is the same one a session uses, so this checks the real placement against the notch.
    public static func preview(names: [String], seconds: Double, settings: AppSettings) async {
        let shots = sampleShots()
        let model = OverlayModel()
        // A state before the panel exists: the panel hides itself on an idle state, and its subscription delivers
        // the first value a run-loop turn later, so an empty start would hide the first preview right after show().
        if let first = shots.first(where: { names.contains($0.name) }) { model.show(first.state) }
        let panel = NotchPanelController(model: model, settings: settings, onOpenSettings: { _ in })
        defer { panel.close() }
        for name in names {
            guard let shot = shots.first(where: { $0.name == name }) else {
                FileHandle.standardError.write(Data("preview: no sample state \(name)\n".utf8))
                continue
            }
            model.show(shot.state)
            panel.show()
            print("preview: \(name) window \(panel.windowNumber)")
            try? await Task.sleep(for: .seconds(seconds))
        }
    }

    /// Renders every shot over both backdrops into `dir`. Returns the written paths.
    public static func renderAll(to dir: URL, shots: [Shot]? = nil, scales: [TextScale] = [.medium]) async throws -> [URL] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // VERSE_RENDER_LANG=it|tr|en renders the island in that interface language (set before the sample states are built).
        let renderLanguage = ProcessInfo.processInfo.environment["VERSE_RENDER_LANG"].flatMap(InterfaceLanguage.init(rawValue:))
        if let renderLanguage { L10nState.shared.apply(renderLanguage) }
        let shots = shots ?? sampleShots() + shortCardShots()
        var out: [URL] = []
        let suite = "\(AppIdentity.bundleID).render"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        // VERSE_RENDER_FILTER=island-4,island-7 keeps only shots whose name starts with one of those.
        let only = (ProcessInfo.processInfo.environment["VERSE_RENDER_FILTER"] ?? "").split(separator: ",").map(String.init)
        for shot in shots where only.isEmpty || only.contains(where: { shot.name.hasPrefix($0) }) {
            for b in Backdrop.allCases {
                for sc in scales {
                    let d = UserDefaults(suiteName: suite)!
                    d.removePersistentDomain(forName: suite)
                    let settings = AppSettings(defaults: d)
                    if let renderLanguage { settings.interfaceLanguage = renderLanguage }
                    settings.cardWidth = shot.width
                    settings.textScale = sc
                    if let o = shot.islandOpacity { settings.islandOpacity = o }
                    let suffix = scales.count > 1 ? "-\(sc.rawValue)" : ""
                    let url = dir.appendingPathComponent("\(shot.name)-\(b.rawValue)\(suffix).png")
                    try await render(shot.state, settings: settings, backdrop: b, prompter: shot.prompter, a11y: shot.a11y,
                                     practiceCapsule: shot.practiceCapsule, hover: shot.hover, spokenWords: shot.spokenWords,
                                     updatePage: shot.updatePage, updatePages: shot.updatePages ?? sampleUpdate, canvasHeight: shot.canvasHeight, to: url)
                    out.append(url)
                }
            }
        }
        return out
    }

    static func render(_ state: OverlayState, settings: AppSettings, backdrop: Backdrop, prompter: PrompterModel? = nil,
                              a11y: IslandA11y? = nil, practiceCapsule: Bool = false, hover: Bool = false, spokenWords: Int = 0,
                              updatePage: Int? = nil, updatePages: [UpdatePage] = sampleUpdate, canvasHeight: CGFloat = canvas.height, to url: URL) async throws {
        let model = OverlayModel()
        model.show(state)
        if let updatePage { model.showUpdateForPreview(updatePages, page: updatePage) }
        let canvas = CGSize(width: canvas.width, height: canvasHeight)
        let prompter = prompter ?? PrompterModel()
        if spokenWords > 0, let say = state.card?.say { prompter.cardReading.presentForPreview(say: say, spokenWords: spokenWords) }
        let metrics = NotchMetrics.macBookPro
        let wallpaper: MockWallpaper = backdrop == .white ? .light : .dark
        let scene = ZStack(alignment: .top) {
            MockWallpaperView(kind: wallpaper)
            VStack(spacing: 0) {
                MockMenuBar(kind: wallpaper)
                MockAppUnderIsland(kind: wallpaper).padding(.horizontal, 36).padding(.top, 10)
            }
            // The hardware notch stand-in.
            UnevenRoundedRectangle(bottomLeadingRadius: 10, bottomTrailingRadius: 10, style: .continuous).fill(Color.black)
                .frame(width: metrics.notchWidth, height: metrics.notchHeight)
            OverlayView(model: model, settings: settings, prompter: prompter, metrics: metrics,
                        forcePracticeCapsule: practiceCapsule)
                .environment(\.islandA11yOverride, a11y ?? IslandA11y())
                .environment(\.islandHoverOverride, hover)
        }
        .frame(width: canvas.width, height: canvas.height, alignment: .top)
        .clipped()

        let window = NSWindow(contentRect: NSRect(origin: .zero, size: canvas), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)   // behind every app window
        window.collectionBehavior = [.ignoresCycle, .transient]
        window.hasShadow = false
        window.appearance = NSAppearance(named: backdrop == .white ? .aqua : .darkAqua)
        window.contentView = NSHostingView(rootView: scene)
        // All but a 2-point strip below the bottom edge of the main screen: the window stays capturable (a window fully
        // off screen is not) but practically nothing of it shows on the display, and only for half a second.
        if let s = NSScreen.main { window.setFrameOrigin(NSPoint(x: s.frame.midX - canvas.width / 2, y: s.frame.minY - canvas.height + 2)) }
        window.orderBack(nil)
        defer { window.orderOut(nil); window.close() }
        try await Task.sleep(for: .milliseconds(450))   // let the glass settle

        let content = try await SCShareableContent.currentProcess
        guard let w = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
            throw NSError(domain: "ScreenRenderer", code: 1, userInfo: [NSLocalizedDescriptionKey: "window not capturable"])
        }
        let filter = SCContentFilter(desktopIndependentWindow: w)
        let cfg = SCStreamConfiguration()
        let px = filter.pointPixelScale
        cfg.width = Int(canvas.width * CGFloat(px))
        cfg.height = Int(canvas.height * CGFloat(px))
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true
        // The capture service fails now and then on a loaded machine (SCStreamError -3811); a retry succeeds.
        var image: CGImage?
        var lastError: Error?
        for attempt in 0..<5 where image == nil {
            do { image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) } catch {
                lastError = error
                try await Task.sleep(for: .milliseconds(250 * (attempt + 1)))
            }
        }
        guard let image else { throw lastError ?? NSError(domain: "ScreenRenderer", code: 3) }
        let rep = NSBitmapImageRep(cgImage: image)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw NSError(domain: "ScreenRenderer", code: 2) }
        try png.write(to: url)
    }
}
