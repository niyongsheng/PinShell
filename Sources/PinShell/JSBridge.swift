import AppKit
import WebKit
import PinShellCore

/// HTML ↔ 原生桥：
/// - documentStart 注入 window.pinshell；
/// - 通过 WKScriptMessageHandler 接收页面指令；
/// - 页面 emit 的事件转发给 ControlServer（CLI listen）。
final class JSBridge: NSObject, WKScriptMessageHandler {
    weak var controller: OverlayWindowController?

    private static let maxMessageBytes = 64 * 1024

    static func injectionScript(appLanguage: String,
                                languages: [String],
                                templateLanguage: String?,
                                providers: [String],
                                capabilities: [String],
                                session: String,
                                initialState: JSONValue) -> String {
        let escapedLanguage = JSLiteral.string(appLanguage)
        let languagesJSON = JSLiteral.strings(languages)
        let providersJSON = JSLiteral.strings(providers)
        let capabilitiesJSON = JSLiteral.strings(capabilities)
        let notificationsDeclared = capabilities.contains("notifications") ? "true" : "false"
        let templateLanguageJSON = templateLanguage.map(JSLiteral.string) ?? "null"
        let sessionJSON = JSLiteral.string(session)
        let initialStateJSON = ControlWire.jsonText(initialState)
        return #"""
    (function () {
      if (window.pinshell) { return; }
      function post(payload) {
        try { window.webkit.messageHandlers.pinshell.postMessage(payload); } catch (e) {}
      }
      function clone(value) {
        try { return JSON.parse(JSON.stringify(value)); } catch (e) { return value; }
      }
      function mergePatch(target, patch) {
        if (patch === null || typeof patch !== 'object' || Array.isArray(patch)) {
          return patch;
        }
        var base = (target && typeof target === 'object' && !Array.isArray(target))
          ? target : {};
        for (var key in patch) {
          if (!Object.prototype.hasOwnProperty.call(patch, key)) { continue; }
          if (patch[key] === null) { delete base[key]; }
          else { base[key] = mergePatch(base[key], patch[key]); }
        }
        return base;
      }
      var session = \#(sessionJSON);
      var state = \#(initialStateJSON);
      var notificationSeq = 0;
      var notificationPending = {};
      var notificationsDeclared = \#(notificationsDeclared);
      function notificationRequest(op, options) {
        if (!notificationsDeclared) {
          return Promise.resolve({ ok: false, reason: 'unsupported' });
        }
        return new Promise(function (resolve) {
          var id = String(++notificationSeq);
          notificationPending[id] = resolve;
          post({ action: 'notification', op: op, id: id, options: clone(options || {}) });
        });
      }
      window.__pinshellNotificationResult = function (id, resultJson) {
        var resolve = notificationPending[id];
        if (!resolve) { return; }
        delete notificationPending[id];
        var result = resultJson;
        try { result = JSON.parse(resultJson); } catch (e) {
          result = { ok: false, reason: 'invalid-response' };
        }
        resolve(result);
      };
      var notifications = {
        supported: notificationsDeclared,
        permission: function () { return notificationRequest('permission', {}); },
        requestPermission: function () { return notificationRequest('requestPermission', {}); },
        send: function (options) { return notificationRequest('send', options); },
        schedule: function (options) { return notificationRequest('schedule', options); },
        cancel: function (id) { return notificationRequest('cancel', { id: String(id) }); },
        cancelAll: function () { return notificationRequest('cancelAll', {}); },
        pending: function () { return notificationRequest('pending', {}); }
      };
      var pinshell = {
        version: '3',
        session: session,
        language: \#(escapedLanguage),
        languages: \#(languagesJSON),
        providers: \#(providersJSON),
        capabilities: \#(capabilitiesJSON),
        templateLanguage: \#(templateLanguageJSON),
        getState: function () {
          return clone(state);
        },
        setState: function (next) {
          state = clone((next && typeof next === 'object') ? next : {});
          post({ action: 'setState', state: state });
          return clone(state);
        },
        patchState: function (patch) {
          state = mergePatch(state, patch);
          post({ action: 'patchState', patch: patch });
          return clone(state);
        },
        ready: function (data) { pinshell.emit('ui:ready', data); },
        input: function (data) { pinshell.emit('ui:input', data); },
        submit: function (data) { pinshell.emit('ui:submit', data); },
        cancel: function (data) { pinshell.emit('ui:cancel', data); },
        message: function (data) { pinshell.emit('ui:message', data); },
        setSize: function (width, height) {
          post({ action: 'setSize', width: Number(width), height: Number(height) });
        },
        setPosition: function (x, y) {
          if (typeof x === 'string') {
            post({ action: 'setPosition', anchor: x });
          } else {
            post({ action: 'setPosition', x: Number(x), y: Number(y) });
          }
        },
        setPassthrough: function (enabled) {
          post({ action: 'setPassthrough', enabled: !!enabled });
        },
        setOpacity: function (value) {
          post({ action: 'setOpacity', value: Number(value) });
        },
        setRadius: function (value) {
          post({ action: 'setRadius', value: Number(value) });
        },
        emit: function (name, data) {
          post({ action: 'emit', name: String(name), data: data });
        },
        log: function () {
          post({ action: 'log', message: Array.prototype.map.call(arguments, String).join(' ') });
        },
        on: function (name, callback) {
          window.addEventListener('pinshell:event', function (event) {
            var detail = event.detail || {};
            if (detail.name === name && typeof callback === 'function') {
              callback(detail.data);
            }
          });
        },
        onLoad: function (callback) { pinshell.on('lifecycle:load', callback); },
        onShow: function (callback) { pinshell.on('lifecycle:show', callback); },
        onHide: function (callback) { pinshell.on('lifecycle:hide', callback); },
        onResize: function (callback) { pinshell.on('lifecycle:resize', callback); },
        onUnload: function (callback) { pinshell.on('lifecycle:unload', callback); },
        onLifecycle: function (name, callback) {
          pinshell.on('lifecycle:' + String(name), callback);
        }
      };
      pinshell.notifications = notifications;
      var fetchSeq = 0;
      var fetchPending = {};
      pinshell.fetch = function (url, options) {
        return new Promise(function (resolve, reject) {
          if (typeof url !== 'string' || !/^https:\/\//i.test(url)) {
            reject(new Error('pinshell.fetch: only https URLs are supported'));
            return;
          }
          var id = String(++fetchSeq);
          fetchPending[id] = { resolve: resolve, reject: reject };
          post({ action: 'fetch', id: id, url: url,
                 headers: (options && options.headers) || {} });
        });
      };
      window.__pinshellFetchResult = function (id, ok, body, error) {
        var pending = fetchPending[id];
        if (!pending) { return; }
        delete fetchPending[id];
        if (ok) { pending.resolve(body); }
        else { pending.reject(new Error(error || 'fetch failed')); }
      };
      window.pinshell = pinshell;
    })();
    """#
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame,
              let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }

        // 防止页面发送超大 payload 占满内存/通道
        if let data = try? JSONSerialization.data(withJSONObject: body),
           data.count > Self.maxMessageBytes {
            controller?.broadcast(.error("bridge message exceeds \(Self.maxMessageBytes) bytes"))
            return
        }

        let payload = JSONValue(any: body)
        switch action {
        case "setSize":
            guard let width = payload["width"]?.doubleValue,
                  let height = payload["height"]?.doubleValue else { return }
            controller?.setWindowSize(width: width, height: height)

        case "setPosition":
            if let anchor = payload["anchor"]?.stringValue,
               let position = WindowPosition.parse(anchor) {
                controller?.setWindowPosition(position)
            } else if let x = payload["x"]?.doubleValue,
                      let y = payload["y"]?.doubleValue {
                controller?.setWindowPosition(.absolute(x: x, y: y))
            }

        case "setPassthrough":
            if let enabled = payload["enabled"]?.boolValue {
                controller?.setPassthrough(enabled)
            }

        case "setOpacity":
            if let value = payload["value"]?.doubleValue {
                controller?.setWindowOpacity(value)
            }

        case "setRadius":
            if let value = payload["value"]?.doubleValue, value >= 0 {
                controller?.setWindowRadius(value)
            }

        case "emit":
            guard let name = payload["name"]?.stringValue, !name.isEmpty else { return }
            controller?.broadcast(.emit(name: String(name.prefix(256)),
                                        data: payload["data"] ?? .null))

        case "notification":
            guard let op = payload["op"]?.stringValue,
                  let requestID = payload["id"]?.stringValue,
                  !requestID.isEmpty,
                  requestID.count <= 64 else { return }
            controller?.handleNotificationRequest(
                op: op,
                requestID: requestID,
                options: payload["options"] ?? .object([:])
            )

        case "setState":
            controller?.setPanelState(payload["state"] ?? .object([:]))

        case "patchState":
            controller?.patchPanelState(payload["patch"] ?? .null)

        case "log":
            let text = payload["message"]?.stringValue ?? ""
            NSLog("PinShell JS: %@", text)
            controller?.broadcast(.log(String(text.prefix(4096))))

        case "fetch":
            guard let id = payload["id"]?.stringValue,
                  let rawURL = payload["url"]?.stringValue,
                  let url = URL(string: rawURL),
                  url.scheme?.lowercased() == "https",
                  url.host != nil else {
                if let id = payload["id"]?.stringValue {
                    controller?.resolveFetch(id: id, ok: false, body: "",
                                             error: "pinshell.fetch: invalid https URL")
                }
                return
            }
            var headers: [String: String] = [:]
            if let values = payload["headers"]?.objectValue {
                for (key, value) in values.prefix(20) {
                    if key.count <= 128, let string = value.stringValue, string.count <= 2048 {
                        headers[key] = string
                    }
                }
            }
            controller?.performFetch(id: id, url: url, headers: headers)

        default:
            NSLog("PinShell JS: unknown bridge action %@", action)
        }
    }
}

/// 把 Swift 值编码成可安全嵌入 JavaScript 的 JSON 字面量。
enum JSLiteral {
    static func string(_ value: String) -> String {
        ControlWire.jsonText(.string(value))
    }

    static func strings(_ values: [String]) -> String {
        ControlWire.jsonText(.array(values.map { .string($0) }))
    }
}
