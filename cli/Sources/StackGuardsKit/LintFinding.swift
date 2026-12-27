import Foundation
import HarnessCore

public struct LintFinding: Equatable, Sendable {
    public let path: String
    public let line: Int
    public let column: Int?
    public let message: String

    public init(path: String, line: Int, column: Int? = nil, message: String) {
        self.path = path
        self.line = line
        self.column = column
        self.message = message
    }

    public var formatted: String {
        if let column {
            return "\(path):\(line):\(column): error: \(message)"
        }
        return "\(path):\(line): error: \(message)"
    }
}
