// SPDX-License-Identifier: GPL-3.0-only
// Read-only catalog formats from hongguo-android v0.8.2, ActorRankCatalog and SeriesReviewPages.
import Foundation

enum ActorBoard: String, CaseIterable, Identifiable {
    case drama = "ranklist_series_actor"
    case starlight = "ranklist_actor_fans"

    var id: Self { self }
    var title: String { self == .drama ? "剧星榜" : "星光榜" }
}

struct ActorRankCursor: Equatable, Sendable {
    let offset: Int
    let sessionID: String
}

struct RankedActor: Identifiable, Sendable {
    let id: String
    let name: String
    let avatar: URL?
    let rank: Int
    let popularity: String
    let intro: String
}

struct ActorRankPage: Sendable {
    let actors: [RankedActor]
    let next: ActorRankCursor?
}

struct SeriesReview: Identifiable, Sendable {
    let id: String
    let author: String
    let text: String
    let date: Date?
    let score: Double?
    let likes: Int
}

struct SeriesReviewPage: Sendable {
    let reviews: [SeriesReview]
    let total: Int?
    let averageScore: Double?
    let nextOffset: Int?
}

enum CommunityCatalog {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 12
        return URLSession(configuration: configuration, delegate: ProtocolSessionDelegate(), delegateQueue: nil)
    }()

    static func actors(_ board: ActorBoard, cursor: ActorRankCursor?) async throws -> ActorRankPage {
        let query = [
            "cell_id": "7470092475068071998", "cell_sub_id": "0", "selected_items": "ranklist_celebrity",
            "sub_selected_items": board.rawValue, "tab_type": cursor == nil ? "26" : "18",
            "client_req_type": "2", "client_template": "2", "category_id": "0", "gender": "2",
            "limit": "20", "offset": String(cursor?.offset ?? 0), "session_id": cursor?.sessionID ?? "",
            "background_selected_items": "", "panel_selected_items": "", "filter_ids": "",
            "unlimited_selector_change_type": "0"
        ]
        let result = try await get("/reading/bookapi/bookmall/cell/change/v", query: query)
        return try actorPage(result, board: board, cursor: cursor)
    }

    static func reviews(seriesID: String, offset: Int) async throws -> SeriesReviewPage {
        guard ProtocolJSON.identifier(seriesID) == seriesID, seriesID.count >= 6, (0...1_000_000).contains(offset) else {
            throw HGError.message("剧评分页信息无效")
        }
        let result = try await get("/reading/ugc/novel_comment/book/v1/", query: [
            "book_id": seriesID, "group_id": seriesID, "offset": String(offset), "count": "20", "sort": "1"
        ])
        return try reviewPage(result, seriesID: seriesID, offset: offset)
    }

    private static func get(_ path: String, query: [String: String]) async throws -> [String: Any] {
        var address = URLComponents()
        address.scheme = "https"
        address.host = "api5-normal-sinfonlinea.fqnovel.com"
        address.path = path
        address.queryItems = [URLQueryItem(name: "aid", value: "8662")] + query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = address.url else { throw HGError.message("内容地址无效") }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.url == url, http.statusCode == 200 else {
            throw HGError.message("平台暂未提供这项内容，请稍后重试")
        }
        let limit = 2 * 1024 * 1024
        guard response.expectedContentLength <= limit else { throw HGError.message("内容响应过大") }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw HGError.message("内容响应过大") }
            data.append(byte)
        }
        guard !data.isEmpty else { throw HGError.message("平台暂未返回内容，请稍后重试") }
        return try ProtocolJSON.object(data)
    }

    private static func payload(_ root: [String: Any]) throws -> [String: Any] {
        guard ProtocolJSON.text(root["code"]) == "0", let data = root["data"] as? [String: Any] else {
            throw HGError.message("平台暂未提供这项内容，请稍后重试")
        }
        return data
    }

    static func actorPage(_ root: [String: Any], board: ActorBoard, cursor: ActorRankCursor?) throws -> ActorRankPage {
        let data = try payload(root)
        let offset = cursor?.offset ?? 0
        guard let view = data["cell_view"] as? [String: Any] else {
            throw HGError.message("演员榜格式已变化")
        }
        func selected(_ selector: Any?) -> [String: Any]? {
            let row = ProtocolJSON.dictionary(ProtocolJSON.dictionary(selector)["outer_row"])
            return (row["items"] as? [[String: Any]])?.first { ProtocolJSON.bool($0["is_selected"]) }
        }
        if let category = selected(view["cell_selector"]) {
            guard ProtocolJSON.text(category["selector_item_id"]) == "ranklist_celebrity" else { throw HGError.message("平台返回了其他榜单") }
            if let sub = selected(category["sub_cell_selector"]), ProtocolJSON.text(sub["selector_item_id"]) != board.rawValue {
                throw HGError.message("平台返回的演员榜与所选榜单不符")
            }
        }
        let cells: [[String: Any]]
        if let items = view["cell_data"] as? [[String: Any]] { cells = items }
        else if view["cell_data"] == nil, data["has_more"] as? Bool == false, Int(ProtocolJSON.text(data["next_offset"])) == 0 {
            cells = []
        } else { throw HGError.message("演员榜列表格式已变化") }
        let rows = cells.flatMap { $0["ugc_user_data"] as? [[String: Any]] ?? [] }
        var seen = Set<String>()
        let actors = rows.enumerated().compactMap { index, row -> RankedActor? in
            let info = ProtocolJSON.dictionary(row["user_info"]), base = ProtocolJSON.dictionary(info["base_info"])
            let name = ProtocolJSON.text(base["user_name"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let id = ProtocolJSON.identifier(info["user_id"]) ?? ProtocolJSON.identifier(base["user_id"]), !name.isEmpty, seen.insert(id).inserted else { return nil }
            var image = URLComponents(string: ProtocolJSON.text(base["user_avatar"]))
            if image?.scheme == "http" { image?.scheme = "https" }
            let avatar = image?.scheme == "https" && image?.host != nil && image?.user == nil ? image?.url : nil
            return RankedActor(id: id, name: name, avatar: avatar, rank: offset + index + 1,
                               popularity: ProtocolJSON.text(ProtocolJSON.dictionary(row["rec_text_item"])["RecommendText"]),
                               intro: ProtocolJSON.text(row["intro"]))
        }
        let more = ProtocolJSON.bool(data["has_more"])
        guard !actors.isEmpty || (cells.isEmpty && !more) else { throw HGError.message("未能读取演员榜中的演员资料") }
        let nextOffset = ProtocolJSON.integer(data["next_offset"])
        let sessionID = ProtocolJSON.text(data["session_id"])
        let next = more && nextOffset > offset && nextOffset <= 1_000_000
            ? ActorRankCursor(offset: nextOffset, sessionID: sessionID.isEmpty ? cursor?.sessionID ?? "" : sessionID) : nil
        return ActorRankPage(actors: actors, next: next)
    }

    static func reviewPage(_ root: [String: Any], seriesID: String, offset: Int) throws -> SeriesReviewPage {
        let data = try payload(root)
        let total = Int(ProtocolJSON.text(data["comment_cnt"])).flatMap { $0 >= 0 ? $0 : nil }
        let book = ProtocolJSON.dictionary(data["book_info"])
        if let bookID = ProtocolJSON.identifier(book["book_id"]), bookID != seriesID { throw HGError.message("平台返回了其他剧集的剧评") }
        let rows: [[String: Any]]
        if let comments = data["comment"] as? [[String: Any]] { rows = comments }
        else if total == 0, !ProtocolJSON.bool(data["has_more"]) { rows = [] }
        else { throw HGError.message("剧评格式已变化") }
        var seen = Set<String>()
        let reviews = rows.compactMap { row -> SeriesReview? in
            if let status = row["status"], ProtocolJSON.text(status) != "1" { return nil }
            let group = ProtocolJSON.text(row["group_id"])
            guard group.isEmpty || group == seriesID else { return nil }
            let id = ProtocolJSON.text(row["comment_id"])
            let text = ["text", "content", "comment_text", "comment_content"].lazy.map { richText(row[$0]) }.first { !$0.isEmpty } ?? ""
            guard !id.isEmpty, id.count <= 120, !text.isEmpty, seen.insert(id).inserted else { return nil }
            let author = ProtocolJSON.text(ProtocolJSON.dictionary(row["user_info"])["user_name"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let timestamp = ProtocolJSON.integer(row["create_timestamp"])
            return SeriesReview(id: id, author: author.isEmpty ? "红果用户" : String(author.prefix(60)), text: String(text.prefix(2000)),
                                date: timestamp > 0 ? Date(timeIntervalSince1970: Double(timestamp > 10_000_000_000 ? timestamp / 1000 : timestamp)) : nil,
                                score: score(row["score"]), likes: max(0, ProtocolJSON.integer(row["digg_count"])))
        }
        let next = data["next_offset"].map { ProtocolJSON.integer($0) } ?? offset + rows.count
        // A page may contain only moderated or image-only reviews. Keep its valid continuation available.
        let hasMore = ProtocolJSON.bool(data["has_more"]) && !rows.isEmpty && next > offset && next <= 1_000_000
        return SeriesReviewPage(reviews: reviews, total: total, averageScore: score(book["score"]), nextOffset: hasMore ? next : nil)
    }

    private static func score(_ input: Any?) -> Double? {
        guard let value = Double(ProtocolJSON.text(input)), value > 0, value <= 10 else { return nil }
        return value
    }

    private static func richText(_ value: Any?, depth: Int = 0) -> String {
        guard depth < 12 else { return "" }
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            if (trimmed.hasPrefix("{") || trimmed.hasPrefix("[{")), let object = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) {
                return richText(object, depth: depth + 1)
            }
            return trimmed
        }
        if let parts = value as? [Any] { return parts.map { richText($0, depth: depth + 1) }.joined() }
        if let object = value as? [String: Any] {
            for key in ["text", "content", "description"] {
                let result = richText(object[key], depth: depth + 1)
                if !result.isEmpty { return result }
            }
        }
        return ""
    }
}
