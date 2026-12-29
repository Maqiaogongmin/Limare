import Foundation

struct ConversationSearchHit: Identifiable, Equatable, Sendable {
    var id: UUID { conversation.id }
    let conversation: ConversationRecord
    let matchedTitle: Bool
    let matchedMessageID: UUID?
    let snippet: String?
    let matchCount: Int
}

struct ConversationSearchResults: Equatable, Sendable {
    let query: String
    let tokens: [String]
    let projects: [ProjectRecord]
    let conversations: [ConversationSearchHit]

    var isEmpty: Bool {
        projects.isEmpty && conversations.isEmpty
    }
}

enum ConversationSearch {
    static func tokens(for query: String) -> [String] {
        query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
    }

    static func search(
        query: String,
        projects: [ProjectRecord],
        conversations: [ConversationRecord]
    ) -> ConversationSearchResults {
        let queryTokens = tokens(for: query)
        let activeConversations = conversations.filter { !$0.isNativeDelegationChild && !$0.isArchived }

        guard !queryTokens.isEmpty else {
            let unpinnedProjects = projects.filter { !$0.isPinned }
                .sorted { $0.updatedAt > $1.updatedAt }
            let pinnedProjects = projects.filter(\.isPinned)
                .sorted { ($0.pinnedAt ?? .distantPast, $0.updatedAt) > ($1.pinnedAt ?? .distantPast, $1.updatedAt) }
            let hits = activeConversations.map {
                ConversationSearchHit(
                    conversation: $0,
                    matchedTitle: true,
                    matchedMessageID: nil,
                    snippet: nil,
                    matchCount: 0
                )
            }
            return ConversationSearchResults(
                query: query,
                tokens: [],
                projects: unpinnedProjects + pinnedProjects,
                conversations: hits
            )
        }

        let matchingProjects = projects.filter { project in
            queryTokens.allSatisfy { containsToken(project.name, token: $0) }
        }

        var hits: [ConversationSearchHit] = []
        for conversation in activeConversations {
            if let hit = evaluate(conversation: conversation, queryTokens: queryTokens) {
                hits.append(hit)
            }
        }

        hits.sort { lhs, rhs in
            if lhs.matchedTitle != rhs.matchedTitle {
                return lhs.matchedTitle && !rhs.matchedTitle
            }
            return lhs.conversation.updatedAt > rhs.conversation.updatedAt
        }

        return ConversationSearchResults(
            query: query,
            tokens: queryTokens,
            projects: matchingProjects,
            conversations: hits
        )
    }

    static func searchArchived(
        query: String,
        projects: [ProjectRecord],
        conversations: [ConversationRecord]
    ) -> ConversationSearchResults {
        let queryTokens = tokens(for: query)
        let archivedConversations = conversations.filter { !$0.isNativeDelegationChild && $0.isArchived }
        let projectNamesByID = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0.name) })

        guard !queryTokens.isEmpty else {
            let sorted = archivedConversations.sorted {
                ($0.archivedAt ?? .distantPast, $0.updatedAt) > ($1.archivedAt ?? .distantPast, $1.updatedAt)
            }
            let hits = sorted.map {
                ConversationSearchHit(
                    conversation: $0,
                    matchedTitle: true,
                    matchedMessageID: nil,
                    snippet: nil,
                    matchCount: 0
                )
            }
            return ConversationSearchResults(
                query: query,
                tokens: [],
                projects: [],
                conversations: hits
            )
        }

        var hits: [ConversationSearchHit] = []
        for conversation in archivedConversations {
            let projectName = conversation.projectID.flatMap { projectNamesByID[$0] }
            if let hit = evaluate(conversation: conversation, projectName: projectName, queryTokens: queryTokens) {
                hits.append(hit)
            }
        }

        hits.sort { lhs, rhs in
            if lhs.matchedTitle != rhs.matchedTitle {
                return lhs.matchedTitle && !rhs.matchedTitle
            }
            return (lhs.conversation.archivedAt ?? .distantPast, lhs.conversation.updatedAt)
                > (rhs.conversation.archivedAt ?? .distantPast, rhs.conversation.updatedAt)
        }

        return ConversationSearchResults(
            query: query,
            tokens: queryTokens,
            projects: [],
            conversations: hits
        )
    }

    static func matches(
        conversation: ConversationRecord,
        query: String
    ) -> Bool {
        let queryTokens = tokens(for: query)
        guard !queryTokens.isEmpty else { return true }
        return evaluate(conversation: conversation, queryTokens: queryTokens) != nil
    }

    /// Returns only user prompts and each assistant turn's final reply (never intermediate
    /// execution-step narration, tool-calling messages, system notices, or runtime notices).
    static func searchableMessages(in messages: [ChatMessage]) -> [ChatMessage] {
        var result: [ChatMessage] = []
        var currentAssistantTurn: [ChatMessage] = []

        func flushAssistantTurn() {
            defer { currentAssistantTurn.removeAll(keepingCapacity: true) }
            guard let final = currentAssistantTurn.last,
                  final.runtimeNotice == nil,
                  final.toolCalls.isEmpty
            else { return }
            result.append(final)
        }

        for message in messages {
            if message.role == .user {
                flushAssistantTurn()
                if !message.isSystemNotice {
                    result.append(message)
                }
            } else {
                currentAssistantTurn.append(message)
            }
        }
        flushAssistantTurn()
        return result
    }

    private static func evaluate(
        conversation: ConversationRecord,
        projectName: String? = nil,
        queryTokens: [String]
    ) -> ConversationSearchHit? {
        let title = conversation.displayTitle
        let titleMatchedTokens = queryTokens.map { token in
            containsToken(title, token: token)
                || (projectName.map { containsToken($0, token: token) } ?? false)
        }
        let titleMatchesAll = titleMatchedTokens.allSatisfy { $0 }

        var tokensSatisfiedAcrossConversation = titleMatchedTokens
        var fullMatchMessage: (id: UUID, text: String)?
        var fullMatchCount = 0
        var preferredMatchMessage: (id: UUID, text: String)?
        var anyMatchMessage: (id: UUID, text: String)?
        var anyMatchCount = 0

        for message in searchableMessages(in: conversation.messages).reversed() {
            let attachmentText = message.attachments.isEmpty
                ? ""
                : message.attachments.map(\.filename).joined(separator: " ")

            var allInThisMessage = true
            var anyInThisMessage = false
            var matchesPreferredToken = false
            var matchedContentInThisMessage = false

            for (index, token) in queryTokens.enumerated() {
                let inContent = containsToken(message.content, token: token)
                let inAttachment = !inContent && !attachmentText.isEmpty && containsToken(attachmentText, token: token)
                if inContent || inAttachment {
                    anyInThisMessage = true
                    if inContent { matchedContentInThisMessage = true }
                    tokensSatisfiedAcrossConversation[index] = true
                    if !titleMatchedTokens[index] {
                        matchesPreferredToken = true
                    }
                } else {
                    allInThisMessage = false
                }
            }

            guard anyInThisMessage else { continue }
            let snippetSource = matchedContentInThisMessage ? message.content : attachmentText
            anyMatchCount += 1
            if anyMatchMessage == nil {
                anyMatchMessage = (message.id, snippetSource)
            }
            if matchesPreferredToken && preferredMatchMessage == nil {
                preferredMatchMessage = (message.id, snippetSource)
            }
            if allInThisMessage {
                fullMatchCount += 1
                if fullMatchMessage == nil {
                    fullMatchMessage = (message.id, snippetSource)
                }
            }
        }

        guard titleMatchesAll || fullMatchMessage != nil || tokensSatisfiedAcrossConversation.allSatisfy({ $0 }) else {
            return nil
        }

        let primaryMatch = fullMatchMessage ?? preferredMatchMessage ?? anyMatchMessage
        let matchCount = fullMatchMessage != nil ? fullMatchCount : anyMatchCount
        let snippet = primaryMatch.flatMap { makeSnippet(from: $0.text, tokens: queryTokens) }

        return ConversationSearchHit(
            conversation: conversation,
            matchedTitle: titleMatchesAll,
            matchedMessageID: primaryMatch?.id,
            snippet: snippet,
            matchCount: matchCount
        )
    }

    private static func containsToken(_ text: String, token: String) -> Bool {
        text.range(of: token, options: .caseInsensitive, locale: .current) != nil
    }

    static func makeSnippet(
        from text: String,
        tokens: [String],
        leadingContext: Int = 18,
        trailingContext: Int = 56
    ) -> String? {
        guard !text.isEmpty, !tokens.isEmpty else { return nil }
        var earliestMatch: Range<String.Index>?
        for token in tokens {
            if let range = text.range(of: token, options: .caseInsensitive, locale: .current) {
                if earliestMatch == nil || range.lowerBound < earliestMatch!.lowerBound {
                    earliestMatch = range
                }
            }
        }

        let rawSlice: Substring
        let hadLeadingTrim: Bool
        let hadTrailingTrim: Bool

        if let match = earliestMatch {
            let windowStart = text.index(match.lowerBound, offsetBy: -200, limitedBy: text.startIndex) ?? text.startIndex
            let windowEnd = text.index(match.upperBound, offsetBy: 300, limitedBy: text.endIndex) ?? text.endIndex
            rawSlice = text[windowStart..<windowEnd]
            hadLeadingTrim = windowStart > text.startIndex
            hadTrailingTrim = windowEnd < text.endIndex
        } else {
            let windowEnd = text.index(text.startIndex, offsetBy: 300, limitedBy: text.endIndex) ?? text.endIndex
            rawSlice = text[text.startIndex..<windowEnd]
            hadLeadingTrim = false
            hadTrailingTrim = windowEnd < text.endIndex
        }

        let normalized = rawSlice
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard !normalized.isEmpty else { return nil }

        var normalizedMatch: Range<String.Index>?
        for token in tokens {
            if let range = normalized.range(of: token, options: .caseInsensitive, locale: .current) {
                if normalizedMatch == nil || range.lowerBound < normalizedMatch!.lowerBound {
                    normalizedMatch = range
                }
            }
        }

        let start: String.Index
        let end: String.Index
        if let match = normalizedMatch {
            start = normalized.index(match.lowerBound, offsetBy: -leadingContext, limitedBy: normalized.startIndex) ?? normalized.startIndex
            end = normalized.index(match.upperBound, offsetBy: trailingContext, limitedBy: normalized.endIndex) ?? normalized.endIndex
        } else {
            start = normalized.startIndex
            end = normalized.index(start, offsetBy: leadingContext + trailingContext, limitedBy: normalized.endIndex) ?? normalized.endIndex
        }

        var snippet = String(normalized[start..<end]).trimmingCharacters(in: .whitespaces)
        if hadLeadingTrim || start > normalized.startIndex {
            snippet = "…" + snippet
        }
        if hadTrailingTrim || end < normalized.endIndex {
            snippet += "…"
        }
        return snippet
    }
}
