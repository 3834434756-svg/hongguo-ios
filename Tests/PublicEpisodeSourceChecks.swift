// SPDX-License-Identifier: GPL-3.0-only
import Foundation

func checkPublicEpisodes() throws {
    try checkCommunityCatalog()
    let series = "7000000000000000001", first = "7000000000000000002", locked = "7000000000000000003"
    func page(vid: String = first, login: Bool = false, metadataID: String = first, seo: Bool = true) throws -> String {
        var loader: [String: Any] = [
            "isSuccess": true, "series_id": series, "vid": vid,
            "req": ["pcLoginRequired": login, "pcAuthenticatedPlayback": false],
            "seriesDetail": ["series_id": series, "accessible_episode_cnt": 1, "vid_list": [first, locked]],
            "publicVideoSeo": ["available": true, "seriesId": series, "itemId": metadataID,
                               "durationSeconds": 125.14, "width": 360, "height": 640]
        ]
        if !seo { loader.removeValue(forKey: "publicVideoSeo") }
        let bytes = try ProtocolJSON.data(["loaderData": ["player_(series_id)/(vid)/page": loader]])
        return "<script>_ROUTER_DATA = " + String(decoding: bytes, as: UTF8.self) + ";</script>"
    }
    func rejected<T>(_ reason: String, _ operation: () throws -> T) {
        do { _ = try operation(); preconditionFailure(reason) }
        catch { precondition(error is PublicEpisodeSource.Failure, reason) }
    }

    let info = try PublicEpisodeSource.episodeInfo(html: page(), seriesID: series, episodeID: first)
    precondition(info.duration == .declared(125.14) && info.definition.contains("360"))
    let unlisted = try PublicEpisodeSource.episodeInfo(html: page(seo: false), seriesID: series, episodeID: first)
    precondition(unlisted.duration == .unlisted)
    rejected("Page redirected to a different episode") {
        try PublicEpisodeSource.episodeInfo(html: page(), seriesID: series, episodeID: locked)
    }
    rejected("Series metadata advertises an inaccessible episode") {
        try PublicEpisodeSource.episodeInfo(html: page(vid: locked, metadataID: locked), seriesID: series, episodeID: locked)
    }
    rejected("Sign-in required") { try PublicEpisodeSource.episodeInfo(html: page(login: true), seriesID: series, episodeID: first) }
    rejected("Preview metadata is for a different episode") {
        try PublicEpisodeSource.episodeInfo(html: page(metadataID: locked), seriesID: series, episodeID: first)
    }

    let media = "https://v3-hgweb.qznovelvod.com/example.mp4"
    func read(_ url: String, expiry: Int = 1010, code: Int = 0) throws -> VideoTrack {
        let bytes = try ProtocolJSON.data(["base_resp": ["StatusCode": code], "main_url": url, "url_expire": expiry])
        return try PublicEpisodeSource.track(response: bytes, info: info, now: Date(timeIntervalSince1970: 1000))
    }
    let track = try read(media)
    precondition(track.url.absoluteString == media && track.expectedDuration == info.duration && !track.encrypted)
    rejected("Stale media URL") { try read(media, expiry: 995) }
    rejected("Nonzero guest status") { try read(media, code: 1) }
    for invalid in ["https://qznovelvod.com.example/video.mp4", "http://v3.qznovelvod.com/video.mp4",
                    "https://name@fqnovelvod.com/video.mp4", "https://127.0.0.1/video.mp4"] {
        rejected("Unexpected media origin") { try read(invalid) }
    }
}

private func checkCommunityCatalog() throws {
    func actor(_ id: String, _ name: String) -> [String: Any] {
        ["user_info": ["user_id": id, "base_info": ["user_name": name, "user_avatar": "http://example.com/actor.jpg"]]]
    }
    let people = [actor("", "无编号"), actor("999", "林夏"), actor("999", "林夏")]
    let selected: [String: Any] = [
        "is_selected": true, "selector_item_id": "ranklist_celebrity",
        "sub_cell_selector": ["outer_row": ["items": [["is_selected": true, "selector_item_id": ActorBoard.starlight.rawValue]]]]
    ]
    let view: [String: Any] = ["cell_selector": ["outer_row": ["items": [selected]]], "cell_data": [["ugc_user_data": people]]]
    let response: [String: Any] = ["code": 0, "data": ["cell_view": view, "has_more": true, "next_offset": 40]]
    let cursor = ActorRankCursor(offset: 20, sessionID: "previous")
    let actors = try CommunityCatalog.actorPage(response, board: .starlight, cursor: cursor)
    precondition(actors.actors.count == 1 && actors.actors[0].rank == 22 && actors.actors[0].avatar?.scheme == "https")
    precondition(actors.next == ActorRankCursor(offset: 40, sessionID: "previous"))
    let wrongBoard = try? CommunityCatalog.actorPage(response, board: .drama, cursor: cursor)
    precondition(wrongBoard == nil)
    let emptyBoard = try CommunityCatalog.actorPage(["code": 0, "data": ["cell_view": [:], "has_more": false, "next_offset": 0]],
                                                    board: .starlight, cursor: nil)
    precondition(emptyBoard.actors.isEmpty && emptyBoard.next == nil)
    let refusal = try? CommunityCatalog.actorPage(["code": 403, "data": [:]], board: .drama, cursor: nil)
    precondition(refusal == nil)

    let seriesID = "7111111"
    let review: [String: Any] = ["comment_id": "101", "group_id": seriesID, "text": #"[{"text":"好"},{"content":"看"}]"#,
                                 "score": 8.5, "digg_count": 2, "create_timestamp": 1_700_000_000_000]
    var other = review
    other["comment_id"] = "102"
    other["group_id"] = "7222222"
    var hidden = review
    hidden["status"] = 2
    let data: [String: Any] = ["comment": [review, review, other, hidden], "comment_cnt": "24",
                               "book_info": ["score": "9.3"], "has_more": true, "next_offset": 20]
    let page = try CommunityCatalog.reviewPage(["code": 0, "data": data], seriesID: seriesID, offset: 0)
    precondition(page.reviews.count == 1 && page.reviews[0].text == "好看" && page.reviews[0].likes == 2)
    precondition(page.reviews[0].date?.timeIntervalSince1970 == 1_700_000_000 && page.reviews[0].score == 8.5)
    precondition(page.total == 24 && page.averageScore == 9.3 && page.nextOffset == 20)
    let stale = try CommunityCatalog.reviewPage(["code": 0, "data": data], seriesID: seriesID, offset: 20)
    precondition(stale.nextOffset == nil)
    let malformed = try? CommunityCatalog.reviewPage(["code": 0, "data": [:]], seriesID: seriesID, offset: 0)
    precondition(malformed == nil)
    print("PASS catalog: actor boards, rank cursors, reviews, scores, pagination and service errors")
}
