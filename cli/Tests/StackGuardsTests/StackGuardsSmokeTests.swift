import Foundation
import Testing
@testable import StackGuardsKit

@Suite("StackGuards Web & Android")
struct StackGuardsTests {
    @Test func webLintGuardsCleanAndViolations() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("web-guards-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        try fm.createDirectory(at: tmp.appendingPathComponent("src/app/items/[id]"), withIntermediateDirectories: true)
        try fm.createDirectory(at: tmp.appendingPathComponent("src/components"), withIntermediateDirectories: true)
        try fm.createDirectory(at: tmp.appendingPathComponent("src/lib/__tests__"), withIntermediateDirectories: true)
        try fm.createDirectory(at: tmp.appendingPathComponent("src/ingest"), withIntermediateDirectories: true)

        let pageTsx = tmp.appendingPathComponent("src/app/items/[id]/page.tsx")
        let cardTsx = tmp.appendingPathComponent("src/components/Card.tsx")
        let ingestTs = tmp.appendingPathComponent("src/ingest/run.ts")

        try "export default function ItemPage() { return <main>Item</main>; }\n".write(to: pageTsx, atomically: true, encoding: .utf8)
        try "export const apiUrl = process.env.NEXT_PUBLIC_API_URL ?? '';\nexport function Card() { return <section>{apiUrl}</section>; }\n".write(to: cardTsx, atomically: true, encoding: .utf8)
        try "console.log('ingested 42 records');\n".write(to: ingestTs, atomically: true, encoding: .utf8)

        // Test files must be ignored.
        try "// eslint-disable\n// @ts-ignore\n".write(to: tmp.appendingPathComponent("src/lib/__tests__/helper.ts"), atomically: true, encoding: .utf8)
        try "// eslint-disable\nconsole.log(process.env.SECRET_KEY);\n".write(to: tmp.appendingPathComponent("src/components/Card.test.tsx"), atomically: true, encoding: .utf8)

        #expect(WebLintGuards.check(repoRoot: tmp).isEmpty)

        try "// eslint-disable-next-line\n// @ts-ignore\nconsole.log('debug');\n".write(to: pageTsx, atomically: true, encoding: .utf8)
        try "// @ts-nocheck\nconst bad = { dangerouslySetInnerHTML: { __html: '<b/>' } };\nconsole.log('card');\nconst okAndBad = process.env.NEXT_PUBLIC_URL ?? process.env.DATABASE_URL;\n".write(to: cardTsx, atomically: true, encoding: .utf8)

        let findings = WebLintGuards.check(repoRoot: tmp).map(\.formatted)
        #expect(findings.contains { $0.contains("src/app/items/[id]/page.tsx:1: error:") && $0.contains("eslint-disable") })
        #expect(findings.contains { $0.contains("src/app/items/[id]/page.tsx:2: error:") && $0.contains("@ts-ignore") })
        #expect(findings.contains { $0.contains("src/app/items/[id]/page.tsx:3: error:") && $0.contains("console.log()") })
        #expect(findings.contains { $0.contains("src/components/Card.tsx:2: error:") && $0.contains("dangerouslySetInnerHTML") })
        #expect(findings.contains { $0.contains("src/components/Card.tsx:4: error:") && $0.contains("NEXT_PUBLIC_") })
    }

    @Test func androidLintGuardsCleanAndViolations() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("android-guards-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fm = FileManager.default

        try fm.createDirectory(at: tmp.appendingPathComponent("app/src/main/kotlin"), withIntermediateDirectories: true)
        try fm.createDirectory(at: tmp.appendingPathComponent("app/src/test/kotlin"), withIntermediateDirectories: true)

        let mainKt = tmp.appendingPathComponent("app/src/main/kotlin/App.kt")
        let testKt = tmp.appendingPathComponent("app/src/test/kotlin/AppTest.kt")

        try "package com.example\n\nfun greet(): String = \"hi\"\n".write(to: mainKt, atomically: true, encoding: .utf8)
        try "@Suppress(\"MagicNumber\")\nclass AppTest\n".write(to: testKt, atomically: true, encoding: .utf8)

        #expect(AndroidLintGuards.check(repoRoot: tmp).isEmpty)

        try "@Suppress(\"MagicNumber\")\n@SuppressLint(\"Unused\")\n// ktlint-disable\nval x = GlobalScope\n".write(to: mainKt, atomically: true, encoding: .utf8)

        let findings = AndroidLintGuards.check(repoRoot: tmp).map(\.formatted)
        #expect(findings.count == 4, "Got: \(findings)")
        #expect(findings.contains { $0.contains("ktlint-disable") })
        #expect(findings.contains { $0.contains("@SuppressLint") })
        #expect(findings.contains { $0.contains("@Suppress in production") })
        #expect(findings.contains { $0.contains("GlobalScope") })
    }
}
