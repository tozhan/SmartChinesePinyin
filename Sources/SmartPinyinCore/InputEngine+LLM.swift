import Foundation

// MARK: - Layer 2: Local Offline MLX LLM Prediction & Candidate Merging

extension InputEngine {
    func shouldTriggerNextPrediction(after committed: String) -> Bool {
        guard !committed.isEmpty else { return false }
        let trimmed = committed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let lastScalar = committed.unicodeScalars.last else { return false }
        // Never trigger next-input recommendations after punctuation, symbols, spaces, or newlines
        if CharacterSet.whitespacesAndNewlines.contains(lastScalar)
            || CharacterSet.punctuationCharacters.contains(lastScalar)
            || CharacterSet.symbols.contains(lastScalar) {
            return false
        }
        return true
    }

    func hideNextPredictions() {
        pendingLLMTask?.cancel()
        nextPredictions = []
        if panelMode == .nextPredict {
            panelMode = .hidden
            selectedIndex = 0
            llmStatus.isPredicting = false
            emitState()
        }
    }

    func scheduleLLMPinyinPrediction(emitStatus: Bool = true) {
        guard settings.enableLLMPrediction, !isInSecureField, !WindowContextReader.isSystemSecureInputActive() else { return }
        pendingLLMTask?.cancel()
        llmClient.cancelQueuedPredictions()
        predictionGeneration &+= 1
        let gen = predictionGeneration

        let taskId = contextStore.currentTaskId
        let contextText = contextStore.combinedLLMContext(extraSuffix: committedPrefix)
        let scheme = settings.scheme
        let raw = rawInput
        let segs = currentSegmentations
        let base = baseCandidates
        let rawLen = raw.count
        let enMode = isEnglishForced
        let prefEn = preferEnglishInCurrentInput

        llmStatus.isPredicting = true
        if emitStatus { emitState() }

        pendingLLMTask = Task { [weak self] in
            // 65ms burst debounce coalesces rapid touch-typing (8-12 keys/sec) so MLX runs once per pause
            // while Layer 1 updates the candidate bar instantaneously (< 1ms) on every single keystroke!
            try? await Task.sleep(nanoseconds: 65_000_000)
            guard !Task.isCancelled, let self else { return }

            let segSyllables = segs.prefix(3).map { $0.spans.map(\.syllable) }
            let segFlags = segs.prefix(3).map { $0.spans.map(\.isComplete) }

            // Single-syllable inputs need a wider LLM window so common chars (的/一/是) stay visible
            // after rerank; multi-syllable stays compact for latency.
            let llmMax = (segs.first?.spans.count == 1) ? max(15, self.settings.pageSize * 3) : 10
            let resp = await self.llmClient.predictPinyin(
                taskId: taskId,
                context: contextText,
                scheme: scheme,
                rawInput: raw,
                segmentations: segSyllables,
                isCompleteFlags: segFlags,
                baseCandidates: base,
                maxResults: llmMax,
                englishMode: enMode,
                preferEnglish: prefEn
            )

            await MainActor.run {
                guard self.predictionGeneration == gen, self.panelMode == .composing else { return }
                self.llmStatus.isPredicting = false

                guard let resp, resp.ok else {
                    self.llmStatus.connected = false
                    self.emitState()
                    return
                }

                self.llmStatus.connected = true
                self.llmStatus.lastLatencyMs = resp.latencyMs
                if resp.kvCacheHit {
                    self.llmStatus.kvCacheHits += 1
                }

                self.mergeLLMCandidates(resp.candidates, rawInputLength: rawLen, primarySpans: segs.first?.spans ?? [])
                self.emitState()
            }
        }
    }

    func mergeLLMCandidates(
        _ llmItems: [LLMClient.PredictedItem],
        rawInputLength: Int,
        primarySpans: [PinyinSpan]
    ) {
        guard !llmItems.isEmpty else { return }

        var byText: [String: Candidate] = [:]
        for c in baseCandidates {
            byText[c.text] = c
        }

        var promoted: [Candidate] = []
        var seen = Set<String>()

        for item in llmItems {
            guard !item.text.isEmpty, seen.insert(item.text).inserted else { continue }
            // Do not let LLM re-prioritize or inject a right-click deleted or temporarily rolled-back word;
            // non-permanent rollbacks still appear from `baseCandidates` at their default unboosted rank.
            guard !isSuppressed(word: item.text) else { continue }
            let existing = byText[item.text]
            let consumedLen: Int
            let consumedSyls: Int
            if let existing {
                consumedLen = existing.consumedInputLength
                consumedSyls = existing.consumedSyllables
            } else if let sylCount = item.consumedSyllables, sylCount > 0, sylCount <= primarySpans.count {
                consumedSyls = sylCount
                consumedLen = primarySpans[sylCount - 1].end
            } else {
                consumedLen = rawInputLength
                consumedSyls = primarySpans.count
            }

            let source: CandidateSource
            if item.source == "llm_english" {
                source = .llmEnglish
            } else if item.source == "llm_generated" {
                source = .llmGenerated
            } else {
                source = .llmReranked
            }
            let defaultBadge: String
            switch source {
            case .llmEnglish: defaultBadge = "AI·EN"
            case .llmGenerated: defaultBadge = "AI预测"
            default: defaultBadge = "AI"
            }
            let badge = item.annotation ?? defaultBadge

            let finalConsumedLen = (source == .llmEnglish) ? rawInputLength : consumedLen

            promoted.append(Candidate(
                text: item.text,
                pinyin: item.pinyin.isEmpty ? (existing?.pinyin ?? "") : item.pinyin,
                consumedInputLength: finalConsumedLen,
                consumedSyllables: consumedSyls,
                score: item.score,
                source: source,
                annotation: badge
            ))
        }

        // Rebuild after LLM:
        // - Single-syllable: Chinese by offline frequency (的 before 锝); EN/AI ≈1/4 early window
        // - Multi-syllable: keep whole-input phrases (LLM order first, then offline), NEVER bury them
        //   behind first-chars; only frequency-sort the single-char strip
        let shouldPinAnchors = !isEnglishForced && !preferEnglishInCurrentInput
        var merged: [Candidate]
        if shouldPinAnchors {
            let window = max(settings.pageSize, min(27, settings.pageSize * 3))
            let isMultiSyl = primarySpans.count >= 2

            func offlineScore(for text: String) -> Double {
                byText[text]?.score ?? 0
            }

            var auxiliary: [Candidate] = []
            var seenMerge = Set<String>()
            let pool = promoted + baseCandidates

            if isMultiSyl {
                // 1) Whole-input phrases: preserve LLM `promoted` order, then fill from base.
                //    If the LLM ranked an exact-match 3+ letter English word #1 (e.g. `cache` -> `Cache` over `擦车`),
                //    keep it eligible for Position #1 instead of forcing it into the auxiliary tail.
                let lowRaw = rawInput.lowercased()
                let llmExactEnWinner = (lowRaw.count >= 3
                    && promoted.first?.source == .llmEnglish
                    && promoted.first?.text.lowercased() == lowRaw) ? promoted.first?.text : nil
                var fullPhrases: [Candidate] = []
                for c in pool {
                    let allowExactEn = (c.text == llmExactEnWinner)
                    let isFull = c.consumedInputLength >= rawInputLength
                        && c.consumedSyllables >= primarySpans.count
                        && (!Self.isAuxiliaryCandidate(c) || allowExactEn)
                        && c.source != .rawInput
                    guard isFull, seenMerge.insert(c.text).inserted else { continue }
                    fullPhrases.append(c)
                }
                let promotedFullTexts = Set(promoted.filter {
                    $0.consumedInputLength >= rawInputLength && $0.consumedSyllables >= primarySpans.count
                }.map(\.text))
                let llmFirst = fullPhrases.filter { promotedFullTexts.contains($0.text) }
                let baseRest = fullPhrases
                    .filter { !promotedFullTexts.contains($0.text) }
                    .sorted { offlineScore(for: $0.text) > offlineScore(for: $1.text) }
                let orderedFull = llmFirst + baseRest

                // 2) Mid-length phrases + single chars (frequency-sorted)
                var midAndChars: [Candidate] = []
                for c in pool where seenMerge.insert(c.text).inserted {
                    if Self.isAuxiliaryCandidate(c) {
                        auxiliary.append(c)
                    } else if c.source != .rawInput {
                        midAndChars.append(c)
                    }
                }
                let chars = midAndChars
                    .filter { $0.consumedSyllables == 1 }
                    .sorted { offlineScore(for: $0.text) > offlineScore(for: $1.text) }
                let mids = midAndChars
                    .filter { $0.consumedSyllables != 1 }
                    .sorted { offlineScore(for: $0.text) > offlineScore(for: $1.text) }

                let tail = Self.interleaveFrequencyChinese(
                    withAuxiliary: auxiliary,
                    chinese: chars + mids,
                    windowSize: window
                )
                merged = orderedFull + tail
            } else {
                var chinese: [Candidate] = []
                for c in pool where seenMerge.insert(c.text).inserted {
                    if Self.isAuxiliaryCandidate(c) {
                        auxiliary.append(c)
                    } else if c.source != .rawInput {
                        chinese.append(c)
                    }
                }
                let orderedChinese = chinese.sorted { offlineScore(for: $0.text) > offlineScore(for: $1.text) }
                merged = Self.interleaveFrequencyChinese(
                    withAuxiliary: auxiliary,
                    chinese: orderedChinese,
                    windowSize: window
                )
            }
            for c in baseCandidates where c.source == .rawInput {
                if !merged.contains(where: { $0.text == c.text }) {
                    merged.append(c)
                }
            }
        } else {
            merged = promoted
            for c in baseCandidates where seen.insert(c.text).inserted {
                merged.append(c)
            }
        }
        mergedCandidates = applySessionSuppression(to: merged)
    }

    /// English / pure-AI suggestions that may take the ~1/4 auxiliary quota in the early window.
    static func isAuxiliaryCandidate(_ cand: Candidate) -> Bool {
        switch cand.source {
        case .english, .llmEnglish, .llmGenerated, .llmNextPredict:
            return true
        case .llmReranked, .lexicon, .sentence, .userHistory, .rawInput:
            return false
        }
    }

    /// Build a candidate list where:
    /// - Chinese items stay in frequency/score order (常用字 never after 低频字)
    /// - Auxiliary English/AI items occupy about 1/4 of the early `windowSize` slots (every 4th)
    /// - Remaining Chinese then remaining auxiliary follow after the window
    static func interleaveFrequencyChinese(
        withAuxiliary auxiliary: [Candidate],
        chinese: [Candidate],
        windowSize: Int
    ) -> [Candidate] {
        let window = max(4, windowSize)
        let auxQuota = max(1, window / 4)
        let zhQuota = window - auxQuota

        var zh = Array(chinese)
        var aux = Array(auxiliary)
        var result: [Candidate] = []
        var used = Set<String>()

        func takeZh() -> Candidate? {
            while let c = zh.first {
                zh.removeFirst()
                if used.insert(c.text).inserted { return c }
            }
            return nil
        }
        func takeAux() -> Candidate? {
            while let c = aux.first {
                aux.removeFirst()
                if used.insert(c.text).inserted { return c }
            }
            return nil
        }

        var zhTaken = 0
        var auxTaken = 0
        while result.count < window && (zhTaken < zhQuota || auxTaken < auxQuota) {
            // Pattern C C C A C C C A … — slot index % 4 == 3 is auxiliary.
            let wantAux = (result.count % 4 == 3) && auxTaken < auxQuota
            if wantAux, let a = takeAux() {
                result.append(a)
                auxTaken += 1
            } else if zhTaken < zhQuota, let z = takeZh() {
                result.append(z)
                zhTaken += 1
            } else if let a = takeAux() {
                result.append(a)
                auxTaken += 1
            } else if let z = takeZh() {
                result.append(z)
                zhTaken += 1
            } else {
                break
            }
        }

        while let z = takeZh() { result.append(z) }
        while let a = takeAux() { result.append(a) }
        return result
    }

    func scheduleLLMNextPrediction(debounceMs: UInt64 = 0, force: Bool = false) {
        guard settings.enableLLMPrediction && settings.enableNextInputPrediction else { return }
        guard !isInSecureField && !WindowContextReader.isSystemSecureInputActive() else { return }
        let typedCheck = contextStore.currentContextText()
        let contextText = contextStore.combinedLLMContext()
        guard !contextText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if !force && dismissedContextForAutoRec == typedCheck {
            return
        }

        pendingLLMTask?.cancel()
        predictionGeneration &+= 1
        let gen = predictionGeneration

        let taskId = contextStore.currentTaskId

        llmStatus.isPredicting = true
        emitState()

        pendingLLMTask = Task { [weak self] in
            if debounceMs > 0 {
                try? await Task.sleep(nanoseconds: debounceMs * 1_000_000)
                guard !Task.isCancelled else { return }
            }
            guard let self else { return }
            let resp = await self.llmClient.predictNext(
                taskId: taskId,
                context: contextText,
                maxResults: self.settings.pageSize
            )

            await MainActor.run {
                guard self.predictionGeneration == gen,
                      self.rawInput.isEmpty,
                      self.committedPrefix.isEmpty,
                      !self.isInSecureField,
                      (force || self.dismissedContextForAutoRec != typedCheck) else { return }
                self.llmStatus.isPredicting = false
                guard let resp, resp.ok, !resp.predictions.isEmpty else {
                    if resp == nil {
                        self.llmStatus.connected = false
                    }
                    self.emitState()
                    return
                }

                self.llmStatus.connected = true
                self.llmStatus.lastLatencyMs = resp.latencyMs
                if resp.kvCacheHit {
                    self.llmStatus.kvCacheHits += 1
                }

                let filteredRecs = resp.predictions.filter { !self.isSuppressed(word: $0.text) }
                guard !filteredRecs.isEmpty else {
                    self.emitState()
                    return
                }
                self.nextPredictions = filteredRecs.map { item in
                    let src: CandidateSource = (item.source == "llm_english") ? .llmEnglish : .llmNextPredict
                    return Candidate(
                        text: item.text,
                        pinyin: item.pinyin,
                        consumedInputLength: 0,
                        consumedSyllables: 0,
                        score: item.score,
                        source: src,
                        annotation: item.annotation ?? (src == .llmEnglish ? "AI·EN" : "AI推荐")
                    )
                }
                self.selectedIndex = 0
                self.panelMode = .nextPredict
                let acceptBadge = self.settings.effectiveAcceptKeyBadge
                self.preeditDisplay = "✨ AI 自动推荐（\(acceptBadge) 采纳 / 数字键选择 / 直接打字继续）"
                self.secondaryHint = ""
                self.emitState()
            }
        }
    }
}
