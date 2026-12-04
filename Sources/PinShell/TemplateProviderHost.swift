import Foundation
import PinShellCore

/// 模板声明的原生数据 source。生命周期由 TemplateProviderHost 统一管理：
/// 只在模板可见时运行，隐藏/切换模板/重载时停止。
protocol TemplateDataProvider: AnyObject {
    var identifier: String { get }
    func start(emit: @escaping (String, JSONValue) -> Void)
    func stop()
}

/// 原生 provider 注册表。模板通过 `<meta name="pinshell:provider">` 声明需要的能力；
/// provider 名必须已注册，未知名称会被忽略，不会执行模板中的任意代码。
final class TemplateProviderHost {
    private var providers: [String: TemplateDataProvider] = [:]
    private var active: Set<String> = []
    var onEvent: ((String, JSONValue) -> Void)?

    var activeIdentifiers: [String] { active.sorted() }

    func register(_ provider: TemplateDataProvider) {
        providers[provider.identifier] = provider
    }

    /// `declared` 来自当前模板元数据；`running` 通常为「页面已加载且窗口可见」。
    func update(declared: [String], running: Bool) {
        let desired = running
            ? Set(declared).intersection(providers.keys)
            : []
        for identifier in active.subtracting(desired) {
            providers[identifier]?.stop()
        }
        for identifier in desired.subtracting(active) {
            guard let provider = providers[identifier] else { continue }
            provider.start { [weak self, weak provider] name, data in
                guard let self, let provider, self.active.contains(provider.identifier) else {
                    return
                }
                self.onEvent?(name, data)
            }
        }
        active = desired
    }
}

/// system-monitor 的原生数据源：每 2 秒采样一次并通过 system:stats 推给页面。
final class SystemStatsProvider: TemplateDataProvider {
    let identifier = "system-stats"

    private let queue = DispatchQueue(label: "com.pinshell.system-stats", qos: .utility)
    private let sampler = SystemStatsSampler()
    private var timer: DispatchSourceTimer?
    private var running = false
    private var emit: ((String, JSONValue) -> Void)?

    func start(emit: @escaping (String, JSONValue) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopLocked()
            self.emit = emit
            self.running = true
            self.sampler.reset()

            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(
                deadline: .now() + .milliseconds(800),
                repeating: .seconds(2),
                leeway: .milliseconds(100)
            )
            timer.setEventHandler { [weak self] in
                self?.tick()
            }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopLocked()
        }
    }

    private func stopLocked() {
        running = false
        timer?.cancel()
        timer = nil
        emit = nil
    }

    private func tick() {
        guard running, let emit else { return }
        let value = JSONValue(any: sampler.snapshot().dictionary())
        DispatchQueue.main.async {
            emit("system:stats", value)
        }
    }
}
