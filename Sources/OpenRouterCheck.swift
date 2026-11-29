// OpenRouter from the command line: one real request, end to end, with the key from OPENROUTER_API_KEY.
// The app itself keeps an OpenRouter key in the Keychain (Settings, Assistant, Other, OpenRouter) and talks to
// it through the OpenAI compatible client in OtherBrains.swift. This check is for trying a key or a model
// without touching the app's settings. The key is never printed, logged or saved.
//
//   OPENROUTER_API_KEY=sk-or-... build/Mercury.app/Contents/MacOS/Mercury --openrouter [model] [question]

import Foundation

enum OpenRouterCheck {
    static let endpoint = URL(string: "https://openrouter.ai/api/v1/chat/completions")!
    static let defaultModel = "anthropic/claude-opus-5.5"

    /// What went wrong, in plain words, from OpenRouter's status code and error message.
    static func explain(status: Int, message: String) -> String {
        let why = message.isEmpty ? "" : " (\(message))"
        switch status {
        case 400: return "OpenRouter refused the request: check the model slug at https://openrouter.ai/models\(why)."
        case 401: return "The key wasn't accepted. Make a new one at https://openrouter.ai/keys\(why)."
        case 402: return "Out of credits. Add some at https://openrouter.ai/settings/credits\(why)."
        case 403: return "The request was blocked by moderation\(why)."
        case 404: return "No such model. Check the slug at https://openrouter.ai/models\(why)."
        case 408: return "OpenRouter timed out. Try again\(why)."
        case 429: return "Too many requests. Wait a moment and try again\(why)."
        case 502, 503: return "The model's provider is down or busy. Try again, or another model\(why)."
        default: return "OpenRouter answered \(status)\(why)."
        }
    }

    /// Sends one question and returns the answer, or throws with a plain reason.
    static func ask(_ question: String, model: String, key: String) async throws -> (answer: String, model: String) {
        var req = URLRequest(url: endpoint, timeoutInterval: 90)
        req.httpMethod = "POST"
        req.setValue("Bearer \(key)", forHTTPHeaderField: "authorization")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue("https://harryngu.github.io/mercury", forHTTPHeaderField: "HTTP-Referer")  // optional app attribution
        req.setValue("Mercury", forHTTPHeaderField: "X-Title")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model,
            "messages": [["role": "user", "content": question]],
        ])
        let data: Data, response: URLResponse
        do { (data, response) = try await URLSession.shared.data(for: req) }
        catch { throw LiveListener.Failure("Couldn't reach OpenRouter: \(error.localizedDescription)") }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        // OpenRouter reports errors as {"error": {"code", "message"}}, sometimes with a 200 status.
        if let err = json?["error"] as? [String: Any] {
            let code = (err["code"] as? Int) ?? status
            throw LiveListener.Failure(explain(status: code, message: err["message"] as? String ?? ""))
        }
        guard status == 200 else { throw LiveListener.Failure(explain(status: status, message: "")) }
        guard let choice = (json?["choices"] as? [[String: Any]])?.first,
              let text = (choice["message"] as? [String: Any])?["content"] as? String, !text.isEmpty else {
            throw LiveListener.Failure("OpenRouter answered, but with no text.")
        }
        return (text, json?["model"] as? String ?? model)
    }

    /// The --openrouter hook: prints the answer and exits 0, or prints why not and exits 1.
    static func run(_ args: [String]) -> Never {
        let key = (ProcessInfo.processInfo.environment["OPENROUTER_API_KEY"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            print("OPENROUTER_API_KEY isn't set. Make a key at https://openrouter.ai/keys, then run:")
            print("  export OPENROUTER_API_KEY=sk-or-...")
            exit(1)
        }
        let rest = Array(args.drop { $0 != "--openrouter" }.dropFirst()).filter { !$0.hasPrefix("-") }
        let model = rest.first ?? defaultModel
        let question = rest.count > 1 ? rest.dropFirst().joined(separator: " ") : "Say hello in one short sentence."
        let done = DispatchSemaphore(value: 0)
        var code: Int32 = 0
        Task {
            do {
                let (answer, used) = try await ask(question, model: model, key: key)
                print("openrouter: \(used) answered:\n\(answer)")
            } catch {
                print("openrouter: \(error.localizedDescription)")
                code = 1
            }
            done.signal()
        }
        done.wait()
        exit(code)
    }
}
