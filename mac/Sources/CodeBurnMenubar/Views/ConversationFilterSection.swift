import SwiftUI

struct ConversationFilterSection: View {
    @Environment(AppStore.self) private var store
    @State private var isExpanded = false
    @State private var searchText = ""

    private var conversations: [ConversationUsage] {
        store.payload.current.conversations
    }

    private var selectedConversation: ConversationUsage? {
        guard let id = store.selectedConversationId else { return nil }
        return conversations.first { $0.id == id }
    }

    private var filteredConversations: [ConversationUsage] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return conversations }
        return conversations.filter { displayTitle($0).localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        if store.activeScope == .local && !conversations.isEmpty {
            CollapsibleSection(
                caption: L("Conversation"),
                isExpanded: $isExpanded,
                trailing: {
                    HStack(spacing: 6) {
                        Text(selectedConversation.map(displayTitle) ?? L("All conversations"))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let selectedConversation {
                            Text(selectedConversation.cost.asCompactCurrency())
                                .monospacedDigit()
                        }
                    }
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: 190, alignment: .trailing)
                }
            ) {
                VStack(alignment: .leading, spacing: 6) {
                    TextField(L("Search conversation titles"), text: $searchText)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11))

                    Button {
                        store.selectConversation(nil)
                        isExpanded = false
                    } label: {
                        HStack {
                            Text(L("All conversations"))
                            Spacer()
                            if store.selectedConversationId == nil {
                                Image(systemName: "checkmark")
                            }
                        }
                        .font(.system(size: 11.5, weight: .medium))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, 3)

                    ForEach(filteredConversations) { conversation in
                        Button {
                            store.selectConversation(conversation.id)
                            isExpanded = false
                        } label: {
                            ConversationFilterRow(
                                conversation: conversation,
                                isSelected: conversation.id == store.selectedConversationId
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    if filteredConversations.isEmpty {
                        Text(L("No conversations match this title."))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                            .padding(.vertical, 3)
                    }
                }
                .padding(.horizontal, 2)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }

    private func displayTitle(_ conversation: ConversationUsage) -> String {
        guard let title = conversation.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            return L("Untitled conversation")
        }
        return title
    }
}

private struct ConversationFilterRow: View {
    let conversation: ConversationUsage
    let isSelected: Bool

    private var title: String {
        guard let title = conversation.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            return L("Untitled conversation")
        }
        return title
    }

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text("\(conversation.provider) · \(conversation.date)")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            VStack(alignment: .trailing, spacing: 2) {
                Text(conversation.cost.asCompactCurrency())
                    .font(.system(size: 10.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Text(L("Cost"))
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
            }

            if isSelected {
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.brandAccent)
            }
        }
        .contentShape(Rectangle())
        .padding(.vertical, 4)
    }
}
