import Foundation

/// Keeps the pictures of stamps in files of their own, once each, so that the lists of changes stay small. Coders find it in
/// their `userInfo`; without it, a picture is written into the list itself.
final class MarkPictures: @unchecked Sendable {
    let folder: URL
    /// The files' names start with it.
    let prefix: String
    private let write: (Data, URL) throws -> Void
    private(set) var names: Set<String> = []

    static let key = CodingUserInfoKey(rawValue: "MarkPictures")!

    init(folder: URL, prefix: String = "", write: @escaping (Data, URL) throws -> Void = { try AtomicFile.write($0, to: $1) }) {
        self.folder = folder
        self.prefix = prefix
        self.write = write
    }

    var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.userInfo[Self.key] = self
        return encoder
    }

    var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.userInfo[Self.key] = self
        return decoder
    }

    fileprivate func store(_ data: Data) throws -> String {
        let name = prefix + FileHasher.sha256(of: data) + ".picture"
        let file = folder.appendingPathComponent(name)
        if !names.contains(name), !FileManager.default.fileExists(atPath: file.path) { try write(data, file) }
        names.insert(name)
        return name
    }

    fileprivate func load(_ name: String) throws -> Data {
        guard name == (name as NSString).lastPathComponent else { throw CocoaError(.fileReadInvalidFileName) }
        let data = try Data(contentsOf: folder.appendingPathComponent(name))
        names.insert(name)
        return data
    }
}

extension MarkPicture: Codable {
    private enum CodingKeys: String, CodingKey { case data, file, width, height }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        width = try values.decode(Int.self, forKey: .width)
        height = try values.decode(Int.self, forKey: .height)
        if let name = try values.decodeIfPresent(String.self, forKey: .file) {
            guard let pictures = decoder.userInfo[MarkPictures.key] as? MarkPictures else { throw CocoaError(.fileReadNoSuchFile) }
            data = try pictures.load(name)
        } else {
            data = try values.decode(Data.self, forKey: .data)
        }
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(width, forKey: .width)
        try values.encode(height, forKey: .height)
        if let pictures = encoder.userInfo[MarkPictures.key] as? MarkPictures {
            try values.encode(pictures.store(data), forKey: .file)
        } else {
            try values.encode(data, forKey: .data)
        }
    }
}
