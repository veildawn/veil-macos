import Foundation
import VeilEngine

/// TypeSafe System One. Only a locally defined choice may reach the executing agent.
package enum Jev {
    package struct Answer: Sendable {
        package let action: ThreadDecision.Action
        package let confidence: Double
        package init(action: ThreadDecision.Action, confidence: Double) {
            self.action = action
            self.confidence = confidence
        }
    }

    private struct Request: Encodable {
        let model = "jev-latest"
        let state: ThreadDecision
        let questions: [String: Question]

        struct Question: Encodable {
            let type = "choice"
            let instructions = """
            Recommend the next orchestration step from the local task features and child status.
            The latest features take precedence over previousFeatures, which may refer to an older goal.
            Respect analysisOnly and solo constraints. A short task alone does not require clarification.
            Prefer primary when context is insufficient or signals conflict.
            """
            let criteria: [String: String]
        }
    }

    private struct Response: Decodable {
        struct Choice: Decodable {
            let type: String
            let choice: String
            let confidence: Double
            let probabilities: [String: Double]
        }
        let answers: [String: Choice]
    }

    package static func decide(_ context: ThreadDecision, key: String) async throws -> Answer {
        try await decide(context, key: key, fetch: UsageHTTP.live)
    }

    package static func decide(_ context: ThreadDecision, key: String, fetch: UsageHTTPFetch) async throws -> Answer {
        var request = URLRequest(url: URL(string: "https://api.typesafe.ai/v1/systemone")!, timeoutInterval: 3)
        request.httpMethod = "POST"
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let options = Dictionary(uniqueKeysWithValues: context.actions.map { ($0.rawValue, $0.instruction) })
        request.httpBody = try JSONEncoder().encode(Request(state: context, questions: ["next": .init(criteria: options)]))
        let (status, data) = try await fetch(request)
        guard status == 200, data.count <= 65_536 else { throw URLError(.badServerResponse) }
        let result = try JSONDecoder().decode(Response.self, from: data)
        guard let answer = result.answers["next"], answer.type == "choice",
              let action = ThreadDecision.Action(rawValue: answer.choice), options[answer.choice] != nil,
              (0...1).contains(answer.confidence), Set(answer.probabilities.keys) == Set(options.keys),
              answer.probabilities.values.allSatisfy({ (0...1).contains($0) }),
              abs(answer.probabilities.values.reduce(0, +) - 1) < 0.01,
              answer.probabilities[answer.choice] == answer.probabilities.values.max()
        else { throw URLError(.cannotParseResponse) }
        return Answer(action: action, confidence: answer.confidence)
    }
}
