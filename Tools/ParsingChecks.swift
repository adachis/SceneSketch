import Foundation
import CoreGraphics

enum ParsingChecks {
    static func run() throws {
        let labels = ["ON THE TV SCREEN:", "ON THE TV SCREEN", "ON THE MONITOR", "INSERT:", "CLOSE ON MARA",
                      "MARA'S POV", "POV OF MARA", "THROUGH THE BINOCULARS", "MONTAGE:", "BACK TO SCENE"]
        for label in labels {
            let draft = ScreenplayImporter.parseText("INT. ROOM - NIGHT\n\nMara sits.\n\n\(label)\n\nA presenter stands beside a map.\n\nMara turns away.", title: "Labels")
            precondition(draft.frames.count == 3, "Split shot label: \(label)")
            precondition(draft.frames[1].sourceText.contains(label) && draft.frames[1].sourceText.contains("presenter"))
            precondition(!draft.entities.contains { $0.kind == .character && $0.name.normalizedName == label.normalizedName })
        }
        let lowerCaseAction = ScreenplayImporter.parseText("INT. ROOM - NIGHT\n\nShe points to:\n\nA locked door.", title: "Action")
        precondition(lowerCaseAction.frames.first?.sourceText == "She points to:")
        let upperCaseAction = ScreenplayImporter.parseText("INT. ROOM - NIGHT\n\nSHE POINTS TO:\n\nA locked door.", title: "Action")
        precondition(upperCaseAction.frames.count == 1 && upperCaseAction.frames[0].sourceText.contains("SHE POINTS TO:"))
        let cut = ScreenplayImporter.parseText("INT. ROOM - DAY\n\nMara waits.\n\nCUT TO:\n\nEXT. ROAD - NIGHT\n\nA car stops.", title: "Cut")
        precondition(cut.scenes.count == 2 && cut.frames.count == 2)
        precondition(cut.frames.allSatisfy { !$0.sourceText.contains("CUT TO:") })
        for transition in ["FADE TO:", "SMASH TO:", "FLASH TO:", "FADE TO BLACK.", "DISSOLVES TO:", "WIPE TO:", "> CUT TO:"] {
            let draft = ScreenplayImporter.parseText("INT. ROOM - DAY\n\nMara waits.\n\n\(transition)\n\nA car stops.", title: "Transition")
            precondition(draft.frames.count == 2 && !draft.frames.contains { $0.sourceText.contains(transition) })
        }
        let forced = ScreenplayImporter.parseText("INT. ROOM - DAY\n\n!MARA SHUTS THE DOOR\n\n@MARA\nWait.", title: "Forced elements")
        precondition(forced.frames.count == 1 && forced.frames[0].sourceText.contains("MARA SHUTS THE DOOR"))
        precondition(forced.frames[0].sourceText.contains("Mara: Wait."))
        let spokenTransition = ScreenplayImporter.parseText("INT. ROOM - DAY\n\nMara waits.\n\nMARA\nCUT TO:\nA car, please.", title: "Spoken words")
        precondition(spokenTransition.frames.count == 1 && spokenTransition.frames[0].sourceText.contains("Mara: CUT TO: A car, please."))
        let introduction = ScreenplayImporter.parseText("INT. ROOM - DAY\n\nA HOTEL RECEPTIONIST (20s) waits by the phone.\n\nRECEPTIONIST\nWe have one room left.", title: "Introduction")
        precondition(introduction.entities.filter { $0.kind == .character }.map(\.name) == ["Receptionist"])

        func p(_ kind: String, _ text: String, page: Bool = false) -> ScriptParagraph { .init(kind: kind, text: text, startsPage: page) }
        let continued = ScreenplayImporter.parse([p("Scene Heading", "INT. ROOM - DAY"), p("Action", "Mara opens the"), p("Action", "heavy door.", page: true)], title: "Continuation")
        precondition(continued.frames.count == 1 && continued.frames[0].sourceText == "Mara opens the heavy door.")
        let complete = ScreenplayImporter.parse([p("Scene Heading", "INT. ROOM - DAY"), p("Action", "Mara waits."), p("Action", "A car stops.", page: true)], title: "New paragraph")
        precondition(complete.frames.count == 2)
        let ambiguousPage = ScreenplayImporter.parse([p("Action", "MARA WAITS"), p("Action", "A car stops.", page: true)], title: "Ambiguous page break")
        precondition(ambiguousPage.frames.count == 2)
        let samePage = ScreenplayImporter.parse([p("Action", "Mara opens the"), p("Action", "heavy door.")], title: "Uncertain")
        precondition(samePage.frames.count == 2)
        let boundary = ScreenplayImporter.parse([p("Action", "Mara opens the"), p("Transition", "CUT TO:"), p("Action", "heavy door.", page: true)], title: "Transition")
        precondition(boundary.frames.count == 2)
        let sceneBoundary = ScreenplayImporter.parse([p("Scene Heading", "INT. ROOM - DAY"), p("Action", "ON THE TV SCREEN:"), p("Scene Heading", "EXT. ROAD - DAY"), p("Action", "A car stops.")], title: "Boundary")
        precondition(sceneBoundary.frames.count == 2 && sceneBoundary.frames[0].sceneID != sceneBoundary.frames[1].sceneID)
        let dialogueOnly = ScreenplayImporter.parse([p("Scene Heading", "INT. ROOM - DAY"), p("Character", "MARA"), p("Dialogue", "Wait."), p("Scene Heading", "EXT. ROAD - DAY"), p("Action", "A car stops.")], title: "Dialogue")
        precondition(dialogueOnly.frames[0].sceneID == dialogueOnly.scenes[0].id)
        precondition(dialogueOnly.frames[0].sourceText.contains("Mara: Wait."))

        var inDialogue = false
        let lines: [ScreenplayImporter.PositionedScriptLine] = [
            .init(text: "12A.", bounds: CGRect(x: 501, y: 790, width: 35, height: 12)),
            .init(text: "INT. ROOM - NIGHT", bounds: CGRect(x: 108, y: 750, width: 220, height: 12)),
            .init(text: "ON THE TV SCREEN", bounds: CGRect(x: 108, y: 726, width: 180, height: 12)),
            .init(text: "A presenter stands beside a map.", bounds: CGRect(x: 108, y: 702, width: 310, height: 12)),
            .init(text: "(CONTINUED)", bounds: CGRect(x: 501, y: 40, width: 60, height: 12))]
        let positioned = ScreenplayImporter.positionedParagraphs(lines, inDialogue: &inDialogue, leftMargin: 108)
        let pdfDraft = ScreenplayImporter.parse(positioned, title: "PDF")
        precondition(pdfDraft.scenes[0].title == "INT. ROOM - NIGHT")
        precondition(pdfDraft.frames.count == 1 && pdfDraft.frames[0].sourceText.contains("presenter"))
        inDialogue = true
        let dialoguePage: [ScreenplayImporter.PositionedScriptLine] = [
            .init(text: "MARA (CONT'D)", bounds: CGRect(x: 252, y: 750, width: 120, height: 12)),
            .init(text: "It is time.", bounds: CGRect(x: 180, y: 726, width: 150, height: 12))]
        let dialogue = ScreenplayImporter.positionedParagraphs(dialoguePage, inDialogue: &inDialogue, leftMargin: 108)
        precondition(dialogue.map(\.kind) == ["Character", "Dialogue"])
        inDialogue = false
        let spokenLines: [ScreenplayImporter.PositionedScriptLine] = [
            .init(text: "MARA", bounds: CGRect(x: 252, y: 750, width: 80, height: 12)),
            .init(text: "CUT TO:", bounds: CGRect(x: 180, y: 726, width: 100, height: 12))]
        let spokenParagraphs = ScreenplayImporter.positionedParagraphs(spokenLines, inDialogue: &inDialogue, leftMargin: 108)
        precondition(spokenParagraphs.map(\.kind) == ["Character", "Dialogue"])
        precondition(ScreenplayStructure.grouped(spokenParagraphs).last?.text == "CUT TO:")

        let fdx = """
        <?xml version="1.0" encoding="UTF-8"?>
        <FinalDraft><Content>
        <Paragraph Type="Scene Heading"><Text>INT. ROOM - NIGHT</Text></Paragraph>
        <Paragraph Type="Shot"><Text>ON THE </Text><Text>TV SCREEN:</Text></Paragraph>
        <Paragraph Type="Action"><Text>A presenter stands beside a map.</Text></Paragraph>
        <Paragraph Type="Character"><Text>ANNOUNCER</Text></Paragraph>
        <Paragraph Type="Dialogue"><Text>A storm is coming.</Text></Paragraph>
        </Content></FinalDraft>
        """
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".fdx")
        defer { try? FileManager.default.removeItem(at: url) }
        try fdx.write(to: url, atomically: true, encoding: .utf8)
        let fdxDraft = try ScreenplayImporter.read(url) { _ in }
        precondition(fdxDraft.frames.count == 1 && fdxDraft.frames[0].sourceText.contains("ON THE TV SCREEN:"))
        precondition(fdxDraft.frames[0].sourceText.contains("Announcer: A storm is coming."))

        // Bible extraction checks (character intros, ages, no leaks, first-action locations).
        let bibleScript = """
        INT. SMALL KITCHEN - DAY

        A cramped wooden kitchen with a cast-iron stove and curtained window.

        SARAH (8), freckled, missing a front tooth, peers out at the yard.

        WALTER (70s), gray beard, leans on his cane.

        SARAH
        Someone is at the gate.

        She drops a teacup on the floor near the door.

        EXT. BATTLEFIELD - NIGHT

        Across a muddy battlefield, the powerfully built CORIN rallies his fellow CIMMERIANS, until he spots ISLENE, a wild-maned Cimmerian beauty, many months pregnant, now clutching her stomach.

        At the center of the pit URAN, an elder Cimmerian warrior speaks.

        EXT. PORCH - DAY

        THOMAS HOVINGTON, a wiry, youngish man in 1920’S-PERIOD CLOTHES, stands with his family.  NATHAN WINER, SR., 30 and ropy from hard work, shouts up at the house.

        WILLIAM TELL OLIVER (late 60’s) hikes through the thick brush, picking his way across.

        GODFREY BASELY (50, dressed in a pin-stripe double-breasted suit, clean-shaven) steps up to a microphone.
        """
        let bibleDraft = ScreenplayImporter.parseText(bibleScript, title: "Bible")
        let charsByName = Dictionary(uniqueKeysWithValues: bibleDraft.entities.filter { $0.kind == .character }.map { ($0.name.normalizedName, $0.description) })
        precondition(charsByName["sarah"]?.contains("8-year-old") == true, "Sarah age: \(charsByName["sarah"] ?? "")")
        precondition(charsByName["sarah"]?.contains("freckled") == true && charsByName["sarah"]?.contains("missing a front tooth") == true)
        precondition(charsByName["sarah"]?.contains(")") == false && charsByName["sarah"]?.contains("peers") == false)
        precondition(charsByName["walter"]?.contains("in his 70s") == true, "Walter age: \(charsByName["walter"] ?? "")")
        precondition(charsByName["corin"]?.contains("powerfully built") == true, "Corin: \(charsByName["corin"] ?? "")")
        precondition(charsByName["islene"]?.contains("wild-maned") == true && charsByName["islene"]?.contains("pregnant") == true)
        precondition(charsByName["uran"]?.contains("elder") == true, "Uran: \(charsByName["uran"] ?? "")")
        precondition(charsByName["thomas hovington"]?.contains("wiry") == true, "Hovington: \(charsByName["thomas hovington"] ?? "")")
        precondition(charsByName["nathan winer sr"]?.contains("30-year-old") == true && charsByName["nathan winer sr"]?.contains("ropy") == true)
        precondition(charsByName["sr"] == nil, "Must not create standalone Sr character")
        precondition(charsByName["william tell oliver"]?.contains("in his late 60s") == true, "Oliver: \(charsByName["william tell oliver"] ?? "")")
        precondition(charsByName["godfrey basely"]?.contains("50-year-old") == true && charsByName["godfrey basely"]?.contains(")") == false && charsByName["godfrey basely"]?.contains("steps") == false)

        let recoveredScene = StoryScene(title: "EXT. ROAD - DAY")
        let traitActions = [
            "A crowd gathers around young CIMMERIAN BOYS, ages 12-15.",
            "Flames reflect in the blue eyes of Conan. The Slave Trader watches.",
            "A guard beats a chained ONE-EYED PRISONER.",
            "The Acheronian Commander moves to the altar.",
            "He grabs her arm. The Commander grabs her other arm, baring his shark-like teeth.",
            "The front door opens and out runs Pearl. Slatternly to begin with, she’s gotten fleshier with age.",
            "One of the stronger looking women, an ELDER MONK, steps forward.",
            "He closes in on the YOUNGEST FEMALE MONK, a true innocent with terrified eyes."
        ]
        let traitFrames = traitActions.map { action in
            var frame = StoryboardFrame(description: action, sceneID: recoveredScene.id)
            frame.sourceText = action
            return frame
        }
        var recovered = ["Cimmerian Boy", "Conan", "Slave Trader", "One-Eyed Prisoner", "Acheronian Commander",
                         "Pearl", "Elder Monk", "Female Monk", "Female Voice"]
            .map { StoryEntity(kind: .character, name: $0) }
        ScreenplayBible.populateBible(entities: &recovered, scenes: [recoveredScene], frames: traitFrames)
        let recoveredTraits = recovered.map(\.description)
        precondition(recoveredTraits == ["ages 12-15", "blue eyes", "", "one-eyed", "shark-like teeth",
                                        "fleshier with age", "stronger-looking", "youngest", ""],
                     "Incorrect name-bound traits: \(recoveredTraits)")

        let kitchenLoc = bibleDraft.entities.first { $0.kind == .location && $0.name.normalizedName == "small kitchen" }
        precondition(kitchenLoc?.description.contains("cast-iron stove") == true && kitchenLoc?.description.contains("teacup") == false)

        // Shot enrichment policy checks (no model needed).
        let parsedHeading = ShotEnrichmentPolicy.parseSceneHeading("EXT. BRIDGE TO NOWHERE - NIGHT")
        precondition(parsedHeading.intExt == "EXT" && parsedHeading.place == "BRIDGE TO NOWHERE" && parsedHeading.timeOfDay == "NIGHT")
        let validJSON = #"""
        ```json
        {"in_frame":["Sarah"],"visual_description":"Sarah, an 8-year-old middle-aged girl with blonde hair and blue eyes wearing glasses and light skin, waits beside the wooden door.","inferred":["dim hallway"]}
        ```
        """#
        let decoded = ShotEnrichmentPolicy.parseJSONObject(from: validJSON)
        precondition(decoded?.inFrame == ["Sarah"])
        precondition(ShotEnrichmentPolicy.parseJSONObject(from: "not json") == nil)
        let scrubbed = ShotEnrichmentPolicy.scrubShotDescription(decoded!.visualDescription)
        for leak in ["8-year-old", "middle-aged", "blonde", "blue eyes", "glasses", "light skin"] {
            precondition(!scrubbed.lowercased().contains(leak), "Trait leak remained: \(leak) in \(scrubbed)")
        }
        let adjusted = ShotEnrichmentPolicy.scrubShotDescription("Nathan Winer, a tall and strapping teen, adjusts their glasses.")
        precondition(adjusted == "Nathan Winer raises a hand.", "Unclean trait removal: \(adjusted)")
        let withoutDirection = ShotEnrichmentPolicy.scrubShotDescription(
            "Wide shot of Pearl stepping out. Pan left. The camera pans left. She moves toward the camera and holds a frying pan."
        )
        precondition(withoutDirection == "Pearl stepping out. She moves ahead and holds a frying pan.", withoutDirection)
        let closeUp = ShotEnrichmentPolicy.scrubShotDescription("Close-up: A doctor opens the door. Low angle on a bed.")
        precondition(closeUp.hasPrefix("A doctor opens the door.") && closeUp.hasSuffix("a bed."), closeUp)
        precondition(ShotEnrichmentPolicy.scrubShotDescription("She turns away from the camera.") == "She turns away.")
        let hospital = ShotEnrichmentPolicy.scrubShotDescription(
            "The doctor sits beside her in a close two-shot composition, pausing. He turns, creating a tight two-shot composition of them both."
        )
        precondition(hospital == "The doctor sits beside her, pausing. He turns.", hospital)
        precondition(ShotEnrichmentPolicy.scrubShotDescription("Wild-maned Islene clutches her stomach.") == "Islene clutches her stomach.")
        let longText = (1...75).map { "word\($0)" }.joined(separator: " ")
        precondition(ShotEnrichmentPolicy.enforceWordLimit(longText, maxWords: 60).split(whereSeparator: \.isWhitespace).count <= 60)
        let sarahID = bibleDraft.entities.first { $0.kind == .character && $0.name.normalizedName == "sarah" }!.id
        let relinked = ShotEnrichmentPolicy.relinkEntities(in: "Sarah waits by the door.", inFrame: ["Sarah"], entities: bibleDraft.entities)
        precondition(relinked.text == EntityTokens.token(sarahID) + " waits by the door.")
        precondition(relinked.inFrameTokens == [EntityTokens.token(sarahID)])

        print("PASS: shot labels, transitions, Fountain forcing, PDF continuation, dialogue margins, scene boundaries, bible extraction, enrichment policy, and FDX Shot paragraphs")
    }
}
