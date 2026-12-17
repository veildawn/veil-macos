/// Callouts shared by history adapters and Markdown views.
public enum HistoryCardKind: String, Sendable {
    case note = "NOTE", tip = "TIP", important = "IMPORTANT", warning = "WARNING", caution = "CAUTION"
    case plan = "PLAN", steps = "STEPS", question = "QUESTION", artifact = "ARTIFACT", error = "ERROR"
}
