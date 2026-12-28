import Foundation
import CodeIslandCore

extension AppState {
    /// Reconcile the Orca conversations behind the Claude cards on screen.
    ///
    /// A coordinator conversation's own Claude turn ends with `Stop` once it
    /// has dispatched a worker, yet Orca keeps the conversation running until
    /// the worker's conversation settles. The hook handlers mark the Stop with
    /// `OrcaOrchestration.waitingOnWorkersKey`; this periodic read keeps two
    /// cases honest as well:
    ///  - an Orca conversation already running when the card settles for any
    ///    other reason is flipped back to `.running`;
    ///  - a card held running for its workers returns to idle (done) once
    ///    Orca reports no live workers.
    ///
    /// The database read runs off the main actor; an unreadable database
    /// (Orca not installed or older schema) leaves the cards untouched.
    func reconcileOrcaOrchestrationIfNeeded() {
        guard !orcaReconcileInFlight else { return }
        let orcaClaudeSessions = sessions.filter {
            $0.value.source == "claude"
                && $0.value.termBundleId == OrcaOrchestration.bundleIdentifier
        }.map(\.key)
        let ids = Set(orcaClaudeSessions).union(orcaWorkerWaitingSessions)
        guard !ids.isEmpty else { return }

        orcaReconcileInFlight = true
        Task.detached(priority: .utility) { [weak self] in
            let active = OrcaOrchestration.activeClaudeSessions(claudeSessionIds: ids)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.orcaReconcileInFlight = false
                guard let active else { return }
                self.applyOrcaOrchestration(active: active)
            }
        }
    }

    /// Apply one Orca-state read to the Claude cards it covers.
    private func applyOrcaOrchestration(active: Set<String>) {
        let backgroundLabel = AntigravityHookContract.backgroundTaskLabel
        var mutated = false
        let orcaClaudeSessions = sessions.filter {
            $0.value.source == "claude"
                && $0.value.termBundleId == OrcaOrchestration.bundleIdentifier
        }
        for (sessionId, session) in orcaClaudeSessions {
            if active.contains(sessionId) {
                if session.status == .idle {
                    sessions[sessionId]?.status = .running
                    sessions[sessionId]?.currentTool = backgroundLabel
                    sessions[sessionId]?.toolDescription = nil
                    mutated = true
                }
                orcaWorkerWaitingSessions.insert(sessionId)
            } else if orcaWorkerWaitingSessions.remove(sessionId) != nil {
                // The workers settled. A card we held carries our background
                // chip and settles to done; one whose own hook already moved
                // it on (a worker running a tool, a new prompt) is left alone.
                if sessions[sessionId]?.status == .running,
                   sessions[sessionId]?.currentTool == backgroundLabel {
                    sessions[sessionId]?.status = .idle
                    sessions[sessionId]?.currentTool = nil
                    sessions[sessionId]?.toolDescription = nil
                    sessions[sessionId]?.lastActivity = Date()
                    mutated = true
                }
            }
        }
        orcaWorkerWaitingSessions = orcaWorkerWaitingSessions.filter { sessions[$0] != nil }
        if mutated {
            refreshDerivedState()
            scheduleSave()
        }
    }
}
