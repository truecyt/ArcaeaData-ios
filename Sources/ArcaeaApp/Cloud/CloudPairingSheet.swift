import ArcaeaCore
import SwiftUI
import UIKit

@MainActor
struct CloudPairingSheet: View {
    @ObservedObject var cloud: CloudStore
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var key = ""
    @State private var showsScanner = false
    @State private var inputMessage: String?
    @State private var pairingTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            Form {
                Section("网页配对信息") {
                    Text("在网页档案中创建设备配对码，输入 10 位配对码或粘贴配对 JSON。")
                    TextField("10 位配对码 / 配对 JSON", text: $text, axis: .vertical)
                        .lineLimit(3...8)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .privacySensitive()
                    HStack {
                        Button {
                            if let pasted = UIPasteboard.general.string {
                                text = pasted
                                inputMessage = nil
                            } else {
                                inputMessage = "剪贴板中没有可用的文本。"
                            }
                        } label: {
                            Label("粘贴", systemImage: "doc.on.clipboard")
                        }
                        Spacer()
                        Button { showsScanner = true } label: {
                            Label("扫二维码", systemImage: "qrcode.viewfinder")
                        }
                    }
                    .buttonStyle(.borderless)
                }
                .disabled(cloud.isPairing)
                Section("端到端加密密钥（可选）") {
                    SecureField("43 位 Base64URL 密钥", text: $key)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .privacySensitive()
                    Text("加密档案可在绑定后补充密钥。二维码包含密钥时会自动读取。")
                        .font(.footnote)
                        .foregroundStyle(Ink.color(Ink.muted))
                }
                .disabled(cloud.isPairing)
                if let inputMessage {
                    Text(inputMessage)
                        .foregroundStyle(Ink.color(Ink.muted))
                }
                if let message = cloud.errorMessage {
                    Text(message)
                        .foregroundStyle(Ink.color(Ink.dangerText))
                }
                Section {
                    Button {
                        pairingTask = Task {
                            if await cloud.pair(text: text, key: key) { dismiss() }
                        }
                    } label: {
                        HStack {
                            Text("绑定档案")
                            if cloud.isPairing { ProgressView() }
                        }
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || cloud.isPairing || cloud.restoreFailed)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Ink.color(Ink.background))
            .navigationTitle("绑定网页档案")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        pairingTask?.cancel()
                        cloud.cancelPending()
                        dismiss()
                    }
                }
            }
            .sheet(isPresented: $showsScanner) {
                NavigationStack {
                    QrScannerView { value in
                        text = value
                        inputMessage = "已读取二维码，请确认后绑定档案。"
                        showsScanner = false
                    } onUnavailable: { message in
                        inputMessage = message
                        showsScanner = false
                    }
                    .ignoresSafeArea(edges: .bottom)
                    .navigationTitle("扫描配对二维码")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("返回") { showsScanner = false }
                        }
                    }
                }
            }
        }
        .tint(Ink.color(Ink.primary))
        .onDisappear {
            pairingTask?.cancel()
            if cloud.isPairing { cloud.cancelPending() }
            text = ""
            key = ""
        }
    }
}
