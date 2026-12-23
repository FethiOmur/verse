import Foundation
import VerseTurns

/// The invented sessions behind the renders and the layout tests: 60 folders over ten weeks, named the way the app (`adhoc-…`) and its
/// prep (a slug, often with the date) name them, so titles are as long and as plain as real ones. Every name, figure and sentence is made up.
enum HomeRenderSamples {
    /// Prepared for tomorrow, not held yet.
    static let next = "quillmere-health-offer-talk"
    /// Its title is 70 characters.
    static let long = "quillmere-health-final-interview-platform-and-applied-machine-learning"
    /// Written by `HomeRender.Fixtures` with its events and chat.
    static let transcript = "brightwave-lena-brandt"

    static func date(daysAgo: Int, _ hour: Int, _ minute: Int, now: Date = Date()) -> Date {
        let cal = Calendar.current
        let d = cal.date(byAdding: .day, value: -daysAgo, to: now) ?? now
        return cal.date(bySettingHour: hour, minute: minute, second: 0, of: d) ?? d
    }

    /// Writes 59 sessions into `dir` (the 60th is `transcript`). Returns the newest call without a prepared session.
    static func write(into dir: URL) throws -> String {
        try write(next, into: dir, date: date(daysAgo: 0, 8, 10),
                  files: prepared(questions: 18, facts: 31).merging(["review.md": review, "call.json": #"{"continues_from":"\#(long)"}"#]) { $1 })
        try write(long, into: dir, date: date(daysAgo: 1, 15, 0),
                  files: prepared(questions: 24, facts: 46).merging(["summary.md": longSummary, "transcript.jsonl": longCall(at: date(daysAgo: 1, 15, 0)).transcript,
                                                                              "events.jsonl": longCall(at: date(daysAgo: 1, 15, 0)).events]) { $1 }, spend: 1.86)
        // Prepared and held, by day.
        let held: [(String, Int)] = [
            ("quillmere-health-second-interview", 6), ("quillmere-health-first-call", 13), ("fernhill-energy-intro", 15), ("tarla-labs-technical-90min", 17),
            ("corvo-studio-pricing", 20), ("fernhill-energy-case-review-2026-11", 23), ("tarla-labs-first-call", 25), ("ledger-migration-planning", 27),
            ("corvo-studio-design-handover", 30), ("pilot-retro-with-support", 33), ("harbor-first-week", 36), ("accountant-year-end", 38),
            ("oakline-partner-demo", 41), ("oakline-follow-up", 45), ("marlow-print-website", 48), ("brightwave-recruiter", 51), ("northgate-school-talk", 55),
            ("landlord-renewal", 58), ("oakline-contract-questions", 61), ("tarla-labs-recruiter", 64),
        ]
        for (i, h) in held.enumerated() {
            try write(h.0, into: dir, date: date(daysAgo: h.1, 9 + i % 8, i % 2 * 30),
                      files: prepared(questions: 8 + i % 9, facts: 12 + i).merging(shortNotes(i)) { $1 }, spend: 0.38 + Double(i % 7) * 0.21)
        }
        // The daily, prepared again every working day.
        let stamp = formatter("yyyy-MM-dd")
        for (i, day) in [1, 2, 3, 6, 7, 8, 9, 10, 13, 14, 15, 16, 17, 20, 21].enumerated() {
            let when = date(daysAgo: day, 9, 30)
            try write("harbor-daily-\(stamp.string(from: when))", into: dir, date: when,
                      files: prepared(questions: 5, facts: 9).merging(shortNotes(i + 3)) { $1 }, spend: 0.42 + Double(i % 5) * 0.09)
        }
        // Started with no prepared session.
        let folder = formatter("yyyyMMdd-HHmm")
        var newest = ""
        for i in 0..<22 {
            let route = i % 4 == 1 ? "room" : "meeting"
            let when = date(daysAgo: 1 + i * 3, 11 + i % 6, (i * 13) % 60)
            let name = "adhoc-\(folder.string(from: when))-\(route)"
            if i == 0 { newest = name }
            var files = shortNotes(i + 1)
            files["meta.json"] = #"{"kind":"adhoc","lang":"en","mode":"unprepared","route":"\#(route)"}"#
            files["pack.md"] = ""
            if i == 0 {
                // The connection broke: the call was started twice.
                files["summary.md"]! += "\n## Earlier run, \(formatter("yyyy-MM-dd HH:mm").string(from: when.addingTimeInterval(-2_400)))\n\n"
                    + "Dana went through the import errors of the week one by one. Most of them come from the same supplier.\n\n"
                    + "### Decisions\n\n- The old import stays until the end of the month\n\n"
                    + "### Actions\n\n- Ask the supplier for a test file\n- Show the error list to support\n"
            }
            try write(name, into: dir, date: when, files: files, spend: 0.17 + Double(i % 6) * 0.11)
        }
        return newest
    }

    private static func write(_ name: String, into dir: URL, date: Date, files: [String: String], spend: Double? = nil) throws {
        let fm = FileManager.default
        let d = dir.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: d, withIntermediateDirectories: true)
        for (file, text) in files {
            let u = d.appendingPathComponent(file)
            try Data(text.utf8).write(to: u)
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: u.path)
        }
        if let spend { SpendLedger.record(sessionDir: d, startedAt: date, costUSD: spend) }
    }

    private static func formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = format
        return f
    }

    /// What prep leaves in a session folder: the pack, the answer bank and the facts. Past the invented ones the lines repeat with a number.
    private static func prepared(questions: Int, facts: Int) -> [String: String] {
        func json(_ o: [String: Any]) -> String {
            String(decoding: (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data(), as: UTF8.self)
        }
        let bank = (0..<questions).map { i -> String in
            let (q, a) = answers[i % answers.count], round = i / answers.count
            return json(["id": String(format: "b%03d", i + 1), "lang": "en", "question": round == 0 ? q : "\(q) (\(round + 1))", "opener": a, "points": ["p"],
                         "conflict": i == 2, "sources": [["kind": "prep", "ref": "prep:L\(20 + i * 4)", "quote": a]]])
        }
        let list = (0..<facts).map { i -> String in
            let text = factLines[i % factLines.count], round = i / factLines.count
            let ref = i % 6 == 4 ? "vault:projects/harbor-ledger.md" : "prep:L\(90 + i)"
            var o: [String: Any] = ["id": String(format: "f%03d", i + 1), "kind": "number", "text": round == 0 ? text : "\(text) (\(round + 1))", "value": "",
                                    "sources": [["kind": "prep", "ref": ref, "quote": text]]]
            if i == 3 { o["conflict"] = [["value": "9 days"], ["value": "11 days"]] }
            return json(o)
        }
        let pack = (1...facts).map { "[f\(String(format: "%03d", $0))] name | Invented fact number \($0). | x | prep:L\($0)" }
        let topics = ["The harbour project", "The ledger", "Working together"]
        let whole = (0..<questions).map { i in
            (i % 6 == 0 ? "### \(topics[i / 6 % topics.count])\n" : "") + String(format: "[b%03d] Q: x\nA: x\n", i + 1)
                + "- The first tide of the day decided the order.\n- A nightly check compared both lists.\n- Two people kept it running.\n- It has been live for a year.\n"
                + "  Q: What would you change? A: I would start with the smaller port."
        }
        let note = "## MEETING\n- Goal: agree on the first three months.\n\n## DO NOT SAY\n- the name of the second port (instead: a port up the coast)\n\n"
            + "## POSITIONS\n- One release a week, not a big one a month.\n- A person approves every change of a price.\n\n"
            + "## MY QUESTIONS\n- Who decides about the launch date?\n- How do you write down what went wrong?\n\n"
        return ["pack.md": note + "## FACTS\n" + pack.joined(separator: "\n") + "\n\n## ANSWER BANK\n" + whole.joined(separator: "\n") + "\n", "bank.jsonl": bank.joined(separator: "\n") + "\n",
                "facts.jsonl": list.joined(separator: "\n") + "\n", "meta.json": #"{"languages":["en"]}"#]
    }

    private static let answers = [
        ("What would you want from us before you say yes?", "Two things: the on-call rota in writing, and who owns the evaluation data."),
        ("When could you start?", "In the first week of March, after my notice period."),
        ("How long did the last close take with the new import?", "Nine days, down from fourteen."),
        ("What would your first ninety days look like?", "Thirty days of listening and small fixes, then one import that I own from end to end."),
        ("Why do you want to leave now?", "The platform is stable, and I want to work closer to the models."),
        ("How do you feel about a shared on-call rota?", "I am fine with it, one week in five, if we fix what wakes us up."),
        ("Which part of the role are you least sure about?", "Labelling. I have done it with two people, not with a team."),
        ("Would you work from the office?", "Two days a week works well for me."),
        ("What should we ask your references?", "Ask them how I behave when a release goes wrong."),
        ("Do you have another offer?", "I am in one other process, and this one comes first for me."),
    ]

    private static let factLines = [
        "The import reads 12 file types and refuses what it does not know.", "The matching job runs every night at 02:30 and takes about forty minutes.",
        "Two people labelled 1,400 payments for the evaluation set.", "Sources disagree on month-end close", "The replay-safe import has run since March without a double posting.",
        "The notice period is three months, less the leave that is left.", "Harriet leads the platform group, eleven people in two time zones.",
        "The public talk on review queues has slides and a recording.", "Support closes about sixty exceptions a week from the new queue.",
        "The old import failed on amounts with a comma.",
    ]

    private static let review = """
    # Verse prep review: offer talk

    ## ⚠ Conflicts to resolve

    2 figure(s) differ between sources.

    ### c1 (number) month-end close
    - `9 days` <- `prep:L34` "The last close took 9 days."
    - `11 days` <- `vault:projects/harbor-ledger.md` "Close: 11 days, from 14."
    - Used by: fact f004; bank b003 (point 1)

    ### c2 (date) start date
    - `1 March` <- `prep:L41` "I can start on 1 March."
    - `15 March` <- `prep:L77` "Earliest start: 15 March."

    ## Warnings
    - budget stop: 1 of 9 sections was skipped

    ## Answer bank
    """

    // MARK: summaries and transcripts

    private static func summary(_ text: String, _ lists: [(String, [String])]) -> String {
        "# Meeting summary\n\n_generated fixture_\n\n## Summary\n\n\(text)\n"
            + lists.map { "\n## \($0.0)\n\n" + $0.1.map { "- \($0)\n" }.joined() }.joined()
    }

    private static func transcript(_ turns: [(speaker: String, text: String)], at start: Double = 1_792_000_000) -> String {
        turns.enumerated().map { i, t in
            #"{"addressee":"\#(t.speaker == "me" ? "other" : "me")","kind":"\#(t.text.hasSuffix("?") ? "question" : "statement")","lang":"en","run_start":\#(start),"speaker":"\#(t.speaker)","t_audio_end":\#(12 + i * 31),"t_wall":\#(start + 12 + Double(i * 31)),"text":"\#(t.text)","turn_id":"\#(t.speaker == "me" ? "m" : "r")\#(i)"}"#
        }.joined(separator: "\n") + "\n"
    }

    private static func shortNotes(_ i: Int) -> [String: String] {
        let texts = [
            "The export job failed twice this week because one supplier sends its amounts with a comma. Dana adds a check before the import; Ines asks the supplier for a fixed format.",
            "A short status round. The matching job runs every night now and flags about forty exceptions. Nobody was blocked.",
            "They compared two ways to price the pilot and leaned towards a fixed monthly amount for the first quarter.",
            "Dana showed the new review queue. Support likes the filters, but the list is slow with more than two thousand rows.",
        ]
        let actions = [["Add the amount check before Thursday", "Send Ines one broken file"], ["Look at the forty exceptions with Joe"],
                       ["Write down both price options on one page", "Ask for the number of sites", "Book the next call"], ["Measure the list with 5,000 rows"]]
        return ["summary.md": summary(texts[i % 4], [("Actions", actions[i % 4])]),
                "transcript.jsonl": transcript([("remote", "Can you say in two sentences where we are?"), ("me", "The import runs, and one supplier file still fails."),
                                                ("remote", "When do you think that is fixed?"), ("me", "By Thursday, with the check in place.")])]
    }

    static let longActions = [
        "Dana — send the two architecture notes on the matching service, with the part about replays marked, before Friday noon",
        "Dana — ask Harriet which of the three start dates works for the platform group",
        "Dana — write one page on how the first ninety days could look",
        "Harriet — share the on-call rota of the last quarter",
        "Tomas — send the description of the evaluation set",
        "Check whether the notice period can be shortened by the leave that is left",
        "Prepare two questions about the on-call rota for the offer talk",
        "Send the reference contact from the freight project",
        "Read the public post about the claims data model",
        "Reply to the recruiter about the salary range, gross and net",
        "Ask for the name of the person who owns the evaluation data",
        "Compare the relocation support with a remote contract",
        "Find the numbers for the incident in March, with the date",
        "Confirm the time of the offer talk",
    ]

    private static let longSummary = summary(
        "The last of three conversations, ninety minutes with Harriet (platform) and Tomas (applied machine learning). Most of the time went into how a model reaches production and who is called when it is wrong. They liked the replay-safe import and pushed hard on the evaluation set, which was the weakest answer. Harriet described the role as half platform, half model work. An offer talk follows next week.",
        [("Decisions", ["The offer talk is next week, with Harriet and someone from the people team", "The role sits in the platform group for the first year",
                        "No further technical round"]),
         ("Actions", longActions),
         ("Open questions", ["Whether the on-call rota covers weekends", "Who owns the evaluation data after the reorganisation", "If the team stays in two time zones"])])

    static let longQuestions = [
        "Can you walk us through the last system you took from an idea to production?", "What was the hardest part of that import?", "How did you notice that payments were posted twice?",
        "How long did it take from the alert to the fix?", "What would you do differently today?", "Who was on call that night?", "How do you decide that a model is good enough to ship?",
        "What was in your evaluation set, and who labelled it?", "How large was it?", "Did you ever ship a model that made things worse?", "How did you find out?",
        "What do you watch in the first week after a release?", "Which of those numbers would wake you up?", "How do you explain a wrong prediction to somebody in the claims team?",
        "What did they do before the model existed?", "Did anyone lose trust in it?", "How did you win that back?", "Would you build the serving part yourself again?",
        "Why PostgreSQL and not a queue?", "At what volume does that stop working?", "How do you test a migration on a table that is always in use?", "What is your rollback plan when it fails halfway?",
        "How do you work with somebody who disagrees with your design?", "Can you give an example where you changed your mind?", "What do you do when a deadline cannot be met?",
        "How do you split work between two people who both want the interesting part?", "Have you mentored anyone?", "What did they get better at?", "How do you read a new code base?",
        "What do you document, and what do you leave out?", "What kind of platform work do you find boring?", "How much of your week do you want to spend on models?",
        "What do you know about how we handle claims?", "Where do you think our data would surprise you?", "How would you spend your first month here?", "What would you need from me in that time?",
        "Are you comfortable with a shared on-call rota?", "When could you start?", "Is there anything in the role that worries you?", "What did we forget to ask?",
    ]

    /// The words of the call and what Verse showed for them, as the short-answer route logs it: most questions with an answer, some with a
    /// detail to add, without a fact or without a card; one question in three pieces, one answered twice, and two remarks with an answer.
    private static func longCall(at date: Date) -> (transcript: String, events: String) {
        let start = date.timeIntervalSince1970.rounded()
        func json(_ o: [String: Any]) -> String {
            String(decoding: (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data(), as: UTF8.self)
        }
        var lines: [String] = [], events = [json(["t": start - 2, "ev": "start", "route": "meeting", "lang": "en"])]
        var clock = 0.0, count = 0
        func turn(_ speaker: String, _ text: String, _ kind: String = "statement", after: String? = nil) -> String {
            clock += speaker == "me" ? 44 : after == nil ? 12 : 4
            count += 1
            let id = (speaker == "me" ? "m" : "r") + "\(count)"
            var o: [String: Any] = ["turn_id": id, "speaker": speaker, "text": text, "kind": kind, "addressee": speaker == "me" ? "other" : "me", "lang": "en",
                                    "run_start": start, "t_audio_end": clock, "t_wall": start + clock]
            if let after { o["continues"] = after }
            lines.append(json(o))
            return id
        }
        func log(_ ev: String, _ turn: String, _ fields: [String: Any]) {
            events.append(json(fields.merging(["t": start + clock + 1.5 + Double(events.count) / 1000, "ev": ev, "turn": turn, "run": RunKey.of(start)]) { a, _ in a }))
        }
        func answer(_ turn: String, _ ask: String?, _ say: String, _ points: [String] = [], add: String? = nil) {
            var o: [String: Any] = ["tier": "W", "id": "k\(events.count)", "say": say, "points": points]
            if let ask { o["ask"] = ask }
            if let add { o["add"] = add }
            log("card_done", turn, o)
        }
        for (i, q) in longQuestions.enumerated() {
            switch i {
            case 0:
                let a = turn("remote", "We both read your note about the harbour project, and Tomas liked the part about the night shift.")
                let b = turn("remote", q, "question", after: a)
                let c = turn("remote", "The one with the two ports, if you like.", "fragment", after: b)
                answer(c, "The last system you took to production", "I moved the ferry timetable of a small harbour to a new system, one route at a time.",
                       ["A nightly check compared both timetables.", "The last route moved after two quiet weeks.", "Two people have run it since spring."])
            case 1:
                let id = turn("remote", q, "question")
                answer(id, "The hardest part of the import", "The hardest part was the replays.", ["The same file could arrive twice."])
                answer(id, "The hardest part of the import", "Amounts with a comma: one supplier sent them, and nothing failed loudly.", ["We found it by comparing the totals of each day."])
            case 2: answer(turn("remote", q, "question"), "How you noticed the double payments", "The daily total was off by exactly one payment.", add: "the day it happened")
            case 3: log("decision", turn("remote", q, "question"), ["verdict": "nofact", "ask": "Time from the alert to the fix"])
            case 5: log("decision", turn("remote", q, "question"), ["verdict": "skip"])
            case 6:
                answer(turn("remote", q, "question"), nil, "When it beats the rule we have today on cases a person has labelled, and nobody finds a new kind of mistake.")
                answer(turn("remote", "I would love to hear more about the labelling."), "How the labelling was done", "Two of us labelled 1,400 payments in one week.",
                       ["We compared our answers every evening."])
            case 9: answer(turn("remote", "So that is the part where most teams give up."), "Why you did not give up", "Because the first version already saved an hour a day.")
                _ = turn("remote", q, "question")
            case 38: _ = turn("room", q, "question")
            default:
                let id = turn("remote", q, "question")
                if i % 5 != 4 { answer(id, nil, ["I would start with the smallest version that a person can check by hand.", "We measured it before and after, with the same people."][i % 2],
                                       i % 3 == 0 ? ["It took about a week.", "Most of it was reading."] : []) }
            }
            _ = turn("me", ["I would start with the smallest version that a person can check by hand.", "We measured it before and after, with the same people.",
                            "That took about a week, and most of it was reading.", "I can give you one example from the payments work."][i % 4])
        }
        return (lines.joined(separator: "\n") + "\n", events.joined(separator: "\n") + "\n")
    }
}
