import SwiftUI

struct SettingsView: View {
    @ObservedObject private var store = AccountStore.shared

    private let intervals = [5, 10, 15, 30, 60]

    var body: some View {
        Form {
            Section {
                Picker("Intervalle de vérification", selection: $store.pollMinutes) {
                    ForEach(intervals, id: \.self) { Text("\($0) min").tag($0) }
                }
                .pickerStyle(.menu)
            } header: {
                Text("Vérification en arrière-plan")
            } footer: {
                Text("En mode Économie, les nouveaux messages sont relevés à cet intervalle. Les notifications peuvent attendre la prochaine vérification.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Mode de chaque compte") {
                ForEach(store.accounts) { account in
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(account.displayName).fontWeight(.medium)
                            Text(account.mode.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Picker("", selection: Binding(
                            get: { account.mode },
                            set: { store.setMode(account.id, $0) }
                        )) {
                            ForEach(AccountMode.allCases) { m in Text(m.label).tag(m) }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(width: 140)
                    }
                    .padding(.vertical, 4)
                }
            }

            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Label("\(AccountMode.alive.label) · \(AccountMode.alive.detail)", systemImage: "bolt.fill")
                    Label("\(AccountMode.polling.label) · \(AccountMode.polling.detail)", systemImage: "leaf.fill")
                    Label("\(AccountMode.manual.label) · \(AccountMode.manual.detail)", systemImage: "hand.tap.fill")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 460)
    }
}
