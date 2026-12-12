import Foundation

// MARK: - Pending Learning Buffer, Survival Confirmation & Typo Rollback

extension InputEngine {
    func enqueuePendingCommit(word: String, insertedText: String, pinyin: String) {
        pendingCommitSeq &+= 1
        let item = PendingCommit(
            id: pendingCommitSeq,
            word: word,
            insertedText: insertedText,
            pinyin: pinyin,
            committedAt: nowProvider()
        )
        pendingCommits.append(item)
        while pendingCommits.count > 3 {
            let oldest = pendingCommits.removeFirst()
            if oldest.backspacedChars == 0 && !oldest.needsHostVerification {
                confirmPendingCommit(oldest)
            }
        }
        schedulePendingConfirmTimer()
    }

    func schedulePendingConfirmTimer() {
        pendingConfirmWorkItem?.cancel()
        pendingConfirmWorkItem = nil

        guard learningConfirmDelaySeconds > 0 else {
            confirmAllUneditedPendingCommits()
            return
        }

        let now = nowProvider()
        guard let earliest = pendingCommits
            .filter({ $0.backspacedChars == 0 && !$0.needsHostVerification })
            .map(\.committedAt)
            .min() else {
            return
        }

        let remaining = max(0.05, learningConfirmDelaySeconds - (now - earliest))
        let work = DispatchWorkItem { [weak self] in
            self?.confirmMaturePendingCommits()
        }
        pendingConfirmWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
    }

    func confirmMaturePendingCommits() {
        let now = nowProvider()
        var stillPending: [PendingCommit] = []
        for commit in pendingCommits {
            if !commit.needsHostVerification && commit.backspacedChars == 0 && (now - commit.committedAt) >= learningConfirmDelaySeconds - 0.02 {
                confirmPendingCommit(commit)
            } else {
                stillPending.append(commit)
            }
        }
        pendingCommits = stillPending
        if !pendingCommits.isEmpty {
            schedulePendingConfirmTimer()
        } else {
            pendingConfirmWorkItem = nil
        }
    }

    func confirmAllUneditedPendingCommits() {
        pendingConfirmWorkItem?.cancel()
        pendingConfirmWorkItem = nil
        guard !pendingCommits.isEmpty else { return }
        let items = pendingCommits
        pendingCommits.removeAll(keepingCapacity: true)
        for commit in items {
            if commit.backspacedChars > 0 {
                let shouldReject = commit.backspacedChars >= rejectionThreshold(for: commit)
                rollbackPendingCommit(commit, applyRejection: shouldReject)
            } else if commit.needsHostVerification {
                // Host didn't confirm survival after a destructive shortcut (⌘Z/⌥⌫/⌘⌫) -> safely discard without writing
                continue
            } else {
                confirmPendingCommit(commit)
            }
        }
    }

    func confirmPendingCommit(_ commit: PendingCommit) {
        lexicon.recordUsage(word: commit.word, pinyin: commit.pinyin)
        clearSuppression(forWord: commit.word)
    }

    func rejectionThreshold(for commit: PendingCommit) -> Int {
        max(1, (commit.word.count + 1) / 2)
    }

    func rollbackPendingCommit(_ commit: PendingCommit, applyRejection: Bool) {
        if applyRejection {
            lexicon.recordRejection(word: commit.word, pinyin: commit.pinyin)
            addSuppression(word: commit.word, pinyin: commit.pinyin, permanentInSession: false)
        }
    }

    /// Track Backspace keystrokes outside composition to detect immediate deletion of a just-committed typo.
    func handlePendingCommitBackspace() {
        pendingConfirmWorkItem?.cancel()
        pendingConfirmWorkItem = nil
        guard !pendingCommits.isEmpty else { return }

        let now = nowProvider()
        var last = pendingCommits.removeLast()
        guard !last.cursorMovedAway && (now - last.committedAt) <= rollbackWindowSeconds else {
            // Outside rollback window or cursor moved elsewhere -> keep unedited commit eligible for normal confirmation
            pendingCommits.append(last)
            schedulePendingConfirmTimer()
            return
        }

        last.backspacedChars += 1
        let targetDeleteLen = max(1, last.insertedText.count)
        if last.backspacedChars >= targetDeleteLen {
            // User deleted the entire just-committed word -> cancel learning and strip priority in cooldown
            rollbackPendingCommit(last, applyRejection: true)
        } else {
            // Partially deleted -> keep in buffer with timer paused; if user finishes deleting or starts retyping, roll back!
            pendingCommits.append(last)
        }
    }

    /// When user starts typing a new word immediately after partially backspacing the previous commit
    /// (e.g. typed "输人", deleted "人", now typing "ru"), treat the previous commit as a typo and roll it back.
    func rollbackPartiallyDeletedPendingIfNeeded() {
        guard let last = pendingCommits.last, last.backspacedChars > 0 else { return }
        pendingConfirmWorkItem?.cancel()
        pendingConfirmWorkItem = nil
        pendingCommits.removeLast()
        let shouldReject = last.backspacedChars >= rejectionThreshold(for: last)
        rollbackPendingCommit(last, applyRejection: shouldReject)
    }

    /// Reconcile pending commits against real host editor text (catches `⌘Z`, `⌥⌫`, `⌘⌫`, `⌘X`,
    /// and mouse-select + single Backspace whenever the host exposes `attributedSubstring` or `AXValue`).
    func reconcilePendingCommitsWithHostText(oldText: String, newText: String) {
        guard !pendingCommits.isEmpty else { return }
        let now = nowProvider()
        var remaining: [PendingCommit] = []

        for commit in pendingCommits {
            let age = now - commit.committedAt
            if commit.needsHostVerification {
                let tailWindow = String(newText.suffix(commit.word.count + 16))
                if tailWindow.contains(commit.word) {
                    confirmPendingCommit(commit)
                } else {
                    rollbackPendingCommit(commit, applyRejection: true)
                }
            } else if age <= rollbackWindowSeconds,
                      !commit.cursorMovedAway,
                      oldText.count > newText.count,
                      (oldText.hasSuffix(commit.insertedText) || oldText.hasSuffix(commit.word)),
                      !newText.hasSuffix(commit.word),
                      (newText.isEmpty ? (oldText.count <= commit.insertedText.count + 4) : oldText.hasPrefix(newText)) {
                // Mouse-selected deletion or external tail deletion removed the just-committed word!
                rollbackPendingCommit(commit, applyRejection: true)
            } else {
                remaining.append(commit)
            }
        }
        pendingCommits = remaining
        if !pendingCommits.isEmpty {
            schedulePendingConfirmTimer()
        }
    }

    // MARK: - Session Suppression Helpers

    private static func wordsMatch(_ lhs: String, _ rhs: String) -> Bool {
        rhs.allSatisfy(\.isASCII) ? (lhs.caseInsensitiveCompare(rhs) == .orderedSame) : (lhs == rhs)
    }

    func pruneExpiredSuppressions(now: TimeInterval) {
        suppressedEntries.removeAll { !$0.permanentInSession && (now - $0.suppressedAt) > sessionSuppressionTTLSeconds }
    }

    func addSuppression(word: String, pinyin: String, permanentInSession: Bool) {
        let now = nowProvider()
        pruneExpiredSuppressions(now: now)
        let existingPerm = suppressedEntries.first(where: { Self.wordsMatch($0.word, word) })?.permanentInSession ?? false
        suppressedEntries.removeAll { Self.wordsMatch($0.word, word) }
        suppressedEntries.append(SuppressedEntry(
            word: word,
            pinyin: pinyin,
            suppressedAt: now,
            permanentInSession: permanentInSession || existingPerm
        ))
        if suppressedEntries.count > 64 {
            suppressedEntries.removeFirst(suppressedEntries.count - 64)
        }
    }

    func clearSuppression(forWord word: String) {
        suppressedEntries.removeAll { Self.wordsMatch($0.word, word) }
    }

    func suppressionMatch(for word: String) -> SuppressedEntry? {
        guard !suppressedEntries.isEmpty else { return nil }
        pruneExpiredSuppressions(now: nowProvider())
        return suppressedEntries.first { Self.wordsMatch($0.word, word) }
    }

    func activeUnprioritizedWords() -> Set<String> {
        guard !suppressedEntries.isEmpty else { return [] }
        pruneExpiredSuppressions(now: nowProvider())
        guard !suppressedEntries.isEmpty else { return [] }
        return Set(suppressedEntries.map(\.word))
    }

    func isSuppressed(word: String) -> Bool {
        suppressionMatch(for: word) != nil
    }

    /// Apply session suppression rules to a candidate list:
    /// - Explicitly right-click deleted candidates (`permanentInSession`) are hidden from the visible list
    ///   (unless hiding them would leave the list completely empty).
    /// - Backspace-rolled-back candidates (`!permanentInSession`) are NOT penalized or pushed to the bottom;
    ///   their user/context/AI priority boosts have already been stripped so they remain at their natural
    ///   default base-lexicon rank.
    func applySessionSuppression(to list: [Candidate]) -> [Candidate] {
        guard !suppressedEntries.isEmpty, !list.isEmpty else { return list }
        pruneExpiredSuppressions(now: nowProvider())
        guard !suppressedEntries.isEmpty else { return list }

        var normal: [Candidate] = []
        var hiddenPermanent: [Candidate] = []

        for cand in list {
            if let match = suppressionMatch(for: cand.text), match.permanentInSession {
                hiddenPermanent.append(cand)
            } else {
                normal.append(cand)
            }
        }

        return normal.isEmpty ? hiddenPermanent : normal
    }
}
