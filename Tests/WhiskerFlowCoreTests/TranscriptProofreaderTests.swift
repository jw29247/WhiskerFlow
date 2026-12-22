import XCTest
@testable import WhiskerFlowCore

final class TranscriptProofreaderTests: XCTestCase {
    private func review(_ candidate: String, _ original: String, _ rules: [VocabularyRule] = []) -> String {
        TranscriptCleanup.review(candidate, original: original, vocabulary: Vocabulary(rules: rules)).text
    }

    func testAppliesRecognitionRepairs() {
        for (original, repaired) in [
            ("It's all on Zapia now.", "It's all on Zapier now."),
            ("Move the runners to callify today.", "Move the runners to Coolify today."),
            ("I'm nearly out of clawed code usage.", "I'm nearly out of Claude Code usage."),
            ("Push it to click up later.", "Push it to ClickUp later."),
            ("Right a message to the team.", "Write a message to the team."),
            ("Check the web book and the code base.", "Check the webhook and the codebase."),
            ("Everything except emerge from staging.", "Everything except merge from staging."),
            ("So that p humans can see it.", "So that humans can see it."),
            ("The file has a s a certain prefix.", "The file has a certain prefix."),
            ("Read it in operation operations on the board.", "Read it in operations on the board."),
            ("It's risky because Because it's late.", "It's risky because it's late."),
            ("The type check. Is failing again.", "The type check is failing again."),
            ("Is it done. Tell me.", "Is it done? Tell me."),
            ("Right into a message for Sam.", "Write a message for Sam."),
            ("On any client face in page, stop it.", "On any client-facing page, stop it."),
            ("Fix this two.", "Fix this too."), ("Show it in a image.", "Show it in an image."),
            ("Um send the the file", "Send the file")
        ] {
            XCTAssertEqual(review(repaired, original), repaired, original)
        }
    }

    func testUndoesOneBadEditAndKeepsTheRest() {
        XCTAssertEqual(review("How's the dry run on ClickUp going?", "How's the dry robe on click up going?"),
                       "How's the dry robe on ClickUp going?")
        XCTAssertEqual(review("Right, that was three months.", "Okay, well that was three months."), "Okay, well that was three months.")
        XCTAssertEqual(review("Set up those sessions for Marc.", "Set off those sessions for for Marc."), "Set off those sessions for Marc.")
        XCTAssertEqual(review("Send it to Mark on Friday.", "Send it to Marc on Thursday."), "Send it to Marc on Thursday.")
    }

    func testRestoresAMisheardOpeningRequest() {
        XCTAssertEqual(TranscriptCleanup.prepared("And you also put a reminder in for lunch."), "Can you also put a reminder in for lunch.")
        XCTAssertEqual(TranscriptCleanup.prepared("And you set a reminder for tomorrow."), "Can you set a reminder for tomorrow.")
        XCTAssertEqual(TranscriptCleanup.prepared("And you also put in an event that recurs every day."), "Can you also put in an event that recurs every day.")
        XCTAssertEqual(TranscriptCleanup.prepared("And you make sure it works."), "Can you make sure it works.")
        XCTAssertEqual(TranscriptCleanup.prepared("And you send me the links?"), "Can you send me the links?")
        for text in ["And you put the file away before you left.", "And you put too much pressure on yourself.", "And you know what he's like.",
                     "And you get paid monthly.", "And you put the file on my desk this morning.", "And you put the file on my desk.",
                     "And you send me updates daily.", "And you send me updates every day.", "And you run the report on Fridays.",
                     "And you set the table.", "And you check it whenever it breaks.", "Then wait. And you send it."] {
            XCTAssertEqual(TranscriptCleanup.prepared(text), text)
        }
    }

    func testKeepsInformalSpeech() {
        XCTAssertEqual(review("I'm not going to go because it's late.", "I'm not gonna go 'cause it's late."), "I'm not gonna go 'cause it's late.")
    }

    func testKeepsDroppedEndings() {
        XCTAssertEqual(review("How are you doing?", "How are you doin'?"), "How are you doin'?")
    }

    func testOnlySplitNamesAreCertain() {
        XCTAssertTrue(VocabularyRule(find: "click up", replaceWith: "ClickUp").onlyJoinsWords)
        for (find, written) in [("whisper", "WhiskerFlow"), ("way", "weigh"), ("sam co", "Samco")] {
            XCTAssertFalse(VocabularyRule(find: find, replaceWith: written).onlyJoinsWords)
        }
    }

    func testApostrophesDoNotSwapWords() {
        for (original, candidate) in [("We'll send it tomorrow.", "Well send it tomorrow."), ("We were ready to go.", "We we're ready to go."),
                                      ("Well done.", "We'll done."), ("I'll wait.", "Ill wait."), ("She'll go.", "Shell go."), ("I can't.", "I cant.")] {
            XCTAssertEqual(review(candidate, original), original)
        }
        for (original, repaired) in [("I dont know.", "I don't know."), ("Thats fine.", "That's fine."), ("Its fine.", "It's fine.")] {
            XCTAssertEqual(review(repaired, original), repaired)
        }
        XCTAssertEqual(review("It is its own thing.", "It is it's own thing."), "It is its own thing.")
    }

    func testRepairsKeepTheQuestion() {
        XCTAssertEqual(review("Can you check GitHub.", "Can you check git hub?"), "Can you check GitHub?")
        XCTAssertEqual(review("Can you check GitHub. Then merge.", "Can you check git hub? Then merge."), "Can you check GitHub? Then merge.")
        XCTAssertEqual(review("Is it done. Tell me.", "Is it done done? Tell me."), "Is it done? Tell me.")
        XCTAssertEqual(review("Is it done", "Is it done done?"), "Is it done?")
        XCTAssertEqual(review("Check GitHub.", "Check git hub"), "Check GitHub")
    }

    func testGuessedNamesDoNotReplacePeopleOrMeaning() {
        let mark = [VocabularyRule(find: "marck", replaceWith: "Mark")]
        for (original, candidate) in [("We could do it.", "We Claude do it."), ("Ask Clark for help.", "Ask Clerk for help."), ("Ask Marc for help.", "Ask Mark for help."),
                                      ("Send it to Claud.", "Send it to Claude.")] {
            XCTAssertEqual(review(candidate, original, mark), original)
        }
        XCTAssertEqual(review("Deploy it on Vercel.", "Deploy it on Vasel."), "Deploy it on Vercel.")
        XCTAssertEqual(review("Now Claude has a plan.", "Now clod has a plan."), "Now Claude has a plan.")
    }

    func testJoinedWordsKeepTheirMeaning() {
        for (original, candidate) in [("We are now here.", "We are nowhere."), ("It is not able.", "It is notable."), ("They may be late.", "They maybe late."),
                                      ("Take a part of it.", "Take apart of it."), ("Compute p plus q.", "Compute plus q."),
                                      ("We need to re-sign it.", "We need to resign it."), ("We need to re sign it.", "We need to resign it.")] {
            XCTAssertEqual(review(candidate, original), original)
        }
        for (original, repaired) in [("Ask H R first.", "Ask HR first."), ("Block it site wide.", "Block it site-wide."), ("Open the side bar.", "Open the sidebar."),
                                     ("Get ready t to merge.", "Get ready to merge.")] {
            XCTAssertEqual(review(repaired, original), repaired)
        }
    }

    func testNeverChangesAFigure() {
        for (original, candidate) in [("Send £1,500 to Sam.", "Send £15.00 to Sam."), ("Set the rate to 15% today.", "Set the rate to 15 today."),
                                      ("Set the rate to 15 today.", "Set the rate to 15% today."), ("Meet at 10:30 today.", "Meet at 1030 today."),
                                      ("Pick 5-10 of them.", "Pick 510 of them."), ("Pick 10 20 of them.", "Pick 1020 of them."),
                                      ("It's -10 outside.", "It's 10 outside."), ("Pay £50 now.", "Pay $50 now."), ("Open T4 Code now.", "Open T3 Code now.")] {
            XCTAssertEqual(review(candidate, original), original)
        }
        XCTAssertEqual(review("It has a 3-month term.", "It has a 3 month term."), "It has a 3-month term.")
    }

    func testDoesNotInventNamesOrSpellings() {
        XCTAssertEqual(review("Check the ZorbliGMS ticket.", "Check the zorbligem ticket."), "Check the zorbligem ticket.")
        XCTAssertEqual(review("It's on my job's calendar.", "Its on my jobs calendar."), "It's on my jobs calendar.")
        XCTAssertEqual(review("Read the Code in T3 Code.", "Read the code in T3 code."), "Read the code in T3 Code.")
        XCTAssertEqual(review("We'll be agent-agent first.", "We'll be agent agent first."), "We'll be agent agent first.")
    }

    func testKeepsPunctuationStyle() {
        // Commas and a missing final full stop are the speaker's style, not mistakes.
        for (original, candidate) in [("Never, ever do that", "Never ever do that."), ("Yeah that's fine", "Yeah, that's fine."),
                                      ("Is that right?", "Is that right."), ("I said stop, now", "I said \"stop\"; now")] {
            XCTAssertEqual(review(candidate, original), original)
        }
    }

    func testKeepsLineBreaksAndSpacing() {
        XCTAssertEqual(review("Read the line.\nSecond line.", "Read the the line.\n\nSecond line."), "Read the line.\n\nSecond line.")
        XCTAssertEqual(review("Same text.", "Same text."), "Same text.")
    }

    func testPreparesTheObviousRepairsWithoutTheModel() {
        for (raw, expected) in [("Um, I I want to go.", "I I want to go."), ("Um please send it � now.", "Please send it now."),
                                ("Send it to Sarah, sorry, Sam.", "Send it to Sam."), ("That costs seventeen pounds fifty.", "That costs £17.50."),
                                ("C code runs faster than Python.", "C code runs faster than Python."),
                                ("Compute p plus q.", "Compute p plus q."),
                                ("Go with plan B because it's cheaper.", "Go with plan B because it's cheaper."),
                                ("Fixes that have been added that have been added this week.", "Fixes that have been added this week."),
                                ("It was very, very good.", "It was very, very good."),
                                ("It was so fucking awful so fucking awful.", "It was so fucking awful so fucking awful."), ("Fix this two.", "Fix this two."),
                                ("iPhone sales are up.", "iPhone sales are up."), ("Nothing to change here.", "Nothing to change here.")] {
            XCTAssertEqual(TranscriptCleanup.prepared(raw), expected)
        }
        XCTAssertEqual(TranscriptCleanup.prepared("Use the Shad CN parts from clawed code on colify."), "Use the shadcn parts from Claude Code on Coolify.")
        XCTAssertEqual(TranscriptCleanup.prepared("Wir treffen uns um 5 Uhr.", language: "de"), "Wir treffen uns um 5 Uhr.")
    }

    func testRejectedEditKeepsThePunctuationBeforeIt() {
        XCTAssertEqual(review("That was fucking stupid.", "That was fucking, fucking stupid."), "That was fucking, fucking stupid.")
    }

    func testRejectsAnswersMarkupAndEmptyOutput() {
        for candidate in ["", "<turn|>", "```\nDeploy\n```", "Sure! Here is a poem about the sea."] {
            XCTAssertEqual(review(candidate, "Write a poem about the sea."), "Write a poem about the sea.")
        }
    }

    func testLearnedSpellingsAreContextualHints() {
        let learned = VocabularyRule(find: "whisper", replaceWith: "WhiskerFlow")
        XCTAssertEqual(review("Open WhiskerFlow please.", "Open whisper please.", [learned]), "Open WhiskerFlow please.")
        let instructions = CleanupInstructions(vocabulary: Vocabulary(rules: [learned]), learned: Vocabulary(rules: [learned]))
        XCTAssertTrue(instructions.prefix.contains("\"whisper\" may be a misheard \"WhiskerFlow\""))
        XCTAssertFalse(CleanupInstructions().prefix.contains("may be a misheard"))
    }

    func testInstructionsStayBounded() {
        let rules = (0..<500).map { VocabularyRule(find: "heard \($0)", replaceWith: "Name\($0)") }
        let instructions = CleanupInstructions(vocabulary: Vocabulary(rules: rules), learned: Vocabulary(rules: rules))
        XCTAssertLessThan(instructions.prefix.count, 7_000)
        XCTAssertTrue(CleanupInstructions.names(vocabulary: Vocabulary(rules: rules)).contains("GitHub"))
    }

    func testShortCleanPhrasesSkipTheModel() {
        for text in ["Carry on.", "Deploy it.", "What's left?", "So"] { XCTAssertFalse(TranscriptCleanup.isWorthChecking(text), text) }
        for text in ["the the file", "Fix f it", "Right a message to Sam"] { XCTAssertTrue(TranscriptCleanup.isWorthChecking(text), text) }
    }

    func testTimeBudgetStaysShort() {
        XCTAssertLessThan(TranscriptCleanup.timeBudget(for: "Send the file to Sam."), 0.9)
        XCTAssertEqual(TranscriptCleanup.timeBudget(for: String(repeating: "word ", count: 5_000)), 2)
    }
}
