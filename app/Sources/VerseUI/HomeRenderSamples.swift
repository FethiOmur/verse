import Foundation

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
        try write(next, into: dir, date: date(daysAgo: 0, 8, 10), files: prepared(questions: 18, facts: 31))
        try write(long, into: dir, date: date(daysAgo: 1, 15, 0),
                  files: prepared(questions: 24, facts: 46).merging(["summary.md": longSummary, "transcript.jsonl": longTranscript]) { $1 }, spend: 1.86)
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

    /// What prep leaves in a session folder: the pack with its facts and the answer bank.
    private static func prepared(questions: Int, facts: Int) -> [String: String] {
        let facts = (1...facts).map { "[f\(String(format: "%03d", $0))] name | Invented fact number \($0). | x | prep:L\($0)" }
        let bank = (1...questions).map { #"{"id":"b\#(String(format: "%03d", $0))","question":"Invented question \#($0)?","points":["p"]}"# }
        return ["pack.md": "## FACTS\n" + facts.joined(separator: "\n") + "\n\n## ANSWER BANK\n", "bank.jsonl": bank.joined(separator: "\n") + "\n",
                "meta.json": #"{"languages":["en"]}"#]
    }

    // MARK: summaries and transcripts

    private static func summary(_ text: String, _ lists: [(String, [String])]) -> String {
        "# Meeting summary\n\n_generated fixture_\n\n## Summary\n\n\(text)\n"
            + lists.map { "\n## \($0.0)\n\n" + $0.1.map { "- \($0)\n" }.joined() }.joined()
    }

    private static func transcript(_ turns: [(speaker: String, text: String)]) -> String {
        turns.enumerated().map { i, t in
            #"{"addressee":"\#(t.speaker == "me" ? "other" : "me")","kind":"\#(t.text.hasSuffix("?") ? "question" : "statement")","lang":"en","run_start":1792000000.0,"speaker":"\#(t.speaker)","t_audio_end":\#(12 + i * 31),"t_wall":\#(1_792_000_012 + i * 31),"text":"\#(t.text)","turn_id":"\#(t.speaker == "me" ? "m" : "r")\#(i)"}"#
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
        "Send the two architecture notes on the matching service, with the part about replays marked, before Friday noon",
        "Ask Harriet which of the three start dates works for the platform group",
        "Write one page on how the first ninety days could look",
        "Share the public talk on review queues",
        "Check whether the notice period can be shortened by the leave that is left",
        "Prepare two questions about the on-call rota for the offer talk",
        "Send the reference contact from the freight project",
        "Read the public post about the claims data model",
        "Reply to the recruiter about the salary range, gross and net",
        "Ask for the name of the person who owns the evaluation data",
        "Compare the relocation support with a remote contract",
        "Find the numbers for the incident in March, with the date",
        "Thank Tomas for the whiteboard session",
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

    private static let longTranscript = transcript(longQuestions.enumerated().flatMap { i, q in
        [("remote", q), ("me", ["I would start with the smallest version that a person can check by hand.", "We measured it before and after, with the same people.",
                                                         "That took about a week, and most of it was reading.", "I can give you one example from the payments work."][i % 4])]
    })
}
