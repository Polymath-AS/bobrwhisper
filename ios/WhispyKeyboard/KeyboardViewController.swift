import SwiftUI
import UIKit

/// 100% public-API keyboard extension driving live dictation through App Group
/// shared state and CoreFoundation Darwin notifications (zero polling timers,
/// zero private selectors).
final class KeyboardViewController: UIInputViewController {
    private let viewModel = KeyboardViewModel()
    private var hostingController: UIHostingController<KeyboardView>?
    private var insertionTracker = LiveInsertionTracker()
    private var darwinTokens: [DarwinNotificationToken] = []
    private let startImpactFeedback = UIImpactFeedbackGenerator(style: .medium)
    private let lightImpactFeedback = UIImpactFeedbackGenerator(style: .light)
    private let warningFeedback = UINotificationFeedbackGenerator()

    override func viewDidLoad() {
        super.viewDidLoad()
        configureCallbacks()
        embedSwiftUIView()
        registerDarwinObservers()
        refreshFromSharedStore(applyTranscript: false)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        viewModel.needsInputModeSwitchKey = needsInputModeSwitchKey
        let fullAccess = hasFullAccess
        viewModel.hasFullAccess = fullAccess
        startImpactFeedback.prepare()
        lightImpactFeedback.prepare()
        warningFeedback.prepare()

        // Publish real keyboard presence + Full Access status so onboarding and
        // Settings detect Whispy Keyboard immediately and proactively warm host.
        let nowMs = SharedLiveSnapshot.nowUnixMs()
        KeyboardSharedState.updateSnapshot { snapshot in
            snapshot.keyboardFullAccessGranted = fullAccess
            snapshot.keyboardLastSeenUnixMs = nowMs
        }

        refreshFromSharedStore(applyTranscript: false)
        updateUndoAvailability()
        // Probe whether the host app already has an active background audio session.
        DarwinNotifier.post(.cmdPing)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
    }

    deinit {
        for token in darwinTokens {
            token.invalidate()
        }
    }

    override func textWillChange(_ textInput: UITextInput?) {
        super.textWillChange(textInput)
        // Reset live range ownership when switching input fields so we never
        // delete text from a newly focused field.
        insertionTracker.reset()
        viewModel.detachedInsertText = nil
        viewModel.canUndoLastDictation = false
        viewModel.needsInputModeSwitchKey = needsInputModeSwitchKey
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        updateUndoAvailability()
    }

    // MARK: - Setup

    private func embedSwiftUIView() {
        let rootView = KeyboardView(viewModel: viewModel)
        let host = UIHostingController(rootView: rootView)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.backgroundColor = .clear

        addChild(host)
        view.addSubview(host.view)
        host.didMove(toParent: self)

        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        hostingController = host
    }

    private func configureCallbacks() {
        viewModel.onStartWarm = { [weak self] in
            guard let self else { return }
            self.startImpactFeedback.impactOccurred()
            self.startImpactFeedback.prepare()
            self.viewModel.detachedInsertText = nil
            self.viewModel.canUndoLastDictation = false
            DarwinNotifier.post(.cmdStart)
        }

        viewModel.onStop = { [weak self] in
            guard let self else { return }
            self.lightImpactFeedback.impactOccurred()
            self.lightImpactFeedback.prepare()
            DarwinNotifier.post(.cmdStop)
        }

        viewModel.onCancel = { [weak self] in
            guard let self else { return }
            self.lightImpactFeedback.impactOccurred()
            self.lightImpactFeedback.prepare()
            self.insertionTracker.reset()
            self.viewModel.detachedInsertText = nil
            self.viewModel.canUndoLastDictation = false
            DarwinNotifier.post(.cmdCancel)
        }

        viewModel.onEnterCancelZone = { [weak self] in
            guard let self else { return }
            self.warningFeedback.notificationOccurred(.warning)
            self.warningFeedback.prepare()
        }

        viewModel.onUndoLastDictation = { [weak self] in
            guard let self else { return }
            guard let deleteCount = self.insertionTracker.consumeUndoLastCommit(
                documentContextBeforeInput: self.textDocumentProxy.documentContextBeforeInput
            ) else {
                self.updateUndoAvailability()
                return
            }
            self.lightImpactFeedback.impactOccurred()
            self.lightImpactFeedback.prepare()
            for _ in 0..<deleteCount {
                self.textDocumentProxy.deleteBackward()
            }
            self.updateUndoAvailability()
        }

        viewModel.onInsertDetached = { [weak self] text in
            guard let self else { return }
            self.textDocumentProxy.insertText(text)
            self.insertionTracker.markManualInsertCompleted(insertedText: text)
            self.viewModel.detachedInsertText = nil
            self.updateUndoAvailability()
        }

        viewModel.onDismissDetached = { [weak self] in
            self?.viewModel.detachedInsertText = nil
        }

        viewModel.onInsertSpace = { [weak self] in
            guard let self else { return }
            self.textDocumentProxy.insertText(" ")
            self.updateUndoAvailability()
        }

        viewModel.onInsertReturn = { [weak self] in
            guard let self else { return }
            self.textDocumentProxy.insertText("\n")
            self.updateUndoAvailability()
        }

        viewModel.onDeleteBackward = { [weak self] in
            guard let self else { return }
            self.textDocumentProxy.deleteBackward()
            self.updateUndoAvailability()
        }

        viewModel.onNextKeyboard = { [weak self] in
            self?.advanceToNextInputMode()
        }
    }

    // MARK: - Darwin Notification IPC

    private func registerDarwinObservers() {
        darwinTokens = [
            DarwinNotifier.observe(.stateChanged) { [weak self] in
                self?.refreshFromSharedStore(applyTranscript: false)
            },
            DarwinNotifier.observe(.transcriptChanged) { [weak self] in
                self?.refreshFromSharedStore(applyTranscript: true)
            },
            DarwinNotifier.observe(.hostPong) { [weak self] in
                guard let self else { return }
                let snapshot = KeyboardSharedState.readSnapshot()
                self.viewModel.applySnapshot(snapshot, forceWarm: true)
            },
        ]
    }

    private func refreshFromSharedStore(applyTranscript: Bool) {
        let snapshot = KeyboardSharedState.readSnapshot()
        viewModel.applySnapshot(snapshot)

        guard applyTranscript else {
            updateUndoAvailability()
            return
        }

        let action = insertionTracker.apply(
            snapshot: snapshot,
            documentContextBeforeInput: textDocumentProxy.documentContextBeforeInput
        )

        switch action {
        case .none:
            break
        case let .edit(deleteBackwardCount, insertText):
            for _ in 0..<deleteBackwardCount {
                textDocumentProxy.deleteBackward()
            }
            if !insertText.isEmpty {
                textDocumentProxy.insertText(insertText)
            }
            viewModel.detachedInsertText = nil
            DarwinNotifier.post(.keyboardConsumed)
        case let .detached(availableText):
            viewModel.detachedInsertText = availableText
        }

        updateUndoAvailability()
        if snapshot.phase == .final && insertionTracker.lastCommittedText != nil {
            DispatchQueue.main.async { [weak self] in
                self?.updateUndoAvailability()
            }
        }
    }

    private func updateUndoAvailability() {
        viewModel.canUndoLastDictation = insertionTracker.canUndoLastCommit(
            documentContextBeforeInput: textDocumentProxy.documentContextBeforeInput
        )
    }
}
