// Names the language of texts with the recognizer built into macOS. It works
// offline and needs no download.
//
// stdin:  {"ja": {"messageKey": "text"}}
// stdout: {"ja": {"messageKey": {"language": "ja", "confidence": 0.99}}}
import Foundation
import NaturalLanguage

let input = FileHandle.standardInput.readDataToEndOfFile()
let texts = try JSONDecoder().decode([String: [String: String]].self, from: input)

struct Guess: Encodable {
  let language: String
  let confidence: Double
}

let guesses = texts.mapValues { messages in
  messages.compactMapValues { text -> Guess? in
    let recognizer = NLLanguageRecognizer()
    recognizer.languageConstraints = [
      .english, .simplifiedChinese, .traditionalChinese, .japanese, .german,
      .french, .spanish, .portuguese, .russian, .arabic, .hindi,
    ]
    recognizer.processString(text)
    return recognizer.languageHypotheses(withMaximum: 1).first.map {
      Guess(language: $0.key.rawValue, confidence: $0.value)
    }
  }
}
FileHandle.standardOutput.write(try JSONEncoder().encode(guesses))
