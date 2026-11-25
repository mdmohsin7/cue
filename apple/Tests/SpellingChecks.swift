import Foundation

@main enum VocabularyChecks {
    static func main() {
        let rule = Spelling.suggestion(before: "Send jot ring to Eric.", after: "Send Jotring to Eric.")!
        let casing = Spelling.suggestion(before: "ask eric", after: "ask Eric")!
        let chained = Spelling(heard: "jotring", spelling: "unexpected", updated: 1)
        precondition(Spelling.apply([rule, casing, chained], to: "JOT RING, Ericson, eric and jot ring.") == "Jotring, Ericson, Eric and Jotring.")
        precondition(Spelling.suggestion(before: "Hello!", after: "Hello.") == nil)
        precondition(Spelling.suggestion(before: "call Eric", after: "call Eric tomorrow") == nil)
        precondition(Spelling.suggestion(before: "Learn see plus plus", after: "Learn C++") == nil)
        precondition(Spelling.apply([rule], to: "a jot. Ring") == "a jot. Ring")
    }
}
