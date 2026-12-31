import Foundation
import CryptoKit

struct SourceNote: Codable {
    let id, time, title, description: String
    let overview, activity: String?
}
struct WorkItem: Codable {
    let id, time, action: String
    let tags, sources: [String]
}
struct WorkDiscovery {
    struct ExtractionInput: Codable {
        let output_language: String
        let summaries: [SourceNote]
    }
    struct TaskList: Decodable {
        struct Item: Decodable {
            let action: String
            let tags, source_ids: [String]
        }
        let tasks: [Item]
    }
    struct Evidence: Codable {
        let id, time, action: String
        let sources: [String]
    }
    struct DecisionInput: Codable {
        let output_language: String
        let current_tasks, historical_tasks: [Evidence]
    }
    enum Invalid: Error { case duplicate, unknown, format }
    static func identifier(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format:"%02x", $0) }.joined()
    }
    static func encode<T: Encodable>(_ x:T) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try e.encode(x)
    }
    static func tasks(from data:Data, notes:[SourceNote]) throws -> [WorkItem] {
        let list = try JSONDecoder().decode(TaskList.self, from:data).tasks
        guard Set(notes.map(\.id)).count == notes.count else { throw Invalid.duplicate }
        let byID = Dictionary(uniqueKeysWithValues: notes.map { ($0.id,$0) })
        guard list.count <= 6 else { throw Invalid.format }
        var seen = Set<String>()
        return try list.compactMap { t in
            let ids = t.source_ids
            let tags = t.tags.map { masked($0).lowercased() }
            let action = masked(t.action)
            guard (1...3).contains(ids.count), Set(ids).count == ids.count,
                  let note = ids.first.flatMap({ byID[$0] }), ids.allSatisfy({ byID[$0] != nil }) else { throw Invalid.unknown }
            guard (2...5).contains(tags.count), tags.allSatisfy({ !$0.isEmpty && $0.count <= 80 }), !action.isEmpty, action.count <= 512 else { throw Invalid.format }
            let words = ([action] + tags).joined(separator: " ")
            guard !byID.keys.contains(where: { words.localizedCaseInsensitiveContains($0) }) else { throw Invalid.format }
            let id = identifier(ids.sorted().joined(separator:"|") + "|" + action)
            guard seen.insert(id).inserted else { return nil }
            return WorkItem(id:id,time:note.time,action:action,tags:tags,sources:ids)
        }
    }
    static func decision(current:[WorkItem], history:[WorkItem], sources:[String:SourceNote], language:String) throws -> DecisionInput {
        func evidence(_ item:WorkItem) throws -> Evidence {
            let snippets = try item.sources.prefix(2).map { id -> String in
                guard let note = sources[id] else { throw Invalid.unknown }
                return String((note.title + " " + note.description).prefix(150))
            }
            return Evidence(id:item.id,time:item.time,action:item.action,sources:snippets)
        }
        guard Set((current+history).map(\.id)).count == current.count + history.count else { throw Invalid.duplicate }
        return DecisionInput(output_language:language, current_tasks:try current.map(evidence), historical_tasks:try history.map(evidence))
    }
}
