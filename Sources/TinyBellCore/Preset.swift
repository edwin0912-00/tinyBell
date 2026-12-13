import Foundation

// A named batch of commands the parent can fire with one tap.
// Editable on the phone; stored in presets.json.
public struct Preset: Codable, Equatable {
    public let name: String
    public let commands: [Command]

    public init(name: String, commands: [Command]) {
        self.name = name
        self.commands = commands
    }

    public static func load(from url: URL) throws -> [Preset] {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode([Preset].self, from: data)
    }
}
