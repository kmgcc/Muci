import Foundation

public struct SkinParameterDefinition: Identifiable, Codable {
    public struct Choice: Identifiable, Codable, Hashable {
        public let id: String
        public let title: String
        /// Optional note shown beneath the picker when this option is selected.
        public var detail: String? = nil
    }

    public enum Control: Codable {
        case toggle
        case range(min: Double, max: Double, step: Double)
        case choice([Choice])
        case color

        private enum CodingKeys: String, CodingKey { case type, min, max, step, choices }
        private enum Kind: String, Codable { case toggle, range, choice, color }

        public init(from decoder: any Decoder) throws {
            let keys = try decoder.container(keyedBy: CodingKeys.self)
            switch try keys.decode(Kind.self, forKey: .type) {
            case .toggle: self = .toggle
            case .range:
                self = .range(min: try keys.decode(Double.self, forKey: .min),
                              max: try keys.decode(Double.self, forKey: .max),
                              step: try keys.decodeIfPresent(Double.self, forKey: .step) ?? 1)
            case .choice: self = .choice(try keys.decode([Choice].self, forKey: .choices))
            case .color: self = .color
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var keys = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .toggle: try keys.encode(Kind.toggle, forKey: .type)
            case .range(let min, let max, let step):
                try keys.encode(Kind.range, forKey: .type)
                try keys.encode(min, forKey: .min)
                try keys.encode(max, forKey: .max)
                try keys.encode(step, forKey: .step)
            case .choice(let choices):
                try keys.encode(Kind.choice, forKey: .type)
                try keys.encode(choices, forKey: .choices)
            case .color: try keys.encode(Kind.color, forKey: .type)
            }
        }
    }

    public enum Tier: String, Codable {
        case user
        case developer
    }

    public let id: String
    public let title: String
    public let defaultValue: SkinParameterValue
    public let control: Control
    public var surfaces: Set<SkinSurface> = [.window, .fullscreen]
    public var isUserVisible: Bool = false
    /// Developer parameters are the author's tuning knobs: they set defaults but
    /// never appear in the product settings or the quick panel.
    public var tier: Tier = .user
    public var visibleWhen: String? = nil
    /// Rows that share a section are grouped under its title in settings and the quick panel.
    public var section: String? = nil
    /// A short note shown from the info mark beside the row title.
    public var info: String? = nil
    /// When a change shows up. `nextLine` marks values the skin reads once per lyric line.
    public var applies: Applies = .immediately

    public enum Applies: String, Codable {
        case immediately
        case nextLine
    }

    private enum CodingKeys: String, CodingKey { case id, title, defaultValue, control, surfaces, isUserVisible, tier, visibleWhen, section, info, applies }
}

extension SkinParameterDefinition {
    public init(from decoder: any Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        id = try keys.decode(String.self, forKey: .id)
        title = try keys.decode(String.self, forKey: .title)
        defaultValue = try keys.decode(SkinParameterValue.self, forKey: .defaultValue)
        control = try keys.decode(Control.self, forKey: .control)
        surfaces = try keys.decodeIfPresent(Set<SkinSurface>.self, forKey: .surfaces) ?? [.window, .fullscreen]
        isUserVisible = try keys.decodeIfPresent(Bool.self, forKey: .isUserVisible) ?? false
        tier = try keys.decodeIfPresent(Tier.self, forKey: .tier) ?? .user
        visibleWhen = try keys.decodeIfPresent(String.self, forKey: .visibleWhen)
        section = try keys.decodeIfPresent(String.self, forKey: .section)
        info = try keys.decodeIfPresent(String.self, forKey: .info)
        applies = try keys.decodeIfPresent(Applies.self, forKey: .applies) ?? .immediately
    }
}
