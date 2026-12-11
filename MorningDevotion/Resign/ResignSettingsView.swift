//
//  ResignSettingsView.swift
//  MorningDevotion
//

#if DEBUG
import SwiftUI

struct ResignSettingsView: View {
    @State private var model: ResignSettingsModel
    @State private var failureLines: [String] = []
    private let failureLog: FailureLogStore

    // Autoclosure: State keeps the first model even if the parent re-evaluates
    init(model: @autoclosure @escaping () -> ResignSettingsModel, failureLog: FailureLogStore) {
        _model = State(wrappedValue: model())
        self.failureLog = failureLog
    }

    var body: some View {
        List {
            LabeledContent("버전", value: ResignSettingsModel.versionText(Bundle.main.infoDictionary))
            LabeledContent("서명 만료", value: model.expiryText)
            LabeledContent("맥 상태") {
                if let text = model.statusText {
                    Text(text).multilineTextAlignment(.trailing)
                } else {
                    ProgressView()
                }
            }
            Section {
                HStack {
                    Button(ResignSettingsModel.resignButtonTitle) { Task { await model.resign() } }
                        .disabled(model.isSending)
                    if model.isSending {
                        Spacer()
                        ProgressView()
                    }
                }
            } footer: {
                if let message = model.resignMessage {
                    Text(message).font(.footnote)
                }
            }
            Section(FailureHistory.title) {
                if failureLines.isEmpty {
                    Text(FailureHistory.emptyText)
                } else {
                    ForEach(Array(failureLines.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.footnote)
                    }
                }
            }
        }
        .navigationTitle("설정")
        .task {
            failureLines = FailureHistory.lines(failureLog.recent(), calendar: .current)
            await model.loadStatus()
        }
    }
}
#endif
