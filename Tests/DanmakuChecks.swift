// SPDX-License-Identifier: GPL-3.0-only
// Offline regression checks for parsing, timed display, visual settings and buffering.
import Foundation

func checkDanmakuLogic(signer: ProtocolSigner) async throws {
    // Emoji expansion: known codes, unknown codes kept, stickers dropped, plain text untouched.
    precondition(DanmakuEmoji.display("哈哈[大笑]") == "哈哈😄")
    precondition(DanmakuEmoji.display("[doge][666]") == "🐶🙌")
    precondition(DanmakuEmoji.display("[没见过的]") == "[没见过的]", "Unknown codes stay literal")
    precondition(DanmakuEmoji.display("前面\u{FFFC}贴纸") == "前面贴纸", "U+FFFC placeholders are dropped")
    precondition(DanmakuEmoji.display("普通文本不改") == "普通文本不改")
    precondition(DanmakuEmoji.display("[OPEN") == "[OPEN", "Unclosed bracket stays")
    precondition(DanmakuEmoji.display("[大笑") == "[大笑", "Missing close stays")
    // Case-insensitive lookup.
    precondition(DanmakuEmoji.display("[DOGE]") == "🐶")
    precondition(DanmakuEmoji.display("[飞吻][敬礼][求爆更][KISS][打call]") == "😘🫡🙏😘🙌")
    // Emoji cluster ranges: composite sequences stay one cluster for the stroke pass.
    let composite = DanmakuEmoji.display("[爱心]")
    let ranges = DanmakuEmoji.emojiRanges(in: composite)
    precondition(ranges.count == 1, "❤️ plus VS16 is one cluster")

    // Dedupe keeps the last of duplicate ids, sorts by offset.
    let duplicated = [
        Danmaku(id: "a", offsetMs: 3000, text: "first", diggCount: 0),
        Danmaku(id: "a", offsetMs: 3000, text: "second", diggCount: 1),
        Danmaku(id: "b", offsetMs: 1000, text: "early", diggCount: 0),
        Danmaku(id: "", offsetMs: 2000, text: "anon", diggCount: 0),
        Danmaku(id: "", offsetMs: 2000, text: "anon", diggCount: 0),
    ]
    let deduped = DanmakuRepository.dedupe(duplicated)
    precondition(deduped.count == 3, "Duplicate ids and anonymous rows collapse")
    precondition(deduped.first?.text == "early", "Sorted by offset")
    precondition(deduped.last?.text == "second", "Last write wins for a repeated id")

    // Risk-control cooldown: server JSON inside the message carries ban seconds (top-level keys).
    let cooldown = DanmakuRepository.cooldownSeconds("{\"min_ban_time\":7,\"max_ban_time\":30}")
    precondition(cooldown == 7, "min_ban_time wins when positive")
    precondition(DanmakuRepository.cooldownSeconds("plain text refusal") == 0, "Non-JSON message means no cooldown")
    precondition(DanmakuRepository.cooldownSeconds("{\"min_ban_time\":0,\"max_ban_time\":9}") == 9, "max used when min is zero")

    // Loader backoff ladder.
    precondition(DanmakuLoader.backoffSeconds(1) == 1)
    precondition(DanmakuLoader.backoffSeconds(2) == 4)
    precondition(DanmakuLoader.backoffSeconds(10) == 15)
    precondition(DanmakuRepository.randomInstallID().count == 16 && DanmakuRepository.randomInstallID().hasPrefix("1"))

    // Settings normalization clamps arbitrary integers from older stores.
    let clamped = DanmakuSettings(enabled: false, coverage: 99, font: -3, opacity: 80, effect: 7, speed: 2).normalized()
    precondition(clamped.coverage == DanmakuPrefs.coverageLabels.count - 1 && clamped.font == 0)
    precondition(clamped.opacity == 75, "80 snaps to the 75 step")
    precondition(clamped.effect == DanmakuPrefs.effectLabels.count - 1 && clamped.speed == 2)
    precondition(DanmakuPrefs.coveragePermille(DanmakuPrefs.coverageDefault) == 200, "1/4 stores as 200 permille")
    precondition(DanmakuPrefs.coverageFromPermille(133) == 0, "133 permille snaps back to 1/6")

    precondition(DanmakuBadge.label(19) == nil)
    let badges = [20: "20+", 99: "90+", 100: "100+", 456: "400+", 999: "900+",
                  1000: "1.0K", 3485: "3.5K", 10_000: "1.0W", 12_333: "1.2W"]
    for (count, label) in badges { precondition(DanmakuBadge.label(count) == label) }

    func row(_ offset: Any?, digg: Any? = nil) -> [String: Any] {
        var expand: [String: Any] = [:]
        expand["offset_time"] = offset
        var comment: [String: Any] = ["common": ["content": ["text": "开场"]], "expand": expand]
        if let digg { comment["stat"] = ["digg_count": digg] }
        return ["comment": comment]
    }
    precondition(DanmakuRepository.decodeComment(row(0))?.offsetMs == 0)
    precondition(DanmakuRepository.decodeComment(row("0"))?.offsetMs == 0)
    precondition(DanmakuRepository.decodeComment(row(1200, digg: 456))?.diggCount == 456, "Integer stat.digg_count must be parsed directly")
    precondition(DanmakuRepository.decodeComment(row(1200, digg: ["value": 120]))?.diggCount == 120, "Nested stat.digg_count.value fallback stays supported")
    for invalid: Any? in [nil, "no time", -1, false, NSNull()] {
        precondition(DanmakuRepository.decodeComment(row(invalid)) == nil)
    }

    // Repository protocol: full App headers, host rotation on empty reply, and one-time identity picking.
    @Sendable func windowPayload(start: Int64, next: Int64, count: Int, digg: Int = 45) -> Data {
        let items = (0..<count).map { i in
            #"{"comment":{"comment_id":"c\#(i)","common":{"content":{"text":"弹幕\#(i)"}},"expand":{"offset_time":\#(start + Int64(i) * 100)},"stat":{"digg_count":\#(digg)}}}"#
        }.joined(separator: ",")
        return Data(#"{"code":0,"data":{"data_list":[\#(items)],"common_list_info":{"cursor":"","has_more":false},"extra":{"next_query_danmaku_list_time":\#(next)}}}"#.utf8)
    }
    final class Recorder: @unchecked Sendable {
        var requests: [URLRequest] = []
        var candidateIndex = 0
    }
    @Sendable func testIdentity(_ iid: String) -> [String: String] {
        var d = DanmakuRepository.freshAnonymousDevice()
        d["iid"] = iid; d["device_id"] = "1000000000000099"
        return d
    }

    // 1. Headers & empty reply host rotation.
    let rotRecorder = Recorder()
    let rotRepo = DanmakuRepository(signer: signer, device: testIdentity("1000000000000001"), transport: { request in
        rotRecorder.requests.append(request)
        if rotRecorder.requests.count == 1 { return Data() }
        return windowPayload(start: 0, next: 30_000, count: 1, digg: 320)
    }, clock: { 0 }, nowMs: { 1_792_016_000_000 }, sleeper: { _ in })
    let rotWindow = try await rotRepo.window(seriesID: "123", vid: "999", durationMs: 120_000, startMs: 0)
    precondition(rotWindow.comments.count == 1 && rotWindow.comments[0].diggCount == 320)
    precondition(rotRecorder.requests.count == 2 && rotRecorder.requests[0].url?.host != rotRecorder.requests[1].url?.host)
    let req0 = rotRecorder.requests[0]
    precondition(req0.value(forHTTPHeaderField: "User-Agent") == DanmakuRepository.videoUserAgent)
    precondition(req0.value(forHTTPHeaderField: "x-tt-request-tag") == "t=0;n=0")
    precondition(req0.value(forHTTPHeaderField: "passport-sdk-version") == "50561")
    precondition(req0.value(forHTTPHeaderField: "sdk-version") == "2")
    precondition(req0.value(forHTTPHeaderField: "x-vc-bdturing-sdk-version") == "3.7.2.cn")
    precondition(req0.value(forHTTPHeaderField: "comment-source") == "601" && req0.value(forHTTPHeaderField: "server-channel") == "1000")
    precondition(URLComponents(url: req0.url!, resolvingAgainstBaseURL: false)?.queryItems?.contains { $0.name == "ts" } == true)

    // 2. Identity picking adopts richer candidate once and reuses it on later windows.
    let pickRecorder = Recorder()
    let pickRepo = DanmakuRepository(signer: signer, device: testIdentity("1000000000000001"), identityCandidates: {
        pickRecorder.candidateIndex += 1
        return testIdentity("200000000000000\(pickRecorder.candidateIndex)")
    }, transport: { request in
        pickRecorder.requests.append(request)
        let iid = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "iid" }?.value ?? ""
        let count = iid == "2000000000000001" ? 8 : 2
        return windowPayload(start: 0, next: 30_000, count: count)
    }, clock: { 0 }, nowMs: { 1_792_016_000_000 }, sleeper: { _ in })
    let picked = try await pickRepo.window(seriesID: "123", vid: "999", durationMs: 120_000, startMs: 0)
    precondition(picked.comments.count == 8 && pickRecorder.requests.count == 2)
    _ = try await pickRepo.window(seriesID: "123", vid: "999", durationMs: 120_000, startMs: 30_000)
    let laterIID = URLComponents(url: pickRecorder.requests.last!.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "iid" }?.value
    precondition(pickRecorder.requests.count == 3 && laterIID == "2000000000000001", "Winning identity must be reused without comparing again")

    // 3. Dense window (>=20) skips identity comparison entirely.
    let denseRecorder = Recorder()
    let denseRepo = DanmakuRepository(signer: signer, device: testIdentity("1000000000000001"), identityCandidates: {
        testIdentity("2000000000000002")
    }, transport: { request in
        denseRecorder.requests.append(request)
        return windowPayload(start: 0, next: 30_000, count: 25)
    }, clock: { 0 }, nowMs: { 1_792_016_000_000 }, sleeper: { _ in })
    let denseWindow = try await denseRepo.window(seriesID: "123", vid: "999", durationMs: 120_000, startMs: 0)
    precondition(denseWindow.comments.count == 25 && denseRecorder.requests.count == 1)
    var buffer = DanmakuBuffer()
    let opening = Danmaku(id: "zero", offsetMs: 0, text: "开场", diggCount: 0)
    let later = Danmaku(id: "later", offsetMs: 500, text: "稍后", diggCount: 100)
    let first = buffer.read(fromMs: 0, toMs: 300, lateFromMs: 0, previousCount: 0)
    precondition(first.comments.isEmpty)
    buffer.append([later, opening])
    let arrived = buffer.read(fromMs: 300, toMs: 500, lateFromMs: 0, previousCount: first.count)
    precondition(arrived.comments == [opening], "a delayed 0ms comment enters once at its current position")
    buffer.append([opening])
    let next = buffer.read(fromMs: 500, toMs: 600, lateFromMs: 0, previousCount: arrived.count)
    precondition(next.comments == [later] && next.count == 2, "half-open frames include the exact lower bound")
    buffer.append([Danmaku(id: "old", offsetMs: 100, text: "已过期", diggCount: 0)])
    let expired = buffer.read(fromMs: 10_100, toMs: 10_200, lateFromMs: 1200, previousCount: next.count)
    precondition(expired.comments.isEmpty)
    precondition(buffer.read(fromMs: 600, toMs: 700, lateFromMs: 0, previousCount: expired.count).comments.isEmpty)

    // A comment posted at 10 seconds enters at the right edge, then reaches the midpoint.
    precondition(DanmakuLayout.left(width: 390, positionMs: 10_000, anchorMs: 10_000, crossingMs: 9000) == 390)
    precondition(DanmakuLayout.left(width: 390, positionMs: 14_500, anchorMs: 10_000, crossingMs: 9000) == 195)
    precondition(DanmakuLayout.left(width: 844, positionMs: 14_500, anchorMs: 10_000, crossingMs: 9000) == 422)
    precondition(DanmakuLayout.left(width: 844, positionMs: 19_000, anchorMs: 10_000, crossingMs: 9000) == 0)
    precondition(DanmakuPrefs.gap(0) == 36 && DanmakuPrefs.gap(1) == 24)
    precondition(DanmakuLayout.trackCount(band: 100, pitch: 18 * DanmakuPrefs.linePitch(0)) == 4)
    precondition(DanmakuLayout.trackCount(band: 100, pitch: 18 * DanmakuPrefs.linePitch(1)) == 5)
    precondition(DanmakuSettings(density: 9).normalized().density == DanmakuPrefs.densityDefault)
    let domain = "HongguoTests.Danmaku." + UUID().uuidString
    let defaults = UserDefaults(suiteName: domain)!
    defer { defaults.removePersistentDomain(forName: domain) }
    precondition(DanmakuSettings.load(from: defaults) == DanmakuSettings())
    defaults.set(0, forKey: "danmaku_font")
    defaults.set(25, forKey: "danmaku_opacity")
    let legacy = DanmakuSettings.load(from: defaults)
    precondition(legacy.font == 0 && legacy.opacity == 25 && legacy.density == DanmakuPrefs.densityDefault)
    let customized = DanmakuSettings(enabled: false, coverage: 3, font: 4, opacity: 100, effect: 2, speed: 0, density: 0)
    customized.store(in: defaults)
    precondition(DanmakuSettings.load(from: defaults) == customized)

    print("PASS danmaku badges, density, clock units, late opening comments, resize progress and preferences")
    print("PASS danmaku logic: emoji expansion and clusters, dedupe order, cooldown parsing, backoff ladder, settings clamps, permille round trip")
}
