import AppKit
import Foundation
import UserNotifications
import PinShellCore

/// 当前模板的通知作用域。key 使用模板文件名，保证同一模板在重载、切换、
/// App 重启后仍能认领自己的排期；agent 推送的临时 HTML 不属于用户模板，不开放通知。
struct TemplateNotificationContext {
    let key: String
    let title: String
    let url: URL
}

/// 模板系统通知的原生托管：
/// - 声明式 capability 的运行时实现（用户同意 + macOS 授权）；
/// - 立即投递与系统排期（默认跨 hide / 模板切换 / App 退出；会话型模板切换时清理）；
/// - 每模板限额、内容截断与作用域隔离；
/// - 点击通知后回到所属模板。
final class TemplateNotificationCenter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = TemplateNotificationCenter()

    /// 通知点击/动作激活：由 AppDelegate 路由到 OverlayWindowController。
    /// App 被通知拉起时，响应可能早于 AppDelegate 完成装配，先缓冲再补发。
    var onActivate: ((_ templateKey: String, _ event: String, _ data: JSONValue) -> Void)? {
        didSet { flushPendingActivations() }
    }
    weak var windowController: OverlayWindowController?

    private let center = UNUserNotificationCenter.current()
    private let defaults = UserDefaults.standard

    private let consentPrefix = "templateNotifications.consent."
    private let minSendInterval: TimeInterval = 5
    private let maxPendingPerTemplate = 16
    private let maxPendingTotal = 60
    private let maxDataBytes = 4 * 1024
    private var lastSend: [String: Date] = [:]
    private var pendingActivations: [(String, String, JSONValue)] = []
    /// 排期是异步的（授权、配额查询）；取消/新排期会让旧请求失效，避免取消后又被补投。
    private var scheduleGeneration: [String: Int] = [:]

    enum Consent: String {
        case granted
        case denied
    }

    private struct ParsedNotification {
        var id: String
        var title: String
        var subtitle: String
        var body: String
        var sound: Bool
        var data: JSONValue
        var hasData: Bool
        var afterSeconds: Double?
        var fireDate: Date?
    }

    private override init() {
        super.init()
    }

    /// 必须在 App 启动早期调用，才能接收「由通知点击拉起 App」的响应。
    func installAsDelegate() {
        center.delegate = self
    }

    // MARK: - Bridge 入口

    func handle(op: String,
                options: JSONValue,
                context: TemplateNotificationContext,
                completion: @escaping (JSONValue) -> Void) {
        switch op {
        case "permission":
            permission(context: context, completion: completion)
        case "requestPermission":
            // 模板里的显式开启动作可以重新询问一次之前拒绝过的模板同意。
            if consent(for: context.key) == .denied {
                setConsent(nil, for: context.key)
            }
            ensureAuthorized(context: context) { reason in
                if let reason {
                    completion(Self.failure(reason))
                } else {
                    completion(Self.success(["template": .string("granted")]))
                }
            }
        case "send":
            send(options: options, context: context, completion: completion)
        case "schedule":
            schedule(options: options, context: context, completion: completion)
        case "cancel":
            guard let id = options["id"]?.stringValue, Self.isValidID(id) else {
                completion(Self.failure("invalid-id"))
                return
            }
            cancel(templateKey: context.key, id: id)
            completion(Self.success())
        case "cancelAll":
            cancelAll(templateKey: context.key)
            completion(Self.success())
        case "pending":
            pending(templateKey: context.key, completion: completion)
        default:
            completion(Self.failure("unsupported-operation"))
        }
    }

    // MARK: - 立即通知

    private func send(options: JSONValue,
                      context: TemplateNotificationContext,
                      completion: @escaping (JSONValue) -> Void) {
        guard AppState.templateNotificationsEnabled else {
            completion(Self.failure("disabled"))
            return
        }
        guard consent(for: context.key) != .denied else {
            completion(Self.failure("template-denied"))
            return
        }
        guard let parsed = parse(options: options, context: context, requireID: false) else {
            completion(Self.failure("invalid-options"))
            return
        }
        if let last = lastSend[context.key],
           Date().timeIntervalSince(last) < minSendInterval {
            completion(Self.failure("rate-limited"))
            return
        }
        if parsed.hasData, Self.byteCount(parsed.data) > maxDataBytes {
            completion(Self.failure("invalid-data"))
            return
        }

        ensureAuthorized(context: context) { [weak self] reason in
            guard let self else { return }
            if let reason {
                completion(Self.failure(reason))
                return
            }
            self.lastSend[context.key] = Date()
            let request = UNNotificationRequest(
                identifier: Self.identifier(templateKey: context.key, id: parsed.id),
                content: self.content(parsed, context: context),
                trigger: nil
            )
            self.center.add(request) { error in
                DispatchQueue.main.async {
                    if let error {
                        NSLog("PinShell notification send failed: %@",
                              error.localizedDescription)
                        completion(Self.failure("delivery-failed"))
                    } else {
                        completion(Self.success(["id": .string(parsed.id)]))
                    }
                }
            }
        }
    }

    // MARK: - 系统排期

    private func schedule(options: JSONValue,
                          context: TemplateNotificationContext,
                          completion: @escaping (JSONValue) -> Void) {
        guard AppState.templateNotificationsEnabled else {
            completion(Self.failure("disabled"))
            return
        }
        guard consent(for: context.key) != .denied else {
            completion(Self.failure("template-denied"))
            return
        }
        guard let parsed = parse(options: options, context: context, requireID: true) else {
            completion(Self.failure("invalid-options"))
            return
        }
        if parsed.hasData, Self.byteCount(parsed.data) > maxDataBytes {
            completion(Self.failure("invalid-data"))
            return
        }
        guard let trigger = Self.trigger(for: parsed) else {
            completion(Self.failure("invalid-trigger"))
            return
        }
        let generation = nextScheduleGeneration(for: context.key)

        ensureAuthorized(context: context) { [weak self] reason in
            guard let self else { return }
            if let reason {
                completion(Self.failure(reason))
                return
            }
            let identifier = Self.identifier(templateKey: context.key, id: parsed.id)
            let request = UNNotificationRequest(
                identifier: identifier,
                content: self.content(parsed, context: context),
                trigger: trigger
            )
            self.center.getPendingNotificationRequests { requests in
                DispatchQueue.main.async {
                    let own = requests.filter {
                        ($0.content.userInfo["templateKey"] as? String) == context.key
                    }
                    let replacing = own.contains { $0.identifier == identifier }
                    guard replacing || own.count < self.maxPendingPerTemplate else {
                        completion(Self.failure("pending-limit"))
                        return
                    }
                    guard replacing || requests.count < self.maxPendingTotal else {
                        completion(Self.failure("system-limit"))
                        return
                    }
                    guard self.scheduleGeneration[context.key] == generation else {
                        completion(Self.failure("cancelled"))
                        return
                    }
                    self.center.add(request) { error in
                        DispatchQueue.main.async {
                            // 投递期间模板已被切换/取消：撤掉刚加入的请求，
                            // 否则会话型通知会在取消之后漏网。
                            guard self.scheduleGeneration[context.key] == generation else {
                                self.center.removePendingNotificationRequests(
                                    withIdentifiers: [identifier]
                                )
                                completion(Self.failure("cancelled"))
                                return
                            }
                            if let error {
                                NSLog("PinShell notification schedule failed: %@",
                                      error.localizedDescription)
                                completion(Self.failure("delivery-failed"))
                            } else {
                                let fireAt = Self.fireDate(for: trigger)?
                                    .timeIntervalSince1970 ?? 0
                                completion(Self.success([
                                    "id": .string(parsed.id),
                                    "fireAt": .number(fireAt * 1000)
                                ]))
                            }
                        }
                    }
                }
            }
        }
    }

    private func cancel(templateKey: String, id: String) {
        _ = nextScheduleGeneration(for: templateKey)
        let identifier = Self.identifier(templateKey: templateKey, id: id)
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    func cancelAll(templateKey: String) {
        // 模板删除可能来自控制通道后台队列；排期代数只在主线程读写。
        if Thread.isMainThread {
            cancelAllOnMain(templateKey: templateKey)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.cancelAllOnMain(templateKey: templateKey)
            }
        }
    }

    /// `notifications-session` 模板离开当前页面：只取消待投递提醒，
    /// 已投递的条目继续留在通知中心。
    func cancelPending(templateKey: String) {
        let work = { [weak self] in
            guard let self else { return }
            _ = self.nextScheduleGeneration(for: templateKey)
            self.center.getPendingNotificationRequests { [weak self] requests in
                guard let self else { return }
                let identifiers = requests.filter {
                    ($0.content.userInfo["templateKey"] as? String) == templateKey
                }.map(\.identifier)
                guard !identifiers.isEmpty else { return }
                self.center.removePendingNotificationRequests(withIdentifiers: identifiers)
            }
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    /// 模板生命周期终结：取消通知并忘记同意记录，避免同名新模板继承旧权限。
    func forgetTemplate(templateKey: String) {
        let work = { [weak self] in
            guard let self else { return }
            self.cancelAllOnMain(templateKey: templateKey)
            self.setConsent(nil, for: templateKey)
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    private func cancelAllOnMain(templateKey: String) {
        _ = nextScheduleGeneration(for: templateKey)
        center.getPendingNotificationRequests { [weak self] requests in
            guard let self else { return }
            let identifiers = requests.filter {
                ($0.content.userInfo["templateKey"] as? String) == templateKey
            }.map(\.identifier)
            guard !identifiers.isEmpty else { return }
            self.center.removePendingNotificationRequests(withIdentifiers: identifiers)
        }
        center.getDeliveredNotifications { [weak self] notifications in
            guard let self else { return }
            let identifiers = notifications.filter {
                ($0.request.content.userInfo["templateKey"] as? String) == templateKey
            }.map(\.request.identifier)
            guard !identifiers.isEmpty else { return }
            self.center.removeDeliveredNotifications(withIdentifiers: identifiers)
        }
    }

    func cancelAllTemplates() {
        scheduleGeneration.removeAll()
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
    }

    private func nextScheduleGeneration(for templateKey: String) -> Int {
        let next = (scheduleGeneration[templateKey] ?? 0) + 1
        scheduleGeneration[templateKey] = next
        return next
    }

    private func pending(templateKey: String,
                         completion: @escaping (JSONValue) -> Void) {
        center.getPendingNotificationRequests { requests in
            let items: [JSONValue] = requests.compactMap { request in
                let userInfo = request.content.userInfo
                guard (userInfo["templateKey"] as? String) == templateKey else { return nil }
                var object: [String: JSONValue] = [:]
                object["id"] = .string(userInfo["notificationID"] as? String ?? "")
                object["title"] = .string(request.content.title)
                object["subtitle"] = .string(request.content.subtitle)
                object["body"] = .string(request.content.body)
                let fireAt = Self.fireDate(for: request.trigger)?
                    .timeIntervalSince1970 ?? 0
                object["fireAt"] = .number(fireAt * 1000)
                if let data = userInfo["data"], !(data is NSNull) {
                    object["data"] = JSONValue(any: data)
                }
                return .object(object)
            }.sorted { lhs, rhs in
                (lhs["fireAt"]?.doubleValue ?? 0) < (rhs["fireAt"]?.doubleValue ?? 0)
            }
            DispatchQueue.main.async {
                completion(Self.success(["notifications": .array(items)]))
            }
        }
    }

    // MARK: - 权限

    private func permission(context: TemplateNotificationContext,
                            completion: @escaping (JSONValue) -> Void) {
        center.getNotificationSettings { settings in
            DispatchQueue.main.async {
                completion(Self.success([
                    "system": .string(Self.systemStatus(settings.authorizationStatus)),
                    "template": .string(self.consent(for: context.key)?.rawValue ?? "unknown"),
                    "master": .bool(AppState.templateNotificationsEnabled)
                ]))
            }
        }
    }

    /// 系统授权状态（控制台展示用）。
    func systemAuthorization(completion: @escaping (String) -> Void) {
        center.getNotificationSettings { settings in
            DispatchQueue.main.async {
                completion(Self.systemStatus(settings.authorizationStatus))
            }
        }
    }

    /// nil 表示已授权；否则返回给页面的失败原因。
    private func ensureAuthorized(context: TemplateNotificationContext,
                                  completion: @escaping (String?) -> Void) {
        guard AppState.templateNotificationsEnabled else {
            completion("disabled")
            return
        }
        switch consent(for: context.key) {
        case .some(.denied):
            completion("template-denied")
            return
        case .some(.granted):
            break
        case .none:
            guard requestConsent(context: context) else {
                setConsent(.denied, for: context.key)
                completion("template-denied")
                return
            }
            setConsent(.granted, for: context.key)
        }

        center.getNotificationSettings { [weak self] settings in
            guard let self else { return }
            DispatchQueue.main.async {
                let status = settings.authorizationStatus
                if status == .denied {
                    completion("system-denied")
                    return
                }
                guard status == .notDetermined else {
                    completion(nil)
                    return
                }
                NSApp.activate(ignoringOtherApps: true)
                self.center.requestAuthorization(options: [.alert, .sound]) { granted, error in
                    DispatchQueue.main.async {
                        if granted {
                            completion(nil)
                        } else {
                            if let error {
                                NSLog("PinShell notification authorization failed: %@",
                                      error.localizedDescription)
                            }
                            completion(error == nil ? "system-denied" : "request-failed")
                        }
                    }
                }
            }
        }
    }

    /// 控制台里显式打开某个模板的通知时，顺手完成系统授权，避免首次触发时才弹窗。
    func requestSystemAuthorization(completion: @escaping (Bool) -> Void) {
        center.getNotificationSettings { [weak self] settings in
            guard let self else { return }
            DispatchQueue.main.async {
                switch settings.authorizationStatus {
                case .notDetermined:
                    NSApp.activate(ignoringOtherApps: true)
                    self.center.requestAuthorization(options: [.alert, .sound]) { granted, error in
                        if let error {
                            NSLog("PinShell notification authorization failed: %@",
                                  error.localizedDescription)
                        }
                        DispatchQueue.main.async { completion(granted) }
                    }
                case .denied:
                    completion(false)
                default:
                    completion(true)
                }
            }
        }
    }

    private func requestConsent(context: TemplateNotificationContext) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(
            format: NSLocalizedString("notifications.consent.title", comment: ""),
            context.title
        )
        alert.informativeText = NSLocalizedString("notifications.consent.body", comment: "")
        alert.addButton(withTitle: NSLocalizedString("notifications.consent.allow", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("notifications.consent.deny", comment: ""))
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: - 模板同意记录

    func consent(for templateKey: String) -> Consent? {
        guard let raw = defaults.string(forKey: consentPrefix + templateKey) else { return nil }
        return Consent(rawValue: raw)
    }

    func setConsent(_ consent: Consent?, for templateKey: String) {
        let key = consentPrefix + templateKey
        if let consent {
            defaults.set(consent.rawValue, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    // MARK: - 清理

    /// 启动时清理所属模板已不存在的排期/已投递通知（模板可能在 App 未运行时被删除）。
    func removeOrphanedNotifications() {
        let directory = TemplateStore.userTemplatesDirectory().standardizedFileURL
        let exists: (String) -> Bool = { key in
            FileManager.default.fileExists(
                atPath: directory.appendingPathComponent(key).path
            )
        }
        // 外部删除的模板不会再走 forgetTemplate；启动时顺手清掉失去文件的同意记录。
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix(consentPrefix) {
            let templateKey = String(key.dropFirst(consentPrefix.count))
            if !exists(templateKey) {
                defaults.removeObject(forKey: key)
            }
        }
        center.getPendingNotificationRequests { [weak self] requests in
            guard let self else { return }
            let identifiers = requests.filter {
                guard let key = $0.content.userInfo["templateKey"] as? String else {
                    return false
                }
                return !exists(key)
            }.map(\.identifier)
            guard !identifiers.isEmpty else { return }
            self.center.removePendingNotificationRequests(withIdentifiers: identifiers)
        }
        center.getDeliveredNotifications { [weak self] notifications in
            guard let self else { return }
            let identifiers = notifications.filter {
                guard let key = $0.request.content.userInfo["templateKey"] as? String else {
                    return false
                }
                return !exists(key)
            }.map(\.request.identifier)
            guard !identifiers.isEmpty else { return }
            self.center.removeDeliveredNotifications(withIdentifiers: identifiers)
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler:
                                    @escaping (UNNotificationPresentationOptions) -> Void) {
        let key = notification.request.content.userInfo["templateKey"] as? String
        // delegate 可能不在主线程；AppKit 窗口状态必须回主线程读。
        DispatchQueue.main.async {
            // 面板是 nonactivating 的，不能依赖 NSApp.isActive；只要该模板正显示在屏幕上，
            // 页面自身的完成态/提示音已经足够，不再重复弹横幅。
            let showingTemplate = (self.windowController?.isWindowVisible ?? false)
                && self.windowController?.currentTemplateKey == key
            completionHandler(showingTemplate ? [.list] : [.banner, .sound])
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let content = response.notification.request.content
        let userInfo = content.userInfo
        guard let templateKey = userInfo["templateKey"] as? String else {
            completionHandler()
            return
        }
        var payload: [String: JSONValue] = [
            "id": .string(userInfo["notificationID"] as? String ?? "")
        ]
        if let data = userInfo["data"] {
            payload["data"] = JSONValue(any: data)
        }

        let event: String
        switch response.actionIdentifier {
        case UNNotificationDefaultActionIdentifier:
            event = "notification:click"
        case UNNotificationDismissActionIdentifier:
            completionHandler()
            return
        default:
            event = "notification:action"
            payload["action"] = .string(response.actionIdentifier)
        }

        DispatchQueue.main.async {
            if let onActivate = self.onActivate {
                onActivate(templateKey, event, .object(payload))
            } else {
                self.pendingActivations.append((templateKey, event, .object(payload)))
            }
            completionHandler()
        }
    }

    private func flushPendingActivations() {
        guard let onActivate, !pendingActivations.isEmpty else { return }
        let pending = pendingActivations
        pendingActivations.removeAll()
        for activation in pending {
            onActivate(activation.0, activation.1, activation.2)
        }
    }

    // MARK: - 解析与编码

    private func parse(options: JSONValue,
                       context: TemplateNotificationContext,
                       requireID: Bool) -> ParsedNotification? {
        guard let object = options.objectValue else { return nil }
        let title = object["title"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !title.isEmpty else { return nil }

        let rawID = object["id"]?.stringValue
        let id: String
        if let rawID, !rawID.isEmpty {
            guard Self.isValidID(rawID) else { return nil }
            id = rawID
        } else {
            guard !requireID else { return nil }
            id = UUID().uuidString.lowercased()
        }

        let subtitle = object["subtitle"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSubtitle = (subtitle?.isEmpty == false) ? (subtitle ?? context.title)
            : context.title
        let body = object["body"]?.stringValue ?? ""
        let sound = object["sound"]?.boolValue ?? true
        let data = object["data"] ?? .null
        let hasData = object["data"] != nil

        var afterSeconds: Double?
        var fireDate: Date?
        if let trigger = object["trigger"]?.objectValue {
            if let after = trigger["after"]?.doubleValue {
                guard after.isFinite, after > 0 else { return nil }
                afterSeconds = after
            } else if let at = trigger["at"]?.doubleValue {
                guard at.isFinite else { return nil }
                // JS Date.now() 是毫秒；兼容秒级时间戳。
                let seconds = at > 1_000_000_000_000 ? at / 1000 : at
                let date = Date(timeIntervalSince1970: seconds)
                guard date > Date() else { return nil }
                fireDate = date
            }
        }

        return ParsedNotification(
            id: id,
            title: Self.clamp(title, 120),
            subtitle: Self.clamp(resolvedSubtitle, 120),
            body: Self.clamp(body, 800),
            sound: sound,
            data: data,
            hasData: hasData,
            afterSeconds: afterSeconds,
            fireDate: fireDate
        )
    }

    private func content(_ parsed: ParsedNotification,
                         context: TemplateNotificationContext) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = parsed.title
        content.subtitle = parsed.subtitle
        content.body = parsed.body
        if parsed.sound { content.sound = .default }
        content.threadIdentifier = "pin.\(context.key)"
        var userInfo: [String: Any] = [
            "templateKey": context.key,
            "templateTitle": context.title,
            "notificationID": parsed.id
        ]
        if parsed.hasData {
            userInfo["data"] = parsed.data.anyValue
        }
        content.userInfo = userInfo
        return content
    }

    private static func trigger(for parsed: ParsedNotification) -> UNNotificationTrigger? {
        if let seconds = parsed.afterSeconds {
            return UNTimeIntervalNotificationTrigger(
                timeInterval: max(seconds, 0.5), repeats: false
            )
        }
        if let date = parsed.fireDate {
            let components = Calendar.current.dateComponents(
                [.year, .month, .day, .hour, .minute, .second], from: date
            )
            return UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        }
        return nil
    }

    private static func identifier(templateKey: String, id: String) -> String {
        "pin.\(templateKey).\(id)"
    }

    private static func fireDate(for trigger: UNNotificationTrigger?) -> Date? {
        if let trigger = trigger as? UNTimeIntervalNotificationTrigger {
            return trigger.nextTriggerDate()
        }
        if let trigger = trigger as? UNCalendarNotificationTrigger {
            return trigger.nextTriggerDate()
        }
        return nil
    }

    private static func isValidID(_ id: String) -> Bool {
        !id.isEmpty
            && id.count <= 64
            && id.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil
    }

    private static func clamp(_ text: String, _ limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit))
    }

    private static func byteCount(_ value: JSONValue) -> Int {
        (try? JSONSerialization.data(withJSONObject: [value.anyValue]))?.count ?? Int.max
    }

    private static func systemStatus(_ status: UNAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "notDetermined"
        case .denied: return "denied"
        case .authorized: return "authorized"
        case .provisional: return "provisional"
        case .ephemeral: return "ephemeral"
        @unknown default: return "unknown"
        }
    }

    private static func success(_ fields: [String: JSONValue] = [:]) -> JSONValue {
        var object = fields
        object["ok"] = .bool(true)
        return .object(object)
    }

    private static func failure(_ reason: String) -> JSONValue {
        .object(["ok": .bool(false), "reason": .string(reason)])
    }

    // MARK: - 系统设置

    func openSystemNotificationSettings() {
        let addresses = [
            "x-apple.systempreferences:com.apple.Notifications-Settings.extension",
            "x-apple.systempreferences:com.apple.preference.notifications"
        ]
        for address in addresses {
            if let url = URL(string: address), NSWorkspace.shared.open(url) {
                return
            }
        }
    }
}
