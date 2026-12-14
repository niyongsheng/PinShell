import AppKit
import PinShellCore

@MainActor
final class TemplateLibraryCardView: NSView {
    private let service: TemplateLibraryService
    private let row: TemplateLibraryService.Row

    var onOpenInstalled: (() -> Void)?

    private let primaryButton = NSButton(title: "", target: nil, action: nil)
    private let downloadSpinner = NSProgressIndicator()
    /// 仅图标形态的主按钮（未安装时的下载按钮）保留动作名作为 tooltip。
    private var iconOnlyActionTitle: String?
    /// 图标形态下把按钮固定成和「更多」一致的 22×22 点击区域。
    private var iconButtonConstraints: [NSLayoutConstraint] = []
    private lazy var menuButton = makeIconButton(
        symbol: "ellipsis.circle",
        accessibilityLabel: NSLocalizedString("library.menu.more", comment: ""),
        target: self,
        action: #selector(menuTapped))

    init(service: TemplateLibraryService, row: TemplateLibraryService.Row) {
        self.service = service
        self.row = row
        super.init(frame: .zero)
        build()
        configure()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func build() {
        let categoryStyle = ConsoleTheme.categoryStyle(for: row.entry.category)
        let iconTile = SettingsIconTile(
            symbol: categoryStyle.symbol,
            tint: categoryStyle.tint,
            size: 30)

        let titleLabel = NSTextField(labelWithString: row.localizedName)
        titleLabel.font = ConsoleTheme.Font.rowTitle
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let descriptionLabel = NSTextField(wrappingLabelWithString: row.localizedDescription)
        descriptionLabel.font = ConsoleTheme.Font.caption
        descriptionLabel.textColor = .secondaryLabelColor
        descriptionLabel.maximumNumberOfLines = 2
        descriptionLabel.lineBreakMode = .byWordWrapping
        descriptionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let metaRow = buildMetaRow()

        let textStack = NSStackView(views: [titleLabel, descriptionLabel, metaRow])
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        descriptionLabel.widthAnchor.constraint(lessThanOrEqualTo: textStack.widthAnchor).isActive = true

        primaryButton.bezelStyle = .rounded
        primaryButton.controlSize = .small
        primaryButton.target = self
        primaryButton.action = #selector(primaryTapped)
        primaryButton.setContentHuggingPriority(.required, for: .horizontal)
        primaryButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        downloadSpinner.style = .spinning
        downloadSpinner.controlSize = .small
        downloadSpinner.isIndeterminate = true
        downloadSpinner.isDisplayedWhenStopped = false
        downloadSpinner.isHidden = true
        downloadSpinner.translatesAutoresizingMaskIntoConstraints = false
        primaryButton.addSubview(downloadSpinner)
        NSLayoutConstraint.activate([
            downloadSpinner.centerXAnchor.constraint(equalTo: primaryButton.centerXAnchor),
            downloadSpinner.centerYAnchor.constraint(equalTo: primaryButton.centerYAnchor),
            downloadSpinner.widthAnchor.constraint(equalToConstant: 14),
            downloadSpinner.heightAnchor.constraint(equalToConstant: 14),
        ])

        let buttonRow = NSStackView(views: [primaryButton, menuButton])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 6
        buttonRow.alignment = .centerY
        buttonRow.setContentHuggingPriority(.required, for: .horizontal)

        // 弹性占位把右侧操作推到行右缘
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [iconTile, textStack, spacer, buttonRow])
        stack.orientation = .horizontal
        stack.spacing = 12
        stack.alignment = .centerY
        stack.edgeInsets = NSEdgeInsets(top: 10, left: ConsoleTheme.Space.rowInset,
                                        bottom: 10, right: ConsoleTheme.Space.rowInset)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 64),
            textStack.widthAnchor.constraint(greaterThanOrEqualToConstant: 160),
        ])
    }

    private func configure() {
        let evaluation = row.evaluation
        let readOnly = row.sourceIsReadOnly || service.stateReadOnly

        if evaluation.needsNewerApp {
            // 禁用态会把标题整体压暗，蓝底上几乎看不见；改为可点击的升级入口，
            // 点击走 App 更新检查，而不是尝试安装模板。
            setButtonTitle(String(
                format: NSLocalizedString("library.action.requires", comment: ""),
                row.entry.minimumAppVersion),
                tone: .action)
            primaryButton.isEnabled = true
        } else if evaluation.installState == .installed && !evaluation.updateAvailable {
            setButtonTitle(NSLocalizedString("library.action.open", comment: ""),
                           tone: .success)
            primaryButton.isEnabled = true
        } else if evaluation.installState == .unmanagedLocal {
            let enabled = !service.isInstalling && !readOnly
            setButtonTitle(NSLocalizedString("library.action.replace", comment: ""),
                           tone: enabled ? .warning : .neutral)
            primaryButton.isEnabled = enabled
        } else if evaluation.installState == .notInstalled {
            setButtonTitle(NSLocalizedString("library.action.get", comment: ""),
                           tone: .action,
                           symbol: "icloud.and.arrow.down")
            primaryButton.isEnabled = !service.isInstalling && !readOnly
        } else {
            let enabled = !service.isInstalling && !readOnly
            setButtonTitle(NSLocalizedString(
                evaluation.isRepair ? "library.action.repair" : "library.action.update",
                comment: ""),
                tone: enabled ? (evaluation.isRepair ? .warning : .action) : .neutral)
            primaryButton.isEnabled = enabled
        }

        // 状态提示收进按钮 tooltip，卡片上只保留一个可操作按钮。
        if evaluation.needsNewerApp {
            let hint = String(
                format: NSLocalizedString("library.action.requiresHint", comment: ""),
                row.entry.minimumAppVersion)
            primaryButton.toolTip = hint
            primaryButton.setAccessibilityLabel(hint)
        } else {
            primaryButton.toolTip = iconOnlyActionTitle ?? statusText(for: evaluation)
        }
        applyInstallProgress()

        let category = service.categoryName(for: row.entry.category)
        toolTip = [row.localizedName, category, "v\(row.entry.version)",
                   row.isOfficialSource ? "" : row.sourceDisplayName]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    /// 正在安装当前模板时，把图标按钮变成内联 spinner；完成后短暂显示对勾。
    private func applyInstallProgress() {
        guard let progress = service.progress,
              progress.templateID == row.entry.id else {
            downloadSpinner.stopAnimation(nil)
            downloadSpinner.isHidden = true
            return
        }

        let phaseText = installPhaseText(progress.phase)
        primaryButton.isEnabled = false
        primaryButton.toolTip = phaseText
        primaryButton.setAccessibilityLabel(phaseText)

        if progress.phase == .done {
            downloadSpinner.stopAnimation(nil)
            downloadSpinner.isHidden = true
            setProgressIcon("checkmark.circle.fill", tint: .systemGreen)
            return
        }

        setProgressIcon(nil, tint: ConsoleTheme.Color.accent)
        downloadSpinner.isHidden = false
        downloadSpinner.startAnimation(nil)
    }

    /// 安装期间把主按钮固定成 22×22 图标位，避免文字按钮和图标按钮来回跳布局。
    private func setProgressIcon(_ symbol: String?, tint: NSColor) {
        NSLayoutConstraint.deactivate(iconButtonConstraints)
        iconButtonConstraints = [
            primaryButton.widthAnchor.constraint(equalToConstant: 22),
            primaryButton.heightAnchor.constraint(equalToConstant: 22),
        ]
        NSLayoutConstraint.activate(iconButtonConstraints)
        primaryButton.title = ""
        primaryButton.image = symbol.flatMap {
            NSImage(systemSymbolName: $0, accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(
                    pointSize: 16, weight: .regular))
        }
        primaryButton.imagePosition = .imageOnly
        primaryButton.imageScaling = .scaleProportionallyDown
        primaryButton.bezelStyle = .texturedRounded
        primaryButton.isBordered = false
        primaryButton.bezelColor = nil
        primaryButton.contentTintColor = tint
    }

    private func installPhaseText(_ phase: TemplateLibraryService.InstallPhase) -> String {
        switch phase {
        case .downloading:
            return NSLocalizedString("library.phase.downloading", comment: "")
        case .verifying:
            return NSLocalizedString("library.phase.verifying", comment: "")
        case .installing:
            return NSLocalizedString("library.phase.installing", comment: "")
        case .done:
            return NSLocalizedString("library.phase.done", comment: "")
        }
    }

    private func statusText(for evaluation: TemplateLibraryEvaluation) -> String {
        let key: String
        if evaluation.needsNewerApp {
            key = "library.state.incompatible"
        } else if evaluation.installState == .notInstalled {
            key = "library.state.notInstalled"
        } else if evaluation.installState == .unmanagedLocal {
            key = "library.state.local"
        } else if evaluation.isIgnored {
            key = "library.state.ignored"
        } else if evaluation.isEdited {
            key = "library.state.edited"
        } else if evaluation.updateAvailable {
            key = evaluation.isRepair ? "library.state.repair" : "library.state.update"
        } else {
            key = "library.state.installed"
        }
        return NSLocalizedString(key, comment: "")
    }

    private func buildMetaRow() -> NSView {
        let version = makeMetaLabel("v\(row.entry.version)", mono: true)
        let categoryName = service.categoryName(for: row.entry.category)
        let category = makeMetaLabel(categoryName, mono: false)
        category.isHidden = categoryName.isEmpty

        let categoryDot = makeMetaSeparator()
        categoryDot.isHidden = categoryName.isEmpty

        let sizeText = row.entry.preview.map { "\($0.width ?? 0)×\($0.height ?? 0)" } ?? ""
        let size = makeMetaLabel(sizeText, mono: true)
        let sizeDot = makeMetaSeparator()
        size.isHidden = sizeText.isEmpty
        sizeDot.isHidden = sizeText.isEmpty

        // 附加来源的模板标注来源，避免和官方库同名模板混淆。
        let sourceName = row.isOfficialSource ? "" : row.sourceDisplayName
        let source = makeMetaLabel(sourceName, mono: false)
        let sourceDot = makeMetaSeparator()
        source.isHidden = sourceName.isEmpty
        sourceDot.isHidden = sourceName.isEmpty
        source.toolTip = row.source.url.absoluteString

        let row = NSStackView(views: [version, categoryDot, category, sizeDot, size,
                                     sourceDot, source])
        row.orientation = .horizontal
        row.spacing = 5
        row.alignment = .centerY
        return row
    }

    private func makeMetaLabel(_ text: String, mono: Bool) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = mono ? ConsoleTheme.Font.monoMeta : ConsoleTheme.Font.caption
        label.textColor = .tertiaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        return label
    }

    private func makeMetaSeparator() -> NSTextField {
        let label = NSTextField(labelWithString: "·")
        label.font = ConsoleTheme.Font.caption
        label.textColor = .tertiaryLabelColor
        return label
    }

    private enum InstallTone {
        case action
        case success
        case warning
        /// 系统默认（中性）按钮：用于禁用态，避免彩色底压暗后文字不可读。
        case neutral
    }

    private func setButtonTitle(_ title: String, tone: InstallTone, symbol: String? = nil) {
        iconOnlyActionTitle = symbol == nil ? nil : title
        primaryButton.title = symbol == nil ? title : ""
        primaryButton.setAccessibilityLabel(title)
        NSLayoutConstraint.deactivate(iconButtonConstraints)

        guard let symbol else {
            // 文字按钮：恢复系统圆角边框与状态色。
            iconButtonConstraints = []
            primaryButton.image = nil
            primaryButton.imagePosition = .noImage
            primaryButton.bezelStyle = .rounded
            primaryButton.isBordered = true
            primaryButton.contentTintColor = nil
            switch tone {
            case .action:
                primaryButton.bezelColor = ConsoleTheme.Color.accent
            case .success, .neutral:
                primaryButton.bezelColor = nil
            case .warning:
                primaryButton.bezelColor = ConsoleTheme.Color.warning
            }
            return
        }

        // 图标按钮：只留一个蓝色下载图标，和右侧「更多」同一视觉层级。
        iconButtonConstraints = [
            primaryButton.widthAnchor.constraint(equalToConstant: 22),
            primaryButton.heightAnchor.constraint(equalToConstant: 22),
        ]
        NSLayoutConstraint.activate(iconButtonConstraints)
        primaryButton.image = NSImage(systemSymbolName: symbol,
                                      accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 16,
                                                                 weight: .regular))
        primaryButton.imagePosition = .imageOnly
        primaryButton.imageScaling = .scaleProportionallyDown
        primaryButton.bezelStyle = .texturedRounded
        primaryButton.isBordered = false
        primaryButton.bezelColor = nil
        primaryButton.contentTintColor = ConsoleTheme.Color.accent
    }

    // MARK: - Actions

    @objc private func primaryTapped() {
        let evaluation = row.evaluation
        if evaluation.needsNewerApp {
            // 模板要求的 App 版本比当前高：引导用户检查 App 更新。
            NotificationCenter.default.post(name: .pinshellCheckForUpdatesRequested, object: nil)
            return
        }
        if evaluation.installState == .installed && !evaluation.updateAvailable {
            onOpenInstalled?()
            return
        }

        let proceed: (TemplateLibraryService.ConflictDecision) -> Void = { [weak self] decision in
            guard let self else { return }
            Task { @MainActor in
                do {
                    try await self.service.install(self.row, conflict: decision)
                } catch {
                    self.showErrorAlert(error)
                }
            }
        }

        if service.conflictDecisionNeeded(for: row) {
            let alert = NSAlert()
            let edited = row.record != nil
            alert.messageText = NSLocalizedString(
                edited ? "library.conflict.editedTitle" : "library.conflict.unmanagedTitle",
                comment: "")
            alert.informativeText = NSLocalizedString(
                edited ? "library.conflict.editedInfo" : "library.conflict.unmanagedInfo",
                comment: "")
            alert.alertStyle = .warning
            alert.addButton(withTitle: NSLocalizedString("library.conflict.backup", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("library.conflict.replace", comment: ""))
            alert.addButton(withTitle: NSLocalizedString("library.conflict.cancel", comment: ""))
            let handler: (NSApplication.ModalResponse) -> Void = { response in
                switch response {
                case .alertFirstButtonReturn:
                    proceed(.backupAndInstall)
                case .alertSecondButtonReturn:
                    proceed(.replace)
                default:
                    proceed(.cancel)
                }
            }
            if let window {
                alert.beginSheetModal(for: window, completionHandler: handler)
            } else {
                handler(alert.runModal())
            }
        } else {
            proceed(.replace)
        }
    }

    @objc private func menuTapped() {
        let menu = NSMenu()
        let detail = NSMenuItem(title: NSLocalizedString("library.menu.details", comment: ""),
                                action: #selector(showDetails), keyEquivalent: "")
        detail.target = self
        menu.addItem(detail)

        let website = NSMenuItem(title: NSLocalizedString("library.menu.website", comment: ""),
                                 action: #selector(openWebsite), keyEquivalent: "")
        website.target = self
        menu.addItem(website)

        if row.evaluation.updateAvailable && !row.evaluation.isIgnored {
            let ignore = NSMenuItem(
                title: String(format: NSLocalizedString("library.menu.ignore", comment: ""),
                              row.entry.version),
                action: #selector(ignoreVersion), keyEquivalent: "")
            ignore.target = self
            menu.addItem(ignore)
        }
        if row.evaluation.isIgnored {
            let unignore = NSMenuItem(title: NSLocalizedString("library.menu.unignore", comment: ""),
                                      action: #selector(unignoreVersion), keyEquivalent: "")
            unignore.target = self
            menu.addItem(unignore)
        }
        if row.evaluation.installState != .notInstalled {
            menu.addItem(.separator())
            let reveal = NSMenuItem(title: NSLocalizedString("library.menu.reveal", comment: ""),
                                    action: #selector(reveal), keyEquivalent: "")
            reveal.target = self
            menu.addItem(reveal)
        }

        menu.popUp(positioning: nil,
                   at: NSPoint(x: 0, y: menuButton.bounds.height + 4),
                   in: menuButton)
    }

    @objc private func showDetails() {
        let entry = row.entry
        var lines: [String] = []
        if let listing = row.localizedListing {
            if let tagline = listing.tagline, !tagline.isEmpty {
                lines.append(tagline)
            }
            if let highlights = listing.highlights, !highlights.isEmpty {
                lines.append(NSLocalizedString("library.detail.highlights", comment: ""))
                lines.append(contentsOf: highlights.map { "• \($0)" })
            }
        }
        if let author = entry.author {
            lines.append("")
            var line = "\(NSLocalizedString("library.detail.author", comment: "")) · \(author.name)"
            if let url = author.url {
                line += "\n\(url)"
            }
            lines.append(line)
        }
        if let notes = entry.changelogNotes(
            version: entry.version,
            preferredLanguages: LanguageTag.templatePreferredLanguages) {
            lines.append("")
            lines.append("\(NSLocalizedString("library.detail.changelog", comment: "")) · v\(entry.version)")
            lines.append(notes)
        }
        if let size = entry.preview {
            lines.append("")
            lines.append("v\(entry.version) · \(size.width ?? 0)×\(size.height ?? 0)")
        }

        let alert = NSAlert()
        alert.messageText = row.localizedName
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: NSLocalizedString("library.menu.website", comment: ""))
        let authorURL = entry.author?.url.flatMap { URL(string: $0) }
        if authorURL != nil {
            alert.addButton(withTitle: NSLocalizedString("library.detail.authorPage", comment: ""))
        }
        alert.addButton(withTitle: NSLocalizedString("library.detail.close", comment: ""))
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            service.openWebsite(for: row)
        } else if let authorURL, response == .alertSecondButtonReturn {
            NSWorkspace.shared.open(authorURL)
        }
    }

    @objc private func openWebsite() {
        service.openWebsite(for: row)
    }

    @objc private func ignoreVersion() {
        do {
            try service.ignore(row)
        } catch {
            showErrorAlert(error)
        }
    }

    @objc private func unignoreVersion() {
        do {
            try service.unignore(row)
        } catch {
            showErrorAlert(error)
        }
    }

    @objc private func reveal() {
        service.revealInFinder(row)
    }

    private func showErrorAlert(_ error: Error) {
        presentConsoleErrorAlert(error, in: window)
    }
}
