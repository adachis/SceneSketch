import Foundation

enum StagingChecks {
    struct PositiveCase {
        let name: String
        let input: String
        let sourceText: String
        let subject: String
        let expectedPlace: String
        let expectedPronoun: String
        let expectedFragments: [String]
    }

    struct NegativeCase {
        let name: String
        let input: String
        let sourceText: String
        let expectedExact: String?
    }

    static let positives: [PositiveCase] = [
        .init(
            name: "Mildred exact with sourceText",
            input: "Mildred (11, red-cheeked, bespectacled), inside her bedroom, leaning out the window with a pair of binoculars",
            sourceText: "MILDRED (11, red-cheeked, bespectacled) at the window, looks through binoculars, into the backyard:",
            subject: "Mildred (11, red-cheeked, bespectacled)",
            expectedPlace: "from inside her bedroom",
            expectedPronoun: "she",
            expectedFragments: ["her hands hold binoculars against her eyes", "leans across the open sill", "into the back yard"]
        ),
        .init(
            name: "Mildred exact without sourceText",
            input: "Mildred (11, red-cheeked, bespectacled), inside her bedroom, leaning out the window with a pair of binoculars",
            sourceText: "",
            subject: "Mildred (11, red-cheeked, bespectacled)",
            expectedPlace: "from inside her bedroom",
            expectedPronoun: "she",
            expectedFragments: ["her hands hold binoculars against her eyes", "looking out through the window"]
        ),
        .init(
            name: "Tom kitchen window",
            input: "Tom stands at the kitchen window, looking out at the street",
            sourceText: "",
            subject: "Tom",
            expectedPlace: "from inside the kitchen",
            expectedPronoun: "he",
            expectedFragments: ["he stands at the kitchen window", "looking out at the street"]
        ),
        .init(
            name: "Sam cabin door",
            input: "Sam, inside the cabin, peers out the door at the storm",
            sourceText: "",
            subject: "Sam",
            expectedPlace: "from inside the cabin",
            expectedPronoun: "they",
            expectedFragments: ["they face outward at the door", "peering out at the storm"]
        ),
        .init(
            name: "Ava watches rain from bedroom window",
            input: "Ava watches the rain from her bedroom window",
            sourceText: "",
            subject: "Ava",
            expectedPlace: "from inside her bedroom",
            expectedPronoun: "she",
            expectedFragments: ["watching the rain outside"]
        ),
        .init(
            name: "Explicit he with telescope",
            input: "Marco, inside his study, gazes out the window with a brass telescope at the harbor",
            sourceText: "",
            subject: "Marco",
            expectedPlace: "from inside his study",
            expectedPronoun: "he",
            expectedFragments: ["his hands hold a brass telescope to his eye", "gazing out at the harbor"]
        ),
        .init(
            name: "Explicit they with camera and hatch",
            input: "Jordan, inside their attic, spies through the hatch with a camera at the convoy",
            sourceText: "",
            subject: "Jordan",
            expectedPlace: "from inside their attic",
            expectedPronoun: "they",
            expectedFragments: ["their hands hold a camera to their eye", "spying out at the convoy"]
        ),
        .init(
            name: "Plural subjects at watchtower slit",
            input: "Two guards, inside the watchtower, peer out the narrow slit with binoculars at the ridge",
            sourceText: "",
            subject: "Two guards",
            expectedPlace: "from inside the watchtower",
            expectedPronoun: "they",
            expectedFragments: ["their hands hold binoculars against their eyes", "peering out at the ridge"]
        ),
        .init(
            name: "Porthole inside submarine",
            input: "The captain, inside the submarine, stares through the porthole at the dark reef",
            sourceText: "",
            subject: "The captain",
            expectedPlace: "from inside the submarine",
            expectedPronoun: "they",
            expectedFragments: ["staring out at the dark reef"]
        ),
        .init(
            name: "Implied ship porthole",
            input: "Leo leans out of the ship's porthole, staring across the waves",
            sourceText: "",
            subject: "Leo",
            expectedPlace: "from inside the ship",
            expectedPronoun: "he",
            expectedFragments: ["leans out the open porthole", "staring out across the waves"]
        ),
        .init(
            name: "Doorway with implied cabin",
            input: "Elena peers out of the cabin doorway into the snow",
            sourceText: "",
            subject: "Elena",
            expectedPlace: "from inside the cabin",
            expectedPronoun: "she",
            expectedFragments: ["peering out into the snow"]
        ),
        .init(
            name: "Subject traits preserved once",
            input: "The old keeper, weathered and gray-bearded, stands at the lighthouse window, gazing out over the cliffs",
            sourceText: "",
            subject: "The old keeper, weathered and gray-bearded",
            expectedPlace: "from inside the lighthouse",
            expectedPronoun: "he",
            expectedFragments: ["gazing out over the cliffs"]
        ),
        .init(
            name: "Extra trailing clause preserved",
            input: "Tom stands at the kitchen window, looking out at the street, holding a steaming mug",
            sourceText: "",
            subject: "Tom",
            expectedPlace: "from inside the kitchen",
            expectedPronoun: "he",
            expectedFragments: ["looking out at the street", "Holding a steaming mug"]
        ),
        .init(
            name: "Extra clothing clause preserved",
            input: "Nora, inside her bedroom, wearing a yellow raincoat, peers out the window at the alley",
            sourceText: "",
            subject: "Nora",
            expectedPlace: "from inside her bedroom",
            expectedPronoun: "she",
            expectedFragments: ["peering out at the alley", "Wearing a yellow raincoat"]
        ),
        .init(
            name: "Leading Inside place phrase",
            input: "Inside the wheelhouse, the pilot looks through the window with binoculars at the tugboat",
            sourceText: "",
            subject: "the pilot",
            expectedPlace: "from inside the wheelhouse",
            expectedPronoun: "they",
            expectedFragments: ["their hands hold binoculars against their eyes", "looking out at the tugboat"]
        ),
        .init(
            name: "Leading At opening phrase",
            input: "At his office doorway, Walter gazes out toward the courtyard",
            sourceText: "",
            subject: "Walter",
            expectedPlace: "from inside his office",
            expectedPronoun: "he",
            expectedFragments: ["gazing out toward the courtyard"]
        ),
        .init(
            name: "Sitting stance with telescope",
            input: "Claire sits by her attic window, peering out through a telescope at the moon",
            sourceText: "",
            subject: "Claire",
            expectedPlace: "from inside her attic",
            expectedPronoun: "she",
            expectedFragments: ["hold a telescope to her eye", "she sits at her attic window", "peering out at the moon"]
        ),
        .init(
            name: "Crouching at bunker hatch",
            input: "David crouches at the bunker hatch, spying out into the fog",
            sourceText: "",
            subject: "David",
            expectedPlace: "from inside the bunker",
            expectedPronoun: "he",
            expectedFragments: ["he crouches at the bunker hatch", "spying out into the fog"]
        ),
        .init(
            name: "Skylight from inside loft",
            input: "Maya, inside the loft, looks out the skylight at the searchlights",
            sourceText: "",
            subject: "Maya",
            expectedPlace: "from inside the loft",
            expectedPronoun: "she",
            expectedFragments: ["looking out at the searchlights"]
        ),
        .init(
            name: "Casement window with sourceText destination",
            input: "John, inside his cottage, leans out the casement window",
            sourceText: "JOHN leans out the casement window, staring down into the garden.",
            subject: "John",
            expectedPlace: "from inside his cottage",
            expectedPronoun: "he",
            expectedFragments: ["leans across the open sill", "down into the garden"]
        ),
        .init(
            name: "Multi-sentence shot keeps second sentence",
            input: "Ava watches the rain from her bedroom window. Thunder rattles the glass.",
            sourceText: "",
            subject: "Ava",
            expectedPlace: "from inside her bedroom",
            expectedPronoun: "she",
            expectedFragments: ["watching the rain outside", "Thunder rattles the glass."]
        ),
        .init(
            name: "Kneeling at barn doorway with camera",
            input: "Marco kneels at the barn doorway, looking out with a camera at the pasture",
            sourceText: "",
            subject: "Marco",
            expectedPlace: "from inside the barn",
            expectedPronoun: "he",
            expectedFragments: ["his hands hold a camera to his eye", "he kneels at the barn doorway", "looking out at the pasture"]
        )
    ]

    static let negatives: [NegativeCase] = [
        .init(
            name: "Already names camera",
            input: "The camera looks over Tom's shoulder at the kitchen window, watching the street.",
            sourceText: "",
            expectedExact: "The camera looks over Tom's shoulder at the kitchen window, watching the street."
        ),
        .init(
            name: "Already names angle",
            input: "Low angle on Ava looking out her bedroom window at the rain.",
            sourceText: "",
            expectedExact: "Low angle on Ava looking out her bedroom window at the rain."
        ),
        .init(
            name: "Already names POV",
            input: "Mildred's POV through binoculars looking out her bedroom window into the back yard.",
            sourceText: "",
            expectedExact: "Mildred's POV through binoculars looking out her bedroom window into the back yard."
        ),
        .init(
            name: "Outside looking in (Tom in yard)",
            input: "Tom, in the yard, looks in the window at Mildred",
            sourceText: "",
            expectedExact: "Tom, in the yard, looks in the window at Mildred"
        ),
        .init(
            name: "Outside looking through cafe window into room",
            input: "Outside in the alley, Mara peers through the cafe window into the room.",
            sourceText: "",
            expectedExact: "Outside in the alley, Mara peers through the cafe window into the room."
        ),
        .init(
            name: "Opening acted on: closes window",
            input: "Ava closes the bedroom window before the storm hits.",
            sourceText: "",
            expectedExact: "Ava closes the bedroom window before the storm hits."
        ),
        .init(
            name: "Opening acted on: opens door",
            input: "Dotty opens the front door to reveal the guests.",
            sourceText: "",
            expectedExact: "Dotty opens the front door to reveal the guests."
        ),
        .init(
            name: "Opening acted on: climbs out window",
            input: "Sam climbs out the cabin window into the bushes.",
            sourceText: "",
            expectedExact: "Sam climbs out the cabin window into the bushes."
        ),
        .init(
            name: "Looking at window itself",
            input: "Mildred looks at the frosted bedroom window.",
            sourceText: "",
            expectedExact: "Mildred looks at the frosted bedroom window."
        ),
        .init(
            name: "Looking at card on window",
            input: "Strawn looks to the card on the window, then back to Mildred.",
            sourceText: "",
            expectedExact: "Strawn looks to the card on the window, then back to Mildred."
        ),
        .init(
            name: "Outdoors without opening",
            input: "Mildred raises an eyebrow, looking out at the vista beyond.",
            sourceText: "",
            expectedExact: "Mildred raises an eyebrow, looking out at the vista beyond."
        ),
        .init(
            name: "Existing lowers binoculars preserved",
            input: "Mildred lowers the binoculars, glancing over to the TV.",
            sourceText: "",
            expectedExact: "Mildred holds the binoculars down at waist level, turning their head and looking at the TV. The hands and binoculars are near the hips, far below the uncovered face."
        )
    ]

    static func run() throws {
        var failures: [String] = []
        for item in positives {
            let output = ShotStaging.prepare(item.input, sourceText: item.sourceText)
            if !output.hasPrefix("The camera looks over the shoulder of ") && !output.hasPrefix("The camera is behind ") {
                failures.append("[\(item.name)] did not trigger: \(output)")
                continue
            }
            if !output.lowercased().contains(item.expectedPlace.lowercased()) {
                failures.append("[\(item.name)] missing place '\(item.expectedPlace)': \(output)")
            }
            let subjectMatches = output.components(separatedBy: item.subject).count - 1
            if subjectMatches != 1 {
                failures.append("[\(item.name)] expected subject once, got \(subjectMatches): \(output)")
            }
            let lower = output.lowercased()
            let pronounPattern = "\\b" + item.expectedPronoun + "\\b"
            if lower.range(of: pronounPattern, options: .regularExpression) == nil {
                failures.append("[\(item.name)] missing pronoun '\(item.expectedPronoun)': \(output)")
            }
            for frag in item.expectedFragments {
                if !lower.contains(frag.lowercased()) {
                    failures.append("[\(item.name)] missing fragment '\(frag)': \(output)")
                }
            }
        }
        for item in negatives {
            let output = ShotStaging.prepare(item.input, sourceText: item.sourceText)
            if output.hasPrefix("The camera looks over the shoulder of ") || output.hasPrefix("The camera is behind ") {
                failures.append("[NEG \(item.name)] triggered unexpectedly: \(output)")
            }
            if let expected = item.expectedExact, output != expected {
                failures.append("[NEG \(item.name)] output mismatch.\n  expected: \(expected)\n  actual:   \(output)")
            }
        }
        if !failures.isEmpty {
            for failure in failures {
                FileHandle.standardError.write(Data(("FAIL: " + failure + "\n").utf8))
            }
            throw CocoaError(.validationInvalidDate)
        }
        print("PASS: \(positives.count) positive and \(negatives.count) negative staging cases (\(positives.count + negatives.count) total)")
    }
}
