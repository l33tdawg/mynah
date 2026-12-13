import XCTest
@testable import SageVoiceCore

final class HeardSpeechTests: XCTestCase {

    /// The one that actually happened.
    ///
    /// Nobody spoke. Whisper returned ありがとうございました, the model replied
    /// どういたしまして, and an English voice spent ten seconds on it.
    func testHesitationsJoinWithoutExecutingPartialCommands() {
        var voice = SpokenFragments()
        XCTAssertNil(voice.accept("Um, can, can you add…"))
        XCTAssertNil(voice.accept("Milk to my…"))
        XCTAssertEqual(voice.accept("shopping list."), "can you add Milk to my shopping list.")
        XCTAssertEqual(voice.accept("T-t-tell me about Malaysia."), "tell me about Malaysia.")
        XCTAssertEqual(voice.accept("Meet Tuesday, no, Thursday at 3."), "Meet Thursday at 3.")
        XCTAssertNil(voice.accept("Remind me to"))
        XCTAssertEqual(voice.accept("Never mind."), "Never mind.")
        XCTAssertNil(voice.accept("Remind me to…"))
        let reminder = voice.accept("remove milk from my shopping list.") ?? ""
        XCTAssertEqual(reminder, "Remind me to remove milk from my shopping list.")
        XCTAssertNil(PersonaVoice.shoppingEdit(reminder, history: []))
        XCTAssertNil(voice.accept("Tell me about"))
        XCTAssertEqual(voice.accept("Paris.", now: Date().addingTimeInterval(15)), "Paris.")
        for phrase in ["2", "42.", "3:30"] {
            XCTAssertFalse(HeardSpeech.isNothing(phrase, milliseconds: 500))
            XCTAssertTrue(HeardSpeech.isNothing(phrase, milliseconds: 500, cameFromSilence: true))
        }
    }

    func testWhispersJapaneseHallucinationIsNotSpeech() {
        XCTAssertTrue(HeardSpeech.isNothing("ありがとうございました", milliseconds: 600))
        XCTAssertTrue(HeardSpeech.isNothing("ご視聴ありがとうございました", milliseconds: 900))
    }

    func testTheOtherStockPhrasesAreNotSpeech() {
        for phrase in ["Thanks for watching!", "[BLANK_AUDIO]",
                       "Subtitles by the Amara.org community"] {
            XCTAssertTrue(
                HeardSpeech.isNothing(phrase, milliseconds: 700),
                "\(phrase) should be treated as silence"
            )
        }
    }

    func testPunctuationOnlyIsNotSpeech() {
        for noise in ["", "   ", ".", "。", "...", "♪", "♪♪♪"] {
            XCTAssertTrue(HeardSpeech.isNothing(noise, milliseconds: 500), "\(noise)")
        }
    }

    /// The filter must not eat real speech, which is the whole risk of having it.
    func testRealSpeechSurvives() {
        for said in [
            "Can you check your SAGE backlog?",
            "What about the Eurorack shopping list?",
            "Hey bro, are you there?",
            "yes",
            "no",
            "It's not one module, it's a EuroRack module."
        ] {
            XCTAssertFalse(
                HeardSpeech.isNothing(said, milliseconds: 1800),
                "\(said) was discarded as noise"
            )
        }
    }

    /// Saying thanks must reach it.
    ///
    /// This filter used to swallow "thank you" as an artefact, and the call went
    /// silent when the owner thanked it. Whisper does invent that phrase over
    /// silence — but it is also among the most ordinary things anyone says to an
    /// assistant, and no length check separates the two.
    ///
    /// The costs are not symmetric, which is what decides it. Filtering real
    /// speech means ignoring the owner, who cannot tell why. Not filtering a
    /// hallucination means answering a quiet room, which is merely odd.
    func testSayingThanksIsHeard() {
        for thanks in ["Thanks.", "Thank you.", "thanks bro", "Thanks, that's great.",
                       "Cheers.", "yes", "no", "you"] {
            XCTAssertFalse(
                HeardSpeech.isNothing(thanks, milliseconds: 700),
                "\(thanks) was discarded; the owner would be ignored with no way to know why"
            )
        }
    }
}
