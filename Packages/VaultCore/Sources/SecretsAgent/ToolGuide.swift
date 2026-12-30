/// Guide navigation only. These checks never grant access or establish that a program is safe.
public enum ToolGuide {
    public static func showsTools(saved: Bool?, hasTools: Bool) -> Bool { saved ?? hasTools }

    public enum Step: Int, CaseIterable, Sendable {
        case key, tool, helper, launch, daily
        public init(restoring value: Int) { self = Self(rawValue: value) ?? .key }

        public func canContinue(keyReady: Bool, toolReady: Bool, helperReady: Bool, launchConfirmed: Bool = false) -> Bool {
            switch self {
            case .key: keyReady || toolReady
            case .tool: toolReady
            case .helper: toolReady && helperReady
            case .launch: toolReady && helperReady && launchConfirmed
            case .daily: true
            }
        }
    }
}

/// A local exercise shared by the guide and its bundled checker. There is no
/// vault lookup, user-supplied value, or inherited shell environment here.
public enum PracticeTool {
    public static let argument = "--check-practice-key"
    public static let variable = "TRIWARDEN_TEST_KEY"
    private static let sample = "triwarden-preview-only"

    public static func environment() throws -> [String: String] {
        try LaunchPolicy.environment(parent: [:], variable: variable, value: sample)
    }

    public static func validate(environment: [String: String]) -> Bool {
        environment[variable] == sample
    }
}
