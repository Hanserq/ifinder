import CoreGraphics
import Foundation
import Testing

@testable import iFinder

@Suite("Screen OCR")
struct ScreenOCRTests {
    // MARK: - OCRMode

    @Test func ocrModeCyclesAutoCodeProse() {
        #expect(OCRMode.auto.next == .code)
        #expect(OCRMode.code.next == .prose)
        #expect(OCRMode.prose.next == .auto)
    }

    // MARK: - Code Detection

    @Test(arguments: [
        // Swift
        """
        func greet(name: String) -> String {
            guard !name.isEmpty else { return "hi" }
            return "Hello, \\(name)"
        }
        """,
        // Python
        """
        def fibonacci(n):
            if n <= 1:
                return n
            return fibonacci(n - 1) + fibonacci(n - 2)
        """,
        // JavaScript / TypeScript
        "const sum = (a, b) => a + b;",
        """
        export interface User {
          id: string;
          displayName: string;
        }
        """,
        // Rust
        """
        pub fn main() {
            println!("hello world");
        }
        """,
        // Go
        """
        package main
        import "fmt"
        func main() {
            fmt.Println("ok")
        }
        """,
        // C
        """
        #include <stdio.h>
        int main() {
            printf("ok\\n");
            return 0;
        }
        """,
        // SQL
        "SELECT id, email FROM users WHERE active = 1 ORDER BY id DESC;",
        // JSON
        """
        {
          "name": "iFinder",
          "version": 2,
          "features": ["ocr", "launcher"]
        }
        """,
        // YAML
        """
        services:
          web:
            image: nginx:latest
            ports:
              - "80:80"
        """,
        // Shell
        """
        #!/usr/bin/env bash
        curl -s https://api.example.com/status | grep ok
        """,
        "git status && swift build",
        // HTML
        """
        <div class="card">
          <h1>Status</h1>
        </div>
        """,
        // CSS
        """
        .card {
          color: #333;
          font-size: 14px;
        }
        """
    ])
    func detectCodeRecognizesSourceLanguages(_ snippet: String) {
        #expect(OCRFormatting.detectCode(snippet))
    }

    @Test(arguments: [
        "Hey team, let's meet at 3pm tomorrow. Please bring the Q4 deck and review Alice's notes.",
        """
        Hi Sarah,

        Thanks for sending the invoice (INV-2026-04). I will process it by Friday afternoon.

        Best,
        Alex
        """,
        "Contact support at john_doe@example.com or visit https://example.com/help-center.",
        "Meeting notes: budget is $500, timeline is 2-3 weeks, owner: Sam.",
        "Please let us know when you can return the draft from the design review for the class of 2026.",
        "Remember to export your calendar before Friday's migration."
    ])
    func detectCodeRejectsNormalProse(_ prose: String) {
        #expect(!OCRFormatting.detectCode(prose))
    }

    // MARK: - Text Reconstruction

    @Test func reconstructTextReturnsEmptyForEmptyAndWhitespaceInput() {
        #expect(OCRFormatting.reconstructText(from: [], mode: .auto) == "")
        let blanks = [
            OCRLineBox(text: "   ", minX: 0.1, minY: 0.8, width: 0.2, height: 0.03),
            OCRLineBox(text: "\n\t", minX: 0.1, minY: 0.7, width: 0.1, height: 0.03)
        ]
        #expect(OCRFormatting.reconstructText(from: blanks, mode: .code) == "")
    }

    @Test func reconstructTextOrdersTopToBottomAndClustersSameLineFragments() {
        // Vision coordinates: higher minY is higher on screen.
        let boxes = [
            OCRLineBox(text: "Second line", minX: 0.10, minY: 0.75, width: 0.22, height: 0.03),
            OCRLineBox(text: "world", minX: 0.23, minY: 0.802, width: 0.10, height: 0.03),
            OCRLineBox(text: "Hello", minX: 0.10, minY: 0.80, width: 0.10, height: 0.03),
            OCRLineBox(text: "“quoted”", minX: 0.10, minY: 0.70, width: 0.16, height: 0.03)
        ]
        let output = OCRFormatting.reconstructText(from: boxes, mode: .prose)
        #expect(output == "Hello world\nSecond line\n“quoted”")
    }

    @Test func reconstructTextPreservesAlignedMultiSpaceGaps() {
        // Char width ~0.02 (0.10 / 5). Gap between 0.20 and 0.28 is 0.08 (~4 spaces).
        let boxes = [
            OCRLineBox(text: "alpha", minX: 0.10, minY: 0.80, width: 0.10, height: 0.03),
            OCRLineBox(text: "12345", minX: 0.28, minY: 0.80, width: 0.10, height: 0.03)
        ]
        let output = OCRFormatting.reconstructText(from: boxes, mode: .code)
        #expect(output == "alpha    12345")
    }

    @Test func reconstructTextPreservesIntentionalBlankLinesOnly() {
        let boxes = [
            OCRLineBox(text: "Line one", minX: 0.10, minY: 0.90, width: 0.16, height: 0.03),
            OCRLineBox(text: "Line two", minX: 0.10, minY: 0.86, width: 0.16, height: 0.03),
            // Gap = 0.86 - (0.76 + 0.03) = 0.07 (> 1.2 * 0.03 = 0.036)
            OCRLineBox(text: "Paragraph two", minX: 0.10, minY: 0.76, width: 0.26, height: 0.03)
        ]
        let output = OCRFormatting.reconstructText(from: boxes, mode: .prose)
        #expect(output == "Line one\nLine two\n\nParagraph two")
    }

    @Test func reconstructTextPreservesNestedIndentationForPythonInCodeAndAutoModes() {
        // Monospace width: 0.01 per char.
        let boxes = [
            OCRLineBox(text: "def calc(x):", minX: 0.10, minY: 0.90, width: 0.12, height: 0.025),
            OCRLineBox(text: "if x > 0:", minX: 0.14, minY: 0.86, width: 0.09, height: 0.025),
            OCRLineBox(text: "return x", minX: 0.18, minY: 0.82, width: 0.08, height: 0.025),
            OCRLineBox(text: "return 0", minX: 0.14, minY: 0.78, width: 0.08, height: 0.025)
        ]
        let expected = """
            def calc(x):
                if x > 0:
                    return x
                return 0
            """
        #expect(OCRFormatting.reconstructText(from: boxes, mode: .code) == expected)
        #expect(OCRFormatting.reconstructText(from: boxes, mode: .auto) == expected)

        let proseOutput = OCRFormatting.reconstructText(from: boxes, mode: .prose)
        #expect(proseOutput == "def calc(x):\nif x > 0:\nreturn x\nreturn 0")
    }

    @Test func reconstructTextPreservesSwiftAndJSONIndentation() {
        let swiftBoxes = [
            OCRLineBox(text: "struct Item {", minX: 0.05, minY: 0.90, width: 0.13, height: 0.025),
            OCRLineBox(text: "let id: Int", minX: 0.09, minY: 0.86, width: 0.11, height: 0.025),
            OCRLineBox(text: "}", minX: 0.05, minY: 0.82, width: 0.01, height: 0.025)
        ]
        #expect(
            OCRFormatting.reconstructText(from: swiftBoxes, mode: .auto)
                == "struct Item {\n    let id: Int\n}")

        let jsonBoxes = [
            OCRLineBox(text: "{", minX: 0.10, minY: 0.90, width: 0.01, height: 0.025),
            OCRLineBox(text: "\"ok\": true", minX: 0.12, minY: 0.86, width: 0.10, height: 0.025),
            OCRLineBox(text: "}", minX: 0.10, minY: 0.82, width: 0.01, height: 0.025)
        ]
        #expect(
            OCRFormatting.reconstructText(from: jsonBoxes, mode: .code)
                == "{\n  \"ok\": true\n}")
    }

    // MARK: - Launcher Query Matching

    @Test(arguments: ["ocr", "OCR", "  screen   ocr  ", "capture ocr", "scan text", "ocr code", "ocr text"])
    func matchesRecognizesExplicitOCRQueries(_ query: String) {
        #expect(ScreenOCRService.matches(query))
        let entries = ScreenOCRService.entries(for: query)
        #expect(entries.count == 1)
        #expect(entries[0].id == ScreenOCRService.entryID)
    }

    @Test func modeMappingRespectsExplicitSuffix() {
        #expect(ScreenOCRService.mode(for: "ocr") == .auto)
        #expect(ScreenOCRService.mode(for: "screen ocr") == .auto)
        #expect(ScreenOCRService.mode(for: "ocr code") == .code)
        #expect(ScreenOCRService.mode(for: "ocr text") == .prose)
        #expect(ScreenOCRService.mode(for: "ocr prose") == .prose)
    }

    @Test(arguments: ["ochre", "across", "octopus", "microscope", "democracy", "screen", "scan", "text", ""])
    func matchesRejectsOrdinaryWords(_ query: String) {
        #expect(!ScreenOCRService.matches(query))
        #expect(ScreenOCRService.entries(for: query).isEmpty)
    }

    // MARK: - Coordinate Conversion

    @Test func cgRectFromAppKitConvertsPrimaryAndSecondaryDisplays() {
        let primaryHeight: CGFloat = 900

        // Primary display top-left corner.
        #expect(
            ScreenOCRService.cgRectFromAppKit(
                CGRect(x: 0, y: 800, width: 200, height: 100),
                primaryScreenHeight: primaryHeight)
                == CGRect(x: 0, y: 0, width: 200, height: 100))

        // Primary display bottom-left corner.
        #expect(
            ScreenOCRService.cgRectFromAppKit(
                CGRect(x: 0, y: 0, width: 200, height: 100),
                primaryScreenHeight: primaryHeight)
                == CGRect(x: 0, y: 800, width: 200, height: 100))

        // Secondary display to the right.
        #expect(
            ScreenOCRService.cgRectFromAppKit(
                CGRect(x: 1440, y: 400, width: 300, height: 200),
                primaryScreenHeight: primaryHeight)
                == CGRect(x: 1440, y: 300, width: 300, height: 200))

        // Secondary display to the left (negative X).
        #expect(
            ScreenOCRService.cgRectFromAppKit(
                CGRect(x: -1920, y: 0, width: 1920, height: 1080),
                primaryScreenHeight: primaryHeight)
                == CGRect(x: -1920, y: -180, width: 1920, height: 1080))

        // Secondary display above primary (negative CG Y).
        #expect(
            ScreenOCRService.cgRectFromAppKit(
                CGRect(x: 0, y: 900, width: 1920, height: 1080),
                primaryScreenHeight: primaryHeight)
                == CGRect(x: 0, y: -1080, width: 1920, height: 1080))

        // Secondary display below primary.
        #expect(
            ScreenOCRService.cgRectFromAppKit(
                CGRect(x: 0, y: -1080, width: 1920, height: 1080),
                primaryScreenHeight: primaryHeight)
                == CGRect(x: 0, y: 900, width: 1920, height: 1080))

        // Non-standardized rect is normalized before conversion.
        #expect(
            ScreenOCRService.cgRectFromAppKit(
                CGRect(x: 300, y: 700, width: -100, height: -200),
                primaryScreenHeight: primaryHeight)
                == CGRect(x: 200, y: 200, width: 100, height: 200))
    }
}
