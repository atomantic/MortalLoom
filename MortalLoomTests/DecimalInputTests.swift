import XCTest
@testable import MortalLoom

final class DecimalInputTests: XCTestCase {
    private let german = Locale(identifier: "de_DE")
    private let us = Locale(identifier: "en_US")

    func testGermanRegionAcceptsCommaAndPeriod() {
        XCTAssertEqual(DecimalInput.parse("1,25", locale: german), 1.25)
        XCTAssertEqual(DecimalInput.parse("-1,25", locale: german), -1.25)
        XCTAssertEqual(DecimalInput.parse(" 1.25 ", locale: german), 1.25)
        XCTAssertNil(DecimalInput.parse("1.234,5", locale: german))
    }

    func testUSRegionAcceptsOnlyPeriod() {
        XCTAssertEqual(DecimalInput.parse("1.25", locale: us), 1.25)
        XCTAssertEqual(DecimalInput.parse("-1.25", locale: us), -1.25)
        XCTAssertNil(DecimalInput.parse("1,25", locale: us))
        XCTAssertNil(DecimalInput.parse("-1,25", locale: us))
    }

    func testLocalizedDigitsAreRead() {
        let arabic = Locale(identifier: "ar_SA")
        let separator = arabic.decimalSeparator ?? "."
        XCTAssertEqual(DecimalInput.parse("\u{0661}\(separator)\u{0662}\u{0665}", locale: arabic), 1.25)
    }

    func testEmptyIsNotInvalidButGarbageAndNonFiniteAre() {
        XCTAssertFalse(DecimalInput.isInvalid("  ", locale: us))
        XCTAssertTrue(DecimalInput.isInvalid("-", locale: us))
        XCTAssertTrue(DecimalInput.isInvalid("nan", locale: us))
        XCTAssertTrue(DecimalInput.isInvalid("inf", locale: us))
    }

    func testFormatThenParseReturnsOriginalValue() {
        for locale in [german, us] {
            for value in [0, 12, -1.25, 4.4, 11.1587, 330 * 0.033814] {
                XCTAssertEqual(DecimalInput.parse(DecimalInput.format(value, locale: locale), locale: locale), value)
            }
        }
        XCTAssertEqual(DecimalInput.format(11.1587, locale: german), "11,1587")
        XCTAssertEqual(DecimalInput.format(12, locale: german), "12")
    }

    func testBodyMeasurementsAcceptCommas() {
        let result = BodyView.validateManualMeasurements(weightText: "180,5", bodyFatText: "18,5", locale: german)
        XCTAssertEqual(result?.weight, 180.5)
        XCTAssertEqual(result?.fat, 18.5)
    }

    func testEyeExamParsesCommasAndRefusesUnparseableFields() {
        func exam(sphere: String, axis: String = "") -> EyeExam? {
            EyeExamFormView.makeExam(
                id: UUID(), date: "2026-01-01",
                leftSphere: sphere, leftCylinder: "", leftAxis: axis,
                rightSphere: "", rightCylinder: "", rightAxis: "",
                locale: german
            )
        }
        XCTAssertEqual(exam(sphere: "-1,50", axis: "90")?.leftSphere, -1.5)
        XCTAssertNotNil(exam(sphere: ""))
        XCTAssertNil(exam(sphere: "-1,5,0"))
        XCTAssertNil(exam(sphere: "-1,50", axis: "9x"))
    }

    func testEpigeneticTestParsesCommasAndRefusesUnparseableFields() {
        func test(pace: String, heart: String) -> EpigeneticTest? {
            EpigeneticTestFormView.makeTest(
                date: "2026-01-01", chronoAge: "40,5", bioAge: "35,5",
                paceOfAging: pace, organScores: ["Heart": heart, "Liver": ""], locale: german
            )
        }
        let parsed = test(pace: "0,85", heart: "33,5")
        XCTAssertEqual(parsed?.chronologicalAge, 40.5)
        XCTAssertEqual(parsed?.paceOfAging, 0.85)
        XCTAssertEqual(parsed?.organScores, ["Heart": 33.5])
        XCTAssertNil(test(pace: "fast", heart: ""))
        XCTAssertNil(test(pace: "", heart: "x"))
    }
}
