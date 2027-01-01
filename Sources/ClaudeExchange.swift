struct ClaudeExchange: Equatable {
    let index: Int
    let prompt: String
    let answer: String
    var progress: [String]? = nil
    var fullText: String { ((progress ?? []) + [answer]).joined(separator:"\n\n") }
}
