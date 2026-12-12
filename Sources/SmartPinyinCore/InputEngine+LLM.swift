import Foundation

// MARK: - Layer 2: Local Offline MLX LLM Prediction & Candidate Merging

extension InputEngine {
    func shouldTriggerNextPrediction(after committed: String) -> Bool {
        guard !committed.isEmpty else { return false }
        let trimmed = committed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let lastScalar = committed.unicodeScalars.last else { return false }
        if !isChineseMode {
            // In English mode, Space commits append a trailing space (`"hello "`), so allow continuous
            // AI next-word recommendations whenever the word before trailing horizontal space ends with a letter/digit.
            if lastScalar == "\n" || lastScalar == "\r" {
                return false
            }
            let strippedTail = committed.reversed().drop(while: { $0 == " " || $0 == "\t" })
            guard let wordLast = strippedTail.first?.unicodeScalars.last else { return false }
            if CharacterSet.punctuationCharacters.contains(wordLast)
                || CharacterSet.symbols.contains(wordLast)
                || CharacterSet.whitespacesAndNewlines.contains(wordLast) {
                return false
            }
            return true
        }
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
        let enMode = !isChineseMode
        let prefEn = !isChineseMode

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
            // after rerank; multi-syllable requests 12 items so exact matches + proactive AI continuations both fit.
            let llmMax = (segs.first?.spans.count == 1) ? max(15, self.settings.pageSize * 3) : 12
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
                guard self.predictionGeneration == gen,
                      self.isChineseMode == !enMode,
                      self.panelMode == .composing else { return }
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
            // Strict mode separation:
            // - Chinese mode: drop all English candidates (`llm_english` or pure ASCII)
            // - English mode: keep only English/ASCII candidates
            let itemIsEnglish = (item.source == "llm_english") || item.text.allSatisfy(\.isASCII)
            if isChineseMode && itemIsEnglish { continue }
            if !isChineseMode && !itemIsEnglish { continue }
            let finalText: String
            if !isChineseMode {
                finalText = Self.applyEnglishCasing(item.text, rawInput: rawInput)
            } else {
                finalText = item.text
            }
            let existing = byText[finalText] ?? byText[item.text]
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
            let defaultBadge: String?
            switch source {
            case .llmEnglish: defaultBadge = "AI·EN"
            case .llmGenerated: defaultBadge = "AI预测"
            default: defaultBadge = nil
            }
            let badge = item.annotation ?? existing?.annotation ?? defaultBadge

            let finalConsumedLen = (source == .llmEnglish) ? rawInputLength : consumedLen

            promoted.append(Candidate(
                text: finalText,
                pinyin: item.pinyin.isEmpty ? (existing?.pinyin ?? "") : item.pinyin,
                consumedInputLength: finalConsumedLen,
                consumedSyllables: consumedSyls,
                score: item.score,
                source: source,
                annotation: badge
            ))
        }

        // Rebuild after LLM:
        // - Preserve high-frequency Chinese anchors while applying the ~1/4 AI/auxiliary quota directly
        //   across the front window for BOTH single-syllable and multi-syllable inputs (never buried
        //   behind dozens of offline phrases in the tail).
        let shouldPinAnchors = isChineseMode
        var merged: [Candidate]
        if shouldPinAnchors {
            let window = max(settings.pageSize, min(27, settings.pageSize * 3))
            let isMultiSyl = primarySpans.count >= 2
            let isCompleteSingleSyl = (!isMultiSyl && (primarySpans.first?.isComplete == true))

            func offlineScore(for text: String) -> Double {
                byText[text]?.score ?? 0
            }

            func mergeLLMWithOfflineDominance(llmFirst: [Candidate], baseRest: [Candidate]) -> [Candidate] {
                var result: [Candidate] = []
                var li = 0
                var bi = 0
                while li < llmFirst.count && bi < baseRest.count {
                    let lc = llmFirst[li]
                    let bc = baseRest[bi]
                    let bOff = offlineScore(for: bc.text)
                    let lOff = offlineScore(for: lc.text)
                    let lIsPureLLMGen = (lc.source == .llmGenerated || lc.source == .llmEnglish) && byText[lc.text] == nil
                    if !lIsPureLLMGen && bOff >= lOff + 1.5 {
                        result.append(bc)
                        bi += 1
                    } else {
                        result.append(lc)
                        li += 1
                    }
                }
                while li < llmFirst.count { result.append(llmFirst[li]); li += 1 }
                while bi < baseRest.count { result.append(baseRest[bi]); bi += 1 }
                return result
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

                let orderedFull = mergeLLMWithOfflineDominance(llmFirst: llmFirst, baseRest: baseRest)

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

                // For 3+ syllable inputs (e.g. `buyciifj` -> `不要吃饭`), keep exact full-length words and the #1
                // full-sentence candidate at the top, then surface top sub-phrases (`不要`, `不要吃`) RIGHT ON PAGE 1
                // before secondary Viterbi sentences and single characters!
                let orderedChineseMulti: [Candidate]
                if primarySpans.count >= 3 && !mids.isEmpty {
                    var leadFull: [Candidate] = []
                    var secondarySentences: [Candidate] = []
                    var keptTopSentence = false
                    for c in orderedFull {
                        if c.source == .sentence {
                            if !keptTopSentence {
                                leadFull.append(c)
                                keptTopSentence = true
                            } else {
                                secondarySentences.append(c)
                            }
                        } else {
                            leadFull.append(c)
                        }
                    }
                    orderedChineseMulti = leadFull + Array(mids.prefix(8)) + secondarySentences + chars + Array(mids.dropFirst(8))
                } else {
                    orderedChineseMulti = orderedFull + mids + chars
                }

                // Interleave Chinese AI recommendations into the FRONT window so Page 1 (slot #4) and
                // Pages 2-3 reliably preserve the ~1/4 AI recommendation quota.
                let orderedAux = Self.prioritizeAuxiliaryCandidates(auxiliary)
                merged = Self.interleaveFrequencyChinese(
                    withAuxiliary: orderedAux,
                    chinese: orderedChineseMulti,
                    windowSize: window
                )
            } else {
                var chinese: [Candidate] = []
                for c in pool where seenMerge.insert(c.text).inserted {
                    if Self.isAuxiliaryCandidate(c) {
                        auxiliary.append(c)
                    } else if c.source != .rawInput {
                        chinese.append(c)
                    }
                }
                let orderedChinese: [Candidate]
                if isCompleteSingleSyl {
                    // Keep ultra-high-frequency complete-syllable anchors (的/得/地, 一/以/已, 对) frequency-sorted first,
                    // while letting LLM contextual rerank lift relevant homophones among remaining candidates.
                    let anchors = chinese
                        .filter { offlineScore(for: $0.text) >= 11.0 }
                        .sorted { offlineScore(for: $0.text) > offlineScore(for: $1.text) }
                    let anchorSet = Set(anchors.map(\.text))
                    let rest = chinese.filter { !anchorSet.contains($0.text) }
                    let promotedTexts = Set(promoted.map(\.text))
                    let llmRest = rest.filter { promotedTexts.contains($0.text) }
                    let baseRest = rest
                        .filter { !promotedTexts.contains($0.text) }
                        .sorted { offlineScore(for: $0.text) > offlineScore(for: $1.text) }
                    orderedChinese = anchors + mergeLLMWithOfflineDominance(llmFirst: llmRest, baseRest: baseRest)
                } else {
                    // Incomplete 1-letter initial (`h`, `j`, `sh`): let LLM contextual rerank surface context-matched
                    // characters (e.g. `会` after `产品评审`) ahead of comparable-frequency peers!
                    let promotedTexts = Set(promoted.map(\.text))
                    let llmChars = chinese.filter { promotedTexts.contains($0.text) }
                    let baseChars = chinese
                        .filter { !promotedTexts.contains($0.text) }
                        .sorted { offlineScore(for: $0.text) > offlineScore(for: $1.text) }
                    orderedChinese = mergeLLMWithOfflineDominance(llmFirst: llmChars, baseRest: baseChars)
                }
                let orderedAux = Self.prioritizeAuxiliaryCandidates(auxiliary)
                merged = Self.interleaveFrequencyChinese(
                    withAuxiliary: orderedAux,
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
            // English mode (`!isChineseMode`):
            // Combine LLM-ranked English words (`AI·EN` / `任务词` / `常用` / `EN`) with offline base candidates.
            // Hard guarantee: whenever `rawInput` is an exact complete word (e.g. `be`, `in`, `code`, `test`, `I`, `a`),
            // pin that exact word at #1 so Space NEVER replaces a complete typed word with a longer prefix (`before`)!
            var enMerged: [Candidate] = []
            var enSeenLower = Set<String>()
            for c in promoted where enSeenLower.insert(c.text.lowercased()).inserted {
                enMerged.append(c)
            }
            for c in baseCandidates where enSeenLower.insert(c.text.lowercased()).inserted {
                enMerged.append(c)
            }
            let lowRaw = rawInput.lowercased()
            if let exactIdx = enMerged.firstIndex(where: { $0.text.lowercased() == lowRaw }),
               exactIdx > 0 {
                let exactCand = enMerged[exactIdx]
                let isKnownWord = rawInput.count == 1
                    || exactCand.annotation == "任务词"
                    || exactCand.source == .userHistory
                    || lexicon.hasExactEnglishWord(lowRaw)
                if isKnownWord {
                    enMerged.remove(at: exactIdx)
                    enMerged.insert(exactCand, at: 0)
                }
            }
            merged = enMerged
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

    /// Prioritize Chinese AI recommendations (`AI推荐`/`AI预测`) ahead of task-context English and generic
    /// offline English words so generic English never starves the Page-1 ~1/4 AI recommendation slot.
    static func prioritizeAuxiliaryCandidates(_ items: [Candidate]) -> [Candidate] {
        var zhAI: [Candidate] = []
        var enAIOrTask: [Candidate] = []
        var enGeneric: [Candidate] = []
        for c in items {
            switch c.source {
            case .llmGenerated, .llmNextPredict:
                zhAI.append(c)
            case .llmEnglish:
                enAIOrTask.append(c)
            case .english:
                if c.annotation == "任务词" {
                    enAIOrTask.append(c)
                } else {
                    enGeneric.append(c)
                }
            default:
                enGeneric.append(c)
            }
        }
        return zhAI + enAIOrTask + enGeneric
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
        let requestedChineseMode = isChineseMode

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
                maxResults: self.settings.pageSize,
                englishMode: !requestedChineseMode
            )

            await MainActor.run {
                guard self.predictionGeneration == gen,
                      self.isChineseMode == requestedChineseMode,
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

                // Mode-pure next-input recommendations: Chinese mode shows Chinese only; English mode shows English only.
                let filteredRecs = resp.predictions.filter { item in
                    guard !self.isSuppressed(word: item.text) else { return false }
                    let isEn = (item.source == "llm_english") || item.text.allSatisfy(\.isASCII)
                    return requestedChineseMode ? !isEn : isEn
                }
                guard !filteredRecs.isEmpty else {
                    self.emitState()
                    return
                }
                self.nextPredictions = filteredRecs.map { item in
                    let src: CandidateSource = (item.source == "llm_english") ? .llmEnglish : .llmNextPredict
                    let displayText = requestedChineseMode ? item.text : item.text.lowercased()
                    return Candidate(
                        text: displayText,
                        pinyin: item.pinyin.isEmpty ? displayText.lowercased() : item.pinyin,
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
