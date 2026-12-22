import Foundation

// MARK: - Layer 2: Local Offline MLX LLM Prediction & Candidate Merging

extension InputEngine {
    /// Context-conditioned normalized LLM log-probability (`norm_lp`) tiers:
    /// - Ultra-high (`>= -1.2`, ~30%+): eligible to claim Position #1 (including concise proactive continuations).
    /// - High (`>= -2.5`, ~8%+): promoted directly into front slots (#2/#3) instead of the #4/#8 auxiliary quota.
    static let ultraHighConfidenceLLMLogp: Double = -1.2
    static let highConfidenceLLMLogp: Double = -2.5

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
        let requestedChineseMode = isChineseMode
        let enMode = !isChineseMode || isEnglishForced
        let prefEn = !isChineseMode || isEnglishForced || preferEnglishInCurrentInput

        llmStatus.isPredicting = true
        if emitStatus { emitState() }

        pendingLLMTask = Task { [weak self] in
            // 35ms burst debounce coalesces rapid touch-typing while keeping total LLM arrival well inside
            // the <160ms human visual-reaction window so candidates settle BEFORE the user selects!
            try? await Task.sleep(nanoseconds: 35_000_000)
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
                      self.isChineseMode == requestedChineseMode,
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

                let elapsedSinceKey = self.lastComposingKeystrokeUptime > 0
                    ? max(0.0, self.nowProvider() - self.lastComposingKeystrokeUptime)
                    : 0.0
                // Layered candidate stability guard (calibrated for Qwen3-1.7B + zero Space-bar bait-and-switch):
                // - User moved selection (`selectedIndex > 0`) OR response arrived too late (> 0.65s): freeze Page 1.
                // - Fast arrival (<= 0.24s): full merge including #1 (ultra-high-confidence AI can take #1 cleanly).
                // - Medium arrival (0.24s .. 0.48s): freeze ONLY #1 to protect Space-bar muscle memory while letting
                //   high-confidence AI candidates immediately land in #2/#3 instead of being trapped at #4+!
                // - Late arrival (0.48s .. 0.65s): freeze #1-#3 and populate slots #4-#9.
                if self.selectedIndex > 0 || elapsedSinceKey > 0.65 {
                    self.emitState()
                    return
                }
                let freezeTopSlots: Int
                if elapsedSinceKey <= 0.24 {
                    freezeTopSlots = 0
                } else if elapsedSinceKey <= 0.48 {
                    freezeTopSlots = 1
                } else {
                    freezeTopSlots = 3
                }
                self.mergeLLMCandidates(
                    resp.candidates,
                    rawInputLength: rawLen,
                    primarySpans: segs.first?.spans ?? [],
                    freezeTopCount: freezeTopSlots
                )
                self.emitState()
            }
        }
    }

    func mergeLLMCandidates(
        _ llmItems: [LLMClient.PredictedItem],
        rawInputLength: Int,
        primarySpans: [PinyinSpan],
        freezeTopCount: Int = 0
    ) {
        guard !llmItems.isEmpty else { return }
        let priorFrozen: [Candidate] = freezeTopCount > 0 ? Array(mergedCandidates.prefix(freezeTopCount)) : []

        var byText: [String: Candidate] = [:]
        for c in baseCandidates {
            byText[c.text] = c
        }

        var promoted: [Candidate] = []
        var seen = Set<String>()
        var llmLogpByText: [String: Double] = [:]

        for item in llmItems {
            guard !item.text.isEmpty, seen.insert(item.text).inserted else { continue }
            // Do not let LLM re-prioritize or inject a right-click deleted or temporarily rolled-back word;
            // non-permanent rollbacks still appear from `baseCandidates` at their default unboosted rank.
            guard !isSuppressed(word: item.text) else { continue }
            // English mode stays strictly English-only; Chinese mode accepts both Chinese and basic English/AI·EN candidates.
            let itemIsEnglish = (item.source == "llm_english") || item.text.allSatisfy(\.isASCII)
            if !isChineseMode && !itemIsEnglish { continue }
            let finalText: String
            if itemIsEnglish {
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

            if let lp = item.llmLogp {
                if let prev = llmLogpByText[finalText] {
                    llmLogpByText[finalText] = max(prev, lp)
                } else {
                    llmLogpByText[finalText] = lp
                }
            }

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
        let shouldPinAnchors = isChineseMode && !isEnglishForced && !preferEnglishInCurrentInput
        var merged: [Candidate]
        if shouldPinAnchors {
            let window = max(settings.pageSize, min(27, settings.pageSize * 3))
            let isMultiSyl = primarySpans.count >= 2
            let isCompleteSingleSyl = (!isMultiSyl && (primarySpans.first?.isComplete == true))

            func offlineScore(for text: String) -> Double {
                byText[text]?.score ?? 0
            }
            func llmLogp(for text: String) -> Double? {
                llmLogpByText[text]
            }
            func isUltraHighConfAI(_ c: Candidate) -> Bool {
                guard c.source == .llmGenerated || c.source == .llmReranked else { return false }
                guard !c.text.allSatisfy(\.isASCII), let lp = llmLogp(for: c.text) else { return false }
                return lp >= Self.ultraHighConfidenceLLMLogp
            }
            func isHighConfAI(_ c: Candidate) -> Bool {
                guard c.source == .llmGenerated || c.source == .llmReranked else { return false }
                guard !c.text.allSatisfy(\.isASCII), let lp = llmLogp(for: c.text) else { return false }
                return lp >= Self.highConfidenceLLMLogp
            }
            func isLongerChineseExt(_ c: Candidate) -> Bool {
                !c.text.allSatisfy(\.isASCII) && c.text.count > primarySpans.count
            }
            func shouldPromoteGenToMain(_ c: Candidate) -> Bool {
                guard c.source == .llmGenerated, !c.text.allSatisfy(\.isASCII) else { return false }
                guard let lp = llmLogp(for: c.text) else { return false }
                if lp >= Self.ultraHighConfidenceLLMLogp { return true }
                return lp >= Self.highConfidenceLLMLogp && !isLongerChineseExt(c)
            }
            func shouldPromoteGenToFrontSlot(_ c: Candidate) -> Bool {
                guard c.source == .llmGenerated, !c.text.allSatisfy(\.isASCII) else { return false }
                guard let lp = llmLogp(for: c.text) else { return false }
                return lp >= Self.highConfidenceLLMLogp && lp < Self.ultraHighConfidenceLLMLogp && isLongerChineseExt(c)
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
                    let lUltra = isUltraHighConfAI(lc)
                    let lHigh = isHighConfAI(lc)
                    let offlineOverride = !lIsPureLLMGen && !lUltra && (
                        (lHigh && bOff >= lOff + 3.0) || (!lHigh && bOff >= lOff + 1.5)
                    )
                    if offlineOverride {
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
                    let allowMainGen = shouldPromoteGenToMain(c)
                    let isFull = c.consumedInputLength >= rawInputLength
                        && c.consumedSyllables >= primarySpans.count
                        && (!Self.isAuxiliaryCandidate(c) || allowExactEn || allowMainGen)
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
                var frontHighConfAI: [Candidate] = []
                for c in pool where seenMerge.insert(c.text).inserted {
                    if shouldPromoteGenToFrontSlot(c) {
                        frontHighConfAI.append(c)
                    } else if Self.isAuxiliaryCandidate(c) {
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
                var orderedChineseMulti: [Candidate]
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
                if !frontHighConfAI.isEmpty {
                    let leadingUltraCount = orderedChineseMulti.prefix(while: { isUltraHighConfAI($0) }).count
                    let insertAt = min(max(1, leadingUltraCount), orderedChineseMulti.count)
                    orderedChineseMulti.insert(contentsOf: frontHighConfAI.prefix(2), at: insertAt)
                    if frontHighConfAI.count > 2 {
                        auxiliary.insert(contentsOf: frontHighConfAI.dropFirst(2), at: 0)
                    }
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
                var frontHighConfAI: [Candidate] = []
                for c in pool where seenMerge.insert(c.text).inserted {
                    if shouldPromoteGenToMain(c) {
                        chinese.append(c)
                    } else if shouldPromoteGenToFrontSlot(c) {
                        frontHighConfAI.append(c)
                    } else if Self.isAuxiliaryCandidate(c) {
                        auxiliary.append(c)
                    } else if c.source != .rawInput {
                        chinese.append(c)
                    }
                }
                var orderedChinese: [Candidate]
                if isCompleteSingleSyl {
                    // Keep ultra-high-frequency complete-syllable anchors (的/得/地, 一/以/已, 对) frequency-sorted first,
                    // EXCEPT when an AI candidate has ultra-high contextual confidence (`>= -1.2`), which joins the front.
                    let ultraFront = chinese.filter { isUltraHighConfAI($0) }
                    let ultraSet = Set(ultraFront.map(\.text))
                    let anchors = chinese
                        .filter { !ultraSet.contains($0.text) && offlineScore(for: $0.text) >= 11.0 }
                        .sorted { offlineScore(for: $0.text) > offlineScore(for: $1.text) }
                    let anchorSet = Set(anchors.map(\.text))
                    let rest = chinese.filter { !ultraSet.contains($0.text) && !anchorSet.contains($0.text) }
                    let promotedTexts = Set(promoted.map(\.text))
                    let llmRest = rest.filter { promotedTexts.contains($0.text) }
                    let baseRest = rest
                        .filter { !promotedTexts.contains($0.text) }
                        .sorted { offlineScore(for: $0.text) > offlineScore(for: $1.text) }
                    orderedChinese = ultraFront + anchors + mergeLLMWithOfflineDominance(llmFirst: llmRest, baseRest: baseRest)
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
                if !frontHighConfAI.isEmpty {
                    let leadingUltraCount = orderedChinese.prefix(while: { isUltraHighConfAI($0) }).count
                    let insertAt = min(max(1, leadingUltraCount), orderedChinese.count)
                    orderedChinese.insert(contentsOf: frontHighConfAI.prefix(2), at: insertAt)
                    if frontHighConfAI.count > 2 {
                        auxiliary.insert(contentsOf: frontHighConfAI.dropFirst(2), at: 0)
                    }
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
            if (!isChineseMode || isEnglishForced),
               let exactIdx = enMerged.firstIndex(where: { $0.text.lowercased() == lowRaw }),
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
        let suppressed = applySessionSuppression(to: merged)
        if !priorFrozen.isEmpty {
            var llmEnhancedByText: [String: Candidate] = [:]
            for c in suppressed where llmEnhancedByText[c.text] == nil {
                llmEnhancedByText[c.text] = c
            }
            var stabilized: [Candidate] = []
            var seenFrozen = Set<String>()
            for c in priorFrozen where seenFrozen.insert(c.text).inserted {
                // Keep exact word order at #1-#3, but allow upgrading its badge/source (e.g. `AI`) if LLM confirmed it.
                if let enhanced = llmEnhancedByText[c.text], enhanced.annotation != nil {
                    stabilized.append(enhanced)
                } else {
                    stabilized.append(c)
                }
            }
            for c in suppressed where seenFrozen.insert(c.text).inserted {
                stabilized.append(c)
            }
            mergedCandidates = stabilized
        } else {
            mergedCandidates = suppressed
        }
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
                maxResults: min(6, self.settings.pageSize),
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

                // English mode stays strictly English-only; Chinese mode allows Chinese + contextual English (`AI·EN`).
                let filteredRecs = resp.predictions.filter { item in
                    guard !self.isSuppressed(word: item.text) else { return false }
                    let isEn = (item.source == "llm_english") || item.text.allSatisfy(\.isASCII)
                    return requestedChineseMode ? true : isEn
                }
                guard !filteredRecs.isEmpty else {
                    self.emitState()
                    return
                }
                self.nextPredictions = filteredRecs.map { item in
                    let src: CandidateSource = (item.source == "llm_english") ? .llmEnglish : .llmNextPredict
                    let isEn = (src == .llmEnglish) || item.text.allSatisfy(\.isASCII)
                    let displayText = isEn ? Self.applyEnglishCasing(item.text, rawInput: "") : item.text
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
