import SwiftUI

struct ConversationDetailView: View {
    @Environment(AppStore.self) private var store

    private var selectedConversation: ConversationUsage? {
        guard let id = store.selectedConversationId else { return nil }
        return store.payload.current.conversations.first { $0.id == id }
    }

    private var modelsByCost: [ModelEntry] {
        store.payload.current.topModels.sorted { $0.cost > $1.cost }
    }

    private var unpricedModels: [UnpricedModelEntry] {
        store.payload.current.unpricedModels.sorted {
            $0.model.localizedCaseInsensitiveCompare($1.model) == .orderedAscending
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button {
                    store.selectConversation(nil)
                } label: {
                    Label(L("All conversations"), systemImage: "chevron.left")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.plain)

                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)

            ConversationFilterSection()
            Divider().opacity(0.5)

            if let conversation = selectedConversation {
                VStack(alignment: .leading, spacing: 8) {
                    Text(displayTitle(conversation))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .truncationMode(.tail)

                    Text("\(conversation.provider) · \(conversation.date)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)

                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("Cost"))
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.secondary)
                            Text(conversation.cost.asCompactCurrency())
                                .font(.system(size: 30, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(
                                    LinearGradient(
                                        colors: [Theme.brandAccent, Theme.brandAccentDeep],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                )
                        }

                        Spacer()

                        VStack(alignment: .trailing, spacing: 2) {
                            Text(L("Calls"))
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.secondary)
                            Text(conversation.calls.asThousandsSeparated())
                                .font(.system(size: 12, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }

                    if store.selectedPayloadMayBeIncomplete {
                        Text(L("This total may be incomplete."))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 10)

                Divider().opacity(0.5)

                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 8) {
                        Text(L("Models"))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(L("Cost"))
                            .frame(width: 88, alignment: .trailing)
                        Text(L("Calls"))
                            .frame(width: 44, alignment: .trailing)
                    }
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)

                    ForEach(modelsByCost, id: \.name) { model in
                        ConversationModelCostRow(
                            name: model.name,
                            cost: model.cost,
                            calls: model.calls,
                            isEstimated: model.isEstimated
                        )
                    }

                    ForEach(unpricedModels, id: \.model) { model in
                        ConversationModelCostRow(
                            name: model.model,
                            cost: nil,
                            calls: model.calls,
                            isEstimated: false
                        )
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 12)
            } else {
                Text(L("No conversations match this title."))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
        }
    }

    private func displayTitle(_ conversation: ConversationUsage) -> String {
        guard let title = conversation.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            return L("Untitled conversation")
        }
        return title
    }
}

private struct ConversationModelCostRow: View {
    let name: String
    let cost: Double?
    let calls: Int
    let isEstimated: Bool

    var body: some View {
        HStack(spacing: 8) {
            Text(name)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(formattedCost)
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 88, alignment: .trailing)

            Text(calls.asThousandsSeparated())
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .trailing)
        }
        .padding(.vertical, 2)
    }

    private var formattedCost: String {
        guard let cost else { return "—" }
        let currency = CurrencyState.shared
        let amount = String(format: "%@%.4f", currency.symbol, cost * currency.rate)
        return isEstimated ? "≈\(amount)" : amount
    }
}
