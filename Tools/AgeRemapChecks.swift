import Foundation

enum AgeRemapChecks {
    static func run() throws {
        precondition(StyleAdapter.scale == 2.5, "StyleAdapter.scale must be 2.5")
        precondition(AgeRemap.adapterScale == StyleAdapter.scale, "StyleAdapter.scale (\(StyleAdapter.scale)) differs from AgeRemap.json adapterScale (\(AgeRemap.adapterScale))")

        let jsonURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/AgeRemap.json")
        let tableData = try Data(contentsOf: jsonURL)
        let table = try JSONDecoder().decode(AgeRemap.Table.self, from: tableData)
        precondition(table.adapterScale == StyleAdapter.scale, "AgeRemap.json adapterScale drifted from StyleAdapter.scale")
        precondition(table.promptedAgeByWantedAge.count == 101)
        precondition(AgeRemap.promptedAge(for: 40) == 35)
        precondition(AgeRemap.promptedAge(for: 30) == 23)
        precondition(AgeRemap.promptedAge(for: 2) == 3)
        precondition(AgeRemap.promptedAge(for: 45) == 37)
        precondition(AgeRemap.promptedAge(for: 101) == nil)

        let cases: [(String, String)] = [
            // Year-old / years-old forms
            ("A 40-year-old woman reads at a kitchen table.", "A 35-year-old woman reads at a kitchen table."),
            ("A 30 year old man waits by the door.", "A 23 year old man waits by the door."),
            ("She is 35-years-old today.", "She is 31-years-old today."),
            ("He is 35 years old.", "He is 31 years old."),
            ("A 2-year-old child plays with blocks.", "A 3-year-old child plays with blocks."),
            ("The child is 1 year old.", "The child is 3 years old."),
            ("Two 40-year-olds stand on the porch.", "Two 35-year-olds stand on the porch."),

            // aged / age
            ("A detective aged 40 enters the diner.", "A detective aged 35 enters the diner."),
            ("Age 30, short brown hair.", "Age 23, short brown hair."),
            ("A woman at the age of 45.", "A woman at the age of 37."),

            // Spelled-out numbers (digits in same shape)
            ("A nine-year-old boy runs down the hall.", "An 11-year-old boy runs down the hall."),
            ("A thirty-five-year-old mechanic checks the hood.", "A 31-year-old mechanic checks the hood."),
            ("Thirty-five years old and carrying a toolbox.", "31 years old and carrying a toolbox."),
            ("Aged forty, wearing a heavy wool coat.", "Aged 35, wearing a heavy wool coat."),
            ("A hundred-year-old elm shades the yard.", "An 85-year-old elm shades the yard."),

            // Screenplay style parentheticals right after a name
            ("SARAH (8) waves from the steps.", "SARAH (8) waves from the steps."),
            ("SARAH (9) waves from the steps.", "SARAH (11) waves from the steps."),
            ("SARAH (40) sits across from him.", "SARAH (35) sits across from him."),
            ("Walter (70s) looks out the window.", "Walter (early 80s) looks out the window."),
            ("A HOTEL RECEPTIONIST (20s) waits by the phone.", "A HOTEL RECEPTIONIST (early 20s) waits by the phone."),
            ("Sarah (early 40s) pours coffee.", "Sarah (mid 30s) pours coffee."),

            // Decades
            ("A woman in her 40s sits alone.", "A woman in her late 30s sits alone."),
            ("A man in his forties leans on the rail.", "A man in his late thirties leans on the rail."),
            ("Someone in their early 30s crosses the street.", "Someone in their early 30s crosses the street."),
            ("A man in his late '60s walks slowly.", "A man in his early '60s walks slowly."),
            ("A mentor (70s) nods quietly.", "A mentor (early 80s) nods quietly."),
            ("A woman in her 60s reads a map.", "A woman in her 50s reads a map."),
            ("A woman in her mid-60s reads a map.", "A woman in her mid-50s reads a map."),
            ("30s, short black hair.", "early 30s, short black hair."),
            ("MARA, 30s, short black hair, opens the door.", "MARA, early 30s, short black hair, opens the door."),
            ("A 70s actor steps onto the stage.", "An early 80s actor steps onto the stage."),

            // Article adjustments (8, 11, 18, 80-89)
            ("a 18-year-old student", "an 18-year-old student"),
            ("an 11-year-old girl", "a 15-year-old girl"),
            ("a 73-year-old fisherman", "an 80-year-old fisherman"),
            ("an 80-year-old neighbor", "an 85-year-old neighbor"),
            ("an early 40s painter", "a mid 30s painter"),

            // Must NOT change
            ("A 6-month-old baby sleeps in a crib.", "A 6-month-old baby sleeps in a crib."),
            ("3 men carry 1024 bricks.", "3 men carry 1024 bricks."),
            ("At 10:30, a 6-foot shelf holds 50 mm lenses.", "At 10:30, a 6-foot shelf holds 50 mm lenses."),
            ("A 105-year-old tortoise crosses the path.", "A 105-year-old tortoise crosses the path."),
            ("A teenage runner, a toddler, and an elderly neighbor.", "A teenage runner, a toddler, and an elderly neighbor."),
            ("Scene (2) on page 40 shows image 11 from the 1970s.", "Scene (2) on page 40 shows image 11 from the 1970s."),
            ("Music in the late '60s plays for 30s.", "Music in the late '60s plays for 30s."),
            ("SBFRM7. Wide shot. One continuous frame.", "SBFRM7. Wide shot. One continuous frame.")
        ]

        for (input, expected) in cases {
            let actual = AgeRemap.apply(input)
            precondition(actual == expected, "AgeRemap mismatch for '\(input)': expected '\(expected)', got '\(actual)'")
        }

        // Verify prompt wiring pattern leaves stored document text untouched.
        var document = StoryboardDocument()
        let character = StoryEntity(kind: .character, name: "Mara", description: "A woman in her 40s with short black hair.")
        document.entities = [character]
        document.frames[0].description = EntityTokens.token(character.id) + " speaks to a 40-year-old clerk."
        let storedFrameDescription = document.frames[0].description
        let storedEntityDescription = document.entities[0].description
        let context = try StoryContext(frame: document.frames[0], document: document)
        let remappedEntities = [character.id: AgeRemap.apply(RenderTextPolicy.prepare(character.description))]
        let prompt = try context.prompt(
            sceneDescription: AgeRemap.apply(RenderTextPolicy.prepare(ShotStaging.prepare(context.description))),
            englishDescriptions: remappedEntities,
            englishScene: context.sceneContext
        )
        precondition(prompt.contains("35-year-old clerk") && prompt.contains("in her late 30s"))
        precondition(document.frames[0].description == storedFrameDescription)
        precondition(document.entities[0].description == storedEntityDescription)

        print("PASS: \(cases.count) age remap cases, StyleAdapter.scale == adapterScale (\(StyleAdapter.scale)), and stored text preservation")
    }
}
