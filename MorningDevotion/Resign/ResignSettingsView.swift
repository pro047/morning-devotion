//
//  ResignSettingsView.swift
//  MorningDevotion
//

#if DEBUG
import SwiftUI

struct ResignSettingsView: View {
    let model: ResignSettingsModel

    init(model: ResignSettingsModel) { self.model = model }

    var body: some View {
        List {
            LabeledContent("서명 만료", value: model.expiryText)
            LabeledContent("맥 상태") {
                if let text = model.statusText {
                    Text(text).multilineTextAlignment(.trailing)
                } else {
                    ProgressView()
                }
            }
            Section {
                Button("지금 갱신") { Task { await model.resign() } }
                    .disabled(model.isSending)
            } footer: {
                if let message = model.resignMessage {
                    Text(message).font(.footnote)
                }
            }
        }
        .navigationTitle("설정")
        .task { await model.loadStatus() }
    }
}
#endif
