import Foundation

/// Why a reply ended before the task did, shown as a card under it (instead of raw error text in the answer).
public struct AgentStopInfo: Codable, Equatable {
    public enum Kind: String, Codable, Equatable {
        /// The provider's safety / usage-policy filter. Never retried or routed to another model by the app.
        case policy
        case quota, auth, signInCopilot, signInClaude, network, tooLarge, model, empty, roundLimit, unfinished, error

        /// "Tiếp tục" makes sense: the work so far is fine, the model only has to carry on.
        public var canContinue: Bool { [.roundLimit, .unfinished, .network, .quota, .empty].contains(self) }
        /// The same request can simply be sent again.
        public var canRetry: Bool { [.quota, .auth, .network, .empty, .model, .error, .signInCopilot, .signInClaude].contains(self) }
        public var suggestsModelChange: Bool { [.quota, .auth, .tooLarge, .model, .empty].contains(self) }
    }

    public var kind: Kind
    public var title: String
    public var detail: String
    /// The provider's own words.
    public var raw: String

    public init(kind: Kind, title: String, detail: String, raw: String = "") {
        self.kind = kind
        self.title = title
        self.detail = detail
        self.raw = raw
    }

    // MARK: - Classification

    /// A provider refused on content grounds.
    public static func isPolicyRefusal(_ message: String) -> Bool {
        let text = message.lowercased()
        return ["usage guidelines", "usage policy", "usage policies", "content policy", "content_policy",
                "request blocked", "safety reasons", "content_filter", "content filter", "content management policy",
                "responsibleaipolicyviolation", "moderation", "was flagged", "flagged for", "blocked by safety",
                "violates our"].contains { text.contains($0) }
    }

    /// Stop reasons that mean "the filter cut the reply" (OpenAI, Anthropic, Gemini names).
    public static func isFilterStopReason(_ reason: String) -> Bool {
        ["content_filter", "content-filter", "safety", "recitation", "refusal", "prohibited_content", "blocklist",
         "spii", "image_safety"].contains(reason.lowercased())
    }

    /// HTTP-like status of an `error` object sent inside a stream (OpenRouter, Anthropic, OpenAI shapes); 0 = unknown.
    public static func streamErrorStatus(_ error: Any) -> Int {
        guard let object = error as? [String: Any] else { return 0 }
        if let code = (object["code"] as? NSNumber)?.intValue, (400...599).contains(code) { return code }
        if let code = object["code"] as? String, let number = Int(code), (400...599).contains(number) { return number }
        if let status = (object["status"] as? NSNumber)?.intValue, (400...599).contains(status) { return status }
        let label = [object["type"] as? String, object["code"] as? String, object["status"] as? String]
            .compactMap { $0?.lowercased() }.joined(separator: " ")
        if label.contains("rate_limit") || label.contains("resource_exhausted") || label.contains("insufficient_quota") { return 429 }
        if label.contains("overloaded") { return 529 }
        if label.contains("authentication") { return 401 }
        if label.contains("permission") { return 403 }
        if label.contains("server_error") || label.contains("api_error") || label.contains("internal") { return 500 }
        if label.contains("unavailable") { return 503 }
        return 0
    }

    /// A reply that ended without any end-of-stream signal is only continued when it visibly stops mid-way.
    public static func looksIncomplete(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return false }
        if trimmed.components(separatedBy: "```").count % 2 == 0 { return true }
        for tag in ["file_edit", "file_patch", "run_command", "new_terminal"] {
            if trimmed.components(separatedBy: "<" + tag).count > trimmed.components(separatedBy: "</" + tag + ">").count { return true }
        }
        return !".!?…:)]}\"'`>*_|。！？".contains(last) && !(last.unicodeScalars.first?.properties.isEmojiPresentation ?? false)
    }

    /// Claude Code says it has no usable sign-in (not signed in, expired).
    public static func isClaudeAuthFailure(_ message: String) -> Bool {
        let text = message.lowercased()
        return ["please run /login", "run `claude login`", "claude auth login", "invalid api key", "authentication_error",
                "oauth token has expired", "oauth token revoked", "not logged in", "invalid bearer token",
                "chưa đăng nhập"].contains { text.contains($0) }
    }

    /// `status` is the HTTP status when there is one, `urlError` the URLError code for a transport failure.
    public static func from(message: String, status: Int?, urlError: Int?, domain: String, code: Int,
                            provider: String, model: String) -> AgentStopInfo {
        let who = model.isEmpty ? provider : "\(provider) · \(model)"
        let lower = message.lowercased()
        func make(_ kind: Kind, _ title: String, _ detail: String) -> AgentStopInfo {
            AgentStopInfo(kind: kind, title: title, detail: detail, raw: String(message.prefix(2000)))
        }
        if domain == "Copilot" && code == 401 {
            return make(.signInCopilot, "GitHub Copilot chưa đăng nhập",
                        "Bấm Đăng nhập: app mở trang GitHub và sao chép mã sẵn. Xác nhận xong, tin nhắn này được gửi lại tự động.")
        }
        if domain == "Codex" && code == 401 {
            return make(.auth, "ChatGPT chưa đăng nhập",
                        "Mở Cấu hình AI › ChatGPT (Codex CLI) › Đăng nhập: app mở trang OpenAI và sao chép mã sẵn. Xong thì bấm Thử lại.")
        }
        if domain == "ClaudeCode" && isClaudeAuthFailure(message) {
            return make(.signInClaude, "Claude chưa đăng nhập",
                        "Đăng nhập ngay bên dưới: mở trang Claude, dán mã quay lại. Xong, tin nhắn này được gửi lại bằng Claude.")
        }
        if isPolicyRefusal(message) {
            return make(.policy, "Nhà cung cấp từ chối theo chính sách nội dung",
                        "\(who) chặn yêu cầu này theo chính sách sử dụng của họ. Đây không phải lỗi của app, và app không tự chuyển model để né. Nhà cung cấp xét yêu cầu cùng ngữ cảnh gửi kèm. Những gì đã làm trước đó vẫn được giữ.")
        }
        if status == 429 || lower.contains("rate limit") || lower.contains("quota") || lower.contains("usage limit") {
            return make(.quota, "Hết lượt / quá giới hạn tốc độ",
                        "\(who) đang giới hạn. Model miễn phí thường giới hạn theo phút và theo ngày: đợi một lát rồi Thử lại, hoặc chọn model khác.")
        }
        if status == 401 || status == 403 || lower.contains("authentication required") {
            return make(.auth, "Không được phép dùng model này",
                        "\(who): API key / đăng nhập không hợp lệ, hoặc tài khoản không có quyền dùng model này.")
        }
        if status == 413 || lower.contains("context length") || lower.contains("context_length") || lower.contains("too many tokens") {
            return make(.tooLarge, "Ngữ cảnh quá lớn",
                        "\(who) không nhận nổi lượng chữ này. Gõ /compact để tóm tắt hội thoại, hoặc chọn model có cửa sổ lớn hơn.")
        }
        if status == 404 || (lower.contains("model") && (lower.contains("not found") || lower.contains("not available") || lower.contains("not supported"))) {
            return make(.model, "Model không dùng được",
                        "\(who) không tồn tại hoặc tài khoản không có model này. Làm mới danh sách model rồi chọn lại.")
        }
        if urlError != nil || [408, 500, 502, 503, 504, 529].contains(status ?? 0) {
            return make(.network, "Mất kết nối hoặc máy chủ quá tải",
                        "Không nhận được trọn phản hồi từ \(who). Phần đã làm được giữ lại: bấm Tiếp tục.")
        }
        return make(.error, "Agent dừng vì lỗi", "\(who) trả về lỗi bên dưới.")
    }
}
